# frozen_string_literal: true

module AxumDsl
  module Lsp
    # What the language server has to know about axum_dsl's own project shape, in small functions so the
    # dialect-neutral parts (Root, Spans, Position) never mention it: which files may be a root and how they
    # include others, what a statement (`query` / `execute`) is and how the compiler rendered it, where a
    # `render` finds its view, which compiler entry declares a name.
    module AxumSource
      EXTENSIONS = %w[.rbst .axum.rb].freeze
      GLOB = "*.{rbst,axum.rb}"
      USE_DSL = /^[ \t]*use_dsl[ \t(]*"([^"]+)"/

      module_function

      def dsl_file?(path) = EXTENSIONS.any? { |ext| path.to_s.end_with?(ext) }

      # The relative paths a DSL text splices in with `use_dsl`.
      def includes(text) = text.scan(USE_DSL).flatten

      # May this text be built on its own? A file whose one top-level call is `fragment`, `model` or
      # `controller` is spliced in by another file and is not a root.
      def root?(text)
        top = Prism.parse(text).value.statements.body.first
        !(top.is_a?(Prism::CallNode) && Reader::FILE_KINDS.include?(top.name))
      end

      # The root file of the app `path` is under (the config/application.rbst of a folder above it), or nil.
      def app_root_file(path)
        dir = File.dirname(File.expand_path(path))
        loop do
          file = File.join(dir, R2rCore::Layout::AXUM.root_file)
          return file if File.file?(file)

          parent = File.dirname(dir)
          return nil if parent == dir

          dir = parent
        end
      end

      # The root file for `path` (`text`): a `use_dsl` root first, else the app tree's config/application.rbst
      # when `text` is a non-root file (model, controller, concern, fragment).
      def root_for(roots, path, text)
        root = roots.find(path)
        return root if root
        return nil if root?(text)

        tree = app_root_file(path)
        tree && AxumDsl.canon(tree)
      end

      # name => the IR entry of every `query` and `execute` the compile read.
      def statements(ir) = ir ? ir["queries"].to_a.to_h { |q| [q["name"], q] } : {}

      # The hover of a statement: its kind, arguments, result, where it is declared and the SQL that runs,
      # exactly as the compiler holds it (a relation block's SQL is the one the compiler rendered; a `destroy`
      # lists its statements in the order they run).
      def statement_markdown(query, migration_sql = nil)
        lines = ["**`#{query['name']}`** - #{query['kind']}", ""]
        lines << "- args: #{args_text(query['args'])}"
        lines << "- returns: #{returns_text(query)}"
        lines << "- #{raises_text(statement_raises(query, migration_sql), "#{query['kind']} `#{query['name']}`")}"
        lines << "- declared at `#{query['at']}`"
        lines << ""
        sqls = query["sqls"]
        if sqls
          lines << "SQL, #{sqls.size} statements run in this order as one unit:"
          sqls.each_with_index { |sql, i| lines.push("", "#{i + 1}.", "```sql", sql, "```") }
        else
          lines.push("```sql", query["sql"].to_s, "```")
        end
        lines.join("\n")
      end

      # The kinds a call of the statement can raise: a database error, and a UNIQUE or PRIMARY KEY violation for a write
      # that can hit one (the same rule the body compiler records in a body's `raises`).
      def statement_raises(query, migration_sql)
        (Db::Unique.risk?(query, migration_sql) ? ["RecordNotUnique"] : []) + (query["validate_password"] ? ["RecordInvalid"] : []) + ["Other"]
      end

      # "raises: RecordNotUnique, Other (execute `x`)", or the helper's kinds through the helper.
      def raises_text(kinds, source)
        kinds.empty? ? "raises: nothing (#{source})" : "raises: #{kinds.join(', ')} (#{source})"
      end

      # The kinds a call of the user helper `name` can raise, from the compile's IR, or nil when it is not a helper.
      def helper_raises(ir, name)
        helper = ir && ir["user_helpers"].to_a.find { |h| h["name"] == name }
        helper && helper["body"]["raises"].to_h.keys
      end

      def migration_sql(ir)
        return nil unless ir

        parts = []
        parts << ir["schema_sql"] if ir["schema_sql"] && !ir["schema_sql"].empty?
        parts.concat(ir["migrations"]["files"].map { |f| f["sql"] }) if ir["migrations"]
        parts.empty? ? nil : parts.join("\n")
      end

      def args_text(args)
        pairs = args.to_a
        pairs.empty? ? "none" : "`#{pairs.map { |name, type| "#{name}: #{type}" }.join(', ')}`"
      end

      def returns_text(query)
        return "`#{query['rtype']}` (rows changed)" if query["shape"] == "execute"

        # The reader folds `returns:` into the entry (shape, record or type, nilable) once the records are known.
        text =
          case query["shape"]
          when "one" then ":#{query['record']}?"
          when "list" then "list(:#{query['record']})"
          else ":#{query['type']}#{'?' if query['nilable']}"
          end
        "`#{text}`"
      end

      # The `declaration` entry the compiler recorded for `call` (one of `calls`) named `name`, as a span of the
      # name token in the file that declares it (see Reader#note_declaration), or nil.
      def declaration(entries, calls, name)
        found = entries.find { |e| e[:kind] == "declaration" && calls.include?(e[:call]) && e[:name].to_s == name.to_s }
        found && declared_span(found)
      end

      # The `current` whose `reader:` is `name` (`current :user, reader: :current_user`).
      def reader_declaration(entries, name)
        found = entries.find { |e| e[:kind] == "declaration" && e[:call] == "current" && e.dig(:keywords, "reader") == name.to_s }
        found && declared_span(found)
      end

      def declared_span(entry)
        { file: entry[:file], line: entry[:name_line] || entry[:line], col: entry[:name_col] || entry[:col],
          end_line: entry[:name_line] || entry[:end_line], end_col: entry[:name_end_col] || entry[:end_col] }
      end

      # The file `render :name` reads, or nil when there is none: the views folder (`set :views`, else the
      # default) beside the root file.
      def view_file(ir, root_path, name)
        dir = (ir && ir["views"]) || Views.default_dir(root_path)
        rel = Views.rel(name, dir, bad: ->(message) { raise ArgumentError, message })
        return nil if rel.nil?

        real = File.expand_path(rel, Views.folder(root_path))
        real if File.file?(real) || Sources[real]
      rescue ArgumentError, SystemCallError
        nil
      end

      # View template names (as strings without .html) under the app's views folder, for `render :` completion.
      def view_names(ir, root_path)
        dir = (ir && ir["views"]) || Views.default_dir(root_path)
        base = File.expand_path(dir, Views.folder(root_path))
        return [] unless File.directory?(base)

        Dir.glob("**/*.html", base: base).sort.map { |rel| rel.delete_suffix(".html") }
      rescue SystemCallError
        []
      end

      # File path of a Rails-style controller name ("Rooms", "Accounts::Bots") in the app tree, if present.
      def controller_file(root_path, name)
        return nil if root_path.nil? || name.to_s.empty?

        rel = name.to_s.split("::").map { |seg| seg.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase }.join("/")
        app_dir = File.dirname(File.dirname(File.expand_path(root_path)))
        EXTENSIONS.each do |ext|
          path = File.join(app_dir, "app/controllers", "#{rel}_controller#{ext}")
          return AxumDsl.canon(path) if File.file?(path) || Sources[path]
        end
        nil
      end
    end
  end
end
