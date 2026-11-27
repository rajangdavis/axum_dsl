# frozen_string_literal: true

module AxumDsl
  module Lsp
    # Completion of DSL declarations by context and Ruby-body symbols (`render :`, `params[:`, `record.`,
    # declared queries/executes, `current` readers, defs and body built-ins). `Completion.at(analysis, line0,
    # utf16_col)` returns LSP CompletionItems.
    #
    # Context uses a lightweight line scan so completion still works on half-typed lines that do not parse yet.
    module Completion
      METHOD = 2   # CompletionItemKind.Method
      FUNCTION = 3 # CompletionItemKind.Function
      FIELD = 5    # CompletionItemKind.Field
      VARIABLE = 6 # CompletionItemKind.Variable
      VALUE = 12   # CompletionItemKind.Value
      DECL = 14    # CompletionItemKind.Keyword

      OPENER = /\b([A-Za-z_][A-Za-z0-9_]*)[^\n]*\bdo\s*(?:\|[^|]*\|)?\s*\z/
      DEF_OPENER = /\A\s*def\s+[A-Za-z_][A-Za-z0-9_?!]*/
      CTRL_OPENER = /(?:\A|\b=|\breturn)\s*(?:if|unless|case|begin|while|until|for)\b/
      SINGLE_LINE_END = /\bend\s*\z/
      CLOSER = /\A\s*end\s*(?:#.*)?\z/

      DECL_CONTEXTS = %i[top model controller concern application_controller cable channel resources collection member].freeze

      module_function

      def at(analysis, line0, utf16_col)
        lines = analysis.lines
        return [] if line0.negative? || line0 > lines.size

        head = head_before(lines[line0].to_s, utf16_col)
        prefix = tail_word(head)
        context = context_at(lines, line0)
        if DECL_CONTEXTS.include?(context)
          declarations(context, prefix)
        elsif context == :params
          field_items(head, prefix)
        else
          body_items(analysis, line0, head, prefix)
        end
      end

      # The declaration names of a context, each carrying the documentation SIG gives it.
      def declarations(context, prefix)
        SigDoc.declarations_for(context).map do |name|
          { label: name, kind: DECL, detail: SigDoc.detail(name),
            documentation: { kind: "markdown", value: SigDoc.hover(name) } }
        end.select { |item| matches?(item[:label], prefix) }
      end

      # Inside a params block: the field's type once its name and comma are there, its keywords once the type
      # is, and otherwise the block's declarations.
      def field_items(head, prefix)
        before = before_word(head, prefix)
        if before.match?(/\bfield\s+:[A-Za-z0-9_]+\s*,\s*\z/)
          field_types(prefix)
        elsif before.match?(/\bfield\b.*,\s*\z/)
          keyword_items(:field, prefix)
        else
          declarations(:params, prefix)
        end
      end

      def field_types(prefix)
        SigDoc::FIELD_TYPE_NAMES.map do |name|
          { label: ":#{name}", kind: VALUE, detail: SigDoc.kind_doc(:fieldtype) }
        end.select { |item| matches?(item[:label], prefix) }
      end

      def keyword_items(name, prefix)
        SigDoc.keywords(name).map do |key|
          { label: "#{key}:", kind: DECL, detail: SigDoc.keyword_detail(name, key) }
        end.select { |item| matches?(item[:label], prefix) }
      end

      # Inside a body (route, def, filter, callback, layout_locals): offer view names after `render :`,
      # params keys after `params[:`, record/params fields after `var.`, or declared queries, currents,
      # defs and WebBody built-ins.
      def body_items(analysis, line0, head, prefix)
        before = before_word(head, prefix)
        return view_items(analysis, prefix) if before.match?(/\b(?:render|render_to_string|render_string)\s*\(?\s*\z/)
        return params_key_items(analysis, prefix) if before.match?(/\bparams\s*\[\s*\z/)

        if (m = before.match(/([A-Za-z_][A-Za-z0-9_?!]*)\.\z/))
          return member_items(analysis, line0, m[1], prefix)
        end

        seen = {}
        items = []
        add = lambda do |item|
          next if seen[item[:label]] || !matches?(item[:label], prefix)

          seen[item[:label]] = true
          items << item
        end

        statement_items(analysis).each(&add)
        current_items(analysis).each(&add)
        def_items(analysis).each(&add)
        builtin_items.each(&add)
        items
      end

      def view_items(analysis, prefix)
        AxumSource.view_names(analysis.ir, analysis.compile_path).map do |name|
          { label: ":#{name}", kind: VALUE, detail: "view template" }
        end.select { |item| matches?(item[:label], prefix) }
      end

      def params_key_items(analysis, prefix)
        groups = analysis.ir ? analysis.ir["params"].to_a : []
        seen = {}
        groups.flat_map { |g| g["fields"].to_a.map { |f| [g["name"], f] } }.each_with_object([]) do |(gname, f), out|
          label = ":#{f['name']}"
          next if seen[label] || !matches?(label, prefix)

          seen[label] = true
          out << { label: label, kind: FIELD, detail: "#{f['type']} (#{gname})" }
        end
      end

      def member_items(analysis, line0, receiver, prefix)
        type_name = receiver_type(analysis, line0 + 1, receiver)
        return [] unless type_name

        base = type_name.sub(/\AT\.nilable\((.+)\)\z/, '\1').sub(/\A:/, "")
        fields = fields_for_type(analysis.ir, base)
        fields.map do |f|
          { label: f["name"].to_s, kind: FIELD, detail: "#{f['type']} (#{base})" }
        end.select { |item| matches?(item[:label], prefix) }
      end

      def receiver_type(analysis, line1, name)
        matches = analysis.entries.select { |e| e[:name].to_s == name && !e[:type].to_s.empty? }
        return nil if matches.empty?

        above = matches.select { |e| e[:line] <= line1 }
        (above.max_by { |e| [e[:line], e[:col]] } || matches.first)[:type].to_s
      end

      def fields_for_type(ir, type_name)
        return [] unless ir

        sources = ir["records"].to_a + ir["params"].to_a + ir["tables"].to_a
        found = sources.find { |s| s["name"].to_s == type_name }
        found ? found["fields"].to_a : []
      end

      def statement_items(analysis)
        migration_sql = AxumSource.migration_sql(analysis.ir)
        AxumSource.statements(analysis.ir).values.flat_map do |q|
          doc = { kind: "markdown", value: AxumSource.statement_markdown(q, migration_sql) }
          detail = "#{q['kind']} -> #{AxumSource.returns_text(q).delete("`")}"
          list = [{ label: q["name"].to_s, kind: FUNCTION, detail: detail, documentation: doc }]
          if q["shape"] == "one"
            list << { label: "#{q['name']}!", kind: FUNCTION, detail: "#{detail} (raises RecordNotFound)", documentation: doc }
          end
          list
        end
      end

      def current_items(analysis)
        analysis.all_entries.filter_map do |e|
          next unless e[:kind] == "declaration" && e[:call] == "current"

          reader = e.dig(:keywords, "reader")
          next if reader.nil? || reader.empty?

          { label: reader, kind: VARIABLE, detail: "current :#{e[:name]}" }
        end
      end

      def def_items(analysis)
        program = Hover.parse(analysis.text)
        local_defs = []
        if program
          Hover.each_node(program) do |node|
            local_defs << { label: node.name.to_s, kind: METHOD, detail: "def" } if node.is_a?(Prism::DefNode)
          end
        end
        helpers = (analysis.ir && analysis.ir["user_helpers"].to_a || []).map do |h|
          { label: h["name"].to_s, kind: FUNCTION, detail: "helper" }
        end
        local_defs + helpers
      end

      def builtin_items
        @builtin_items ||= WebBody::BODY_CALLS.map do |name|
          { label: name.to_s, kind: FUNCTION, detail: "axum_dsl body built-in" }
        end
      end

      # The block the cursor sits in, by a line scan: recognizes `do ... end`, `def ... end` and nested Ruby
      # control-flow blocks so `end` inside a method does not pop the enclosing controller/model.
      def context_at(lines, line0)
        stack = []
        lines[0...line0].each do |line|
          code = line.to_s.sub(/\s*#.*\z/, "").rstrip
          next if code.empty?

          if (m = OPENER.match(code))
            stack << m[1]
          elsif DEF_OPENER.match?(code) && !code.include?(" = ") && !SINGLE_LINE_END.match?(code)
            stack << "def"
          elsif CTRL_OPENER.match?(code) && !SINGLE_LINE_END.match?(code)
            stack << "ctrl"
          elsif CLOSER.match?(code)
            stack.pop
          end
        end
        case stack.last
        when nil, "fragment", "application", "server", "scope", "namespace" then :top
        when "model", "controller", "concern", "application_controller", "cable", "channel", "resources", "collection", "member"
          stack.last.to_sym
        when "resource" then :resources
        when "params", "record", "table" then :params
        else :body
        end
      end

      # The bytes of the line before the cursor.
      def head_before(line, utf16_col)
        line.to_s.byteslice(0, Position.from_lsp(line, utf16_col) - 1).to_s
      end

      # The word being typed at the end of `head`: an identifier, a symbol (`:foo`), or a bare `:` trigger.
      def tail_word(head) = head[/(:[A-Za-z_][A-Za-z0-9_]*|:|[A-Za-z_][A-Za-z0-9_]*)\z/, 1].to_s

      def before_word(head, prefix)
        prefix.empty? ? head : head.byteslice(0, head.bytesize - prefix.bytesize).to_s
      end

      def matches?(label, prefix) = prefix.empty? || label.start_with?(prefix)
    end
  end
end
