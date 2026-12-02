# frozen_string_literal: true

require "prism"

module AxumDsl
  module Db
    # Static Prism parser for Rails `db/schema.rb` files and pluggable DDL generator.
    # Never evaluates Ruby; every construct is inspected via the Prism AST and unknown or
    # dynamic expressions are refused with `AxumDsl::CompileError`.
    module SchemaRb
      COLUMN_TYPES = {
        "string"    => "string",
        "text"      => "string",
        "json"      => "string",
        "jsonb"     => "string",
        "uuid"      => "string",
        "binary"    => "string",
        "integer"   => "i64",
        "bigint"    => "i64",
        "float"     => "f64",
        "decimal"   => "f64",
        "boolean"   => "bool",
        "datetime"  => "string",
        "timestamp" => "string",
        "date"      => "string",
        "time"      => "string"
      }.freeze

      ID_KINDS = {
        "integer"     => { kind: "integer", type: "i64",    auto_increment: true }.freeze,
        "primary_key" => { kind: "integer", type: "i64",    auto_increment: true }.freeze,
        "bigint"      => { kind: "bigint",  type: "i64",    auto_increment: true }.freeze,
        "string"      => { kind: "string",  type: "string", auto_increment: false }.freeze,
        "uuid"        => { kind: "uuid",    type: "string", auto_increment: false }.freeze
      }.freeze

      REF_TYPES = {
        "integer" => { kind: "integer", type: "i64" }.freeze,
        "bigint"  => { kind: "bigint",  type: "i64" }.freeze,
        "string"  => { kind: "string",  type: "string" }.freeze,
        "uuid"    => { kind: "uuid",    type: "string" }.freeze
      }.freeze

      ON_DELETE_SQL = {
        "cascade"   => "CASCADE",
        "nullify"   => "SET NULL",
        "restrict"  => "RESTRICT",
        "no_action" => "NO ACTION"
      }.freeze

      DDL_DIALECTS = {
        "sqlite" => :sqlite_ddl,
        "mysql"  => :mysql_ddl
      }.freeze

      SAFE_IDENT = /\A[A-Za-z_][A-Za-z0-9_]*\z/
      UNSAFE_VTABLE_ARG = /;|--|\/\*|\*\/|\r|\n/
      UNSAFE_SQL_FRAGMENT = /;|--|\/\*|\*\//

      CREATE_TABLE_OPTS = %w[force id primary_key comment if_not_exists].freeze
      COLUMN_OPTS = %w[null default limit precision scale primary_key unique index comment unsigned collation].freeze
      TIMESTAMPS_OPTS = %w[null precision].freeze
      REFERENCES_OPTS = %w[type null default polymorphic index foreign_key comment unsigned limit].freeze
      INDEX_OPTS = %w[name unique where order length using if_not_exists].freeze
      FK_OPTS = %w[column primary_key name on_delete on_update validate].freeze
      REF_FK_OPTS = (%w[to_table] + FK_OPTS).freeze
      CHECK_OPTS = %w[name].freeze

      UNSET = Object.new.freeze

      module_function

      # Parse a Rails `db/schema.rb` string via Prism into a deeply frozen schema IR Hash.
      def parse(source, path: "db/schema.rb")
        Parser.new(source, path: path).parse
      end

      # Convert a parsed `schema_ir` into an Array compatible with `srv["tables"]` / `Db::Schema.from_ir`.
      def to_tables_ir(schema_ir)
        schema_ir["tables"].map do |t|
          {
            "name" => t["name"],
            "columns" => t["columns"].map do |c|
              {
                "name" => c["name"],
                "type" => c["type"],
                "optional" => c["optional"] == true,
                "line" => c["line"],
                "col" => c["col"]
              }
            end,
            "file" => t["file"],
            "line" => t["line"],
            "col" => t["col"]
          }
        end
      end

      # Emit deterministic, idempotent DDL from `schema_ir` for the requested dialect (default `:sqlite`).
      def to_ddl(schema_ir, dialect: :sqlite)
        method_name = DDL_DIALECTS[dialect.to_s]
        unless method_name
          raise ArgumentError, "unsupported DDL dialect: #{dialect.inspect} (supported: #{DDL_DIALECTS.keys.join(", ")})"
        end

        send(method_name, schema_ir)
      end

      def default_index_name(table, columns)
        "index_#{table}_on_#{columns.join("_and_")}"
      end

      # Minimal Rails-compatible singularizer for inferred `add_foreign_key` column names.
      def singularize(word)
        s = word.to_s
        return s.sub(/ies\z/, "y") if s.length > 3 && s.end_with?("ies")
        return s.sub(/es\z/, "") if s.match?(/(?:ch|sh|x|z|s)es\z/)
        return s[0...-1] if s.length > 1 && s.end_with?("s") && !s.end_with?("ss")

        s
      end

      # Minimal Rails-compatible pluralizer for inferred `t.references foreign_key: true` target tables.
      def pluralize(word)
        s = word.to_s
        return s[0...-1] + "ies" if s.match?(/[^aeiou]y\z/)
        return s + "es" if s.match?(/(?:ch|sh|x|z|s)\z/)

        s + "s"
      end

      def sqlite_ddl(schema_ir)
        tables = schema_ir["tables"] || []
        standalone_indexes = schema_ir["indexes"] || []
        foreign_keys = schema_ir["foreign_keys"] || []
        virtual_tables = schema_ir["virtual_tables"] || []

        fks_by_table = Hash.new { |h, k| h[k] = [] }
        foreign_keys.each { |fk| fks_by_table[fk["from_table"]] << fk }

        extra_idx_by_table = Hash.new { |h, k| h[k] = [] }
        standalone_indexes.each { |idx| extra_idx_by_table[idx["table"]] << idx }

        seen_tables = {}
        blocks = []

        tables.each do |table|
          tname = table["name"]
          seen_tables[tname] = true
          lines = []

          body_parts = []
          table["columns"].each do |col|
            body_parts << "  #{sqlite_column_sql(col)}"
          end

          fks_by_table[tname].each do |fk|
            body_parts << "  #{sqlite_fk_sql(fk)}"
          end

          (table["checks"] || []).each do |chk|
            expr = chk["expression"].to_s
            raise ArgumentError, "unsafe check constraint expression: #{expr.inspect}" if expr.match?(UNSAFE_SQL_FRAGMENT)

            prefix = chk["name"] ? "CONSTRAINT #{quote_ident(chk["name"])} " : ""
            body_parts << "  #{prefix}CHECK (#{expr})"
          end

          lines << "CREATE TABLE IF NOT EXISTS #{quote_ident(tname)} (\n#{body_parts.join(",\n")}\n);"

          all_indexes = (table["indexes"] || []) + extra_idx_by_table[tname]
          all_indexes.each do |idx|
            lines << sqlite_index_sql(tname, idx)
          end

          blocks << lines.join("\n")
        end

        orphan_indexes = standalone_indexes.reject { |idx| seen_tables[idx["table"]] }
        unless orphan_indexes.empty?
          blocks << orphan_indexes.map { |idx| sqlite_index_sql(idx["table"], idx) }.join("\n")
        end

        virtual_tables.each do |vt|
          blocks << sqlite_virtual_table_sql(vt)
        end

        blocks.empty? ? "" : "#{blocks.join("\n\n")}\n"
      end
      private_class_method :sqlite_ddl

      def sqlite_column_sql(col)
        name = quote_ident(col["name"])
        if col["primary_key"] && col["auto_increment"]
          return "#{name} integer PRIMARY KEY AUTOINCREMENT NOT NULL"
        end

        parts = [sqlite_type_sql(col)]
        parts << "PRIMARY KEY" if col["primary_key"]
        default_sql = sqlite_default_sql(col["default"])
        parts << default_sql if default_sql
        parts << "NOT NULL" unless col["optional"]
        "#{name} #{parts.join(" ")}"
      end
      private_class_method :sqlite_column_sql

      def sqlite_type_sql(col)
        case col["kind"].to_s
        when "string"
          col["limit"] ? "varchar(#{col["limit"]})" : "varchar"
        when "text"
          "text"
        when "integer"
          "integer"
        when "bigint"
          "bigint"
        when "float"
          "real"
        when "decimal"
          if col["precision"] && col["scale"]
            "decimal(#{col["precision"]}, #{col["scale"]})"
          elsif col["precision"]
            "decimal(#{col["precision"]})"
          else
            "decimal"
          end
        when "boolean"
          "boolean"
        when "datetime", "timestamp"
          "datetime(#{col["precision"] || 6})"
        when "date"
          "date"
        when "time"
          "time"
        when "json", "jsonb"
          "json"
        when "binary"
          "blob"
        when "uuid"
          "varchar"
        else
          raise ArgumentError, "unsupported column kind for sqlite DDL: #{col["kind"].inspect}"
        end
      end
      private_class_method :sqlite_type_sql

      def sqlite_default_sql(val)
        return nil if val.nil?
        return "DEFAULT 1" if val == true
        return "DEFAULT 0" if val == false
        return "DEFAULT #{val}" if val.is_a?(Integer) || val.is_a?(Float)
        return "DEFAULT '#{val.gsub("'", "''")}'" if val.is_a?(String)

        raise ArgumentError, "unsupported default value for sqlite DDL: #{val.inspect}"
      end
      private_class_method :sqlite_default_sql

      def sqlite_fk_sql(fk)
        prefix = fk["name"] ? "CONSTRAINT #{quote_ident(fk["name"])} " : ""
        pk = fk["primary_key"] || "id"
        on_del = if fk["on_delete"]
                   sql_action = ON_DELETE_SQL[fk["on_delete"].to_s]
                   raise ArgumentError, "unsupported on_delete action: #{fk["on_delete"].inspect}" unless sql_action

                   " ON DELETE #{sql_action}"
                 else
                   ""
                 end
        on_upd = if fk["on_update"]
                   sql_action = ON_DELETE_SQL[fk["on_update"].to_s]
                   raise ArgumentError, "unsupported on_update action: #{fk["on_update"].inspect}" unless sql_action

                   " ON UPDATE #{sql_action}"
                 else
                   ""
                 end
        "#{prefix}FOREIGN KEY (#{quote_ident(fk["column"])}) REFERENCES #{quote_ident(fk["to_table"])} (#{quote_ident(pk)})#{on_del}#{on_upd}"
      end
      private_class_method :sqlite_fk_sql

      def sqlite_index_sql(table, idx)
        unique = idx["unique"] ? "UNIQUE " : ""
        cols = idx["columns"]
        idx_name = idx["name"] || default_index_name(table, cols)
        col_list = cols.map { |c| quote_ident(c) }.join(", ")
        where_sql = if idx["where"]
                      w = idx["where"].to_s
                      raise ArgumentError, "unsafe index where clause: #{w.inspect}" if w.match?(UNSAFE_SQL_FRAGMENT)

                      " WHERE #{w}"
                    else
                      ""
                    end
        "CREATE #{unique}INDEX IF NOT EXISTS #{quote_ident(idx_name)} ON #{quote_ident(table)} (#{col_list})#{where_sql};"
      end
      private_class_method :sqlite_index_sql

      def sqlite_virtual_table_sql(vt)
        name = vt["name"].to_s
        using = vt["using"].to_s
        raise ArgumentError, "unsafe virtual table name: #{name.inspect}" unless name.match?(SAFE_IDENT)
        raise ArgumentError, "unsafe virtual table module: #{using.inspect}" unless using.match?(SAFE_IDENT)

        args = (vt["args"] || []).map do |a|
          s = a.to_s
          raise ArgumentError, "unsafe virtual table argument: #{s.inspect}" if s.match?(UNSAFE_VTABLE_ARG)

          s
        end
        arg_sql = args.empty? ? "" : "(#{args.join(", ")})"
        "CREATE VIRTUAL TABLE IF NOT EXISTS #{quote_ident(name)} USING #{using}#{arg_sql};"
      end
      private_class_method :sqlite_virtual_table_sql

      def quote_ident(name)
        "\"#{name.to_s.gsub('"', '""')}\""
      end
      private_class_method :quote_ident

      def quote_mysql_ident(name)
        "`#{name.to_s.gsub('`', '``')}`"
      end
      private_class_method :quote_mysql_ident

      def mysql_ddl(schema_ir)
        tables = schema_ir["tables"] || []
        standalone_indexes = schema_ir["indexes"] || []
        foreign_keys = schema_ir["foreign_keys"] || []
        virtual_tables = schema_ir["virtual_tables"] || []

        unless virtual_tables.empty?
          vname = virtual_tables.first["name"]
          raise AxumDsl::CompileError, "create_virtual_table (`#{vname}`) is SQLite-only and not supported by :mysql"
        end

        fks_by_table = Hash.new { |h, k| h[k] = [] }
        foreign_keys.each { |fk| fks_by_table[fk["from_table"]] << fk }

        extra_idx_by_table = Hash.new { |h, k| h[k] = [] }
        standalone_indexes.each { |idx| extra_idx_by_table[idx["table"]] << idx }

        seen_tables = {}
        blocks = []

        tables.each do |table|
          tname = table["name"]
          seen_tables[tname] = true

          body_parts = []
          table["columns"].each do |col|
            body_parts << "  #{mysql_column_sql(col)}"
          end

          all_indexes = (table["indexes"] || []) + extra_idx_by_table[tname]
          all_indexes.each do |idx|
            body_parts << "  #{mysql_inline_index_sql(tname, idx)}"
          end

          fks_by_table[tname].each do |fk|
            body_parts << "  #{mysql_fk_sql(fk)}"
          end

          (table["checks"] || []).each do |chk|
            expr = chk["expression"].to_s
            raise ArgumentError, "unsafe check constraint expression: #{expr.inspect}" if expr.match?(UNSAFE_SQL_FRAGMENT)

            prefix = chk["name"] ? "CONSTRAINT #{quote_mysql_ident(chk["name"])} " : ""
            body_parts << "  #{prefix}CHECK (#{expr})"
          end

          blocks << "CREATE TABLE IF NOT EXISTS #{quote_mysql_ident(tname)} (\n#{body_parts.join(",\n")}\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;"
        end

        orphan_indexes = standalone_indexes.reject { |idx| seen_tables[idx["table"]] }
        unless orphan_indexes.empty?
          blocks << orphan_indexes.map { |idx| mysql_standalone_index_sql(idx["table"], idx) }.join("\n")
        end

        blocks.empty? ? "" : "#{blocks.join("\n\n")}\n"
      end
      private_class_method :mysql_ddl

      def mysql_column_sql(col)
        name = quote_mysql_ident(col["name"])
        if col["primary_key"] && col["auto_increment"]
          pk_type = col["kind"].to_s == "integer" ? "INT" : "BIGINT"
          return "#{name} #{pk_type} AUTO_INCREMENT PRIMARY KEY"
        end

        parts = [mysql_type_sql(col)]
        parts << "PRIMARY KEY" if col["primary_key"]
        default_sql = mysql_default_sql(col)
        parts << default_sql if default_sql
        parts << "NOT NULL" unless col["optional"] || col["primary_key"]
        "#{name} #{parts.join(" ")}"
      end
      private_class_method :mysql_column_sql

      def mysql_default_sql(col)
        val = col["default"]
        return nil if val.nil?

        lit =
          if val == true
            "1"
          elsif val == false
            "0"
          elsif val.is_a?(Integer) || val.is_a?(Float)
            val.to_s
          elsif val.is_a?(String)
            "'#{val.gsub("\\") { "\\\\" }.gsub("'", "''")}'"
          else
            raise ArgumentError, "unsupported default value for mysql DDL: #{val.inspect}"
          end
        # MySQL 8.0.13+ requires expression syntax DEFAULT (...) for TEXT, JSON, and BLOB columns.
        if %w[text json jsonb binary].include?(col["kind"].to_s)
          "DEFAULT (#{lit})"
        else
          "DEFAULT #{lit}"
        end
      end
      private_class_method :mysql_default_sql

      def mysql_type_sql(col)
        case col["kind"].to_s
        when "string"
          col["limit"] ? "VARCHAR(#{col["limit"]})" : "VARCHAR(255)"
        when "text"
          "TEXT"
        when "integer"
          "INT"
        when "bigint"
          "BIGINT"
        when "float"
          "DOUBLE"
        when "decimal"
          if col["precision"] && col["scale"]
            "DECIMAL(#{col["precision"]},#{col["scale"]})"
          elsif col["precision"]
            "DECIMAL(#{col["precision"]},0)"
          else
            "DECIMAL(10,0)"
          end
        when "boolean"
          "TINYINT(1)"
        when "datetime", "timestamp"
          "DATETIME(#{col["precision"] || 6})"
        when "date"
          "DATE"
        when "time"
          "TIME"
        when "binary"
          "LONGBLOB"
        when "json", "jsonb"
          "JSON"
        when "uuid"
          "CHAR(36)"
        else
          raise ArgumentError, "unsupported column kind for mysql DDL: #{col["kind"].inspect}"
        end
      end
      private_class_method :mysql_type_sql

      def mysql_inline_index_sql(table, idx)
        if idx["where"]
          w = idx["where"].to_s
          raise ArgumentError, "unsafe index where clause: #{w.inspect}" if w.match?(UNSAFE_SQL_FRAGMENT)
          raise AxumDsl::CompileError, "partial index (where: #{w.inspect}) on table `#{table}` is not supported by :mysql"
        end

        cols = idx["columns"]
        idx_name = idx["name"] || default_index_name(table, cols)
        col_list = cols.map { |c| quote_mysql_ident(c) }.join(", ")
        kind = idx["unique"] ? "UNIQUE KEY" : "KEY"
        "#{kind} #{quote_mysql_ident(idx_name)} (#{col_list})"
      end
      private_class_method :mysql_inline_index_sql

      def mysql_standalone_index_sql(table, idx)
        if idx["where"]
          w = idx["where"].to_s
          raise ArgumentError, "unsafe index where clause: #{w.inspect}" if w.match?(UNSAFE_SQL_FRAGMENT)
          raise AxumDsl::CompileError, "partial index (where: #{w.inspect}) on table `#{table}` is not supported by :mysql"
        end

        cols = idx["columns"]
        idx_name = idx["name"] || default_index_name(table, cols)
        col_list = cols.map { |c| quote_mysql_ident(c) }.join(", ")
        unique = idx["unique"] ? "UNIQUE " : ""
        "CREATE #{unique}INDEX #{quote_mysql_ident(idx_name)} ON #{quote_mysql_ident(table)} (#{col_list});"
      end
      private_class_method :mysql_standalone_index_sql

      def mysql_fk_sql(fk)
        prefix = fk["name"] ? "CONSTRAINT #{quote_mysql_ident(fk["name"])} " : ""
        pk = fk["primary_key"] || "id"
        on_del = if fk["on_delete"]
                   sql_action = ON_DELETE_SQL[fk["on_delete"].to_s]
                   raise ArgumentError, "unsupported on_delete action: #{fk["on_delete"].inspect}" unless sql_action

                   " ON DELETE #{sql_action}"
                 else
                   ""
                 end
        on_upd = if fk["on_update"]
                   sql_action = ON_DELETE_SQL[fk["on_update"].to_s]
                   raise ArgumentError, "unsupported on_update action: #{fk["on_update"].inspect}" unless sql_action

                   " ON UPDATE #{sql_action}"
                 else
                   ""
                 end
        "#{prefix}FOREIGN KEY (#{quote_mysql_ident(fk["column"])}) REFERENCES #{quote_mysql_ident(fk["to_table"])} (#{quote_mysql_ident(pk)})#{on_del}#{on_upd}"
      end
      private_class_method :mysql_fk_sql

      def deep_freeze(obj)
        case obj
        when Hash
          obj.each do |k, v|
            deep_freeze(k)
            deep_freeze(v)
          end
          obj.freeze
        when Array
          obj.each { |el| deep_freeze(el) }
          obj.freeze
        when String
          obj.freeze
        else
          obj
        end
      end
      private_class_method :deep_freeze

      # Static Prism AST walker for `ActiveRecord::Schema.define`.
      class Parser
        def initialize(source, path:)
          @source = source.to_s
          @path = path.to_s
          @tables = []
          @tables_by_name = {}
          @indexes = []
          @foreign_keys = []
          @virtual_tables = []
          @pending_checks = []
        end

        def parse
          result = Prism.parse(@source)
          if result.failure?
            msg = result.errors.map do |err|
              loc = err.location
              "#{@path}:#{loc.start_line}:#{loc.start_column + 1}: syntax error: #{err.message}"
            end.join("\n")
            raise AxumDsl::CompileError, msg
          end

          program = result.value
          stmts = program.statements&.body || []
          fail!(program, "expected ActiveRecord::Schema.define block") if stmts.empty?
          fail!(stmts[1], "unexpected top-level statement outside ActiveRecord::Schema.define") if stmts.length > 1

          define_call = stmts.first
          version = parse_schema_wrapper(define_call)

          body_stmts = define_call.block.body&.body || []
          body_stmts.each { |stmt| parse_top_statement(stmt) }

          @pending_checks.each do |entry|
            table = @tables_by_name[entry[:table]]
            fail!(entry[:node], "add_check_constraint references unknown table `#{entry[:table]}`") unless table

            table["checks"] << entry[:check]
          end

          SchemaRb.send(:deep_freeze, {
            "path" => @path,
            "version" => version,
            "tables" => @tables,
            "indexes" => @indexes,
            "foreign_keys" => @foreign_keys,
            "virtual_tables" => @virtual_tables
          })
        end

        private

        def fail!(node, msg)
          loc = node.location
          raise AxumDsl::CompileError, "#{@path}:#{loc.start_line}:#{loc.start_column + 1}: #{msg}"
        end

        def loc_of(node)
          loc = node.location
          [loc.start_line, loc.start_column + 1]
        end

        def parse_schema_wrapper(node)
          unless node.is_a?(Prism::CallNode) && node.name == :define && schema_receiver?(node.receiver)
            fail!(node, "expected ActiveRecord::Schema.define or ActiveRecord::Schema[version].define block")
          end

          unless node.block.is_a?(Prism::BlockNode)
            fail!(node, "ActiveRecord::Schema.define requires a do ... end block")
          end

          if node.block.parameters
            fail!(node.block.parameters, "ActiveRecord::Schema.define block does not accept parameters")
          end

          pos, kw = split_call_args(node)
          fail!(pos.first, "ActiveRecord::Schema.define does not accept positional arguments") unless pos.empty?

          opts = extract_kwargs(kw, allowed: %w[version])
          return nil unless opts.key?("version")

          vnode = opts["version"]
          case vnode
          when Prism::IntegerNode
            vnode.value.to_s
          when Prism::StringNode
            vnode.unescaped
          else
            fail!(vnode, "version: must be an integer or string literal")
          end
        end

        def schema_receiver?(node)
          return true if active_record_schema_const?(node)
          return false unless node.is_a?(Prism::CallNode) && node.name == :[] && active_record_schema_const?(node.receiver)
          return false if node.block

          args = node.arguments&.arguments || []
          return false unless args.length == 1

          arg = args.first
          arg.is_a?(Prism::FloatNode) || arg.is_a?(Prism::IntegerNode) || arg.is_a?(Prism::StringNode)
        end

        def active_record_schema_const?(node)
          return false unless node.is_a?(Prism::ConstantPathNode) && node.name == :Schema

          parent = node.parent
          (parent.is_a?(Prism::ConstantReadNode) && parent.name == :ActiveRecord) ||
            (parent.is_a?(Prism::ConstantPathNode) && parent.parent.nil? && parent.name == :ActiveRecord)
        end

        def parse_top_statement(stmt)
          unless stmt.is_a?(Prism::CallNode) && stmt.receiver.nil?
            fail!(stmt, "unsupported statement inside ActiveRecord::Schema.define")
          end

          case stmt.name
          when :create_table
            parse_create_table(stmt)
          when :add_index
            parse_add_index(stmt)
          when :add_foreign_key
            parse_add_foreign_key(stmt)
          when :create_virtual_table
            parse_create_virtual_table(stmt)
          when :add_check_constraint
            parse_add_check_constraint(stmt)
          else
            fail!(stmt, "unsupported schema statement `#{stmt.name}`")
          end
        end

        def parse_create_table(call)
          pos, kw = split_call_args(call)
          fail!(call, "create_table requires a table name") if pos.empty?
          fail!(pos[1], "create_table accepts only one positional argument (table name)") if pos.length > 1

          table_name = parse_name(pos.first, "table name")
          if @tables_by_name.key?(table_name)
            fail!(call, "duplicate table `#{table_name}`")
          end

          opts = extract_kwargs(kw, allowed: CREATE_TABLE_OPTS)

          if opts.key?("force")
            fnode = opts["force"]
            valid_force = fnode.is_a?(Prism::TrueNode) || fnode.is_a?(Prism::FalseNode) ||
                          ((fnode.is_a?(Prism::SymbolNode) || fnode.is_a?(Prism::StringNode)) && fnode.unescaped == "cascade")
            fail!(fnode, "force: must be :cascade, true, or false") unless valid_force
          end
          parse_string(opts["comment"], "comment:") if opts.key?("comment")
          parse_bool(opts["if_not_exists"], "if_not_exists:") if opts.key?("if_not_exists")

          pk_opt = opts.key?("primary_key") ? parse_name(opts["primary_key"], "primary_key:") : nil
          id_spec = parse_id_option(opts["id"])

          line, col = loc_of(call)
          columns = []
          seen_cols = {}
          indexes = []
          checks = []

          if id_spec
            pk_name = pk_opt || "id"
            seen_cols[pk_name] = true
            columns << {
              "name" => pk_name,
              "kind" => id_spec[:kind],
              "type" => id_spec[:type],
              "optional" => false,
              "primary_key" => true,
              "auto_increment" => id_spec[:auto_increment],
              "default" => nil,
              "line" => line,
              "col" => col
            }
          end

          if call.block
            fail!(call.block, "create_table requires a do |t| ... end block") unless call.block.is_a?(Prism::BlockNode)

            t_var = extract_block_var(call.block)
            body_stmts = call.block.body&.body || []
            body_stmts.each do |stmt|
              parse_table_statement(stmt, t_var, table_name, columns, seen_cols, indexes, checks)
            end
          end

          fail!(call, "table `#{table_name}` declares no columns") if columns.empty?

          effective_pk = if id_spec
                           pk_opt || "id"
                         else
                           pk_col = columns.find { |c| c["primary_key"] }
                           pk_col ? pk_col["name"] : nil
                         end

          table = {
            "name" => table_name,
            "id" => !id_spec.nil?,
            "primary_key" => effective_pk,
            "columns" => columns,
            "indexes" => indexes,
            "checks" => checks,
            "file" => @path,
            "line" => line,
            "col" => col
          }
          @tables << table
          @tables_by_name[table_name] = table
        end

        def parse_id_option(node)
          return ID_KINDS["integer"] if node.nil? || node.is_a?(Prism::TrueNode)
          return nil if node.is_a?(Prism::FalseNode)

          if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
            spec = ID_KINDS[node.unescaped]
            return spec if spec
          end

          fail!(node, "unsupported id: option (expected false, true, :integer, :bigint, :primary_key, :string, or :uuid)")
        end

        def extract_block_var(block)
          params = block.parameters
          unless params.is_a?(Prism::BlockParametersNode) && params.parameters
            fail!(block, "create_table block must declare one block parameter (e.g. do |t|)")
          end

          p = params.parameters
          has_extras = !p.optionals.empty? || !p.rest.nil? || !p.posts.empty? ||
                       !p.keywords.empty? || !p.keyword_rest.nil? || !p.block.nil?
          unless p.requireds.length == 1 && !has_extras && p.requireds.first.is_a?(Prism::RequiredParameterNode)
            fail!(params, "create_table block must declare exactly one simple parameter (e.g. do |t|)")
          end

          p.requireds.first.name
        end

        def parse_table_statement(stmt, t_var, table_name, columns, seen_cols, indexes, checks)
          unless stmt.is_a?(Prism::CallNode) &&
                 stmt.receiver.is_a?(Prism::LocalVariableReadNode) &&
                 stmt.receiver.name == t_var &&
                 stmt.block.nil?
            fail!(stmt, "unsupported statement inside create_table `#{table_name}` (expected calls on `#{t_var}`)")
          end

          mname = stmt.name.to_s
          if COLUMN_TYPES.key?(mname)
            parse_column_helper(stmt, mname, table_name, columns, seen_cols, indexes)
          elsif mname == "column"
            parse_generic_column(stmt, table_name, columns, seen_cols, indexes)
          elsif mname == "timestamps"
            parse_timestamps(stmt, table_name, columns, seen_cols)
          elsif mname == "references" || mname == "belongs_to"
            parse_references(stmt, table_name, columns, seen_cols, indexes)
          elsif mname == "index"
            indexes << parse_table_index(stmt, table_name)
          elsif mname == "check_constraint"
            checks << parse_table_check(stmt)
          else
            fail!(stmt, "unsupported column or table helper `#{t_var}.#{mname}`")
          end
        end

        def parse_column_helper(call, kind, table_name, columns, seen_cols, indexes)
          pos, kw = split_call_args(call)
          fail!(call, "column helper `#{kind}` requires a column name") if pos.empty?

          opts = extract_kwargs(kw, allowed: COLUMN_OPTS)
          col_opts = parse_column_opts(opts)

          pos.each do |arg|
            col_name = parse_name(arg, "column name")
            add_column(call, table_name, col_name, kind, col_opts, columns, seen_cols, indexes)
          end
        end

        def parse_generic_column(call, table_name, columns, seen_cols, indexes)
          pos, kw = split_call_args(call)
          fail!(call, "t.column requires column name and type") unless pos.length == 2

          col_name = parse_name(pos[0], "column name")
          kind = parse_name(pos[1], "column type")
          fail!(pos[1], "unsupported column type `#{kind}`") unless COLUMN_TYPES.key?(kind)

          opts = extract_kwargs(kw, allowed: COLUMN_OPTS)
          col_opts = parse_column_opts(opts)
          add_column(call, table_name, col_name, kind, col_opts, columns, seen_cols, indexes)
        end

        def parse_column_opts(opts)
          primary_key = opts.key?("primary_key") ? parse_bool(opts["primary_key"], "primary_key:") : false
          null_opt = opts.key?("null") ? parse_bool(opts["null"], "null:") : (primary_key ? false : true)
          default_val = opts.key?("default") ? parse_literal(opts["default"]) : UNSET
          limit = opts.key?("limit") ? parse_int(opts["limit"], "limit:") : nil
          precision = opts.key?("precision") ? parse_int(opts["precision"], "precision:") : nil
          scale = opts.key?("scale") ? parse_int(opts["scale"], "scale:") : nil
          unique = opts.key?("unique") ? parse_bool(opts["unique"], "unique:") : false
          index_node = opts["index"]
          parse_string(opts["comment"], "comment:") if opts.key?("comment")
          parse_bool(opts["unsigned"], "unsigned:") if opts.key?("unsigned")
          parse_string(opts["collation"], "collation:") if opts.key?("collation")

          {
            optional: null_opt,
            default: default_val.equal?(UNSET) ? nil : default_val,
            primary_key: primary_key,
            limit: limit,
            precision: precision,
            scale: scale,
            unique: unique,
            index_node: index_node
          }
        end

        def add_column(node, table_name, col_name, kind, col_opts, columns, seen_cols, indexes)
          if seen_cols[col_name]
            fail!(node, "duplicate column `#{col_name}` in table `#{table_name}`")
          end
          seen_cols[col_name] = true

          line, col = loc_of(node)
          entry = {
            "name" => col_name,
            "kind" => kind,
            "type" => COLUMN_TYPES.fetch(kind),
            "optional" => col_opts[:optional] == true,
            "primary_key" => col_opts[:primary_key] == true,
            "auto_increment" => false,
            "default" => col_opts[:default],
            "line" => line,
            "col" => col
          }
          entry["limit"] = col_opts[:limit] unless col_opts[:limit].nil?
          entry["precision"] = col_opts[:precision] unless col_opts[:precision].nil?
          entry["scale"] = col_opts[:scale] unless col_opts[:scale].nil?
          columns << entry

          if col_opts[:index_node]
            idx = build_inline_index(table_name, [col_name], col_opts[:index_node], force_unique: col_opts[:unique])
            indexes << idx if idx
          elsif col_opts[:unique]
            indexes << {
              "table" => table_name,
              "columns" => [col_name],
              "name" => SchemaRb.default_index_name(table_name, [col_name]),
              "unique" => true,
              "where" => nil
            }
          end
        end

        def parse_timestamps(call, table_name, columns, seen_cols)
          pos, kw = split_call_args(call)
          fail!(pos.first, "timestamps does not accept positional arguments") unless pos.empty?

          opts = extract_kwargs(kw, allowed: TIMESTAMPS_OPTS)
          null_opt = opts.key?("null") ? parse_bool(opts["null"], "null:") : false
          precision = opts.key?("precision") ? parse_int(opts["precision"], "precision:") : nil

          line, col = loc_of(call)
          %w[created_at updated_at].each do |cname|
            if seen_cols[cname]
              fail!(call, "duplicate column `#{cname}` in table `#{table_name}`")
            end
            seen_cols[cname] = true
            entry = {
              "name" => cname,
              "kind" => "datetime",
              "type" => "string",
              "optional" => null_opt,
              "primary_key" => false,
              "auto_increment" => false,
              "default" => nil,
              "line" => line,
              "col" => col
            }
            entry["precision"] = precision unless precision.nil?
            columns << entry
          end
        end

        def parse_references(call, table_name, columns, seen_cols, indexes)
          pos, kw = split_call_args(call)
          fail!(call, "#{call.name} requires a reference name") if pos.empty?

          opts = extract_kwargs(kw, allowed: REFERENCES_OPTS)
          ref_type_name = opts.key?("type") ? parse_name(opts["type"], "type:") : "bigint"
          ref_spec = REF_TYPES[ref_type_name]
          fail!(opts["type"], "unsupported references type: `#{ref_type_name}`") unless ref_spec

          null_opt = opts.key?("null") ? parse_bool(opts["null"], "null:") : true
          default_val = opts.key?("default") ? parse_literal(opts["default"]) : nil
          polymorphic = opts.key?("polymorphic") ? parse_bool(opts["polymorphic"], "polymorphic:") : false
          limit = opts.key?("limit") ? parse_int(opts["limit"], "limit:") : nil
          parse_string(opts["comment"], "comment:") if opts.key?("comment")
          parse_bool(opts["unsigned"], "unsigned:") if opts.key?("unsigned")

          line, col = loc_of(call)

          pos.each do |arg|
            ref_name = parse_name(arg, "reference name")
            id_col = "#{ref_name}_id"
            idx_cols = [id_col]

            if polymorphic
              type_col = "#{ref_name}_type"
              if seen_cols[type_col]
                fail!(call, "duplicate column `#{type_col}` in table `#{table_name}`")
              end
              seen_cols[type_col] = true
              columns << {
                "name" => type_col,
                "kind" => "string",
                "type" => "string",
                "optional" => null_opt,
                "primary_key" => false,
                "auto_increment" => false,
                "default" => nil,
                "line" => line,
                "col" => col
              }
              idx_cols = [type_col, id_col]
            end

            if seen_cols[id_col]
              fail!(call, "duplicate column `#{id_col}` in table `#{table_name}`")
            end
            seen_cols[id_col] = true
            entry = {
              "name" => id_col,
              "kind" => ref_spec[:kind],
              "type" => ref_spec[:type],
              "optional" => null_opt,
              "primary_key" => false,
              "auto_increment" => false,
              "default" => default_val,
              "line" => line,
              "col" => col
            }
            entry["limit"] = limit unless limit.nil?
            columns << entry

            index_node = opts["index"]
            if index_node.nil?
              indexes << {
                "table" => table_name,
                "columns" => idx_cols,
                "name" => SchemaRb.default_index_name(table_name, idx_cols),
                "unique" => false,
                "where" => nil
              }
            else
              idx = build_inline_index(table_name, idx_cols, index_node, force_unique: false)
              indexes << idx if idx
            end

            if opts.key?("foreign_key")
              fk = parse_reference_fk(opts["foreign_key"], table_name, ref_name, id_col)
              @foreign_keys << fk if fk && !polymorphic
            end
          end
        end

        def build_inline_index(table_name, cols, node, force_unique:)
          case node
          when Prism::FalseNode
            nil
          when Prism::TrueNode
            {
              "table" => table_name,
              "columns" => cols,
              "name" => SchemaRb.default_index_name(table_name, cols),
              "unique" => force_unique,
              "where" => nil
            }
          when Prism::HashNode
            opts = extract_kwargs(node, allowed: INDEX_OPTS)
            parsed = parse_index_opts(opts)
            {
              "table" => table_name,
              "columns" => cols,
              "name" => parsed[:name] || SchemaRb.default_index_name(table_name, cols),
              "unique" => force_unique || parsed[:unique],
              "where" => parsed[:where]
            }
          else
            fail!(node, "index: must be true, false, or a hash of index options")
          end
        end

        def parse_reference_fk(node, from_table, ref_name, id_col)
          case node
          when Prism::FalseNode
            nil
          when Prism::TrueNode
            {
              "from_table" => from_table,
              "to_table" => SchemaRb.pluralize(ref_name),
              "column" => id_col,
              "primary_key" => "id",
              "name" => nil,
              "on_delete" => nil,
              "on_update" => nil
            }
          when Prism::HashNode
            opts = extract_kwargs(node, allowed: REF_FK_OPTS)
            to_table = opts.key?("to_table") ? parse_name(opts["to_table"], "to_table:") : SchemaRb.pluralize(ref_name)
            parsed = parse_fk_opts(opts, default_col: id_col)
            {
              "from_table" => from_table,
              "to_table" => to_table,
              "column" => parsed[:column],
              "primary_key" => parsed[:primary_key],
              "name" => parsed[:name],
              "on_delete" => parsed[:on_delete],
              "on_update" => parsed[:on_update]
            }
          else
            fail!(node, "foreign_key: must be true, false, or a hash of foreign key options")
          end
        end

        def parse_table_index(call, table_name)
          pos, kw = split_call_args(call)
          fail!(call, "t.index requires column name(s)") unless pos.length == 1

          cols = parse_index_columns(pos.first)
          opts = extract_kwargs(kw, allowed: INDEX_OPTS)
          parsed = parse_index_opts(opts)
          {
            "table" => table_name,
            "columns" => cols,
            "name" => parsed[:name] || SchemaRb.default_index_name(table_name, cols),
            "unique" => parsed[:unique],
            "where" => parsed[:where]
          }
        end

        def parse_table_check(call)
          pos, kw = split_call_args(call)
          fail!(call, "t.check_constraint requires an SQL expression string") unless pos.length == 1

          expr = parse_sql_fragment(pos.first, "check_constraint expression")
          opts = extract_kwargs(kw, allowed: CHECK_OPTS)
          name = opts.key?("name") ? parse_name(opts["name"], "name:") : nil
          { "expression" => expr, "name" => name }
        end

        def parse_add_index(call)
          fail!(call.block, "add_index does not accept a block") if call.block

          pos, kw = split_call_args(call)
          fail!(call, "add_index requires table name and column(s)") unless pos.length == 2

          table_name = parse_name(pos[0], "table name")
          cols = parse_index_columns(pos[1])
          opts = extract_kwargs(kw, allowed: INDEX_OPTS)
          parsed = parse_index_opts(opts)

          @indexes << {
            "table" => table_name,
            "columns" => cols,
            "name" => parsed[:name] || SchemaRb.default_index_name(table_name, cols),
            "unique" => parsed[:unique],
            "where" => parsed[:where]
          }
        end

        def parse_add_foreign_key(call)
          fail!(call.block, "add_foreign_key does not accept a block") if call.block

          pos, kw = split_call_args(call)
          fail!(call, "add_foreign_key requires from_table and to_table") unless pos.length == 2

          from_table = parse_name(pos[0], "from_table")
          to_table = parse_name(pos[1], "to_table")
          opts = extract_kwargs(kw, allowed: FK_OPTS)
          parsed = parse_fk_opts(opts, default_col: "#{SchemaRb.singularize(to_table)}_id")

          @foreign_keys << {
            "from_table" => from_table,
            "to_table" => to_table,
            "column" => parsed[:column],
            "primary_key" => parsed[:primary_key],
            "name" => parsed[:name],
            "on_delete" => parsed[:on_delete],
            "on_update" => parsed[:on_update]
          }
        end

        def parse_create_virtual_table(call)
          fail!(call.block, "create_virtual_table does not accept a block") if call.block

          pos, kw = split_call_args(call)
          fail!(kw, "create_virtual_table does not accept keyword arguments") if kw
          fail!(call, "create_virtual_table requires name, module, and optional arguments array") unless pos.length.between?(2, 3)

          name = parse_name(pos[0], "virtual table name")
          fail!(pos[0], "unsafe virtual table name `#{name}`") unless name.match?(SAFE_IDENT)

          using = parse_name(pos[1], "virtual table module")
          fail!(pos[1], "unsafe virtual table module `#{using}`") unless using.match?(SAFE_IDENT)

          args = if pos[2]
                   unless pos[2].is_a?(Prism::ArrayNode)
                     fail!(pos[2], "create_virtual_table arguments must be an array of strings")
                   end
                   pos[2].elements.map do |el|
                     s = parse_string(el, "virtual table argument")
                     fail!(el, "unsafe virtual table argument `#{s}`") if s.match?(UNSAFE_VTABLE_ARG)

                     s
                   end
                 else
                   []
                 end

          line, col = loc_of(call)
          @virtual_tables << {
            "name" => name,
            "using" => using,
            "args" => args,
            "line" => line,
            "col" => col
          }
        end

        def parse_add_check_constraint(call)
          fail!(call.block, "add_check_constraint does not accept a block") if call.block

          pos, kw = split_call_args(call)
          fail!(call, "add_check_constraint requires table name and SQL expression") unless pos.length == 2

          table_name = parse_name(pos[0], "table name")
          expr = parse_sql_fragment(pos[1], "check_constraint expression")
          opts = extract_kwargs(kw, allowed: CHECK_OPTS)
          name = opts.key?("name") ? parse_name(opts["name"], "name:") : nil

          @pending_checks << {
            table: table_name,
            node: call,
            check: { "expression" => expr, "name" => name }
          }
        end

        def parse_index_columns(node)
          case node
          when Prism::StringNode, Prism::SymbolNode
            [parse_name(node, "index column")]
          when Prism::ArrayNode
            fail!(node, "index column list cannot be empty") if node.elements.empty?

            node.elements.map { |el| parse_name(el, "index column") }
          else
            fail!(node, "expected column name or array of column names for index")
          end
        end

        def parse_index_opts(opts)
          name = opts.key?("name") ? parse_name(opts["name"], "name:") : nil
          unique = opts.key?("unique") ? parse_bool(opts["unique"], "unique:") : false
          where_sql = opts.key?("where") ? parse_sql_fragment(opts["where"], "where:") : nil
          validate_order_opt(opts["order"]) if opts.key?("order")
          validate_length_opt(opts["length"]) if opts.key?("length")
          parse_name(opts["using"], "using:") if opts.key?("using")
          parse_bool(opts["if_not_exists"], "if_not_exists:") if opts.key?("if_not_exists")

          { name: name, unique: unique, where: where_sql }
        end

        def validate_order_opt(node)
          case node
          when Prism::SymbolNode, Prism::StringNode
            parse_name(node, "order:")
          when Prism::HashNode
            node.elements.each do |el|
              fail!(el, "order: hash cannot contain splats") unless el.is_a?(Prism::AssocNode)

              parse_name(el.key, "order: column")
              parse_name(el.value, "order: direction")
            end
          else
            fail!(node, "order: must be a symbol, string, or hash")
          end
        end

        def validate_length_opt(node)
          case node
          when Prism::IntegerNode
            parse_int(node, "length:")
          when Prism::HashNode
            node.elements.each do |el|
              fail!(el, "length: hash cannot contain splats") unless el.is_a?(Prism::AssocNode)

              parse_name(el.key, "length: column")
              parse_int(el.value, "length: value")
            end
          else
            fail!(node, "length: must be an integer or hash")
          end
        end

        def parse_fk_opts(opts, default_col:)
          column = opts.key?("column") ? parse_name(opts["column"], "column:") : default_col
          primary_key = opts.key?("primary_key") ? parse_name(opts["primary_key"], "primary_key:") : "id"
          name = opts.key?("name") ? parse_name(opts["name"], "name:") : nil
          on_delete = if opts.key?("on_delete")
                        val = parse_name(opts["on_delete"], "on_delete:")
                        unless ON_DELETE_SQL.key?(val)
                          fail!(opts["on_delete"], "unsupported on_delete: `#{val}` (expected :cascade, :nullify, :restrict, or :no_action)")
                        end
                        val
                      end
          on_update = if opts.key?("on_update")
                        val = parse_name(opts["on_update"], "on_update:")
                        unless ON_DELETE_SQL.key?(val)
                          fail!(opts["on_update"], "unsupported on_update: `#{val}`")
                        end
                        val
                      end
          parse_bool(opts["validate"], "validate:") if opts.key?("validate")

          { column: column, primary_key: primary_key, name: name, on_delete: on_delete, on_update: on_update }
        end

        def split_call_args(call)
          raw = call.arguments&.arguments || []
          pos = []
          kw = nil
          raw.each_with_index do |arg, idx|
            if arg.is_a?(Prism::KeywordHashNode) && idx == raw.length - 1
              kw = arg
            elsif arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::BlockArgumentNode)
              fail!(arg, "dynamic splat or block arguments are not supported")
            else
              pos << arg
            end
          end
          [pos, kw]
        end

        def extract_kwargs(hash_node, allowed:)
          return {} if hash_node.nil?

          out = {}
          hash_node.elements.each do |el|
            fail!(el, "dynamic keyword splat is not supported") unless el.is_a?(Prism::AssocNode)

            k = case el.key
                when Prism::SymbolNode, Prism::StringNode
                  el.key.unescaped
                else
                  fail!(el.key, "keyword option key must be a static symbol or string")
                end
            fail!(el.key, "unsupported option `#{k}:`") unless allowed.include?(k)
            fail!(el.key, "duplicate option `#{k}:`") if out.key?(k)

            out[k] = el.value
          end
          out
        end

        def parse_name(node, label)
          val = case node
                when Prism::StringNode, Prism::SymbolNode
                  node.unescaped
                else
                  fail!(node, "expected string or symbol literal for #{label}")
                end
          fail!(node, "#{label} cannot be empty") if val.empty?

          val
        end

        def parse_string(node, label)
          fail!(node, "expected string literal for #{label}") unless node.is_a?(Prism::StringNode)

          node.unescaped
        end

        def parse_sql_fragment(node, label)
          sql = parse_string(node, label)
          fail!(node, "unsafe SQL in #{label}: #{sql.inspect}") if sql.match?(UNSAFE_SQL_FRAGMENT)

          sql
        end

        def parse_bool(node, label)
          case node
          when Prism::TrueNode then true
          when Prism::FalseNode then false
          else fail!(node, "expected boolean literal for #{label}")
          end
        end

        def parse_int(node, label)
          fail!(node, "expected non-negative integer literal for #{label}") unless node.is_a?(Prism::IntegerNode) && node.value >= 0

          node.value
        end

        def parse_literal(node)
          case node
          when Prism::StringNode then node.unescaped
          when Prism::IntegerNode then node.value
          when Prism::FloatNode then node.value
          when Prism::TrueNode then true
          when Prism::FalseNode then false
          when Prism::NilNode then nil
          when Prism::CallNode
            if node.arguments.nil? && node.block.nil? &&
               (node.receiver.is_a?(Prism::IntegerNode) || node.receiver.is_a?(Prism::FloatNode))
              return -node.receiver.value if node.name == :-@
              return +node.receiver.value if node.name == :+@
            end
            fail!(node, "unsupported dynamic expression for default: (expected a literal)")
          else
            fail!(node, "unsupported dynamic expression for default: (expected a literal)")
          end
        end
      end
    end
  end
end
