# frozen_string_literal: true

module AxumDsl
  module Db
    # The SQLite backend: everything that is specific to the database lives here, and the emitter reaches it
    # through four narrow calls (`deps`, `items`, `start_lines` and, from Db, `fn_name`), so a later adapter
    # is another module with the same four. Plain rusqlite connections: one writer thread and a few reader threads,
    # each owning a connection, fed boxed closures through a queue; the user's SQL is a constant in the crate, byte
    # for byte, bound with rusqlite's named parameters.
    module Sqlite
      RUST = { "i64" => "i64", "string" => "String", "f64" => "f64", "bool" => "bool", "time" => "String" }.freeze

      # How startup checks a prepared statement (the number in DB_STATEMENTS): 0 only that the SQL prepares,
      # 1 that it returns at least one column, 2 that its column names are the record's field names.
      CHECK = { "execute" => 0, "scalar" => 1, "scalar_list" => 1, "one" => 2, "list" => 2 }.freeze

      module_function

      # The Cargo.toml dependency lines this backend needs.
      def deps
        ["rusqlite = { version = \"0.42\", features = [\"bundled\", \"hooks\", \"functions\"] }"]
      end

      # The statements at the top of main that open the database before anything is served. A database that
      # cannot be opened, migrated or checked stops the server with a message and exit status 2, like a
      # setting that cannot load.
      def start_lines
        ["    if let Err(message) = db_open().await {",
         "        eprintln!(\"{message}\");",
         "        std::process::exit(2);",
         "    }"]
      end

      # The first statements of main when the binary is started with `--schema-check`: the startup checks on a fresh
      # in-memory database, then exit, before the settings are read or anything is bound (db_schema_check).
      def schema_check_lines
        ["    if std::env::args().nth(1).as_deref() == Some(\"--schema-check\") {",
         "        std::process::exit(db_schema_check());",
         "    }"]
      end

      # The Rust items of a service with a database, as [declaration, what, lines] triples: the declaration
      # carries the DSL line the emitter maps the lines back to (nil for the shared runtime).
      ALL_TABLES_MASK = 0xffff_ffff_ffff_ffff

      # Maps every declared table (schema + migrations, including virtual FTS5 tables) to a bit 0..63.
      def table_index(ir)
        names = ir["tables"].to_a.map { |t| (t.is_a?(Hash) ? t["name"] : t).to_s.downcase }
        sql_sources = [ir["schema_sql"], *(ir.dig("migrations", "files") || []).map { |m| m["sql"] }]
        sql_sources.each do |sql|
          sql.to_s.scan(/CREATE\s+(?:VIRTUAL\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?["`]?([a-zA-Z_][a-zA-Z0-9_]*)["`]?/i) do |match|
            names << match[0].downcase
          end
        end
        names.uniq!
        names.sort!
        return {} if names.size > 64

        names.each_with_index.to_h
      end

      # Replaces single-quoted strings and SQL comments with spaces for safe identifier/keyword analysis.
      def strip_sql_literals(sql)
        sql.gsub(/'(?:''|[^'])*'|--[^\n]*|\/\*.*?\*\//m, " ")
      end

      # Extracts `:name` parameters in SQLite's first-appearance positional order (outside quotes and comments).
      # SQLite assigns 1-based indices to `:name` parameters in first-appearance order (reusing the same index on
      # repeats), so `rusqlite::params![...]` binds directly by index with zero sqlite3_bind_parameter_index lookups
      # while keeping `:name` intact in the SQL constant for `--console`. Returns nil if any non-colon placeholder appears.
      def positional_arg_order(sql, args)
        return [] if args.empty?

        arg_set = args.to_h { |n, _| [n, true] }
        used = []
        seen = {}
        i = 0
        len = sql.bytesize
        while i < len
          ch = sql.getbyte(i)
          if ch == 39 # '...'
            i += 1
            while i < len
              if sql.getbyte(i) == 39
                if i + 1 < len && sql.getbyte(i + 1) == 39
                  i += 2
                else
                  i += 1
                  break
                end
              else
                i += 1
              end
            end
          elsif ch == 34 # "..."
            i += 1
            while i < len
              if sql.getbyte(i) == 34
                if i + 1 < len && sql.getbyte(i + 1) == 34
                  i += 2
                else
                  i += 1
                  break
                end
              else
                i += 1
              end
            end
          elsif ch == 45 && i + 1 < len && sql.getbyte(i + 1) == 45 # -- comment
            nl = sql.byteindex("\n", i)
            i = nl ? nl + 1 : len
          elsif ch == 47 && i + 1 < len && sql.getbyte(i + 1) == 42 # /* comment */
            close = sql.byteindex("*/", i + 2)
            i = close ? close + 2 : len
          elsif ch == 63 || ch == 64 || ch == 36 # ?, @, $
            return nil
          elsif ch == 58 # ':'
            prev = i > 0 ? sql.getbyte(i - 1) : 0
            prev_ok = prev != 58 && !((prev >= 48 && prev <= 57) || (prev >= 65 && prev <= 90) || (prev >= 97 && prev <= 122) || prev == 95)
            nxt = i + 1 < len ? sql.getbyte(i + 1) : 0
            nxt_ok = (nxt >= 65 && nxt <= 90) || (nxt >= 97 && nxt <= 122) || nxt == 95
            if prev_ok && nxt_ok
              j = i + 2
              while j < len
                b = sql.getbyte(j)
                break unless (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
                j += 1
              end
              name = sql.byteslice(i + 1, j - i - 1)
              return nil unless arg_set[name]

              unless seen[name]
                seen[name] = true
                used << name
              end
              i = j
              next
            end
            i += 1
          else
            i += 1
          end
        end
        used
      end

      # Parses exact SET column names of a plain `UPDATE t SET c1 = ..., c2 = ... [WHERE ...]`; nil if ambiguous.
      def update_set_columns(clean_sql)
        m = /\bUPDATE(?:\s+OR\s+\w+)?\s+["`]?([a-zA-Z_][a-zA-Z0-9_]*)["`]?\s+SET\s+/i.match(clean_sql)
        return nil unless m

        table = m[1].downcase
        rest = clean_sql[m.end(0)..]
        depth = 0
        set_end = rest.length
        i = 0
        while i < rest.length
          ch = rest[i]
          if ch == "("
            depth += 1
          elsif ch == ")"
            depth -= 1 if depth > 0
          elsif depth == 0 && rest[i..].match?(/\A\b(?:WHERE|RETURNING|FROM|ORDER|LIMIT)\b/i)
            set_end = i
            break
          end
          i += 1
        end
        set_clause = rest[0...set_end]
        cols = []
        depth = 0
        seg_start = 0
        (0..set_clause.length).each do |k|
          ch = k < set_clause.length ? set_clause[k] : ","
          if ch == "("
            depth += 1
          elsif ch == ")"
            depth -= 1 if depth > 0
          elsif ch == "," && depth == 0
            seg = set_clause[seg_start...k]
            cm = /\A\s*["`]?([a-zA-Z_][a-zA-Z0-9_]*)["`]?\s*=/.match(seg)
            return nil unless cm

            cols << cm[1].downcase
            seg_start = k + 1
          end
        end
        cols.empty? ? nil : [table, cols.uniq]
      end

      # Maps written table names to :all (INSERT/DELETE/REPLACE/unknown) or Array of updated column names.
      # Returns {} for read-only statements, or :all_tables if any written table is unknown.
      def written_table_cols(q, table_idx)
        sqls = q["find_or_create"] ? [q["find_or_create"]["insert_sql"]] : (q["sqls"] || [q["sql"]])
        is_write = q["kind"] == "execute" || sqls.any? { |s| strip_sql_literals(s.to_s).match?(/\b(?:INSERT|UPDATE|DELETE|REPLACE)\b/i) }
        return {} unless is_write
        return :all_tables if table_idx.empty?

        writes = {}
        sqls.each do |raw|
          clean = strip_sql_literals(raw.to_s)
          found = clean.scan(/\b(?:INSERT(?:\s+OR\s+\w+)?\s+INTO|REPLACE\s+INTO|UPDATE(?:\s+OR\s+\w+)?|DELETE\s+FROM)\s+["`]?([a-zA-Z_][a-zA-Z0-9_]*)["`]?/i).flatten
          return :all_tables if found.empty?

          if found.size == 1 && clean.match?(/\A\s*UPDATE\b/i) && !clean.match?(/\b(?:INSERT|DELETE|REPLACE)\b/i)
            parsed = update_set_columns(clean)
            if parsed
              t, cols = parsed
              return :all_tables unless table_idx.key?(t)

              writes[t] = writes[t] == :all ? :all : ((writes[t] || []) | cols)
              next
            end
          end
          found.each do |name|
            t = name.downcase
            return :all_tables unless table_idx.key?(t)

            writes[t] = :all
          end
        end
        writes.empty? ? :all_tables : writes
      end

      # Conservative bitmask of tables written by a statement's SQL(s); 0 for read-only SELECTs, ALL_TABLES_MASK if unknown.
      def written_tables_mask(q, table_idx)
        writes = written_table_cols(q, table_idx)
        return 0 if writes.is_a?(Hash) && writes.empty?
        return ALL_TABLES_MASK if writes == :all_tables

        mask = 0
        writes.each_key { |name| mask |= (1 << table_idx.fetch(name)) }
        mask == 0 ? ALL_TABLES_MASK : mask
      end

      # Tables referenced in a SELECT statement (excluding CTEs and json_each); nil if unknown.
      def read_tables_list(sql, table_idx)
        return nil if table_idx.empty? || sql.nil?

        clean = strip_sql_literals(sql)
        ctes = {}
        clean.scan(/\b(?:WITH(?:\s+RECURSIVE)?|,)\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*(?:\([^)]*\))?\s+AS\b/i) { |m| ctes[m[0].downcase] = true }
        refs = clean.scan(/\b(?:FROM|JOIN)\s+["`]?([a-zA-Z_][a-zA-Z0-9_]*)["`]?/i).flatten.map(&:downcase)
        refs.reject! { |t| ctes[t] || t == "json_each" }
        refs.uniq!
        return nil if refs.empty? || refs.any? { |t| !table_idx.key?(t) }

        refs
      end

      # Conservative bitmask of tables read by a SELECT statement; ALL_TABLES_MASK if any referenced table is unknown.
      def read_tables_mask(sql, table_idx)
        refs = read_tables_list(sql, table_idx)
        return ALL_TABLES_MASK unless refs

        refs.reduce(0) { |m, name| m | (1 << table_idx.fetch(name)) }
      end

      # Pure single-string-arg read-only bool scalar query (e.g. Ban.banned?(ip)) eligible for table-generation memoization.
      def cacheable_bool_query_mask(q, table_idx)
        return nil unless q["kind"] == "query" && q["shape"] == "scalar" && q["type"] == "bool" && !q["nilable"]
        return nil unless q["args"].size == 1 && q["args"][0][1] == "string"
        return nil if q["hashed_args"]&.any?

        sql = q["sql"].to_s
        return nil if strip_sql_literals(sql).match?(/\b(?:INSERT|UPDATE|DELETE|REPLACE|strftime|datetime|date|time|random|randomblob|CURRENT_TIMESTAMP|CURRENT_DATE|CURRENT_TIME)\b/i)

        mask = read_tables_mask(sql, table_idx)
        mask == ALL_TABLES_MASK ? nil : mask
      end

      # Soundness check: can a write with `write_cols` possibly change the result of `clean_sql` reading `read_tables`?
      # Any INSERT/DELETE/REPLACE (:all) on a read table affects it; an UPDATE touching only columns that never appear
      # anywhere as identifiers in `clean_sql` (when `clean_sql` has no `SELECT *` / `t.*`) cannot change its result.
      def write_affects_query?(write_cols, read_tables, clean_sql, has_star)
        return true if write_cols == :all_tables

        read_tables.any? do |t|
          cols = write_cols[t]
          next false unless cols
          next true if cols == :all || has_star

          cols.any? { |c| clean_sql.match?(/\b#{Regexp.escape(c)}\b/i) }
        end
      end

      # Allocates column-aware generation slots (after the table bits, within 64 bits) for pure 1-2 i64-arg
      # single-row queries (e.g. room_class_for_user) when at least one write to their tables does not touch
      # any column they read. Returns [query_slot_masks, extra_write_masks, total_gen_count].
      def column_cache_plan(ir, table_idx)
        return [{}, {}, table_idx.size] if table_idx.empty?
        sql_sources = [ir["schema_sql"], *(ir.dig("migrations", "files") || []).map { |m| m["sql"] }]
        has_triggers = sql_sources.any? { |sql| sql.to_s.match?(/\bCREATE\s+(?:TEMP\s+|TEMPORARY\s+)?TRIGGER\b/i) }
        return [{}, {}, table_idx.size] if has_triggers

        queries = ir["queries"].to_a
        writes_by_q = queries.map { |q| written_table_cols(q, table_idx) }
        slot_masks = {}
        extra_writes = Hash.new(0)
        next_bit = table_idx.size
        queries.each do |q|
          break if next_bit >= 64
          next unless q["kind"] == "query" && q["shape"] == "one"
          next if q["hashed_args"]&.any? || !list_fills(ir, q).empty? || q["find_or_create"]
          next unless q["args"].size.between?(1, 2) && q["args"].all? { |_, t| t == "i64" }

          clean = strip_sql_literals(q["sql"].to_s)
          next if clean.match?(/\b(?:INSERT|UPDATE|DELETE|REPLACE|strftime|datetime|date|time|random|randomblob|CURRENT_TIMESTAMP|CURRENT_DATE|CURRENT_TIME)\b/i)

          refs = read_tables_list(q["sql"].to_s, table_idx)
          next unless refs

          has_star = clean.gsub(/\bCOUNT\s*\(\s*\*\s*\)/i, "COUNT(1)").include?("*")
          next if has_star

          # Only allocate a dedicated column-aware slot when at least one write to a referenced table is excluded.
          has_excluded_write = writes_by_q.any? do |wc|
            wc.is_a?(Hash) && refs.any? { |t| wc.key?(t) } && !write_affects_query?(wc, refs, clean, false)
          end
          next unless has_excluded_write

          bit = 1 << next_bit
          next_bit += 1
          slot_masks[q["name"]] = bit
          queries.each_with_index do |wq, wi|
            wc = writes_by_q[wi]
            next if wc.is_a?(Hash) && wc.empty?

            extra_writes[wq["name"]] |= bit if write_affects_query?(wc, refs, clean, false)
          end
        end
        [slot_masks, extra_writes, next_bit]
      end

      def items(ir, pub_items: false)
        offsets = statement_offsets(ir["queries"].to_a)
        cache = ResponseCache.used?(ir)
        tidx = cache ? table_index(ir) : {}
        col_slots, extra_writes, gen_count = cache ? column_cache_plan(ir, tidx) : [{}, {}, 0]
        [*ir["records"].to_a.map { |r| [r, "record `#{r['name']}`", record_lines(r, eq: ir["law_record_eq"], pub_items: pub_items)] },
         [nil, nil, runtime_lines(ir, gen_count: gen_count, pub_items: pub_items)],
         *ir["queries"].to_a.each_with_index.map { |q, i|
           in_tx = ir["queries_in_tx"].to_a.include?(q["name"])
           outside = ir["queries_outside"].to_a.include?(q["name"])
           wmask = cache ? written_tables_mask(q, tidx) : 0
           wmask |= extra_writes[q["name"]] if cache && wmask != ALL_TABLES_MASK && extra_writes[q["name"]]
           rmask = cache ? (cacheable_bool_query_mask(q, tidx) || col_slots[q["name"]]) : nil
           [q, "#{q['kind']} `#{q['name']}`", statement_lines(q, offsets[i], wrapper: !in_tx || outside, fills: list_fills(ir, q),
                                       law_only: ir["law_only_queries"].to_a.include?(q["name"]), profile: ir["profile"] == true,
                                       write_mask: wmask, cache_read_mask: rmask, pub_items: pub_items)]
         }]
      end

      def sql_const(q) = "DB_SQL_#{q['name'].upcase}"

      # The SQL constants of a statement, one for each statement it runs: a `destroy` with dependents carries
      # `sqls` (every DELETE, in the order they run); any other statement is its one `sql`.
      def sql_consts(q) = q["sqls"] ? q["sqls"].each_index.map { |i| "#{sql_const(q)}_#{i + 1}" } : [sql_const(q)]

      # Where each statement's first row is in DB_STATEMENTS (and DB_WRITES): a destroy has a row per DELETE.
      def statement_offsets(queries) = queries.each_with_object([0]) { |q, a| a << a.last + sql_consts(q).size }

      def field_rust(f)
        return "Vec<#{CompositeTypes.object_list_name(f['type'])}>" if f["from"]

        f["optional"] ? "Option<#{RUST.fetch(f['type'])}>" : RUST.fetch(f["type"])
      end

      # A record is a plain struct that is Serialize (json(...) writes it) and Clone (a body clones what it
      # reads), filled from a row by column name, so the order of the SELECT does not matter. A list field is no
      # column: from_row leaves it empty and the statement fills it, one sub-query per row (list_fills).
      def record_lines(r, eq: false, pub_items: false)
        vis = pub_items ? "pub " : ""
        name = r["name"]
        gets = r["fields"].map { |f| f["from"] ? "#{f['name']}: Vec::new()" : "#{f['name']}: __r.get(#{AxumDsl.rstr(f['name'])})?" }
        col_idx = 0
        pos_gets = r["fields"].map do |f|
          if f["from"]
            "#{f['name']}: Vec::new()"
          else
            g = "#{f['name']}: __r.get(#{col_idx})?"
            col_idx += 1
            g
          end
        end
        ["#[derive(Clone, #{eq ? 'PartialEq, ' : ''}serde::Serialize)]", # a law that compares two statements' results needs PartialEq
         "#{vis}struct #{name} {",
         *r["fields"].map { |f| "    #{vis}#{f['name']}: #{field_rust(f)}," },
         "}",
         "",
         "impl #{name} {",
         "    #{vis}fn from_row(__r: &rusqlite::Row<'_>) -> rusqlite::Result<#{name}> {",
         "        Ok(#{name} { #{gets.join(', ')} })",
         "    }",
         "    #[allow(dead_code)]",
         "    #{vis}fn from_row_pos(__r: &rusqlite::Row<'_>) -> rusqlite::Result<#{name}> {",
         "        Ok(#{name} { #{pos_gets.join(', ')} })",
         "    }",
         *r["methods"].to_a.flat_map { |m| method_lines(m, pub_items: pub_items) },
         "}"]
      end

      # A record method (docs/database.md, "Record methods"): a function of the row, read like a field. Nothing may
      # call it (a method no view or body reads), so it carries the allowance rather than a rustc warning.
      def method_lines(m, pub_items: false)
        vis = pub_items ? "pub " : ""
        ret = m["optional"] ? "Option<#{RUST.fetch(m['type'])}>" : RUST.fetch(m["type"])
        ["",
         "    #[allow(dead_code)]",
         "    #{vis}fn #{m['name']}(&self) -> #{ret} {",
         *m["locals"].map { |l| "        #{l}" },
         "        #{m['expr']}",
         "    }"]
      end

      # The Rust return type of a statement.
      def return_rust(q)
        case q["shape"]
        when "list" then "Vec<#{q['record']}>"
        when "one" then "Option<#{q['record']}>"
        when "scalar" then q["nilable"] ? "Option<#{RUST.fetch(q['type'])}>" : RUST.fetch(q["type"])
        when "scalar_list" then q["nilable"] ? "Vec<Option<#{RUST.fetch(q['type'])}>>" : "Vec<#{RUST.fetch(q['type'])}>"
        else "i64"
        end
      end

      # The statements that fill a returned record's list fields, for the row variable `__row`: each runs the
      # field's sub-query on the same connection, its arguments the row's columns of the same names.
      def list_fills(ir, q)
        rec = ir["records"].to_a.find { |r| r["name"] == q["record"] } or return []
        rec["fields"].select { |f| f["from"] }.map do |f|
          sub = ir["queries"].find { |x| x["name"] == f["from"] }
          args = sub["args"].map { |n, t| t == "string" ? "__row.#{n}.clone()" : "__row.#{n}" }
          fill = "__row.#{f['name']} = #{Db.on_name(sub)}(__c#{args.empty? ? '' : ", #{args.join(', ')}"})?;"
          f["only_if"] ? "if __row.#{f['only_if']} { #{fill} }" : fill
        end
      end

      # With `profile` (set :profile, true) the statement function opens a `sql` span, named by the statement, and records the
      # rows it returned; the wrapper opens a `db.query` span around the hand-off to a reader or the writer (db.wait
      # inside it is the time spent in their queue).
      def statement_lines(q, index, wrapper: true, fills: [], law_only: false, profile: false, write_mask: 0, cache_read_mask: nil, pub_items: false)
        vis = pub_items ? "pub " : ""
        params = q["args"].map { |n, t| "#{n}: #{RUST.fetch(t)}" }.join(", ")
        raw_sqls = q["sqls"] || [q["sql"]]
        sql_texts = raw_sqls
        named_fallback = q["args"].empty? ? "rusqlite::params![]" : "rusqlite::named_params! { #{q['args'].map { |n, _| "#{AxumDsl.rstr(":#{n}")}: #{n}" }.join(', ')} }"
        orders = raw_sqls.map { |s| positional_arg_order(s, q["args"]) }
        foc = q["find_or_create"]
        foc_const = foc ? "#{sql_const(q)}_INSERT" : nil
        foc_order = foc ? positional_arg_order(foc["insert_sql"], q["args"]) : nil
        rchecks = q["restrict_checks"].to_a
        chk_consts = rchecks.each_index.map { |ci| "#{sql_const(q)}_CHECK_#{ci + 1}" }
        chk_orders = rchecks.map { |c| positional_arg_order(c["sql"] || c[:sql], q["args"]) }
        binds_for = ->(used) { used.nil? ? named_fallback : (used.empty? ? "rusqlite::params![]" : "rusqlite::params![#{used.join(', ')}]") }
        binds = binds_for.call(orders.first)
        extra_orders = (foc ? [foc_order] : []) + chk_orders
        all_orders = orders + extra_orders
        all_used = all_orders.any?(&:nil?) ? q["args"].map(&:first) : all_orders.flatten.uniq
        unused_args = q["args"].map(&:first) - all_used
        unused_line = unused_args.empty? ? [] : ["    let _ = (#{unused_args.map { |u| "&#{u}" }.join(', ')});"]
        rec = q["record"]
        scalar = q["type"] && RUST[q["type"]]
        mapper_line = "let __mapper = if DB_POS_MATCH.get().is_some_and(|__m| __m[#{index}]) { #{rec}::from_row_pos } else { #{rec}::from_row };"
        body =
          case q["shape"]
          when "list"
            if fills.empty?
              ["let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               mapper_line,
               "let __rows = __stmt.query_map(#{binds}, __mapper)?;",
               "let __out = __rows.collect::<rusqlite::Result<Vec<#{rec}>>>();",
               "__out"]
            else
              ["let mut __out = {",
               "    let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "    #{mapper_line}",
               "    let __rows = __stmt.query_map(#{binds}, __mapper)?;",
               "    let __all = __rows.collect::<rusqlite::Result<Vec<#{rec}>>>();",
               "    __all",
               "}?;",
               "for __row in __out.iter_mut() {",
               *fills.map { |l| "    #{l}" },
               "}",
               "Ok(__out)"]
            end
          when "one"
            if foc
              ["let mut __out = {",
               "    let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "    #{mapper_line}",
               "    rusqlite::OptionalExtension::optional(__stmt.query_row(#{binds}, __mapper))",
               "}?;",
               "if __out.is_none() {",
               "    {",
               "        let mut __ins = __c.prepare_cached(#{foc_const})?;",
               "        __ins.execute(#{binds_for.call(foc_order)})?;",
               "    }",
               "    let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "    #{mapper_line}",
               "    __out = rusqlite::OptionalExtension::optional(__stmt.query_row(#{binds}, __mapper))?;",
               "}",
               *(fills.empty? ? [] : ["if let Some(__row) = __out.as_mut() {", *fills.map { |l| "    #{l}" }, "}"]),
               "Ok(__out)"]
            elsif fills.empty?
              ["let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               mapper_line,
               "let __out = rusqlite::OptionalExtension::optional(__stmt.query_row(#{binds}, __mapper));",
               "__out"]
            else
              ["let mut __out = {",
               "    let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "    #{mapper_line}",
               "    let __one = rusqlite::OptionalExtension::optional(__stmt.query_row(#{binds}, __mapper));",
               "    __one",
               "}?;",
               "if let Some(__row) = __out.as_mut() {",
               *fills.map { |l| "    #{l}" },
               "}",
               "Ok(__out)"]
            end
          when "scalar"
            if q["nilable"]
              ["let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "let __out = rusqlite::OptionalExtension::optional(__stmt.query_row(#{binds}, |__r| __r.get::<_, Option<#{scalar}>>(0))).map(|__v| __v.flatten());",
               "__out"]
            else
              ["let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
               "let __out = __stmt.query_row(#{binds}, |__r| __r.get::<_, #{scalar}>(0));",
               "__out"]
            end
          when "scalar_list"
            elem = q["nilable"] ? "Option<#{scalar}>" : scalar
            ["let mut __stmt = __c.prepare_cached(#{sql_const(q)})?;",
             "let __rows = __stmt.query_map(#{binds}, |__r| __r.get::<_, #{elem}>(0))?;",
             "let __out = __rows.collect::<rusqlite::Result<Vec<#{elem}>>>();",
             "__out"]
          else
            # A destroy runs any pre-flight restrict checks, its earlier UPDATE/DELETEs, then the root DELETE.
            consts = sql_consts(q)
            chk_lines = rchecks.each_with_index.flat_map do |chk, ci|
              mode = (chk["mode"] || chk[:mode]).to_s
              msg = chk["error_message"] || chk[:error_message] || "Cannot delete record because dependent records exist"
              prefix = mode == "restrict_with_exception" ? "DeleteRestrictionError: " : "Validation failed: "
              ["{",
               "    let mut __chk = __c.prepare_cached(#{chk_consts[ci]})?;",
               "    let __exists: bool = __chk.query_row(#{binds_for.call(chk_orders[ci])}, |__r| __r.get::<_, bool>(0))?;",
               "    if __exists {",
               "        return Err(rusqlite::Error::InvalidParameterName(#{AxumDsl.rstr("#{prefix}#{msg}")}.to_string()));",
               "    }",
               "}"]
            end
            [*chk_lines,
             *consts[0...-1].each_with_index.flat_map { |c, ci| ["{", "    let mut __stmt = __c.prepare_cached(#{c})?;", "    __stmt.execute(#{binds_for.call(orders[ci])})?;", "}"] },
             "let mut __stmt = __c.prepare_cached(#{consts.last})?;",
             "let __out = __stmt.execute(#{binds_for.call(orders.last)}).map(|__n| __n as i64);",
             "__out"]
          end
        args = q["args"].map(&:first).join(", ")
        if profile
          rows = { "list" => "__v.len() as u64", "scalar_list" => "__v.len() as u64", "one" => "__v.is_some() as u64", "scalar" => "1u64" }.fetch(q["shape"], "(*__v).max(0) as u64")
          body = ["let __span = ::tracing::info_span!(target: \"profile\", \"sql\", stmt = #{AxumDsl.rstr(q['name'])}, rows = ::tracing::field::Empty);",
                  "let __entered = __span.enter();",
                  "let __result: rusqlite::Result<#{return_rust(q)}> = {",
                  *body.map { |l| "    #{l}" },
                  "};",
                  "if let Ok(#{q["shape"] == "scalar" ? "_" : "__v"}) = &__result {",
                  "    __span.record(\"rows\", #{rows});",
                  "}",
                  "drop(__entered);",
                  "__result"]
        end
        extra_consts = []
        extra_consts << "#{vis}const #{foc_const}: &str = #{AxumDsl.rstr(foc['insert_sql'])};" if foc
        rchecks.each_with_index { |chk, ci| extra_consts << "#{vis}const #{chk_consts[ci]}: &str = #{AxumDsl.rstr(chk['sql'] || chk[:sql])};" }
        note_write = write_mask != 0 ? ["    db_note_table_write(0x#{write_mask.to_s(16)}_u64);"] : []
        lines = [*sql_consts(q).zip(sql_texts).map { |c, sql| "#{vis}const #{c}: &str = #{AxumDsl.rstr(sql)};" },
                 *extra_consts,
                 "",
                 "#{vis}fn #{Db.on_name(q)}(__c: &rusqlite::Connection#{params.empty? ? '' : ", #{params}"}) -> rusqlite::Result<#{return_rust(q)}> {",
                 *unused_line,
                 *note_write,
                 *body.map { |l| "    #{l}" },
                 "}"]
        if wrapper
          dispatch = foc ? "db_write(\"query\", #{AxumDsl.rstr(q['name'])}, move |__c| #{Db.on_name(q)}(__c#{args.empty? ? '' : ", #{args}"}))" : "db_run(#{index}, #{AxumDsl.rstr(q['name'])}, move |__c| #{Db.on_name(q)}(__c#{args.empty? ? '' : ", #{args}"}))"
          run_call =
            if profile
              ["    ::tracing::Instrument::instrument(",
               "        #{dispatch},",
               "        ::tracing::info_span!(target: \"profile\", \"db.query\", stmt = #{AxumDsl.rstr(q['name'])}),",
               "    )",
               "    .await"]
            else
              ["    #{dispatch}",
               "    .await"]
            end
          if cache_read_mask && q["shape"] == "scalar"
            arg_name = q["args"][0][0]
            lines += ["",
                      *(law_only ? ["#[cfg_attr(not(test), allow(dead_code))]"] : []),
                      "#{vis}async fn #{Db.fn_name(q)}(#{params}) -> Result<bool, AppError> {",
                      "    static CACHE: ::std::sync::OnceLock<::std::sync::RwLock<(u64, ::std::collections::HashMap<Box<str>, bool>)>> = ::std::sync::OnceLock::new();",
                      "    let __gen = axum_dsl_tables_version(0x#{cache_read_mask.to_s(16)}_u64);",
                      "    if let Some(__g) = __gen {",
                      "        let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
                      "        let __guard = __cell.read().unwrap_or_else(|p| p.into_inner());",
                      "        if __guard.0 == __g {",
                      "            if let Some(&__hit) = __guard.1.get(#{arg_name}.as_str()) {",
                      "                return Ok(__hit);",
                      "            }",
                      "        }",
                      "    }",
                      "    let __key = __gen.map(|_| #{arg_name}.clone());",
                      "    let __val = {",
                      *run_call.map { |l| "    #{l}" },
                      "    }?;",
                      "    if let (Some(__g), Some(__k)) = (__gen, __key) {",
                      "        if axum_dsl_tables_version(0x#{cache_read_mask.to_s(16)}_u64) == Some(__g) {",
                      "            let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
                      "            let mut __guard = __cell.write().unwrap_or_else(|p| p.into_inner());",
                      "            if __guard.0 != __g {",
                      "                __guard.0 = __g;",
                      "                __guard.1.clear();",
                      "            }",
                      "            if __guard.1.len() < 4096 {",
                      "                __guard.1.insert(__k.into_boxed_str(), __val);",
                      "            }",
                      "        }",
                      "    }",
                      "    Ok(__val)",
                      "}"]
          elsif cache_read_mask && q["shape"] == "one"
            key_type = q["args"].size == 1 ? "i64" : "(i64, i64)"
            key_expr = q["args"].size == 1 ? q["args"][0][0] : "(#{q['args'].map(&:first).join(', ')})"
            ret_t = return_rust(q)
            lines += ["",
                      *(law_only ? ["#[cfg_attr(not(test), allow(dead_code))]"] : []),
                      "#{vis}async fn #{Db.fn_name(q)}(#{params}) -> Result<#{ret_t}, AppError> {",
                      "    static CACHE: ::std::sync::OnceLock<::std::sync::RwLock<(u64, ::std::collections::HashMap<#{key_type}, #{ret_t}>)>> = ::std::sync::OnceLock::new();",
                      "    let __gen = axum_dsl_tables_version(0x#{cache_read_mask.to_s(16)}_u64);",
                      "    let __key = #{key_expr};",
                      "    if let Some(__g) = __gen {",
                      "        let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
                      "        let __guard = __cell.read().unwrap_or_else(|p| p.into_inner());",
                      "        if __guard.0 == __g {",
                      "            if let Some(__hit) = __guard.1.get(&__key) {",
                      "                return Ok(__hit.clone());",
                      "            }",
                      "        }",
                      "    }",
                      "    let __val = {",
                      *run_call.map { |l| "    #{l}" },
                      "    }?;",
                      "    if let Some(__g) = __gen {",
                      "        if axum_dsl_tables_version(0x#{cache_read_mask.to_s(16)}_u64) == Some(__g) {",
                      "            let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
                      "            let mut __guard = __cell.write().unwrap_or_else(|p| p.into_inner());",
                      "            if __guard.0 != __g {",
                      "                __guard.0 = __g;",
                      "                __guard.1.clear();",
                      "            }",
                      "            if __guard.1.len() < 4096 {",
                      "                __guard.1.insert(__key, __val.clone());",
                      "            }",
                      "        }",
                      "    }",
                      "    Ok(__val)",
                      "}"]
          else
            lines += ["",
                      *(law_only ? ["#[cfg_attr(not(test), allow(dead_code))]"] : []), # only a law calls it: compiled, but uncalled, in release
                      "#{vis}async fn #{Db.fn_name(q)}(#{params}) -> Result<#{return_rust(q)}, AppError> {",
                      *hash_lines(q),
                      *run_call,
                      "}"]
          end
        end
        lines
      end

      # has_secure_password: the args a statement hashes (docs/database.md, "Models") are hashed here, on tokio's blocking pool, before the
      # writer is asked: a blank one is Rails' RecordInvalid when the model validates, else it is stored as "" (a digest that never verifies).
      def hash_lines(q)
        q["hashed_args"].to_a.flat_map do |n|
          if q["validate_password"]
            ["    if #{n}.is_empty() {",
             "        return Err(AppError::RecordInvalid(#{AxumDsl.rstr(Db.blank_message(q['validate_password']))}.to_string()));",
             "    }",
             "    let #{n} = axum_dsl_bcrypt_hash(#{n}).await?;"]
          else
            ["    let #{n} = if #{n}.is_empty() { String::new() } else { axum_dsl_bcrypt_hash(#{n}).await? };"]
          end
        end
      end

      # The writer and reader threads, how a statement reaches a connection, and what happens at startup: open the
      # writer's connection, then on it set journal_mode=WAL, apply the migrations, and prepare every declared statement.
      def runtime_lines(ir, gen_count: 0, pub_items: false)
        vis = pub_items ? "pub " : ""
        from_sqlite_call = pub_items ? "db_error_from_sqlite" : "AppError::from_sqlite"
        db = ir["database"]
        queries = ir["queries"].to_a
        has_records = queries.any? { |q| CHECK.fetch(q["shape"]) == 2 }
        has_restrict_exc = queries.any? { |q| q["restrict_checks"].to_a.any? { |c| (c["mode"] || c[:mode]).to_s == "restrict_with_exception" } }
        # With every statement called inside a transaction, no wrapper is emitted and db_run itself
        # would be dead; keep the -D warnings gate while allowing only that shared helper.
        wrappers = queries.any? do |q|
          !ir["queries_in_tx"].to_a.include?(q["name"]) || ir["queries_outside"].to_a.include?(q["name"])
        end
        prof = ir["profile"] == true
        migrations = ir["migrations"]
        schema_sql = ir["schema_sql"]
        path =
          if db["env"]
            ["    let path = match std::env::var(#{AxumDsl.rstr(db['env'])}) {",
             "        Ok(value) if !value.is_empty() => value,",
             "        _ => #{AxumDsl.rstr(db['path'])}.to_string(),",
             "    };"]
          else
            ["    let path = #{AxumDsl.rstr(db['path'])}.to_string();"]
          end
        [
          "// the database (database :#{db['adapter']}): the writer and reader threads, the startup checks and the statements below are written by the compiler",
          "// DB_WRITES says, per DB_STATEMENTS entry, whether the statement writes (sqlite3_stmt_readonly, so a RETURNING write counts).",
          "static DB_WRITES: std::sync::OnceLock<Vec<bool>> = std::sync::OnceLock::new();",
          *(has_records ? ["static DB_POS_MATCH: std::sync::OnceLock<Vec<bool>> = std::sync::OnceLock::new();"] : []),
          "",
          "// Every write (a statement DB_WRITES marks, and every transaction) is a boxed closure sent to ONE writer thread that owns",
          "// one connection and runs them in arrival order, back to back, as once-campfire-rust/crates/db/src/database.rs does:",
          "// writers queue in the process instead of in SQLite's busy handler (which sleeps 1 to 100 ms between retries), and no",
          "// async lock is held across a thread hand-off. The reply comes back on a oneshot, like a read's.",
          "type DbWrite = Box<dyn FnOnce(&mut rusqlite::Connection) + Send>;",
          "static DB_WRITER: std::sync::OnceLock<std::sync::mpsc::Sender<DbWrite>> = std::sync::OnceLock::new();",
          "",
          "// Reads run on DB_READERS dedicated reader threads, each permanently owning one query_only connection so",
          "// Tokio HTTP workers never block on SQLite and prepared statements stay pinned to one thread; notify_one",
          "// runs only when an idle reader is waiting.",
          "const DB_READERS: usize = 5;",
          "type DbRead = Box<dyn FnOnce(&mut rusqlite::Connection) + Send>;",
          "#[derive(Default)]",
          "struct DbReadState {",
          "    jobs: std::collections::VecDeque<DbRead>,",
          "    idle: usize,",
          "}",
          "#[derive(Default)]",
          "struct DbReadQueue {",
          "    state: std::sync::Mutex<DbReadState>,",
          "    ready: std::sync::Condvar,",
          "}",
          "static DB_READS: std::sync::OnceLock<DbReadQueue> = std::sync::OnceLock::new();",
          "",
          "impl DbReadQueue {",
          "    fn push(&self, job: DbRead) {",
          "        let wake = {",
          "            let mut state = self.state.lock().unwrap_or_else(|p| p.into_inner());",
          "            state.jobs.push_back(job);",
          "            state.idle > 0",
          "        };",
          "        if wake {",
          "            self.ready.notify_one();",
          "        }",
          "    }",
          "",
          "    fn next(&self) -> DbRead {",
          "        let mut state = self.state.lock().unwrap_or_else(|p| p.into_inner());",
          "        loop {",
          "            if let Some(job) = state.jobs.pop_front() {",
          "                return job;",
          "            }",
          "            state.idle += 1;",
          "            state = self.ready.wait(state).unwrap_or_else(|p| p.into_inner());",
          "            state.idle -= 1;",
          "        }",
          "    }",
          "}",
          "",
          "// A SQLite error as the app's error: a UNIQUE or PRIMARY KEY violation is RecordNotUnique, anything else Other.",
          "// The text names the `kind` (query or transaction) and `name`, then SQLite's own message.",
          *(pub_items ? [
            "fn db_error_from_sqlite(kind: &str, name: &str, e: rusqlite::Error) -> AppError {",
            "    let message = format!(\"{kind} `{name}`: {e}\");",
            "    match e {",
            "        rusqlite::Error::SqliteFailure(failure, _)",
            "            if failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_UNIQUE",
            "                || failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_PRIMARYKEY =>",
            "        {",
            "            AppError::RecordNotUnique(message)",
            "        }",
            "        rusqlite::Error::InvalidParameterName(m) if m.starts_with(\"Validation failed: \") => AppError::RecordInvalid(m),",
            *(has_restrict_exc ? ["        rusqlite::Error::InvalidParameterName(m) if m.starts_with(\"DeleteRestrictionError: \") => AppError::Runtime(m),"] : []),
            "        _ => AppError::Other(message),",
            "    }",
            "}"
          ] : [
            "impl AppError {",
            "    fn from_sqlite(kind: &str, name: &str, e: rusqlite::Error) -> AppError {",
            "        let message = format!(\"{kind} `{name}`: {e}\");",
            "        match e {",
            "            rusqlite::Error::SqliteFailure(failure, _)",
            "                if failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_UNIQUE",
            "                    || failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_PRIMARYKEY =>",
            "            {",
            "                AppError::RecordNotUnique(message)",
            "            }",
            "            rusqlite::Error::InvalidParameterName(m) if m.starts_with(\"Validation failed: \") => AppError::RecordInvalid(m),",
            *(has_restrict_exc ? ["            rusqlite::Error::InvalidParameterName(m) if m.starts_with(\"DeleteRestrictionError: \") => AppError::Runtime(m),"] : []),
            "            _ => AppError::Other(message),",
            "        }",
            "    }",
            "}"
          ]),
          "",
          "// Sends `work` to the writer thread and waits for its answer; an error names the `kind` (query or transaction) and `name`.",

          "// A panic in `work` is caught on the writer thread (as a reader does), so it answers this caller and the thread lives on.",
          "async fn db_write<T: Send + 'static>(",
          "    kind: &'static str,",
          "    name: &'static str,",
          "    work: impl FnOnce(&mut rusqlite::Connection) -> rusqlite::Result<T> + Send + 'static,",
          ") -> Result<T, AppError> {",
          "    let (tx, rx) = tokio::sync::oneshot::channel();",
          *(prof ? profile_wait("kind") : []),
          "    let job: DbWrite = Box::new(move |__c| {",
          *(ResponseCache.used?(ir) ? ["        db_clear_table_write_mask();"] : []),
          *(prof ? profile_job_start : []),
          "        let __out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| work(__c)));",
          *(if ResponseCache.used?(ir)
              [
                "        if DB_WAL_PAGES.load(std::sync::atomic::Ordering::Relaxed) > 0 {",
                "            axum_dsl_cache_note_commit();",
                "            db_table_gen_commit();",
                "        }"
              ]
            else
              []
            end),
          *(prof ? ["        drop(__entered);"] : []),
          "        let _ = tx.send(__out);",
          "        db_after_write_checkpoint(__c);",
          "    });",
          "    let Some(writer) = DB_WRITER.get() else {",
          "        return Err(AppError::Other(format!(\"{kind} `{name}`: the database writer is gone\")));",
          "    };",
          "    if writer.send(job).is_err() {",
          "        return Err(AppError::Other(format!(\"{kind} `{name}`: the database writer is gone\")));",
          "    }",
          "    match rx.await {",
          "        Ok(Ok(out)) => out.map_err(|e| #{from_sqlite_call}(kind, name, e)),",
          "        Ok(Err(_)) => Err(AppError::Other(format!(\"{kind} `{name}`: the write panicked\"))),",
          "        Err(_) => Err(AppError::Other(format!(\"{kind} `{name}`: the database writer is gone\"))),",
          "    }",
          "}",
          "",
          "// Runs the statement DB_STATEMENTS[index]: a read on a dedicated reader thread, a write on the writer thread.",
          *(wrappers ? [] : ["#[allow(dead_code)]"]),
          "async fn db_run<T: Send + 'static>(",
          "    index: usize,",
          "    name: &'static str,",
          "    work: impl FnOnce(&mut rusqlite::Connection) -> rusqlite::Result<T> + Send + 'static,",
          ") -> Result<T, AppError> {",
          "    if let (true, Some(queue)) = (DB_WRITES.get().is_some_and(|w| !w[index]), DB_READS.get()) {",
          "        let (tx, rx) = tokio::sync::oneshot::channel();",
          *(prof ? profile_wait("\"read\"").map { |l| "    #{l}" } : []),
          "        let job: DbRead = Box::new(move |__c| {",
          *(prof ? profile_job_start.map { |l| "    #{l}" } : []),
          "            let __out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| work(__c)));",
          "            let _ = tx.send(__out);",
          "        });",
          "        queue.push(job);",
          "        return match rx.await {",
          "            Ok(Ok(out)) => out.map_err(|e| #{from_sqlite_call}(\"query\", name, e)),",
          "            Ok(Err(_)) => Err(AppError::Other(format!(\"query `{name}`: the read panicked\"))),",
          "            Err(_) => Err(AppError::Other(format!(\"query `{name}`: the database reader is gone\"))),",
          "        };",
          "    }",
          "    db_write(\"query\", name, move |__c| {",
          "        work(__c)",
          "    })",
          "    .await",
          "}",
          "",
          *(ir["transactions"] ? transaction_lines(prof, ResponseCache.used?(ir), pub_items: pub_items) : []),
          "#{vis}async fn db_open() -> Result<(), String> {",
          *path,
          "    let __flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE",
          "        | rusqlite::OpenFlags::SQLITE_OPEN_CREATE",
          "        | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX",
          "        | rusqlite::OpenFlags::SQLITE_OPEN_URI;",
          "    let mut __writer = rusqlite::Connection::open_with_flags(&path, __flags).map_err(|e| format!(\"database {path}: cannot open it: {e}\"))?;",
          "    db_connection_setup(&mut __writer).map_err(|e| format!(\"database {path}: {e}\"))?;",
          "    __writer.wal_hook(Some(db_note_wal_size)).map_err(|e| format!(\"database {path}: cannot install the WAL hook: {e}\"))?;",
          "    let (__send, __jobs) = std::sync::mpsc::channel::<DbWrite>();",
          "    std::thread::Builder::new()",
          "        .name(\"db-writer\".into())",
          "        .spawn(move || {",
          "            while let Ok(job) = __jobs.recv() {",
          "                job(&mut __writer);",
          "            }",
          "        })",
          "        .map_err(|e| format!(\"database {path}: cannot start the writer: {e}\"))?;",
          "    // The startup checks and migrations run on the writer's connection, as its first job.",
          "    let (__done, __started) = tokio::sync::oneshot::channel();",
          "    let __job: DbWrite = Box::new(move |__c| {",
          "        let _ = __done.send(db_startup(__c));",
          "    });",
          "    __send.send(__job).map_err(|_| format!(\"database {path}: the writer stopped during startup\"))?;",
          "    let _ = DB_WRITER.set(__send);",
          "    __started.await.map_err(|_| format!(\"database {path}: the writer stopped during startup\"))??;",
          "    let (__wake, __woken) = std::sync::mpsc::sync_channel::<()>(1);",
          "    let mut __checkpointer = rusqlite::Connection::open_with_flags(&path, __flags).map_err(|e| format!(\"database {path}: cannot open the checkpointer connection: {e}\"))?;",
          "    db_connection_setup(&mut __checkpointer).map_err(|e| format!(\"database {path}: {e}\"))?;",
          "    std::thread::Builder::new()",
          "        .name(\"db-checkpointer\".into())",
          "        .spawn(move || {",
          "            while __woken.recv().is_ok() {",
          "                if DB_RESTART_WANTED.load(std::sync::atomic::Ordering::Acquire) {",
          "                    continue;",
          "                }",
          "                let _running = DB_CHECKPOINT_RUNNING.lock().unwrap_or_else(|p| p.into_inner());",
          "                let _ = db_checkpoint(&__checkpointer, \"PASSIVE\");",
          "            }",
          "        })",
          "        .map_err(|e| format!(\"database {path}: cannot start the checkpointer: {e}\"))?;",
          "    let _ = DB_WAKE.set(__wake);",
          "    let _ = DB_READS.set(DbReadQueue::default());",
          "    for _ in 0..DB_READERS {",
          "        let mut __reader = rusqlite::Connection::open_with_flags(&path, __flags).map_err(|e| format!(\"database {path}: cannot open a reader connection: {e}\"))?;",
          "        db_connection_setup(&mut __reader).map_err(|e| format!(\"database {path}: {e}\"))?;",
          "        __reader.pragma_update(None, \"query_only\", true).map_err(|e| format!(\"database {path}: cannot make a reader query_only: {e}\"))?;",
          "        std::thread::Builder::new()",
          "            .name(\"db-reader\".into())",
          "            .spawn(move || {",
          "                let queue = DB_READS.get().expect(\"the read queue is set before its readers start\");",
          "                loop {",
          "                    let job = queue.next();",
          "                    job(&mut __reader);",
          "                }",
          "            })",
          "            .map_err(|e| format!(\"database {path}: cannot start a reader: {e}\"))?;",
          "    }",
          *(ResponseCache.used?(ir) ? [ResponseCache.open_line(ir)] : []),
          "    Ok(())",
          "}",
          "",
          *schema_sql_lines(schema_sql, pub_items: pub_items),
          *migration_lines(migrations, pub_items: pub_items),
          *statement_table(queries, pub_items: pub_items),
          "// Per-connection settings, run on the writer's and every reader's connection (journal_mode=WAL is a property of",
          "// the database file and is set once in db_startup). The statement cache holds every declared statement,",
          "// at least rusqlite's default of 16, so prepare_cached never evicts one it will need again.",
          "fn db_connection_setup(__c: &mut rusqlite::Connection) -> Result<(), String> {",
          "    __c.busy_timeout(std::time::Duration::from_millis(5000))",
          "        .map_err(|e| format!(\"database: cannot set busy_timeout: {e}\"))?;",
          "    __c.execute_batch(\"PRAGMA synchronous=NORMAL; PRAGMA cache_size=-32000; PRAGMA temp_store=MEMORY; PRAGMA journal_size_limit=67108864;\")",
          "        .map_err(|e| format!(\"database: cannot set the connection pragmas: {e}\"))?;",
          "    __c.set_prepared_statement_cache_capacity(#{[16, statement_offsets(queries).last].max});",
          *(Sanitize.attachable_ids_sql?(ir) ? [
            "    // SQL function `action_text_attachable_ids(html, 'User')`: a JSON array of the ids the sgids of a body's",
            "    // <action-text-attachment>s name (docs/database.md).",
            "    __c.create_scalar_function(\"action_text_attachable_ids\", 2, rusqlite::functions::FunctionFlags::SQLITE_UTF8 | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC, |ctx| {",
            "        let html: String = ctx.get(0)?;",
            "        let model: String = ctx.get(1)?;",
            "        Ok(axum_dsl_attachable_ids_json(&html, &model))",
            "    })",
            "    .map_err(|e| format!(\"database: cannot register action_text_attachable_ids: {e}\"))?;"
          ] : []),
          "    Ok(())",
          "}",
          "",
          *checkpoint_lines(ResponseCache.used?(ir), gen_count, pub_items: pub_items),
          "fn db_startup(__c: &mut rusqlite::Connection) -> Result<(), String> {",
          "    __c.execute_batch(\"PRAGMA journal_mode=WAL;\")",
          "        .map_err(|e| format!(\"database: cannot set journal_mode=WAL: {e}\"))?;",
          *(schema_sql && !schema_sql.empty? ? apply_schema_loop : []),
          *(migrations ? migrate_loop : []),
          *(queries.empty? ? [] : check_loop(queries)),
          "    Ok(())",
          "}",
          "",
          "// `--schema-check`: the startup path above on a fresh in-memory database, which needs neither the settings nor the",
          "// writer, reader and checkpointer threads and leaves no file behind. Exit status 0 when every statement prepares",
          "// and returns its record's columns, 2 with the startup message when not.",
          "#{vis}fn db_schema_check() -> i32 {",
          "    let mut __c = match rusqlite::Connection::open_in_memory() {",
          "        Ok(c) => c,",
          "        Err(e) => {",
          "            eprintln!(\"database: cannot open an in-memory database: {e}\");",
          "            return 2;",
          "        }",
          "    };",
          "    match db_connection_setup(&mut __c).and_then(|_| db_startup(&mut __c)) {",
          "        Ok(()) => {",
          "            println!(\"schema-check: ok, {} statement(s) prepared\", DB_STATEMENTS.len());",
          "            0",
          "        }",
          "        Err(message) => {",
          "            eprintln!(\"{message}\");",
          "            2",
          "        }",
          "    }",
          "}",
          "",
          *Console.rust_lines(ir, pub_items: pub_items), # `--console` (docs/console.md): its own file, so it can move with the framework extraction
          *(queries.any? { |q| CHECK.fetch(q["shape"]) == 2 } ? ["", *columns_fn] : [])
        ]
      end

      # `set :profile, true`: a `db.wait` span opens where a job is queued and closes where it starts, so its length is the
      # time spent waiting for a reader or the writer; the job then runs inside the span that queued it, which is what
      # puts the `sql` spans of a transaction's statements under the transaction. `kind` is the Rust expression of the field.
      def profile_wait(kind)
        ["    let __parent = ::tracing::Span::current();",
         "    let __wait = ::tracing::info_span!(target: \"profile\", \"db.wait\", kind = #{kind});"]
      end

      def profile_job_start
        ["        drop(__wait);",
         "        let __entered = __parent.enter();"]
      end

      # The transaction helper, written only into a crate whose bodies open `transaction do ... end`: an
      # unused private fn would be dead code, and the generated crate builds with warnings denied.
      def transaction_lines(prof = false, _cache = false, pub_items: false)
        vis = pub_items ? "pub " : ""
        fut = [
          "db_write(\"transaction\", name, move |__c| {",
          "    let __tx = __c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;",
          "    let __out = work(&__tx)?;",
          "    __tx.commit()?;",
          "    Ok(__out)",
          "})"
        ]
        ["// Runs `work` on the writer thread inside a SQLite transaction (IMMEDIATE, so no second writer can",
         "// race mid-transaction): commits on Ok and rolls back on Err or panic.",
         "#{vis}async fn db_tx<T: Send + 'static>(",
         "    name: &'static str,",
         "    work: impl FnOnce(&rusqlite::Connection) -> rusqlite::Result<T> + Send + 'static,",
         ") -> Result<T, AppError> {",
         *(if prof
             ["    ::tracing::Instrument::instrument(",
              *fut[0...-1].map { |l| "        #{l}" },
              "        #{fut.last},",
              "        ::tracing::info_span!(target: \"profile\", \"db.tx\", stmt = name),",
              "    )",
              "    .await"]
           else
             [*fut.map { |l| "    #{l}" }, "    .await"]
           end),
         "}",
         ""]
      end

      # Checkpoints off the committing request, adapted from once-campfire-rust/crates/db/src/database.rs, run
      # after each write on the writer thread: every connection's WAL hook (which replaces the per-commit auto-checkpoint) notes the WAL size, a
      # write that committed wakes a checkpointer thread per 1,000 pages, and at 10,000 runs RESTART itself.
      def checkpoint_lines(cache, table_count = 0, pub_items: false)
        vis = pub_items ? "pub " : ""
        table_gen =
          if cache
            n = [table_count, 1].max
            [
              "// Per-table monotonic generations: own commits bump only the bits written in that transaction;",
              "// external commits (detected by db-cache-observer) bump every table.",
              "const DB_TABLE_GEN_COUNT: usize = #{n};",
              "static DB_TABLE_GENS: [std::sync::atomic::AtomicU64; DB_TABLE_GEN_COUNT] = [const { std::sync::atomic::AtomicU64::new(1) }; DB_TABLE_GEN_COUNT];",
              "thread_local! {",
              "    static DB_TX_WRITE_MASK: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };",
              "}",
              "#[allow(dead_code)]",
              "fn db_clear_table_write_mask() {",
              "    DB_TX_WRITE_MASK.with(|m| m.set(0));",
              "}",
              "#[allow(dead_code)]",
              "fn db_note_table_write(mask: u64) {",
              "    DB_TX_WRITE_MASK.with(|m| m.set(m.get() | mask));",
              "}",
              "#[allow(dead_code)]",
              "fn db_table_gen_bump(mask: u64) {",
              "    let mut bits = mask;",
              "    while bits != 0 {",
              "        let i = bits.trailing_zeros() as usize;",
              "        if i >= DB_TABLE_GEN_COUNT {",
              "            break;",
              "        }",
              "        DB_TABLE_GENS[i].fetch_add(1, std::sync::atomic::Ordering::Release);",
              "        bits &= bits - 1;",
              "    }",
              "}",
              "#[allow(dead_code)]",
              "fn db_table_gen_bump_all() {",
              "    for gen in &DB_TABLE_GENS {",
              "        gen.fetch_add(1, std::sync::atomic::Ordering::Release);",
              "    }",
              "}",
              "#[allow(dead_code)]",
              "fn db_table_gen_commit() {",
              "    let mask = DB_TX_WRITE_MASK.with(|m| m.replace(0));",
              "    if mask == 0 || mask == u64::MAX {",
              "        db_table_gen_bump_all();",
              "    } else {",
              "        db_table_gen_bump(mask);",
              "    }",
              "}",
              "#[allow(dead_code)]",
              "#{vis}fn axum_dsl_tables_version(mask: u64) -> Option<u64> {",
              "    let cache = AXUM_DSL_CACHE.get()?;",
              "    if mask == 0 || mask == u64::MAX {",
              "        return Some(cache.generation.load(std::sync::atomic::Ordering::Acquire));",
              "    }",
              "    let mut sum = 0u64;",
              "    let mut bits = mask;",
              "    while bits != 0 {",
              "        let i = bits.trailing_zeros() as usize;",
              "        if i >= DB_TABLE_GEN_COUNT {",
              "            return Some(cache.generation.load(std::sync::atomic::Ordering::Acquire));",
              "        }",
              "        sum = sum.wrapping_add(DB_TABLE_GENS[i].load(std::sync::atomic::Ordering::Acquire));",
              "        bits &= bits - 1;",
              "    }",
              "    Some(sum)",
              "}",
              ""
            ]
          else
            []
          end
        [*table_gen,
         "// Checkpoints run off the committing request (once-campfire-rust/crates/db/src/database.rs, measured in",
         "// plans/perf-attribution.md): the WAL hook below replaces SQLite's auto-checkpoint and only notes the WAL size.",
         "const DB_AUTOCHECKPOINT_PAGES: i32 = 1000;",
         "const DB_WAL_LIMIT_PAGES: i32 = 10_000;",
         "const DB_WAL_HARD_LIMIT_PAGES: i32 = 16_000;",
         "static DB_WAL_PAGES: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);",
         "static DB_WOKEN_AT: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);",
         "static DB_RESTART_WANTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);",
         "static DB_RESTART_BACKOFF_UNTIL: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);",
         "static DB_WAKE: std::sync::OnceLock<std::sync::mpsc::SyncSender<()>> = std::sync::OnceLock::new();",
         "// Held while a checkpoint runs; RESTART uses try_lock below the hard limit and blocks only at the hard limit.",
         "static DB_CHECKPOINT_RUNNING: std::sync::Mutex<()> = std::sync::Mutex::new(());",
         "",
         "// SQLite calls this only for a commit that wrote frames, so a write that changed nothing (an UPDATE whose",
         "// WHERE matched no row) leaves DB_WAL_PAGES at 0 and does not move the response cache's generation.",
         "fn db_note_wal_size(_: &mut rusqlite::hooks::Wal, pages: std::os::raw::c_int) -> rusqlite::Result<()> {",
         "    DB_WAL_PAGES.store(pages, std::sync::atomic::Ordering::Relaxed);",
         "    Ok(())",
         "}",
         "",
         "// After a write on `__c` has already replied to its caller: wake the checkpointer per 1,000 pages below the",
         "// soft limit (stopping 1,000 pages short of RESTART), try a non-blocking RESTART past 10,000 (backing off on",
         "// busy), and block for RESTART only at the 16,000-page hard limit.",
         "fn db_after_write_checkpoint(__c: &rusqlite::Connection) {",
         "    let pages = DB_WAL_PAGES.swap(0, std::sync::atomic::Ordering::Relaxed);",
         "    if pages == 0 {",
         "        return;",
         "    }",
         "    if pages >= DB_WAL_LIMIT_PAGES {",
         "        if pages < DB_WAL_HARD_LIMIT_PAGES && pages < DB_RESTART_BACKOFF_UNTIL.load(std::sync::atomic::Ordering::Relaxed) {",
         "            return;",
         "        }",
         "        DB_RESTART_WANTED.store(true, std::sync::atomic::Ordering::Release);",
         "        let guard = if pages >= DB_WAL_HARD_LIMIT_PAGES {",
         "            Some(DB_CHECKPOINT_RUNNING.lock().unwrap_or_else(|p| p.into_inner()))",
         "        } else {",
         "            DB_CHECKPOINT_RUNNING.try_lock().ok()",
         "        };",
         "        if let Some(_running) = guard {",
         "            let ok = db_checkpoint(__c, \"RESTART\");",
         "            DB_RESTART_WANTED.store(false, std::sync::atomic::Ordering::Release);",
         "            if ok {",
         "                DB_WOKEN_AT.store(0, std::sync::atomic::Ordering::Relaxed);",
         "                DB_RESTART_BACKOFF_UNTIL.store(0, std::sync::atomic::Ordering::Relaxed);",
         "            } else {",
         "                DB_RESTART_BACKOFF_UNTIL.store(pages.saturating_add(DB_AUTOCHECKPOINT_PAGES), std::sync::atomic::Ordering::Relaxed);",
         "            }",
         "        }",
         "    } else {",
         "        DB_RESTART_WANTED.store(false, std::sync::atomic::Ordering::Release);",
         "        DB_RESTART_BACKOFF_UNTIL.store(0, std::sync::atomic::Ordering::Relaxed);",
         "        let woken_at = DB_WOKEN_AT.load(std::sync::atomic::Ordering::Relaxed);",
         "        if pages < woken_at {",
         "            DB_WOKEN_AT.store(0, std::sync::atomic::Ordering::Relaxed); // the WAL restarted",
         "        }",
         "        let woken_at = DB_WOKEN_AT.load(std::sync::atomic::Ordering::Relaxed);",
         "        // While a checkpoint is still due (the channel is full), the next write tries again.",
         "        if pages - woken_at >= DB_AUTOCHECKPOINT_PAGES && DB_WAKE.get().is_some_and(|w| w.try_send(()).is_ok()) {",
         "            DB_WOKEN_AT.store(pages, std::sync::atomic::Ordering::Relaxed);",
         "        }",
         "    }",
         "}",
         "",
         "// A checkpoint that could not finish is reported in the `busy` column, not as an error.",
         "fn db_checkpoint(__c: &rusqlite::Connection, mode: &str) -> bool {",
         "    match __c.query_row(&format!(\"PRAGMA wal_checkpoint({mode})\"), [], |__r| __r.get::<_, i64>(0)) {",
         "        Ok(0) => true,",
         "        Ok(_) => {",
         "            eprintln!(\"database: WAL checkpoint {mode} could not finish\");",
         "            false",
         "        }",
         "        Err(e) => {",
         "            eprintln!(\"database: WAL checkpoint {mode} failed: {e}\");",
         "            false",
         "        }",
         "    }",
         "}",
         ""]
      end

      # Idempotent startup DDL generated from `db/schema.rb`. Emitted only when a schema.rb is loaded.
      def schema_sql_lines(schema_sql, pub_items: false)
        return [] if schema_sql.nil? || schema_sql.empty?

        vis = pub_items ? "pub " : ""
        ["#{vis}const DB_SCHEMA_SQL: &str = #{AxumDsl.rstr(schema_sql)};", ""]
      end

      def apply_schema_loop
        [
          "    {",
          "        let __tx = __c.transaction().map_err(|e| format!(\"schema: {e}\"))?;",
          "        __tx.execute_batch(DB_SCHEMA_SQL).map_err(|e| format!(\"schema: {e}\"))?;",
          "        __tx.commit().map_err(|e| format!(\"schema: {e}\"))?;",
          "    }"
        ]
      end

      # The migrations, embedded: (file name, sha256 of its text, the text). Only axum_dsl_migrations is
      # created or written; any other table is left as it is.
      def migration_lines(migrations, pub_items: false)
        return [] unless migrations

        vis = pub_items ? "pub " : ""
        rows = migrations["files"].map do |m|
          "    (#{AxumDsl.rstr(m['file'])}, #{AxumDsl.rstr(m['sha256'])}, #{AxumDsl.rstr(m['sql'])}),"
        end
        ["#{vis}const DB_MIGRATIONS: &[(&str, &str, &str)] = &[", *rows, "];", ""]
      end

      def migrate_loop
        [
          "    __c.execute_batch(\"CREATE TABLE IF NOT EXISTS axum_dsl_migrations (version TEXT PRIMARY KEY, sha256 TEXT NOT NULL, applied_at TEXT NOT NULL);\")",
          "        .map_err(|e| format!(\"database: cannot create axum_dsl_migrations: {e}\"))?;",
          "    for &(__file, __sha, __sql) in DB_MIGRATIONS {",
          "        let __done: Option<String> = rusqlite::OptionalExtension::optional(",
          "            __c.query_row(\"SELECT sha256 FROM axum_dsl_migrations WHERE version = ?1\", rusqlite::params![__file], |__r| __r.get(0)),",
          "        )",
          "        .map_err(|e| format!(\"migration {__file}: {e}\"))?;",
          "        match __done {",
          "            Some(__applied) if __applied == __sha => continue,",
          "            Some(__applied) => {",
          "                return Err(format!(",
          "                    \"migration {__file} was changed after it was applied: the database recorded sha256 {__applied}, the file now has {__sha}; add a new migration instead of editing an applied one\"",
          "                ));",
          "            }",
          "            None => {}",
          "        }",
          "        let __tx = __c.transaction().map_err(|e| format!(\"migration {__file}: {e}\"))?;",
          "        __tx.execute_batch(__sql).map_err(|e| format!(\"migration {__file}: {e}\"))?;",
          "        __tx.execute(",
          "            \"INSERT INTO axum_dsl_migrations (version, sha256, applied_at) VALUES (?1, ?2, datetime('now'))\",",
          "            rusqlite::params![__file, __sha],",
          "        )",
          "        .map_err(|e| format!(\"migration {__file}: {e}\"))?;",
          "        __tx.commit().map_err(|e| format!(\"migration {__file}: {e}\"))?;",
          "    }"
        ]
      end

      # Every declared statement as (query name, DSL file:line, SQL, check, the record's field names).
      def statement_table(queries, pub_items: false)
        return [] if queries.empty?

        vis = pub_items ? "pub " : ""
        rows = queries.flat_map do |q|
          fields = (q["fields"] || []).map { |f| AxumDsl.rstr(f) }.join(", ")
          sql_consts(q).map do |c|
            "    (#{AxumDsl.rstr(q['name'])}, #{AxumDsl.rstr(q['at'])}, #{c}, #{CHECK.fetch(q['shape'])}, &[#{fields}]),"
          end
        end
        ["#{vis}const DB_STATEMENTS: &[(&str, &str, &str, u8, &[&str])] = &[", *rows, "];", ""]
      end

      def check_loop(queries)
        has_records = queries.any? { |q| CHECK.fetch(q["shape"]) == 2 }
        arms = []
        arms << "            1 if __stmt.column_count() == 0 => {\n" \
                "                return Err(format!(\"{__at}: query `{__name}` returns no columns, but it is declared to return a single value\"));\n" \
                "            }" if queries.any? { |q| CHECK.fetch(q["shape"]) == 1 }
        arms << "            2 => {\n" \
                "                let __got: Vec<String> = __stmt.column_names().into_iter().map(|__n| __n.to_string()).collect();\n" \
                "                db_columns(__at, __name, &__got, __fields)?;\n" \
                "                __exact = __got.len() == __fields.len() && __got.iter().zip(__fields.iter()).all(|(__g, __f)| __g == __f);\n" \
                "            }" if has_records
        [
          "    let mut __writes = Vec::with_capacity(DB_STATEMENTS.len());",
          *(has_records ? ["    let mut __pos_match = Vec::with_capacity(DB_STATEMENTS.len());"] : []),
          "    for &(__name, __at, __sql, __check, __fields) in DB_STATEMENTS {",
          "        let __stmt = __c.prepare(__sql).map_err(|e| format!(\"{__at}: query `{__name}`: {e}\"))?;",
          "        __writes.push(!__stmt.readonly());",
          *(has_records ? ["        let mut __exact = false;"] : []),
          "        match __check {",
          *arms,
          "            _ => {}",
          "        }",
          *(has_records ? ["        __pos_match.push(__exact);"] : []),
          "    }",
          "    let _ = DB_WRITES.set(__writes);",
          *(has_records ? ["    let _ = DB_POS_MATCH.set(__pos_match);"] : [])
        ]
      end

      # A query that returns a record must select exactly the record's fields, by name.
      def columns_fn
        [
          "fn db_columns(at: &str, name: &str, got: &[String], fields: &[&str]) -> Result<(), String> {",
          "    let missing: Vec<&str> = fields.iter().copied().filter(|f| !got.iter().any(|g| g == f)).collect();",
          "    let extra: Vec<&str> = got.iter().map(|g| g.as_str()).filter(|g| !fields.contains(g)).collect();",
          "    if missing.is_empty() && extra.is_empty() {",
          "        return Ok(());",
          "    }",
          "    Err(format!(",
          "        \"{at}: query `{name}` does not select the columns of its record: missing {missing:?}, not a field {extra:?}\"",
          "    ))",
          "}"
        ]
      end
    end
  end
end
