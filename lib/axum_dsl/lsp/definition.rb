# frozen_string_literal: true

module AxumDsl
  module Lsp
    # Go to definition: what the name under the cursor refers to, as an LSP Location in the file that holds it
    # (a root's fragments are other files). Answers nil for anything it does not know. The declarations are the
    # compiler's own (the `declaration` entries of a compile, kept by Analysis), so a definition is where the
    # compiler read the name from; a `def` is found by parsing the files the compile read.
    module Definition
      module_function

      # line0 and utf16_col are LSP's (0-based, UTF-16).
      def at(analysis, line0, utf16_col)
        lines = analysis.lines
        return nil if line0.negative? || line0 >= lines.size

        offset = Hover.offset_at(lines, line0, Position.from_lsp(lines[line0], utf16_col))
        program = Hover.parse(analysis.text)
        return nil if program.nil?

        chain = [] # the nodes covering the cursor, outermost first
        Hover.each_node(program) { |node| chain << node if Hover.contains?(node.location, offset) }
        target = symbol_target(analysis, chain) || call_target(analysis, chain, offset) ||
                 graph_target(analysis, line0 + 1, Position.from_lsp(lines[line0], utf16_col))
        target && location(analysis, target)
      end

      # The cursor is on a symbol or string: `params: :Group`, `skip: [:filter]`, `render :view`,
      # `before_action :filter`, `controller: "Rooms"`, `action: :show`, `resources :rooms`.
      def symbol_target(analysis, chain)
        node = chain.last
        if node.is_a?(Prism::StringNode)
          return controller_target(analysis, node.unescaped) if keyword_value?(chain[-2], "controller", node)

          return nil
        end
        return nil unless node.is_a?(Prism::SymbolNode)

        name = node.unescaped
        parent = chain[-2]
        grand = chain[-3]
        entries = analysis.all_entries
        if keyword_value?(parent, "params", node)
          AxumSource.declaration(entries, %w[params], name)
        elsif keyword_value?(parent, "controller", node)
          controller_target(analysis, name)
        elsif keyword_value?(parent, "action", node)
          action_target(analysis, chain, name)
        elsif keyword_value?(parent, "skip", node) || (parent.is_a?(Prism::ArrayNode) && keyword_value?(grand, "skip", parent))
          AxumSource.declaration(entries, %w[before_action], name)
        elsif parent.is_a?(Prism::ArgumentsNode) && grand.is_a?(Prism::CallNode) && grand.receiver.nil? && parent.arguments.first.equal?(node)
          case grand.name
          when :render, :render_to_string, :render_string then view_target(analysis, name)
          when :before_action, :skip_before_action then def_target(analysis, name)
          when :resources, :resource then controller_target(analysis, route_controller_name(grand) || camelize(name))
          end
        end
      end

      def controller_target(analysis, name)
        return nil if name.to_s.empty?

        decl = AxumSource.declaration(analysis.all_entries, %w[controller], name)
        return decl if decl

        file = AxumSource.controller_file(analysis.compile_path, name)
        file && { file: file }
      end

      def action_target(analysis, chain, action_name)
        call = chain.reverse.find { |n| n.is_a?(Prism::CallNode) }
        ctrl_name = call && route_controller_name(call)
        if ctrl_name
          ctrl = controller_target(analysis, ctrl_name)
          if ctrl
            found = defs_in(ctrl[:file], text_of(analysis, ctrl[:file]), action_name).first
            return found if found
          end
        end
        def_target(analysis, action_name)
      end

      def route_controller_name(call)
        args = call.arguments&.arguments || []
        hash = args.find { |a| a.is_a?(Prism::KeywordHashNode) }
        return nil unless hash

        assoc = hash.elements.find { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == "controller" }
        return nil unless assoc

        case assoc.value
        when Prism::StringNode, Prism::SymbolNode then assoc.value.unescaped
        end
      end

      def camelize(name)
        name.to_s.split("_").map(&:capitalize).join
      end

      # The cursor is on the name of a call without a receiver: a statement, a `current` reader, a `def`.
      def call_target(analysis, chain, offset)
        call = chain.reverse.find { |n| n.is_a?(Prism::CallNode) && Hover.contains?(n.message_loc, offset) }
        return nil if call.nil? || call.receiver

        name = call.name.to_s
        AxumSource.declaration(analysis.all_entries, %w[query execute], name.delete_suffix("!")) ||
          AxumSource.reader_declaration(analysis.all_entries, name) ||
          def_target(analysis, name)
      end

      # The cursor is on something the compiler derived (a record field, an association, a statement): where the thing it takes
      # its type from is written, e.g. the column a relation selects.
      def graph_target(analysis, line, col)
        graph = analysis.graph or return nil
        node = graph.nodes_at(analysis.real, line, col).find { |n| graph.sources(n.id).any? } or return nil
        graph.sources(node.id).filter_map { |e| graph.location_of(e.from) }.first
      end

      # `references` on a column/expr (TypeGraph dependents) or a query/execute, params group, current reader, or def
      # across every DSL file the compile read, as deduplicated LSP Locations.
      def references(analysis, line0, utf16_col)
        lines = analysis.lines
        return [] if line0.negative? || line0 >= lines.size

        col = Position.from_lsp(lines[line0], utf16_col)
        out = []
        if (graph = analysis.graph)
          out.concat(graph.nodes_at(analysis.real, line0 + 1, col).flat_map { |n| graph.dependents(n.id).map(&:to) }.uniq
                          .filter_map { |id| graph.location_of(id) }.map { |target| location(analysis, target) })
        end
        out.concat(symbol_references(analysis, line0, col).map { |target| location(analysis, target) })
        out.uniq { |loc| [loc[:uri], loc.dig(:range, :start, :line), loc.dig(:range, :start, :character)] }
      end

      def symbol_references(analysis, line0, byte_col)
        program = Hover.parse(analysis.text)
        return [] if program.nil?

        offset = Hover.offset_at(analysis.lines, line0, byte_col)
        chain = []
        Hover.each_node(program) { |node| chain << node if Hover.contains?(node.location, offset) }
        kind, name = reference_target(analysis, chain, offset)
        return [] unless kind && name

        analysis.dsl_files.flat_map { |file| collect_references(file, text_of(analysis, file), kind, name) }
      end

      def reference_target(analysis, chain, offset)
        last = chain.last
        if last.is_a?(Prism::DefNode) && Hover.contains?(last.name_loc, offset)
          return [:def, last.name.to_s]
        end

        if last.is_a?(Prism::SymbolNode)
          name = last.unescaped
          parent = chain[-2]
          grand = chain[-3]
          return [:params, name] if keyword_value?(parent, "params", last)
          if parent.is_a?(Prism::ArgumentsNode) && grand.is_a?(Prism::CallNode) && grand.receiver.nil? && parent.arguments.first.equal?(last)
            return [:params, name] if grand.name == :params
            return [:statement, name] if %i[query execute].include?(grand.name)
            return [:def, name] if %i[before_action skip_before_action].include?(grand.name)
          end
          return [:current, name] if keyword_value?(parent, "reader", last)
        end

        call = chain.reverse.find { |n| n.is_a?(Prism::CallNode) && Hover.contains?(n.message_loc, offset) }
        return [nil, nil] if call.nil? || call.receiver

        base = call.name.to_s.delete_suffix("!")
        return [:statement, base] if AxumSource.declaration(analysis.all_entries, %w[query execute], base)
        return [:current, call.name.to_s] if AxumSource.reader_declaration(analysis.all_entries, call.name.to_s)
        return [:def, call.name.to_s] if def_target(analysis, call.name.to_s)

        [nil, nil]
      end

      def collect_references(file, text, kind, name)
        program = text && Hover.parse(text)
        return [] if program.nil?

        hits = []
        Hover.each_node(program) do |node|
          case kind
          when :statement
            if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name.to_s.delete_suffix("!") == name
              hits << span_of(file, node.message_loc)
            end
          when :current
            if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name.to_s == name
              hits << span_of(file, node.message_loc)
            end
          when :params
            if node.is_a?(Prism::AssocNode) && node.key.is_a?(Prism::SymbolNode) && node.key.unescaped == "params" &&
               node.value.is_a?(Prism::SymbolNode) && node.value.unescaped == name
              hits << span_of(file, node.value.location)
            end
          when :def
            if node.is_a?(Prism::CallNode) && node.receiver.nil?
              if node.name.to_s == name
                hits << span_of(file, node.message_loc)
              elsif %i[before_action skip_before_action].include?(node.name)
                first = node.arguments&.arguments&.first
                hits << span_of(file, first.location) if first.is_a?(Prism::SymbolNode) && first.unescaped == name
              end
            end
          end
        end
        hits
      end

      def span_of(file, loc)
        { file: file, line: loc.start_line, col: loc.start_column + 1, end_line: loc.end_line, end_col: loc.end_column + 1 }
      end

      # Is `node` an `key: value` pair whose key is the symbol `key` and whose value is `value`?
      def keyword_value?(node, key, value)
        node.is_a?(Prism::AssocNode) && node.key.is_a?(Prism::SymbolNode) && node.key.unescaped == key && node.value.equal?(value)
      end

      def view_target(analysis, name)
        file = AxumSource.view_file(analysis.ir, analysis.compile_path, name)
        file && { file: AxumDsl.canon(file) }
      end

      # The `def name` in the files the compile read: the open file's own first, else the first elsewhere.
      def def_target(analysis, name)
        found = analysis.dsl_files.flat_map { |file| defs_in(file, text_of(analysis, file), name) }
        found.find { |t| t[:file] == analysis.real } || found.first
      end

      def defs_in(file, text, name)
        program = text && Hover.parse(text)
        return [] if program.nil?

        found = []
        Hover.each_node(program) do |node|
          next unless node.is_a?(Prism::DefNode) && node.name.to_s == name

          loc = node.name_loc
          found << { file: file, line: loc.start_line, col: loc.start_column + 1, end_line: loc.end_line, end_col: loc.end_column + 1 }
        end
        found
      end

      def text_of(analysis, file)
        return analysis.text if file == analysis.real

        Sources[file] || File.read(file, encoding: "UTF-8")
      rescue SystemCallError
        nil
      end

      # A span (or just a file: a view) as an LSP Location.
      def location(analysis, target)
        range =
          if target[:line]
            Spans.range((text_of(analysis, target[:file]) || "").split("\n", -1), target)
          else
            { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }
          end
        { uri: uri_for(target[:file]), range: range }
      end

      def uri_for(path)
        "file://#{path.gsub(%r{[^A-Za-z0-9_\-.~/]}) { |ch| ch.bytes.map { |b| format('%%%02X', b) }.join }}"
      end
    end
  end
end
