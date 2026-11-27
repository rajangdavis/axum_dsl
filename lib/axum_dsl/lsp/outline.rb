# frozen_string_literal: true

module AxumDsl
  module Lsp
    # The document outline: an LSP DocumentSymbol[] built from the document's Prism AST (so it stays available
    # while typing, even on a buffer with a compile error), enriched with inferred query/field details when
    # available. Pure; no I/O.
    module Outline
      FILE = 1
      MODULE = 2
      NAMESPACE = 3
      CLASS = 5
      METHOD = 6
      PROPERTY = 7
      FIELD = 8
      FUNCTION = 12
      CONSTANT = 14
      STRUCT = 23

      CONTAINERS = {
        application: MODULE, server: MODULE, fragment: MODULE,
        application_controller: CLASS, controller: CLASS, model: CLASS, concern: MODULE,
        namespace: NAMESPACE, scope: NAMESPACE, resources: NAMESPACE, resource: NAMESPACE,
        collection: NAMESPACE, member: NAMESPACE, channel: CLASS,
        params: STRUCT, record: STRUCT, table: STRUCT
      }.freeze

      LEAVES = {
        get: METHOD, post: METHOD, put: METHOD, patch: METHOD, delete: METHOD,
        query: FUNCTION, execute: FUNCTION, expr: PROPERTY, helper: FUNCTION,
        field: FIELD, has_many: PROPERTY, has_one: PROPERTY, belongs_to: PROPERTY,
        has_one_attached: PROPERTY, enum: CONSTANT,
        before_action: FUNCTION, skip_before_action: FUNCTION, rescue_from: FUNCTION,
        current: PROPERTY, setting: CONSTANT, use_layer: CONSTANT, use_dsl: FILE, include: MODULE
      }.freeze

      ROUTES = %i[get post put patch delete].freeze

      module_function

      def for(analysis)
        program = Hover.parse(analysis.text)
        return [] if program.nil?

        statements(analysis, program.statements&.body, in_container: false)
      end

      def statements(analysis, nodes, in_container:)
        Array(nodes).filter_map { |node| symbol_for(analysis, node, in_container: in_container) }
      end

      def symbol_for(analysis, node, in_container:)
        case node
        when Prism::DefNode then def_symbol(analysis, node, in_container: in_container)
        when Prism::CallNode then call_symbol(analysis, node)
        end
      end

      def def_symbol(analysis, node, in_container:)
        out = {
          "name" => node.name.to_s,
          "kind" => in_container ? METHOD : FUNCTION,
          "range" => loc_range(analysis, node.location),
          "selectionRange" => loc_range(analysis, node.name_loc)
        }
        params = def_params(node)
        out["detail"] = "(#{params.join(', ')})" unless params.empty?
        out
      end

      def call_symbol(analysis, node)
        return nil unless node.receiver.nil?

        call = node.name
        if CONTAINERS.key?(call)
          sym = build_call_symbol(analysis, node, call, CONTAINERS.fetch(call))
          children = block_children(analysis, node)
          sym["children"] = children unless children.empty?
          sym
        elsif LEAVES.key?(call)
          build_call_symbol(analysis, node, call, LEAVES.fetch(call))
        end
      end

      def build_call_symbol(analysis, node, call, kind)
        args = node.arguments&.arguments || []
        first = args.first
        sel_loc = first && !first.is_a?(Prism::KeywordHashNode) ? first.location : (node.message_loc || node.location)
        out = {
          "name" => call_label(call, args),
          "kind" => kind,
          "range" => loc_range(analysis, node.location),
          "selectionRange" => loc_range(analysis, sel_loc)
        }
        detail = call_detail(call, args)
        out["detail"] = detail unless detail.empty?
        out
      end

      def block_children(analysis, node)
        body = node.block.is_a?(Prism::BlockNode) ? node.block.body : nil
        return [] unless body.is_a?(Prism::StatementsNode)

        statements(analysis, body.body, in_container: true)
      end

      def call_label(call, args)
        first = literal_text(args.first)
        return "#{call.to_s.upcase} #{first}" if ROUTES.include?(call) && first
        return first if first && !first.empty?

        call.to_s
      end

      def call_detail(call, args)
        kws = keyword_map(args)
        case call
        when *ROUTES
          if kws["controller"] && kws["action"]
            "#{kws['controller']}##{kws['action']}"
          elsif kws["to"]
            kws["to"]
          elsif kws["params"]
            "params: :#{kws['params']}"
          else
            ""
          end
        when :field
          second = literal_text(args[1])
          second ? ":#{second}" : ""
        when :query, :execute
          kws["returns"] || (kws["from"] ? "from :#{kws['from']}" : call.to_s)
        when :model
          kws["table"] ? "table :#{kws['table']}" : ""
        when :application, :server
          kws["version"].to_s
        when :fragment
          kws["dsl"] ? "dsl: :#{kws['dsl']}" : ""
        else
          ""
        end
      end

      def keyword_map(args)
        hash = args.find { |a| a.is_a?(Prism::KeywordHashNode) }
        return {} unless hash

        hash.elements.each_with_object({}) do |el, out|
          next unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

          val = literal_text(el.value)
          out[el.key.unescaped] = val if val
        end
      end

      def literal_text(node)
        case node
        when Prism::SymbolNode then node.unescaped
        when Prism::StringNode then node.unescaped
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode then node.slice
        end
      end

      def def_params(node)
        ps = node.parameters
        return [] unless ps

        ps.requireds.map { |p| p.name.to_s }
      end

      def loc_range(analysis, loc)
        {
          "start" => { "line" => loc.start_line - 1,
                       "character" => Position.to_lsp(analysis.line_text(loc.start_line), loc.start_column + 1) },
          "end" => { "line" => loc.end_line - 1,
                     "character" => Position.to_lsp(analysis.line_text(loc.end_line), loc.end_column + 1) }
        }
      end
    end
  end
end
