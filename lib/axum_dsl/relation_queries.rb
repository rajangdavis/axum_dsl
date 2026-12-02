# frozen_string_literal: true

module AxumDsl
  # The reader's side of a `query` or `execute` (docs/database.md): the one place a statement becomes an entry of
  # srv["queries"], whichever way it is written. Written with `sql:` the entry is made at once. Written as a
  # relation (a block inside a `model` that names its table, read by Db::Chain) the entry is made in the same
  # place, in declaration order, with "sql" nil, and `check_relation_queries` fills the SQL in once every table,
  # model, scope and record is known; nothing downstream sees a difference (the entry has the same keys).
  module RelationQueries
    private

    # The tail every statement shares: the spelling is checked (exactly one of `sql:` and a block), the SQL
    # text's placeholders against `args:` (a relation's are checked when it is rendered), and the entry is pushed.
    # `relation` is the block node, or nil for `sql:`.
    def add_statement(srv, node, name, what, args, returns, sql, relation)
      if sql.nil? == relation.nil?
        both = sql ? "has both `sql:` and a block; write one" : "has neither `sql:` nor a block; write one"
        bad(node, "#{what} `#{name}` #{both}: `#{what} :#{name}, args: {...}, sql: \"SELECT ...\"` or " \
                  "`#{what} :#{name}, args: {...} do where(...) end` (a relation, inside a `model` that names its `table:`)")
      end
      if relation
        check_relation_block(node, what, name, relation)
      else
        bad(node, "`sql:` is empty") if sql.strip.empty?
        check_placeholders(node, what, name, sql, args)
      end
      entry = { "name" => name, "kind" => what, "args" => args.to_a, "sql" => sql,
                "at" => "#{AxumDsl.file_of(node) || @path}:#{node.location.start_line}", **located(node) }
      if what == "query"
        entry["returns"] = returns
      else
        entry["shape"] = "execute"
        entry["rtype"] = "i64"
      end
      srv["queries"] << entry
      (@query_nodes ||= {})[name] = node
      (@flags["queries"] ||= {})[name] = entry
      # `records_at` is how many records are declared by this spot, where a record this relation derives is placed.
      (@relation_queries ||= {})[name] = { node: node, model: @declaring_model, body: relation.body, entry: entry,
                                           records_at: srv["records"].size } if relation
    end

    def check_relation_block(node, what, name, relation)
      model = @declaring_model
      unless model
        bad(node, "#{what} `#{name}` is written as a relation, which belongs in a `model :Name, table: :a_declared_table do ... end`; " \
                  "at the top level give it `sql:`")
      end
      if @models[model]["table"].nil? && !@models[model]["inherits_from"]
        bad(node, "#{what} `#{name}` is a relation, so model \"#{model}\" names its table: `model :#{model}, table: :a_declared_table`; or give the statement `sql:`")
      end
      bad(relation.parameters, "the block of #{what} `#{name}` takes no parameters") if relation.parameters
      bad(relation, "#{what} `#{name}` has an empty block; write the relation, such as `where(id: arg(:id))`") if relation.body.nil?
    end

    # The `:name` placeholders of SQL text against `args:`: `?`, `$name` and `@name` are refused, every `:name`
    # must be declared, every declared argument must be used.
    def check_placeholders(node, what, name, sql, args)
      named = []
      Db::Sql.placeholders(sql).each do |ph|
        case ph.kind
        when :named then named << ph.name
        when :anonymous, :numbered
          bad(node, "#{what} `#{name}` uses a `?` placeholder; write `:name` and declare it in `args:` (SQLite binds `:name` natively, so the SQL stays as written)")
        else
          sigil = ph.kind == :dollar ? "$" : "@"
          bad(node, "#{what} `#{name}` uses `#{sigil}#{ph.name}`; write `:#{ph.name}` instead: `:name` is the placeholder syntax here")
        end
      end
      named.uniq!
      if (missing = (named - args.keys).first)
        declared = args.empty? ? "" : " (declared: #{args.keys.join(', ')})"
        bad(node, "#{what} `#{name}`: the SQL uses `:#{missing}` but `args:` does not declare it#{declared}", word: missing, from: args.keys)
      end
      return unless (extra = (args.keys - named).first)

      bad(node, "#{what} `#{name}`: `args:` declares `#{extra}` but the SQL has no `:#{extra}` placeholder")
    end

    # Once every table, model, scope and record is read (after check_models, before check_queries): each relation
    # statement is read into Db::Rel, rendered, matched with its record and given its SQL, in place, so the entries
    # keep the order they were declared in.
    def check_relation_queries(srv)
      return unless @relation_queries

      schema = Db::Schema.from_ir(srv["tables"])
      models = Db::Models.from_ir(srv["models"], srv["exprs"], schema)
      dialect = (srv.dig("database", "adapter") || "sqlite").to_sym
      @relation_queries.each do |name, rq|
        entry = rq[:entry]
        rq[:infer]&.each do |param, column| # a class predicate's parameter has the type of the column it is compared with
          col = schema.column(models.table(rq[:model]), column) or next
          bad(rq[:node], "class predicate parameter `#{param}` is compared with `#{column}`, a :#{col[:type]} column, and a predicate takes #{Db::SCALARS.map { |t| ":#{t}" }.join(", ")}") unless Db::SCALARS.include?(col[:type])
          entry["args"] = entry["args"].map { |n, t| n == param ? [n, col[:type]] : [n, t] }
        end
        args = entry["args"].to_h
        label = "#{entry['kind']} `#{name}`"
        err_fn = rq[:inline] ? ->(_n, msg, word: nil, from: nil) { bad(rq[:node], msg, word: word, from: from) } : method(:bad)
        chain = Db::Chain.new(model: rq[:model], models: models, schema: schema, args: args, label: label,
                              kind: entry["kind"], bad: err_fn,
                              locals: (rq[:locals] || []).to_h { |p| [p, Db::Rel::Arg.new(p)] },
                              dialect: dialect, inline: rq[:inline] == true)
        out = chain.call(rq[:body], entry["returns"])
        if rq[:inline] && entry["returns"] && %w[scalar scalar_list].include?(entry["returns"]["shape"]) && entry["returns"]["type"].nil?
          entry["returns"]["type"] = out[:returns][:type].to_s
          entry["returns"]["nilable"] = out[:returns][:optional] ? true : false
        end
        entry["scalar_list"] = true if out[:returns][:shape] == :scalar_list
        resolve_relation_record(srv, rq, label, entry["returns"], out[:returns], out[:sources])
        mark_enum_fields(srv, rq, entry["returns"], out[:columns], models)
        entry["enum_args"] = out[:enum_args] if out[:enum_args] # an enum symbol at the call site, lowered by body.rb query_call
        (out[:sqls] || [out[:sql]]).each { |sql| check_placeholders(rq[:node], entry["kind"], name, sql, args) }
        entry["sql"] = out[:sql]
        entry["mysql_last_insert_id"] = true if out[:mysql_last_insert_id]
        entry["current_defaults"] = out[:current_defaults] if out[:current_defaults] # `belongs_to default:`, filled at the call by body.rb query_call
        entry["includes"] = out[:includes] if out[:includes]
        entry["find_or_create"] = out[:find_or_create] if out[:find_or_create]
        entry["restrict_checks"] = out[:restrict_checks] if out[:restrict_checks]
        if out[:hashed_args] # has_secure_password: these args are hashed before they are bound (db/sqlite.rb, body.rb query_call)
          entry["hashed_args"] = out[:hashed_args]
          entry["validate_password"] = out[:validate_password] if out[:validate_password] # the attribute, for the message
        end
        next unless out[:sqls]

        entry["sqls"] = out[:sqls]
        announce_destroy(rq, label, out[:sqls])
      end
    end

    # --- Rails finders (docs/database.md, "Finders") ---------------------------------------------------------------

    FINDERS = %i[find find_by find_by!].freeze

    # The statement `Room.find(id)`, `Room.find_by(id: x)` and `Room.find_by!(id: x)` all stand for: `room_find_by_id`.
    def self.finder_statement(model, columns)
      "#{model.gsub("::", "_").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase}_find_by_#{columns.join("_and_")}"
    end

    # The columns a finder call asks about: `find` takes the id, `find_by` keyword arguments (one per column); nil when the call is
    # not written that way.
    def self.finder_columns(call)
      args = call.arguments&.arguments.to_a
      return nil if call.block
      return (args.size == 1 && !args[0].is_a?(Prism::KeywordHashNode) && !args[0].is_a?(Prism::SplatNode) ? ["id"] : nil) if call.name == :find

      pairs = args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0].elements : []
      pairs.empty? || !pairs.all? { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) } ? nil : pairs.map { |e| e.key.unescaped }
    end

    # Once every model is read, before the relations are rendered: each `Model.find(id)` / `Model.find_by(col: v)` / `Model.find_by!(col: v)` in
    # any file read becomes a relation statement of that model, `where(col: arg(:col))` answering the first row (`:Model?`), made as if
    # written in the model and dropped when no body calls it. The call itself is lowered by body.rb (`find` and `find_by!` raise RecordNotFound
    # on nil, as `name!(...)` does).
    def add_finder_statements(srv)
      return unless @models && @source_programs

      @source_programs.each do |program|
        walk_nodes(program) do |n|
          next unless n.is_a?(Prism::CallNode) && FINDERS.include?(n.name) && (n.receiver.is_a?(Prism::ConstantReadNode) || n.receiver.is_a?(Prism::ConstantPathNode))

          model = @models[n.receiver.slice] or next
          add_finder_statement(srv, n, model)
        end
      end
      add_inline_relations(srv)
    end

    def add_finder_statement(srv, call, model)
      mname = model["name"]
      who = "#{mname}.#{call.name}"
      shape = call.name == :find ? "`#{who}(id)`" : "`#{who}(column: value, ...)`"
      columns = RelationQueries.finder_columns(call) or
        bad(call, call.name == :find ? "`#{who}` takes one argument, the id: #{shape}" : "`#{who}` takes keyword arguments, one per column: #{shape}")
      sname = RelationQueries.finder_statement(mname, columns)
      return if @flags.dig("finders", sname)

      bad(call, "`#{who}` makes the statement `#{sname}`, which is already declared#{first_at(call, @query_nodes[sname])}; call that one") if @flags.dig("queries", sname)
      bad(call, "model \"#{mname}\" names no table, so `#{who}` has nothing to read: `model :#{mname}, table: :a_declared_table`") if model["table"].nil? && !model["inherits_from"]
      schema = (@finder_schema ||= Db::Schema.from_ir(srv["tables"]))
      table = Db::Models.from_ir(srv["models"], srv["exprs"], schema).table(mname)
      args = columns.to_h do |c|
        col = schema.column(table, c)
        have = schema.columns(table).map { |x| x[:name] }
        bad(call, "`#{who}`: table `#{table}` has no column `#{c}` (columns: #{have.join(", ")})", word: c, from: have) unless col
        bad(call, "`#{who}`: `#{c}` is a :#{col[:type]} column, and a finder takes #{Db::SCALARS.map { |t| ":#{t}" }.join(", ")}") unless Db::SCALARS.include?(col[:type])
        [c, col[:type].to_s]
      end
      at = "#{AxumDsl.file_of(call) || @path}:#{call.location.start_line}"
      entry = { "name" => sname, "kind" => "query", "args" => args.to_a, "sql" => nil, "at" => at, **located(call),
                "returns" => { "shape" => "one", "record" => mname.delete(":") }, "derived" => { "from" => "`#{who}`", "at" => at } }
      srv["queries"] << entry
      (@query_nodes ||= {})[sname] = call
      (@flags["queries"] ||= {})[sname] = entry
      (@flags["finders"] ||= {})[sname] = true
      source = "where(#{columns.map { |c| "#{c}: arg(:#{c})" }.join(", ")})"
      (@relation_queries ||= {})[sname] = { node: call, model: mname, body: Prism.parse(source).value.statements, entry: entry, records_at: srv["records"].size }
    end

    # --- Inline RRecord relation chains & CRUD (docs/database.md, "Inline relation chains") -----------------------

    INLINE_READ_TERMINALS = %w[all first first! count exists? pick sum average minimum maximum pluck ids].freeze
    INLINE_CHAIN_FINDERS = %w[find_by find_by! find_or_create_by].freeze
    INLINE_WRITE_TERMINALS = %w[create! update_all update delete_all destroy touch_all touch becomes! increment! decrement!].freeze
    INLINE_TERMINALS = (INLINE_READ_TERMINALS + INLINE_CHAIN_FINDERS + INLINE_WRITE_TERMINALS).freeze
    INLINE_STARTS = (Db::Chain::STEPS + INLINE_READ_TERMINALS + INLINE_CHAIN_FINDERS + INLINE_WRITE_TERMINALS + Db::Chain::RENAMED.keys).uniq.freeze
    POST_QUERY_METHODS = %i[length size empty? [] reverse == != nil? ! + - * / % < <= > >= <=> to_s].freeze
    INLINE_SKIP_BLOCKS = %i[model concern query execute scope].freeze

    def add_inline_relations(srv)
      schema = (@finder_schema ||= Db::Schema.from_ir(srv["tables"]))
      models = Db::Models.from_ir(srv["models"], srv["exprs"], schema)
      @flags["inline_relations"] ||= {}.compare_by_identity
      @inline_dedup ||= {}
      @inline_select_records ||= {}
      @source_programs.each { |program| walk_inline_nodes(program, srv, schema, models) }
    end

    def walk_inline_nodes(node, srv, schema, models)
      return unless node
      return if node.is_a?(Prism::CallNode) && node.receiver.nil? && INLINE_SKIP_BLOCKS.include?(node.name) && node.block

      if node.is_a?(Prism::CallNode) && (info = match_inline_chain(node, models))
        expr_nodes = register_inline_relation(srv, node, info, schema, models)
        expr_nodes.each { |en| walk_inline_nodes(en, srv, schema, models) }
        return
      end
      node.compact_child_nodes.each { |c| walk_inline_nodes(c, srv, schema, models) }
    end

    def inline_step_terminal?(step)
      return true if INLINE_TERMINALS.include?(step[:name])
      return true if step[:name] == "last" && step[:node].arguments.nil?

      false
    end

    def match_inline_chain(node, models)
      return nil if node.block || node.safe_navigation?

      raw = []
      cur = node
      while cur.is_a?(Prism::CallNode)
        return nil if cur.block || cur.safe_navigation?

        raw.unshift(cur)
        cur = cur.receiver
      end
      return nil unless cur.is_a?(Prism::ConstantReadNode) || cur.is_a?(Prism::ConstantPathNode)

      mname = cur.slice
      model = @models[mname] or return nil
      steps = collapse_inline_steps(raw)
      first = steps[0]
      return nil if FINDERS.include?(first[:node].name)
      return nil if @flags.dig("class_predicates", "#{mname}.#{first[:name]}")
      return nil if first[:name] == "new"

      has_table = !model["table"].nil? || !model["inherits_from"].nil?
      valid_start = INLINE_STARTS.include?(first[:name]) || first[:name] == "where.not" ||
                    (has_table && models.scope_names(mname).include?(first[:name]))
      return nil unless valid_start

      if steps.size >= 2
        return nil if steps[0...-1].any? { |s| inline_step_terminal?(s) }
        return nil if POST_QUERY_METHODS.include?(steps.last[:node].name)
      end
      { model: model, mname: mname, steps: steps }
    end

    def collapse_inline_steps(raw)
      steps = []
      i = 0
      while i < raw.size
        c = raw[i]
        nxt = raw[i + 1]
        if c.name == :where && c.arguments.nil? && nxt && nxt.name == :not
          steps << { name: "where.not", node: nxt }
          i += 2
        else
          steps << { name: c.name.to_s, node: c }
          i += 1
        end
      end
      steps
    end

    def inline_call_args(call)
      list = (call.arguments&.arguments || []).dup
      kw = list.last.is_a?(Prism::KeywordHashNode) ? list.pop : nil
      [list, kw ? kw.elements : []]
    end

    def register_inline_relation(srv, call, info, schema, models)
      model = info[:model]
      mname = info[:mname]
      steps = info[:steps]
      if model["table"].nil? && !model["inherits_from"]
        bad(call, "model \"#{mname}\" names no table, so `#{mname}.#{steps.first[:name]}` has nothing to read or write: `model :#{mname}, table: :a_declared_table`")
      end
      table = models.table(mname)
      dialect = (srv.dig("database", "adapter") || "sqlite").to_sym
      ext = { args: [], given: {}, expr_nodes: [], joined: {}, has_select: false, select_src: nil, joins_list: [] }
      last_step = steps.last
      if last_step[:name] == "create!"
        kind, returns, normalized_source, tag, bang = build_inline_create(steps, mname, table, dialect, schema, models, ext)
      else
        kind, returns, normalized_source, tag, bang = build_inline_chain(srv, steps, mname, table, schema, models, ext)
      end
      returns_key = returns ? [returns["shape"], returns["record"], returns["type"], returns["nilable"]] : nil
      dedup_key = [mname, kind, normalized_source, ext[:args], returns_key]
      if (existing = @inline_dedup[dedup_key])
        @flags["inline_relations"][call] = { name: existing, args: ext[:given], bang: bang }
        return ext[:expr_nodes]
      end
      sname = next_inline_statement_name(mname, tag)
      at = "#{AxumDsl.file_of(call) || @path}:#{call.location.start_line}"
      who = "#{mname}.#{steps.map { |s| s[:name] }.join('.')}"
      entry = { "name" => sname, "kind" => kind, "args" => ext[:args], "sql" => nil, "at" => at, **located(call),
                "derived" => { "from" => "`#{who}`", "at" => at } }
      if kind == "query"
        entry["returns"] = returns
      else
        entry["shape"] = "execute"
        entry["rtype"] = "i64"
      end
      srv["queries"] << entry
      (@query_nodes ||= {})[sname] = call
      (@flags["queries"] ||= {})[sname] = entry
      @inline_dedup[dedup_key] = sname
      body_ast = normalized_source.empty? ? nil : Prism.parse(normalized_source).value.statements
      (@relation_queries ||= {})[sname] = { node: call, model: mname, body: body_ast, entry: entry,
                                            records_at: srv["records"].size, inline: true }
      @flags["inline_relations"][call] = { name: sname, args: ext[:given], bang: bang }
      ext[:expr_nodes]
    end

    def build_inline_create(steps, mname, table, dialect, schema, models, ext)
      term = steps.last
      bad(term[:node], "`create!` is called on the model directly: `#{mname}.create!(column: value, ...)`") if steps.size > 1
      list, kw = inline_call_args(term[:node])
      bad(term[:node], "`#{mname}.create!` takes `column: value` pairs: `#{mname}.create!(name: value, ...)`") unless list.empty? && !kw.empty?
      sp = models.secure_password(mname)
      seen = {}
      pairs = kw.map do |el|
        bad(el, "write `column: value` pairs (no splat, no string keys)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        bad(el, "write `column: value`, not the shorthand `#{el.key.unescaped}:`") if el.value.is_a?(Prism::ImplicitNode)
        key = el.key.unescaped
        bad(el.key, "`#{mname}.create!` does not take `#{key}:`") if %w[returning on_duplicate].include?(key)
        seen[key] = true
        val_src =
          if sp && key == sp["attribute"]
            inline_extract_arg(ext, el.value, "string")
          else
            col = schema.column(table, key)
            rewrite_inline_write_value(el.value, mname, key, col, models, ext)
          end
        "#{key}: #{val_src}"
      end
      models.current_defaults(mname).each do |col_name, _curr|
        next if seen[col_name]

        col = schema.column(table, col_name)
        ctype = inline_scalar_type(col ? col[:type] : "i64")
        ext[:args] << [col_name, ctype]
        pairs << "#{col_name}: arg(:#{col_name})"
      end
      id_col = schema.column(table, "id")
      if id_col && (dialect != :mysql || id_col[:type] == "i64")
        pairs << "returning: :id"
        ["query", { "shape" => "scalar", "type" => id_col[:type], "nilable" => false }, "insert!(#{pairs.join(', ')})", "create", false]
      else
        ["execute", nil, "insert!(#{pairs.join(', ')})", "create", false]
      end
    end

    def build_inline_chain(srv, steps, mname, table, schema, models, ext)
      last_step = steps.last
      is_write = INLINE_WRITE_TERMINALS.include?(last_step[:name])
      is_find_by = INLINE_CHAIN_FINDERS.include?(last_step[:name])
      is_last_one = last_step[:name] == "last" && last_step[:node].arguments.nil?
      is_read_term = INLINE_READ_TERMINALS.include?(last_step[:name]) || is_find_by || is_last_one
      prefix = (is_write || is_read_term) ? steps[0...-1] : steps
      term = (is_write || is_read_term) ? last_step : nil
      parts = prefix.map { |s| rewrite_inline_step(s, mname, table, schema, models, ext) }
      bang = false
      if term.nil?
        kind = "query"
        shape = "list"
        tag = "list"
      elsif term[:name] == "all"
        list, kw = inline_call_args(term[:node])
        bad(term[:node], "`all` takes no arguments") unless list.empty? && kw.empty?
        kind = "query"
        shape = "list"
        tag = "all"
      elsif %w[first first!].include?(term[:name])
        list, kw = inline_call_args(term[:node])
        bad(term[:node], "`#{term[:name]}` takes no arguments") unless list.empty? && kw.empty?
        kind = "query"
        shape = "one"
        bang = term[:name] == "first!"
        tag = "first"
      elsif is_last_one
        parts << "last"
        kind = "query"
        shape = "one"
        tag = "last"
      elsif term[:name] == "find_or_create_by"
        list, kw = inline_call_args(term[:node])
        bad(term[:node], "`find_or_create_by` takes keyword arguments, one per column: `find_or_create_by(column: value, ...)`") unless list.empty? && !kw.empty?
        sp = models.secure_password(mname)
        seen = {}
        pairs = kw.map do |el|
          bad(el, "write `column: value` pairs (no splat, no string keys)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "write `column: value`, not the shorthand `#{el.key.unescaped}:`") if el.value.is_a?(Prism::ImplicitNode)
          key = el.key.unescaped
          seen[key] = true
          val_src =
            if sp && key == sp["attribute"]
              inline_extract_arg(ext, el.value, "string")
            else
              col = schema.column(table, key)
              rewrite_inline_write_value(el.value, mname, key, col, models, ext)
            end
          "#{key}: #{val_src}"
        end
        models.current_defaults(mname).each do |col_name, _curr|
          next if seen[col_name]

          col = schema.column(table, col_name)
          ctype = inline_scalar_type(col ? col[:type] : "i64")
          ext[:args] << [col_name, ctype]
          pairs << "#{col_name}: arg(:#{col_name})"
        end
        parts << "find_or_create_by(#{pairs.join(', ')})"
        kind = "query"
        shape = "one"
        tag = "find_or_create_by"
      elsif is_find_by
        list, kw = inline_call_args(term[:node])
        bad(term[:node], "`#{term[:name]}` takes keyword arguments, one per column: `#{term[:name]}(column: value, ...)`") unless list.empty? && !kw.empty?
        parts << "where(#{rewrite_where_kw(kw, mname, table, schema, models, ext).join(', ')})"
        kind = "query"
        shape = "one"
        bang = term[:name] == "find_by!"
        tag = "find_by"
      elsif term[:name] == "count"
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar", "type" => "i64", "nilable" => false }
        tag = "count"
      elsif term[:name] == "exists?"
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar", "type" => "bool", "nilable" => false }
        tag = "exists"
      elsif term[:name] == "average"
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar", "type" => "f64", "nilable" => true }
        tag = "average"
      elsif %w[pick sum minimum maximum].include?(term[:name])
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar", "type" => nil, "nilable" => nil }
        tag = term[:name]
      elsif term[:name] == "ids"
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar_list", "type" => "i64", "nilable" => false }
        tag = "ids"
      elsif term[:name] == "pluck"
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "query"
        returns = { "shape" => "scalar_list", "type" => nil, "nilable" => nil }
        tag = "pluck"
      else
        parts << rewrite_inline_step(term, mname, table, schema, models, ext)
        kind = "execute"
        returns = nil
        tag = term[:name].delete_suffix("!")
      end
      if shape
        rec_name =
          if ext[:has_select]
            inline_select_record_name(srv, mname, [mname, ext[:joins_list], ext[:select_src]])
          else
            mname.delete(":")
          end
        returns = { "shape" => shape, "record" => rec_name }
      end
      [kind, returns, parts.join("."), tag, bang]
    end

    def next_inline_statement_name(mname, tag)
      stem = "#{mname.gsub('::', '_').gsub(/([a-z\d])([A-Z])/, '\\1_\\2').downcase}_inline_#{tag}"
      return stem unless @flags.dig("queries", stem)

      n = 2
      n += 1 while @flags.dig("queries", "#{stem}_#{n}")
      "#{stem}_#{n}"
    end

    def inline_select_record_name(srv, mname, sel_key)
      return @inline_select_records[sel_key] if @inline_select_records.key?(sel_key)

      stem = "#{mname.delete(':')}Selection"
      n = 1
      taken = ->(cand) { srv["records"].any? { |r| r["name"] == cand } || @inline_select_records.value?(cand) }
      n += 1 while taken.call("#{stem}#{n}")
      @inline_select_records[sel_key] = "#{stem}#{n}"
    end

    def inline_scalar_type(type)
      t = type.to_s
      t = "string" if t == "time"
      Db::SCALARS.include?(t) ? t : "string"
    end

    def inline_extract_arg(ext, expr_node, type_str)
      aname = "p#{ext[:args].size}"
      ext[:args] << [aname, inline_scalar_type(type_str)]
      ext[:given][aname] = expr_node
      ext[:expr_nodes] << expr_node
      "arg(:#{aname})"
    end

    def inline_static_literal(node)
      case node
      when Prism::StringNode then node.unescaped.inspect
      when Prism::IntegerNode then node.value.to_s
      when Prism::FloatNode then node.value.to_s
      when Prism::TrueNode then "true"
      when Prism::FalseNode then "false"
      when Prism::NilNode then "nil"
      end
    end

    def rewrite_inline_step(step, mname, table, schema, models, ext)
      name = step[:name]
      node = step[:node]
      list, kw = inline_call_args(node)
      case name
      when "where", "where.not"
        args_src = rewrite_where_pos(list, mname, table, schema, models, ext) + rewrite_where_kw(kw, mname, table, schema, models, ext)
        args_src.empty? ? name : "#{name}(#{args_src.join(', ')})"
      when "where_exists", "where_not_exists"
        pos_src = list.map { |n| n.is_a?(Prism::SymbolNode) ? n.unescaped.to_sym.inspect : n.slice }
        assoc = list.first.is_a?(Prism::SymbolNode) ? (begin; models.association(mname, list.first.unescaped); rescue Db::Models::Unresolved; nil; end) : nil
        target = assoc ? assoc[:target_table] : table
        kw_src = kw.map do |el|
          next el.slice unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

          key = el.key.unescaped
          col = schema.column(target, key)
          "#{key}: #{rewrite_inline_eq_value(el.value, assoc ? assoc[:target_model] : mname, key, col, schema, models, ext)}"
        end
        all_args = pos_src + kw_src
        all_args.empty? ? name : "#{name}(#{all_args.join(', ')})"
      when "or"
        return "or" if list.empty? && kw.empty?

        rhs = list.size == 1 && kw.empty? ? rewrite_inline_or_arg(list[0], mname, table, schema, models, ext) : node.arguments.slice
        "or(#{rhs})"
      when "joins", "left_joins"
        list.each do |n|
          next unless n.is_a?(Prism::SymbolNode)

          aname = n.unescaped
          record_inline_join(mname, aname, models, ext)
          ext[:joins_list] << [name, aname]
        end
        pos_src = list.map { |n| n.is_a?(Prism::SymbolNode) ? n.unescaped.to_sym.inspect : n.slice }
        pos_src.empty? && kw.empty? ? name : "#{name}(#{(pos_src + kw.map(&:slice)).join(', ')})"
      when "select"
        ext[:has_select] = true
        pos_src = list.map { |n| rewrite_inline_select_val(n, mname, schema, models, ext) }
        kw_src = kw.map do |el|
          next el.slice unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

          "#{el.key.unescaped}: #{rewrite_inline_select_val(el.value, mname, schema, models, ext)}"
        end
        all_src = (pos_src + kw_src).join(", ")
        ext[:select_src] = all_src
        all_src.empty? ? "select" : "select(#{all_src})"
      when "order"
        pos_src = list.map { |n| rewrite_inline_order_val(n, mname, schema, models, ext) }
        kw_src = kw.map do |el|
          next el.slice unless el.is_a?(Prism::AssocNode)

          if el.key.is_a?(Prism::SymbolNode)
            "#{el.key.unescaped}: #{el.value.slice}"
          else
            "#{rewrite_inline_order_val(el.key, mname, schema, models, ext)} => #{el.value.slice}"
          end
        end
        all_src = (pos_src + kw_src).join(", ")
        all_src.empty? ? "order" : "order(#{all_src})"
      when "limit", "offset", "last"
        return name if list.empty? && kw.empty?
        return "#{name}(#{node.arguments.slice})" unless list.size == 1 && kw.empty?

        v = list[0]
        lit = inline_static_literal(v)
        "#{name}(#{lit || inline_extract_arg(ext, v, 'i64')})"
      when "includes"
        pos_src = list.map { |n| n.is_a?(Prism::SymbolNode) ? n.unescaped.to_sym.inspect : n.slice }
        pos_src.empty? && kw.empty? ? name : "#{name}(#{(pos_src + kw.map(&:slice)).join(', ')})"
      when "distinct", "none", "count", "ids", "delete_all", "destroy"
        list.empty? && kw.empty? ? name : "#{name}(#{node.arguments.slice})"
      when "touch", "touch_all"
        return name if list.empty? && kw.empty?

        pos_src = list.map { |n| n.is_a?(Prism::SymbolNode) ? n.unescaped.to_sym.inspect : n.slice }
        "#{name}(#{(pos_src + kw.map(&:slice)).join(', ')})"
      when "increment!", "decrement!"
        return name if list.empty? && kw.empty?
        return "#{name}(#{node.arguments.slice})" unless (1..2).cover?(list.size) && kw.empty?

        col_sym = list[0]
        col_src = col_sym.is_a?(Prism::SymbolNode) ? col_sym.unescaped.to_sym.inspect : col_sym.slice
        return "#{name}(#{col_src})" if list.size == 1

        col = col_sym.is_a?(Prism::SymbolNode) ? schema.column(table, col_sym.unescaped) : nil
        by_type = col && %w[i64 f64].include?(col[:type]) ? col[:type] : "i64"
        lit = inline_static_literal(list[1])
        by_src = lit || inline_extract_arg(ext, list[1], by_type)
        "#{name}(#{col_src}, #{by_src})"
      when "exists?"
        return "exists?" if list.empty? && kw.empty?

        args_src = rewrite_where_pos(list, mname, table, schema, models, ext) + rewrite_where_kw(kw, mname, table, schema, models, ext)
        "exists?(#{args_src.join(', ')})"
      when "sum", "average", "minimum", "maximum"
        return name if list.empty? && kw.empty?

        pos_src = list.map { |n| rewrite_inline_order_val(n, mname, schema, models, ext) }
        "#{name}(#{(pos_src + kw.map(&:slice)).join(', ')})"
      when "pick", "pluck"
        return name if list.empty? && kw.empty?

        pos_src = list.map { |n| rewrite_inline_select_val(n, mname, schema, models, ext) }
        "#{name}(#{(pos_src + kw.map(&:slice)).join(', ')})" 
      when "update_all", "update"
        return name if list.empty? && kw.empty?

        sp = name == "update" ? models.secure_password(mname) : nil
        kw_src = kw.map do |el|
          next el.slice unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

          key = el.key.unescaped
          val_src =
            if sp && key == sp["attribute"]
              inline_extract_arg(ext, el.value, "string")
            else
              col = schema.column(table, key)
              rewrite_inline_write_value(el.value, mname, key, col, models, ext)
            end
          "#{key}: #{val_src}"
        end
        "#{name}(#{(list.map(&:slice) + kw_src).join(', ')})"
      when "becomes!"
        list.empty? && kw.empty? ? name : "#{name}(#{node.arguments.slice})"
      else
        if (scope = models.scope(mname, name))
          rewrite_inline_scope(node, scope, list, kw, mname, table, schema, models, ext)
        else
          # Unknown step: preserve name so Db::Chain emits its exact diagnostic.
          list.empty? && kw.empty? ? name : "#{name}(#{list.map { |n| inline_static_literal(n) || '0' }.join(', ')})"
        end
      end
    end

    def record_inline_join(mname, aname, models, ext)
      assoc = begin; models.association(mname, aname); rescue Db::Models::Unresolved; nil; end
      return unless assoc

      if assoc[:through]
        via = begin; models.association(mname, assoc[:through]); rescue Db::Models::Unresolved; nil; end
        ext[:joined][via[:name]] ||= via[:target_table] if via
      end
      ext[:joined][aname] = assoc[:target_table]
    end

    def rewrite_inline_or_arg(arg_node, mname, table, schema, models, ext)
      raw = []
      cur = arg_node
      while cur.is_a?(Prism::CallNode)
        raw.unshift(cur)
        cur = cur.receiver
      end
      if cur.is_a?(Prism::ConstantReadNode) || cur.is_a?(Prism::ConstantPathNode)
        other = cur.slice
        bad(arg_node, "`or` takes a relation on the same model `#{mname}`, not `#{other}`") unless other == mname
      elsif !cur.nil?
        return arg_node.slice
      end
      collapse_inline_steps(raw).map { |s| rewrite_inline_step(s, mname, table, schema, models, ext) }.join(".")
    end

    def rewrite_where_pos(list, mname, table, schema, models, ext)
      list.map do |n|
        if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :expr
          rewrite_inline_expr_call(n, mname, models, ext)
        elsif n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :attached
          n.slice
        elsif n.is_a?(Prism::CallNode) && n.receiver.nil? && Db::Chain::COMPARISONS.key?(n.name.to_s)
          cl, ckw = inline_call_args(n)
          if cl.size == 2 && ckw.empty?
            lhs_src, lhs_type = inline_order_value_and_type(cl[0], mname, table, schema, models, ext)
            rhs_src =
              if n.name != :like && inline_subrelation?(cl[1])
                rewrite_inline_subrelation(cl[1], schema, models, ext)
              else
                rewrite_inline_scalar_value(cl[1], lhs_type, mname, models, ext)
              end
            "#{n.name}(#{lhs_src}, #{rhs_src})"
          else
            n.slice
          end
        else
          n.slice
        end
      end
    end

    def rewrite_where_kw(kw, mname, table, schema, models, ext)
      kw.map do |el|
        next el.slice unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

        key = el.key.unescaped
        if el.value.is_a?(Prism::HashNode)
          jtable = ext[:joined][key] || (ext[:joined].value?(key) ? key : nil)
          jmodel = jtable && models.model_for_table(jtable)
          inner = el.value.elements.map do |iel|
            next iel.slice unless iel.is_a?(Prism::AssocNode) && iel.key.is_a?(Prism::SymbolNode)

            ikey = iel.key.unescaped
            icol = jtable && schema.column(jtable, ikey)
            "#{ikey}: #{rewrite_inline_eq_value(iel.value, jmodel || mname, ikey, icol, schema, models, ext)}"
          end
          "#{key}: { #{inner.join(', ')} }"
        else
          col = schema.column(table, key)
          "#{key}: #{rewrite_inline_eq_value(el.value, mname, key, col, schema, models, ext)}"
        end
      end
    end

    def rewrite_inline_eq_value(node, mname, key, col, schema, models, ext)
      lit = inline_static_literal(node)
      return lit if lit
      return node.unescaped.to_sym.inspect if node.is_a?(Prism::SymbolNode) && models.enum(mname, key)

      if node.is_a?(Prism::ArrayNode)
        enum_vals = models.enum(mname, key)
        elems = node.elements.map do |e|
          if e.is_a?(Prism::SymbolNode) && enum_vals
            e.unescaped.to_sym.inspect
          else
            inline_static_literal(e)
          end
        end
        return "[#{elems.join(', ')}]" if elems.all? && !elems.empty?
      end
      if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :in_ids
        il, ikw = inline_call_args(node)
        if il.size == 1 && ikw.empty?
          return "in_ids(#{inline_extract_arg(ext, il[0], 'string')})"
        end
      end
      return rewrite_inline_expr_call(node, mname, models, ext) if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :expr
      return rewrite_inline_subrelation(node, schema, models, ext) if inline_subrelation?(node)

      inline_extract_arg(ext, node, col ? col[:type] : "string")
    end

    def rewrite_inline_write_value(node, mname, key, col, models, ext)
      lit = inline_static_literal(node)
      return lit if lit
      return node.unescaped.to_sym.inspect if node.is_a?(Prism::SymbolNode) && models.enum(mname, key)
      return rewrite_inline_expr_call(node, mname, models, ext) if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :expr

      inline_extract_arg(ext, node, col ? col[:type] : "string")
    end

    def rewrite_inline_scalar_value(node, type_str, mname, models, ext)
      lit = inline_static_literal(node)
      return lit if lit
      return rewrite_inline_expr_call(node, mname, models, ext) if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :expr

      inline_extract_arg(ext, node, type_str || "string")
    end

    def rewrite_inline_expr_call(node, mname, models, ext)
      list, kw = inline_call_args(node)
      return node.slice unless (1..2).cover?(list.size) && list[0].is_a?(Prism::SymbolNode)

      ename = list[0].unescaped
      key = list[1].is_a?(Prism::SymbolNode) ? list[1].unescaped : nil
      joined = key && (ext[:joined][key] || (ext[:joined].value?(key) ? key : nil))
      emodel = key ? (joined && models.model_for_table(joined)) : mname
      found = models.expr(ename, model: emodel)
      pos_src = list.map { |n| n.is_a?(Prism::SymbolNode) ? n.unescaped.to_sym.inspect : n.slice }
      kw_src = kw.map do |el|
        next el.slice unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

        bkey = el.key.unescaped
        btype = found&.dig(:args, bkey) || "string"
        "#{bkey}: #{rewrite_inline_scalar_value(el.value, btype, mname, models, ext)}"
      end
      "expr(#{(pos_src + kw_src).join(', ')})"
    end

    def rewrite_inline_select_val(node, mname, schema, models, ext)
      return node.unescaped.to_sym.inspect if node.is_a?(Prism::SymbolNode)

      lit = inline_static_literal(node)
      return lit if lit
      return node.slice unless node.is_a?(Prism::CallNode) && node.receiver.nil?

      case node.name
      when :expr then rewrite_inline_expr_call(node, mname, models, ext)
      when :coalesce
        cl, ckw = inline_call_args(node)
        return node.slice unless cl.size >= 2 && ckw.empty?

        first = rewrite_inline_select_val(cl[0], mname, schema, models, ext)
        rest = cl[1..].map { |r| rewrite_inline_scalar_value(r, "string", mname, models, ext) }
        "coalesce(#{([first] + rest).join(', ')})"
      else node.slice
      end
    end

    def rewrite_inline_order_val(node, mname, schema, models, ext)
      return node.unescaped.to_sym.inspect if node.is_a?(Prism::SymbolNode)
      return rewrite_inline_expr_call(node, mname, models, ext) if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :expr

      node.slice
    end

    def inline_order_value_and_type(node, mname, table, schema, models, ext)
      if node.is_a?(Prism::SymbolNode)
        col = schema.column(table, node.unescaped)
        [node.unescaped.to_sym.inspect, col ? col[:type] : "string"]
      elsif node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :col
        cl, ckw = inline_call_args(node)
        if cl.size == 2 && ckw.empty? && cl[0].is_a?(Prism::SymbolNode) && cl[1].is_a?(Prism::SymbolNode)
          jtable = ext[:joined][cl[0].unescaped] || (ext[:joined].value?(cl[0].unescaped) ? cl[0].unescaped : nil)
          col = jtable && schema.column(jtable, cl[1].unescaped)
          ["col(#{cl[0].unescaped.to_sym.inspect}, #{cl[1].unescaped.to_sym.inspect})", col ? col[:type] : "string"]
        else
          [node.slice, "string"]
        end
      elsif node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :expr
        src = rewrite_inline_expr_call(node, mname, models, ext)
        cl, = inline_call_args(node)
        ename = cl[0].is_a?(Prism::SymbolNode) ? cl[0].unescaped : nil
        found = ename && models.expr(ename, model: mname)
        [src, found ? found[:type].to_s : "string"]
      else
        [node.slice, "string"]
      end
    end

    def inline_subrelation?(node)
      return false unless node.is_a?(Prism::CallNode) && node.name == :select && node.receiver && node.block.nil?

      cur = node
      cur = cur.receiver while cur.is_a?(Prism::CallNode)
      (cur.is_a?(Prism::ConstantReadNode) || cur.is_a?(Prism::ConstantPathNode)) && @models.key?(cur.slice)
    end

    def rewrite_inline_subrelation(node, schema, models, ext)
      raw = []
      cur = node
      while cur.is_a?(Prism::CallNode)
        raw.unshift(cur)
        cur = cur.receiver
      end
      sub_mname = cur.slice
      sub_table = models.table(sub_mname) or return node.slice
      sub_ext = { args: ext[:args], given: ext[:given], expr_nodes: ext[:expr_nodes], joined: {}, has_select: false, select_src: nil, joins_list: [] }
      parts = collapse_inline_steps(raw).map { |s| rewrite_inline_step(s, sub_mname, sub_table, schema, models, sub_ext) }
      "#{sub_mname}.#{parts.join('.')}"
    end

    def rewrite_inline_scope(node, scope, list, kw, mname, table, schema, models, ext)
      scan_scope_effects(scope[:body], mname, models, ext, [])
      return scope[:name] if list.empty? && kw.empty?
      return "#{scope[:name]}(#{node.arguments.slice})" unless kw.empty? && list.size == scope[:params].size

      ptypes = infer_scope_param_types(scope, mname, table, schema, models, [])
      args_src = list.each_with_index.map do |an, idx|
        lit = inline_static_literal(an)
        next lit if lit

        if an.is_a?(Prism::ArrayNode)
          elems = an.elements.map { |e| inline_static_literal(e) }
          next "[#{elems.join(', ')}]" if elems.all? && !elems.empty?
        end
        inline_extract_arg(ext, an, ptypes[scope[:params][idx]] || "string")
      end
      "#{scope[:name]}(#{args_src.join(', ')})"
    end

    def scan_scope_effects(body, mname, models, ext, seen)
      walk_nodes(body) do |n|
        next unless n.is_a?(Prism::CallNode)

        if %i[joins left_joins].include?(n.name)
          inline_call_args(n)[0].each do |a|
            next unless a.is_a?(Prism::SymbolNode)

            record_inline_join(mname, a.unescaped, models, ext)
            ext[:joins_list] << [n.name.to_s, a.unescaped]
          end
        elsif n.name == :select
          ext[:has_select] = true
          ext[:select_src] = "select:#{n.arguments&.slice}"
        elsif !seen.include?(n.name.to_s) && (sub = models.scope(mname, n.name.to_s))
          scan_scope_effects(sub[:body], mname, models, ext, seen + [sub[:name]])
        end
      end
    end

    def infer_scope_param_types(scope, mname, table, schema, models, seen)
      params = scope[:params]
      return {} if params.empty?

      types = {}
      joined = {}
      walk_nodes(scope[:body]) do |n|
        if n.is_a?(Prism::CallNode) && %i[joins left_joins].include?(n.name)
          inline_call_args(n)[0].each do |a|
            next unless a.is_a?(Prism::SymbolNode)

            assoc = begin; models.association(mname, a.unescaped); rescue Db::Models::Unresolved; nil; end
            joined[a.unescaped] = assoc[:target_table] if assoc
          end
        end
      end
      walk_nodes(scope[:body]) do |n|
        if n.is_a?(Prism::AssocNode) && n.key.is_a?(Prism::SymbolNode) && n.value.is_a?(Prism::LocalVariableReadNode)
          pname = n.value.name.to_s
          next unless params.include?(pname) && !types.key?(pname)

          col = schema.column(table, n.key.unescaped)
          types[pname] = col[:type] if col
        elsif n.is_a?(Prism::AssocNode) && n.key.is_a?(Prism::SymbolNode) && n.value.is_a?(Prism::HashNode)
          jtable = joined[n.key.unescaped] || (joined.value?(n.key.unescaped) ? n.key.unescaped : nil)
          next unless jtable

          n.value.elements.each do |iel|
            next unless iel.is_a?(Prism::AssocNode) && iel.key.is_a?(Prism::SymbolNode) && iel.value.is_a?(Prism::LocalVariableReadNode)

            pname = iel.value.name.to_s
            next unless params.include?(pname) && !types.key?(pname)

            col = schema.column(jtable, iel.key.unescaped)
            types[pname] = col[:type] if col
          end
        elsif n.is_a?(Prism::CallNode)
          cl, ckw = inline_call_args(n)
          if %i[limit offset last].include?(n.name) && cl.size == 1 && cl[0].is_a?(Prism::LocalVariableReadNode)
            pname = cl[0].name.to_s
            types[pname] ||= "i64" if params.include?(pname)
          elsif n.name == :in_ids && cl.size == 1 && cl[0].is_a?(Prism::LocalVariableReadNode)
            pname = cl[0].name.to_s
            types[pname] ||= "string" if params.include?(pname)
          elsif n.receiver.nil? && Db::Chain::COMPARISONS.key?(n.name.to_s) && cl.size == 2 && cl[1].is_a?(Prism::LocalVariableReadNode)
            pname = cl[1].name.to_s
            next unless params.include?(pname) && !types.key?(pname)

            col = cl[0].is_a?(Prism::SymbolNode) ? schema.column(table, cl[0].unescaped) : nil
            types[pname] = col[:type] if col
          elsif !seen.include?(n.name.to_s) && (sub = models.scope(mname, n.name.to_s)) && ckw.empty? && cl.size == sub[:params].size
            sub_types = infer_scope_param_types(sub, mname, table, schema, models, seen + [sub[:name]])
            cl.each_with_index do |a, i|
              next unless a.is_a?(Prism::LocalVariableReadNode) && params.include?(a.name.to_s)

              types[a.name.to_s] ||= sub_types[sub[:params][i]] if sub_types[sub[:params][i]]
            end
          end
        end
      end
      types
    end
    # --- has_one_attached (docs/database.md, "Attachments") ---------------------------------------------------------------

    ATTACHMENT_TABLE = "active_storage_attachments"
    VARIANT_TABLE = "active_storage_variant_records"
    BLOB_TABLE = "active_storage_blobs"
    ATTACHED_COLUMNS = { ATTACHMENT_TABLE => %w[name record_type record_id blob_id],
                         BLOB_TABLE => %w[key filename content_type metadata service_name byte_size checksum] }.freeze

    # The models that own Active Storage's tables, [attachment model, blob model]: a `has_one_attached` reads and writes
    # through them, whatever they are named.
    def attached_models(node, who)
      [ATTACHMENT_TABLE, BLOB_TABLE].map do |table|
        owners = @models.values.select { |m| m["table"] == table }.map { |m| m["name"] }
        bad(node, "#{who} needs a model that owns the table `#{table}`: `model :#{table == ATTACHMENT_TABLE ? 'Attachment' : 'Blob'}, table: :#{table}`") if owners.empty?
        bad(node, "#{who}: the table `#{table}` is owned by several models (#{owners.join(', ')}), so no one model reads it") if owners.size > 1
        owners.first
      end
    end

    # The derived `:<name>_attachment` association names the attachment model (check_models, before the registry is built).
    def resolve_attached(models)
      models.each_value do |m|
        (m["attached"] || []).each do |a|
          node = @attached_nodes.fetch([m["name"], a["name"]])
          attachment, = attached_models(node, "model \"#{m['name']}\" has_one_attached :#{a['name']}")
          m["associations"].find { |x| x["name"] == "#{a['name']}_attachment" }["model"] = attachment
        end
      end
    end

    # The statements `attach(:name, owner_id, stored)` runs, made as if written in the models that own their tables: the blob
    # row, the old attachment removed, the attachment row and the owner touched. They are ordinary relation statements, rendered
    # by check_relation_queries, each carrying where it came from ("derived"), and `attach` (body.rb) is the one call that runs
    # them, in this order. @flags["attached"] tells it their names.
    def check_attached(srv)
      @models&.each_value do |m|
        (m["attached"] || []).each { |a| add_attached_statements(srv, m, a) }
      end
    end

    def add_attached_statements(srv, model, attached)
      name = attached["name"]
      node = @attached_nodes.fetch([model["name"], name])
      who = "model \"#{model['name']}\" has_one_attached :#{name}"
      attachment_model, blob_model = attached_models(node, who)
      schema = Db::Schema.from_ir(srv["tables"])
      ATTACHED_COLUMNS.each do |table, columns|
        have = schema.columns(table).map { |c| c[:name] }
        missing = columns - have
        bad(node, "#{who}: table `#{table}` has no column `#{missing.first}` (columns: #{have.join(', ')})", word: missing.first, from: have) unless missing.empty?
      end
      other = (@flags["attached"] || {})[name]
      bad(node, "#{who}: model \"#{other['model']}\" declares `has_one_attached :#{name}` too, and `attach(:#{name}, ...)` names the attachment alone; give them different names") if other
      snake = model["name"].split("::").last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      stem = "#{snake}_#{name}"
      owner = "#{snake}_id"
      owner_args = { owner => "i64" }
      specs = [
        ["insert", "insert_#{stem}_blob", blob_model,
         { "key" => "string", "filename" => "string", "content_type" => "string", "metadata" => "string", "byte_size" => "i64", "checksum" => "string" },
         'insert!(key: arg(:key), filename: arg(:filename), content_type: arg(:content_type), metadata: arg(:metadata), service_name: "local", byte_size: arg(:byte_size), checksum: arg(:checksum))'],
        ["detach", "detach_#{stem}", attachment_model, owner_args,
         "where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").delete_all"],
        ["attach", "attach_#{stem}", attachment_model, owner_args.merge("key" => "string"),
         "insert_from(#{blob_model}.where(key: arg(:key)), name: \"#{name}\", record_type: \"#{model['name']}\", record_id: arg(:#{owner}), blob_id: :id)"]
      ]
      if schema.columns(model["table"]).any? { |c| c[:name] == "updated_at" }
        specs << ["touch", "touch_#{stem}", model["name"], owner_args, "where(id: arg(:#{owner})).touch_all"]
      end
      # `purge(:name, owner_id)` runs these (and the touch and the detach above): the variants of the owner's blob (their image
      # attachments, records and blobs), then the blob. Each finds the blob through the owner's attachment row, so they run before the detach.
      variant_model = @models.values.find { |m| m["table"] == VARIANT_TABLE }&.fetch("name")
      mine = "#{attachment_model}.where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").select(:blob_id)"
      images = "record_type: \"ActiveStorage::VariantRecord\", record_id: #{variant_model}.where(blob_id: #{mine}).select(:id)"
      # SQLite enforces the foreign keys of the Active Storage tables, so a child goes before its parent: the blob ids are read first
      # (the attachments that name them are about to go), then the variant images, the variant records, the variant blobs, the
      # attachment and last the blob, each blob by the ids read.
      ids_arg = { "ids" => "string" }
      ids_of = "pick(coalesce(group_concat(:blob_id), \"\"))"
      own_ids = "where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").#{ids_of}"
      if variant_model
        specs << ["purge_read_variant_blob_ids", "purge_#{stem}_variant_blob_ids", attachment_model, owner_args, "where(#{images}).#{ids_of}"]
        specs << ["purge_read_blob_ids", "purge_#{stem}_blob_ids", attachment_model, owner_args, own_ids]
        specs << ["purge_variant_images", "purge_#{stem}_variant_images", attachment_model, owner_args, "where(#{images}).delete_all"]
        specs << ["purge_variants", "purge_#{stem}_variants", variant_model, owner_args, "where(blob_id: #{mine}).delete_all"]
        specs << ["purge_variant_blobs", "purge_#{stem}_variant_blobs", blob_model, ids_arg, "where(id: in_ids(arg(:ids))).delete_all"]
      else
        specs << ["purge_read_blob_ids", "purge_#{stem}_blob_ids", attachment_model, owner_args, own_ids]
      end
      specs << ["purge_blob", "purge_#{stem}_blob", blob_model, ids_arg, "where(id: in_ids(arg(:ids))).delete_all"]
      derived = { "from" => attached["from"], "at" => attached["at"] }
      statements = {}
      purge = {}
      specs.each do |role, sname, owner_model, args, source|
        bad(node, "#{who} makes the statement `#{sname}`, which is already declared; remove that one (`attach(:#{name}, ...)` runs the generated statement)") if @flags.dig("queries", sname)
        entry = { "name" => sname, "kind" => "execute", "args" => args.to_a, "sql" => nil,
                  "at" => "#{AxumDsl.file_of(node) || @path}:#{node.location.start_line}", **located(node),
                  "shape" => "execute", "rtype" => "i64", "derived" => derived }
        # The blob ids a purge reads: a query answering a string (check_queries gives it its shape and type).
        entry = entry.except("shape", "rtype").merge("kind" => "query", "returns" => { "shape" => "scalar", "type" => "string", "nilable" => false }) if role.start_with?("purge_read_")
        srv["queries"] << entry
        (@query_nodes ||= {})[sname] = node
        (@flags["queries"] ||= {})[sname] = entry
        (@relation_queries ||= {})[sname] = { node: node, model: owner_model, body: Prism.parse(source).value.statements, entry: entry,
                                              records_at: srv["records"].size }
        (role.start_with?("purge_") ? purge : statements)[role] = sname
        graph_attached_statement(model["name"], name, sname, role, derived)
      end
      purge_run = [statements["touch"], *purge.values_at("purge_read_variant_blob_ids", "purge_read_blob_ids", "purge_variant_images", "purge_variants", "purge_variant_blobs"),
                   statements["detach"], purge["purge_blob"]].compact
      (@flags["attached"] ||= {})[name] = { "model" => model["name"], "owner_arg" => owner, "statements" => statements, "purge" => purge,
                                           # `purge` runs these, the owner touched first; `attach(..., replace: :purge)` the same without the touch, before the blob row
                                           "purge_run" => purge_run, "replace_run" => purge_run - [statements["touch"]],
                                           # the statements that take the blob ids a read answered: name => that read's name
                                           "ids_from" => { purge["purge_variant_blobs"] => purge["purge_read_variant_blob_ids"], purge["purge_blob"] => purge["purge_read_blob_ids"] }.compact,
                                           **derived }
    end

    # The notice lists the statements with their SQL in the order `attach` runs them, so none of it is hidden.
    def announce_attached(_srv)
      (@flags["attached"] || {}).each do |name, info|
        list = info["statements"].values.each_with_index.map { |sname, i| "#{i + 1}. #{sname}: #{@flags['queries'].fetch(sname)['sql']}" }.join("; ")
        Notify.add(@path, @attached_nodes.fetch([info["model"], name]), "N-ATTACHED",
                   "#{info['from']} of model \"#{info['model']}\" derives the associations `#{name}_attachment` and `#{name}_blob`, " \
                   "the condition `attached(:#{name})` and the statements `attach(:#{name}, #{info['owner_arg']}, stored)` runs in this order " \
                   "inside a `transaction` (`fresh: true` leaves out the detach and the touch; `replace: :purge` runs the purge statements below, without the touch, in place of the detach): #{list}. " \
                   "`purge(:#{name}, #{info['owner_arg']})` runs these in this order inside a `transaction` (the files stay on disk): #{info["purge_run"].each_with_index.map { |sname, i| "#{i + 1}. #{sname}: #{@flags['queries'].fetch(sname)['sql']}" }.join("; ")}",
                   short: "#{info['from']} derives `#{name}_attachment`, `#{name}_blob`, `attached(:#{name})`, `attach` (#{info['statements'].size} statements) " \
                          "and `purge` (#{info['purge_run'].size} statements); `axum_dsl check` prints their SQL")
      end
    end
    # A destroy runs several statements as one unit (the call site must be a `transaction`); the notice lists them in
    # the order they run, so the deletes the `dependent:` declarations imply are not hidden.
    def announce_destroy(rq, label, sqls)
      list = sqls.each_with_index.map { |sql, i| "#{i + 1}. #{sql}" }.join("; ")
      Notify.add(@path, rq[:node], "N-DESTROY",
                 "#{label} destroys the row and what depends on it with #{sqls.size} statements, run in this order as one unit " \
                 "inside a `transaction`: #{list}",
                 short: "#{label} destroys the row and what depends on it with #{sqls.size} statements in one `transaction`; `axum_dsl check` prints them")
    end

    # --- after_create / after_create_commit / after_update_commit / after_destroy_commit / after_save_commit (docs/database.md, "Callbacks") ---------------------------------------------------------------

    # Once every statement is read (after check_relation_queries): each callback of a model is a statement, run after every `insert!`
    # relation of that model. How each argument of the callback is bound is decided here, by name, and refused when it is ambiguous:
    #   ["create", name]  an argument of the insert of the same name
    #   ["id"]            `id` or `<model>_id`: the id the insert returns (`returning: :id`), so its call is assigned to a local
    #   ["extra", name]   otherwise a keyword on the call of the insert, `create_message(..., body: indexed)`
    # @flags["callbacks"][insert statement] = [{ "name", "kind", "args" => { argument => binding } }], read by body.rb (transaction_expr).
    def check_callbacks(_srv)
      (@models || {}).each_value do |m|
        callbacks = m["callbacks"] or next
        sites = (@relation_queries || {}).select { |_n, rq| rq[:model] == m["name"] && !rq[:entry]["derived"] && callback_event(rq) }
        callbacks.each do |c|
          node = @callback_nodes.fetch([m["name"], c["name"]])
          events = CALLBACK_EVENTS.fetch(c["kind"])
          bad(node, "model \"#{m["name"]}\" declares `#{c["kind"]} :#{c["name"]}`, but has no #{events.map { |e| CALLBACK_RELATIONS.fetch(e) }.join(" or ")} relation for it to follow; " \
                    "declare one: #{CALLBACK_EXAMPLES.fetch(events[0]).sub("MODEL", snake_name(m["name"]))}") unless sites.any? { |_n, rq| events.include?(callback_event(rq)) }
          bad(node, "model \"#{m["name"]}\" `#{c["kind"]} :#{c["name"]}`: no statement `#{c["name"]}`", word: c["name"], from: @flags["queries"].keys) unless @flags.dig("queries", c["name"])
        end
        sites.each do |cname, rq|
          event = callback_event(rq)
          bound = callbacks.select { |c| CALLBACK_EVENTS.fetch(c["kind"]).include?(event) }
                           .map { |c| { "name" => c["name"], "kind" => c["kind"], "args" => bind_callback(m, cname, rq, c, event) } }
          next if bound.empty?

          (@flags["callbacks"] ||= {})[cname] = bound
          announce_callbacks(m, cname, bound)
        end
      end
    end

    # Which statements each callback follows: the terminal of the relation (`update_all`, `delete_all`, `touch_all` and `becomes!` skip callbacks, as in Rails).
    CALLBACK_EVENTS = { "after_create" => %i[create], "after_create_commit" => %i[create], "after_update_commit" => %i[update],
                        "after_destroy_commit" => %i[destroy], "after_save_commit" => %i[create update] }.freeze
    CALLBACK_RELATIONS = { create: "`insert!`", update: "`update`", destroy: "`destroy`" }.freeze
    CALLBACK_EXAMPLES = { create: "`query :create_MODEL, args: {...}, returns: :i64 do insert!(..., returning: :id) end`",
                          update: "`execute :update_MODEL, args: { id: :i64, ... } do where(id: arg(:id)).update(...) end`",
                          destroy: "`execute :destroy_MODEL, args: { id: :i64 } do where(id: arg(:id)).destroy end`" }.freeze

    # :create, :update or :destroy: the terminal call of a relation statement (the whole relation), or nil.
    def callback_event(rq)
      st = rq[:body]
      call = st.is_a?(Prism::StatementsNode) && st.body.size == 1 ? st.body[0] : nil
      return nil unless call.is_a?(Prism::CallNode)
      return callback_insert(rq) ? :create : nil if call.receiver.nil?

      { update: :update, destroy: :destroy }[call.name]
    end

    # The `insert!`/`insert` call of a relation statement (the whole relation), or nil.
    def callback_insert(rq)
      st = rq[:body]
      call = st.is_a?(Prism::StatementsNode) && st.body.size == 1 ? st.body[0] : nil
      call if call.is_a?(Prism::CallNode) && call.receiver.nil? && %i[insert! insert].include?(call.name)
    end

    def snake_name(model) = model.split("::").last.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase

    def bind_callback(model, cname, rq, cb, event = :create)
      node = @callback_nodes.fetch([model["name"], cb["name"]])
      cq = @flags["queries"].fetch(cb["name"])
      who = "model \"#{model["name"]}\" `#{cb["kind"]} :#{cb["name"]}` (after `#{cname}`)"
      bad(node, "#{who}: a callback cannot be the statement it follows") if cb["name"] == cname
      create_args = rq[:entry]["args"].to_h { |n, t| [n.to_s, t.to_s] }
      id_names = ["id", "#{snake_name(model["name"])}_id"]
      cq["args"].to_h do |aname, atype|
        aname = aname.to_s
        in_create = create_args.key?(aname)
        is_id = id_names.include?(aname)
        bad(node, "#{who}: its argument `#{aname}` is both an argument of `#{cname}` and the new row's id; rename one") if in_create && is_id && event == :create
        if in_create
          bad(node, "#{who}: its argument `#{aname}` is #{atype} but `#{cname}` takes `#{aname}` as #{create_args[aname]}") unless create_args[aname] == atype.to_s
          [aname, ["create", aname]]
        elsif is_id && event != :create
          bad(node, "#{who}: its argument `#{aname}` is the row's id; `#{cname}` must take it as an argument named `#{aname}` (type i64), for the callback to be bound to the row it changed")
        elsif is_id
          call = callback_insert(rq)
          returning = call.arguments&.arguments&.last.then { |h| h.is_a?(Prism::KeywordHashNode) && h.elements.any? { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == "returning" } }
          ret = rq[:entry]["returns"]
          unless returning && ret.is_a?(Hash) && ret["type"].to_s == "i64" && atype.to_s == "i64"
            bad(node, "#{who}: its argument `#{aname}` is the new row's id, which needs `#{cname}` to `insert!(..., returning: :id)` and return :i64, and the argument to be i64")
          end
          [aname, ["id"]]
        else
          [aname, ["extra", aname]]
        end
      end
    end

    # The notice at the insert, update or destroy lists each callback, its SQL and where each argument comes from.
    def announce_callbacks(model, cname, bound)
      list = bound.each_with_index.map do |b, i|
        from = b["args"].map { |a, src| "#{a} from #{src[0] == "create" ? "the argument `#{a}`" : src[0] == "id" ? "the new row's id" : "the keyword `#{a}:` on the call"}" }.join(", ")
        "#{i + 1}. #{b["kind"]} #{b["name"]}(#{from}): #{@flags["queries"].fetch(b["name"])["sql"]}"
      end
      Notify.add(@path, @query_nodes.fetch(cname), "N-CALLBACKS",
                 "`#{cname}` of model \"#{model["name"]}\" runs its callbacks at the end of the `transaction` that calls it, before the block's final expression, " \
                 "in this order (the callbacks expand alike: one SQLite transaction): #{list.join("; ")}",
                 short: "`#{cname}` runs #{bound.size} callback(s) at the end of its `transaction`: #{bound.map { |b| b["name"] }.join(", ")}; " \
                        "`axum_dsl check` prints their SQL")
    end

    # Where the record a relation query returns comes from. A declared record is matched as always
    # (match_relation_record). A name no `record` declares is DERIVED: the compiler declares it from the fields the
    # relation selects, in selection order, at the place of the first query that names it, as if the `record` block
    # were written there. Another relation query may name a derived record only when it selects the same fields in
    # the same order. A `sql:` query never derives: check_queries still refuses its unknown record, as it did. This
    # runs before check_queries and before any body is read, so a derived record is in srv["records"] for both.
    def resolve_relation_record(srv, rq, label, ret, got, sources = nil)
      return unless ret && %w[one list].include?(ret["shape"])

      name = ret["record"]
      first = (@derived_records ||= {})[name]
      if first
        check_same_derived(rq[:node], label, name, first, got[:fields])
      elsif srv["records"].any? { |r| r["name"] == name }
        match_relation_record(srv, rq[:node], label, ret, got)
      else
        derive_record(srv, rq, label, name, got[:fields])
      end
      graph_record_fields(srv, rq[:node], name, got[:fields], sources)
    end

    # A record field read straight from an enum column of the relation's model keeps the enum's values, so a body may write
    # `row.bot?` and `row.role == :bot` (body.rb struct_field). One read from the `type` column of an inheritance family answers `is_a?`.
    def mark_enum_fields(srv, rq, ret, columns, models)
      return unless columns && ret && %w[one list].include?(ret["shape"])

      rec = srv["records"].find { |r| r["name"] == ret["record"] } or return
      rec["fields"].each do |f|
        column = columns[f["name"]] or next
        (family = models.family(rq[:model])) && column.to_s == "type" && f["sti"] = family # `row.is_a?(Rooms::Open)` (body.rb struct_field)
        values = models.enum(rq[:model], column) or next
        f["enum_values"] = values
        (prefix = models.enum_prefix(rq[:model], column)) && f["enum_prefix"] = prefix
      end
    end

    def derive_record(srv, rq, label, name, fields)
      list = fields.map { |f| { "name" => f[:name], "type" => f[:type].to_s, **(f[:optional] ? { "optional" => true } : {}) } }
      # Each earlier derived record sits before this spot, so it moves the index by one.
      srv["records"].insert(rq[:records_at] + @derived_records.size,
                            { "name" => name, "kind" => "record", "fields" => list, **located(rq[:node]) })
      @derived_records[name] = { label: label, fields: fields }
      (@record_nodes ||= {})[name] = rq[:node]
    end

    def check_same_derived(node, label, name, first, fields)
      key = ->(f) { [f[:name], f[:type].to_s, f[:optional] ? true : false] }
      shown = ->(f) { f ? "`#{f[:name]}` (:#{f[:type]}#{"?" if f[:optional]})" : "no field" }
      other = first[:fields]
      at = (0...[other.size, fields.size].max).find { |i| other[i].nil? || fields[i].nil? || key.call(other[i]) != key.call(fields[i]) }
      return unless at

      bad(node, "#{label} returns record `#{name}`, which #{first[:label]} derives from its own relation, but the two relations do not select " \
                "the same fields: field #{at + 1} is #{shown.call(other[at])} in #{first[:label]} and #{shown.call(fields[at])} here; " \
                "select the same fields in the same order, or declare `record :#{name}` and both are matched against it")
    end

    # A :time column is TEXT, held as a String, so a relation may fill a :time record field from a :string column and
    # the other way round. A :bool value (SQLite already holds it as 0 or 1) may fill an :i64 field, not the other way
    # round (an integer is not always 0 or 1); every other type must be the same.
    def same_column_type?(got, want) = got == want || [got, want].all? { |t| %w[string time].include?(t) } || (got == "bool" && want == "i64")

    # The record a relation query returns has the fields the relation selects: the same names, types and
    # optionality, in any order (the server matches columns to fields by name). Only a record that is declared
    # comes here (resolve_relation_record derives the others).
    def match_relation_record(srv, node, label, ret, got)
      return unless ret && %w[one list].include?(ret["shape"])

      rec = srv["records"].find { |r| r["name"] == ret["record"] } or return
      want = rec["fields"].reject { |f| f["from"] }
      have = got[:fields]
      show = ->(type, optional) { ":#{type}#{'?' if optional}" }
      have.each do |g|
        next if want.any? { |f| f["name"] == g[:name] }

        bad(node, "#{label}: the relation selects `#{g[:name]}` (#{show.call(g[:type], g[:optional])}), which record `#{rec['name']}` does not have " \
                  "(its fields: #{want.map { |f| f['name'] }.join(', ')})")
      end
      want.each do |f|
        g = have.find { |x| x[:name] == f["name"] }
        unless g
          bad(node, "#{label}: record `#{rec['name']}` has the field `#{f['name']}` (#{show.call(f['type'], f['optional'])}), which the relation does not select; add it to `select(...)`")
        end
        next if same_column_type?(g[:type].to_s, f["type"]) && g[:optional] == (f["optional"] ? true : false)

        bad(node, "#{label}: field `#{f['name']}` is #{show.call(f['type'], f['optional'])} in record `#{rec['name']}`, " \
                  "but the relation gives #{show.call(g[:type], g[:optional])}")
      end
    end
  end
end
