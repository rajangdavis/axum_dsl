# frozen_string_literal: true

require "json"
require "prism"

module AxumDsl
  # Rails-style `axum_dsl routes` inspector over the compiled IR (`AxumDsl.read`).
  # Enriches IR routes with Prefix and Controller#Action metadata parsed statically
  # from the input DSL files via Prism.
  module RoutesReport
    HTTP_VERBS = %i[get post put patch delete head options].freeze
    RESOURCE_ACTIONS = %w[index new create show edit update destroy].freeze
    SINGULAR_ACTIONS = %w[new create show edit update destroy].freeze
    HEADERS = ["Prefix", "Verb", "URI Pattern", "Controller#Action", "Params", "Skips"].freeze

    module_function

    def report(file, format: "text")
      rows = extract(file)
      format == "json" ? format_json(file, rows) : format_text(rows)
    end

    def extract(file)
      ir = AxumDsl.read(file)
      root = R2rCore::Layout.app_root(R2rCore::Layout::AXUM, file)
      meta = scan_inputs(ir["inputs"].to_a.uniq, root)

      ir["routes"].to_a.map do |r|
        verbs = ([r["method"]] + r["also"].to_a).map { |v| v.to_s.upcase }
        uri = r["path"].to_s.gsub(/\{([^}]+)\}/, ":\\1")
        src_file = resolve_source_file(r["file"], root)
        line = r["line"].to_i
        info = meta[[src_file, line, r["method"].to_s, uri]] || meta[[src_file, line]] || {}
        controller = info[:controller]
        action = info[:action]
        ctrl_act =
          if controller && action
            "#{underscore_controller(controller)}##{action}"
          elsif controller
            "#{underscore_controller(controller)}#(inline)"
          else
            "(inline)"
          end
        {
          "prefix" => info[:prefix].to_s,
          "verb" => verbs.join("|"),
          "verbs" => verbs,
          "uri" => uri,
          "controller" => controller,
          "action" => action,
          "controller_action" => ctrl_act,
          "params" => r["params"],
          "skips" => r["skip"].to_a,
          "file" => r["file"],
          "line" => line,
          "description" => r["description"]
        }
      end
    end

    def format_text(rows)
      return "(no routes)" if rows.empty?

      table = rows.map do |r|
        [
          r["prefix"].to_s,
          r["verb"].to_s,
          r["uri"].to_s,
          r["controller_action"].to_s,
          r["params"].to_s,
          r["skips"].to_a.join(", ")
        ]
      end

      widths = HEADERS.each_with_index.map do |h, idx|
        ([h.length] + table.map { |row| row[idx].length }).max
      end

      fmt = ->(cols) { cols.each_with_index.map { |c, i| c.ljust(widths[i]) }.join(" | ").rstrip }
      sep = widths.map { |w| "-" * w }.join("-+-")
      ([fmt.call(HEADERS), sep] + table.map(&fmt)).join("\n")
    end

    def format_json(file, rows)
      JSON.pretty_generate({ "file" => file, "routes" => rows })
    end

    def resolve_source_file(file, root)
      return nil unless file

      cand = File.expand_path(file, root)
      File.exist?(cand) ? File.realpath(cand) : cand
    rescue SystemCallError
      File.expand_path(file, root)
    end
    private_class_method :resolve_source_file

    def underscore_controller(name)
      name.to_s.split("::").map { |part| part.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase }.join("/")
    end
    private_class_method :underscore_controller

    def camelize(name)
      name.to_s.split("_").map(&:capitalize).join
    end
    private_class_method :camelize

    def pluralize(name)
      s = name.to_s
      return s if s.end_with?("s")
      return "#{s[0..-2]}ies" if s.end_with?("y") && !%w[a e i o u].include?(s[-2])
      return "#{s}es" if s.match?(/(?:ch|sh|x|z)\z/)

      "#{s}s"
    end
    private_class_method :pluralize

    def singularize(name)
      s = name.to_s
      return "#{s[0..-4]}y" if s.end_with?("ies")
      return s[0..-3] if s.match?(/(?:ches|shes|xes|zes|sses)\z/)
      return s[0..-2] if s.end_with?("s") && !s.end_with?("ss")

      s
    end
    private_class_method :singularize

    def scan_inputs(inputs, root)
      meta = {}
      inputs.each do |path|
        next unless File.file?(path)
        next unless path.end_with?(".rbst", ".axum.rb", ".rb")
        next if File.basename(path) == "schema.rb"

        real = File.realpath(path)
        res = Prism.parse_file(real)
        next unless res.success?

        ctx = { file: real, root: root, controller: nil, prefix: nil, as: nil, mod: nil }
        walk_statements(res.value.statements, ctx, meta)
      end
      meta
    end
    private_class_method :scan_inputs

    def walk_statements(stmts, ctx, meta)
      return unless stmts.is_a?(Prism::StatementsNode)

      stmts.body.each do |node|
        next unless node.is_a?(Prism::CallNode)

        pos, kw = extract_args(node)
        blk = node.block.is_a?(Prism::BlockNode) ? node.block.body : nil
        case node.name
        when :fragment
          walk_statements(blk, ctx, meta)
        when :controller
          cname = pos[0] || inferred_controller_name(ctx[:file], ctx[:root])
          walk_statements(blk, ctx.merge(controller: cname), meta)
        when :scope
          new_prefix = join_prefix(ctx[:prefix], kw[:path])
          new_as = kw[:as] ? [ctx[:as], kw[:as]].compact.join("_") : ctx[:as]
          new_mod = kw[:module] ? [ctx[:mod], kw[:module].split("/").map { |p| camelize(p) }.join("::")].compact.join("::") : ctx[:mod]
          walk_statements(blk, ctx.merge(prefix: new_prefix, as: new_as, mod: new_mod), meta)
        when :resources, :resource
          record_resources(node, pos, kw, blk, ctx, meta, singular: node.name == :resource)
        when *HTTP_VERBS
          path = join_uri(ctx[:prefix], pos[0].to_s)
          ctrl = kw[:controller] || ctx[:controller]
          ctrl = "#{ctx[:mod]}::#{ctrl}" if ctrl && ctx[:mod] && !ctx[:controller]
          act = kw[:action]
          line = node.location.start_line
          entry = { prefix: kw[:as].to_s, controller: ctrl, action: act }
          meta[[ctx[:file], line, node.name.to_s, path]] = entry
          meta[[ctx[:file], line]] ||= entry
        end
      end
    end
    private_class_method :walk_statements

    def record_resources(node, pos, kw, blk, ctx, meta, singular: false)
      name = pos[0].to_s
      return if name.empty?

      all = singular ? SINGULAR_ACTIONS : RESOURCE_ACTIONS
      chosen = if kw[:only]
                 Array(kw[:only])
               elsif kw[:except]
                 all - Array(kw[:except])
               else
                 all
               end
      raw_ctrl = kw[:controller] || camelize(singular ? pluralize(name) : name)
      ctrl = ctx[:mod] ? "#{ctx[:mod]}::#{raw_ctrl}" : raw_ctrl
      base = join_uri(ctx[:prefix], "/#{name}")
      as_prefix = ctx[:as] ? "#{ctx[:as]}_" : ""
      many = "#{as_prefix}#{name}"
      one = "#{as_prefix}#{singular ? name : singularize(name)}"
      line = node.location.start_line
      actions_map = kw[:actions].is_a?(Hash) ? kw[:actions] : {}

      chosen.each do |act|
        verb, uri, pfx = resource_entry(base, act, singular, many, one)
        target_act = actions_map[act] || act
        meta[[ctx[:file], line, verb, uri]] = { prefix: pfx, controller: ctrl, action: target_act }
      end

      return unless blk.is_a?(Prism::StatementsNode)

      blk.body.each do |child|
        next unless child.is_a?(Prism::CallNode)

        cpos, ckw = extract_args(child)
        cblk = child.block.is_a?(Prism::BlockNode) ? child.block.body : nil
        case child.name
        when :resources, :resource
          one_seg = singularize(name)
          nested_ctx = ctx.merge(prefix: "#{base.delete_prefix("/")}/:#{one_seg}_id", as: [ctx[:as], one_seg].compact.join("_"))
          record_resources(child, cpos, ckw, cblk, nested_ctx, meta, singular: child.name == :resource)
        when :collection, :member
          next unless cblk.is_a?(Prism::StatementsNode)

          cblk.body.each do |rn|
            next unless rn.is_a?(Prism::CallNode) && HTTP_VERBS.include?(rn.name)

            rpos, rkw = extract_args(rn)
            seg = rpos[0].to_s
            uri = child.name == :collection ? "#{base}/#{seg}" : "#{base}/:id/#{seg}"
            pfx = "#{seg}_#{child.name == :collection ? many : one}"
            meta[[ctx[:file], rn.location.start_line, rn.name.to_s, uri]] = {
              prefix: pfx, controller: ctrl, action: (rkw[:action] || seg)
            }
          end
        end
      end
    end
    private_class_method :record_resources

    def resource_entry(base, act, singular, many, one)
      if singular
        case act
        when "new"     then ["get", "#{base}/new", "new_#{one}"]
        when "create"  then ["post", base, ""]
        when "show"    then ["get", base, one]
        when "edit"    then ["get", "#{base}/edit", "edit_#{one}"]
        when "update"  then ["patch", base, ""]
        when "destroy" then ["delete", base, ""]
        end
      else
        case act
        when "index"   then ["get", base, many]
        when "new"     then ["get", "#{base}/new", "new_#{one}"]
        when "create"  then ["post", base, ""]
        when "show"    then ["get", "#{base}/:id", one]
        when "edit"    then ["get", "#{base}/:id/edit", "edit_#{one}"]
        when "update"  then ["patch", "#{base}/:id", ""]
        when "destroy" then ["delete", "#{base}/:id", ""]
        end
      end
    end
    private_class_method :resource_entry

    def inferred_controller_name(file, root)
      rel = file.delete_prefix(root.chomp("/") + "/")
      rel = rel.sub(%r{\Aapp/controllers/}, "").sub(/\.(?:rbst|axum\.rb|rb)\z/, "")
      parts = rel.split("/")
      parts[-1] = parts[-1].sub(/_controller\z/, "")
      parts.map { |p| camelize(p) }.join("::")
    end
    private_class_method :inferred_controller_name

    def join_prefix(outer, inner)
      return outer if inner.nil? || inner.empty?
      return inner.delete_prefix("/") if outer.nil? || outer.empty?

      "#{outer.chomp("/")}/#{inner.delete_prefix("/")}"
    end
    private_class_method :join_prefix

    def join_uri(prefix, path)
      p = path.start_with?("/") ? path : "/#{path}"
      return p if prefix.nil? || prefix.empty?

      "/#{prefix.delete_prefix("/").chomp("/")}#{p == "/" ? "" : p}"
    end
    private_class_method :join_uri

    def extract_args(node)
      pos = []
      kw = {}
      return [pos, kw] unless node.arguments

      node.arguments.arguments.each do |arg|
        if arg.is_a?(Prism::KeywordHashNode)
          arg.elements.each do |el|
            next unless el.is_a?(Prism::AssocNode)

            k = scalar_val(el.key)
            kw[k.to_sym] = expr_val(el.value) if k
          end
        else
          pos << expr_val(arg)
        end
      end
      [pos, kw]
    end
    private_class_method :extract_args

    def scalar_val(node)
      case node
      when Prism::StringNode then node.unescaped
      when Prism::SymbolNode then node.unescaped
      end
    end
    private_class_method :scalar_val

    def expr_val(node)
      case node
      when Prism::StringNode, Prism::SymbolNode then node.unescaped
      when Prism::ArrayNode then node.elements.map { |e| scalar_val(e) }.compact
      when Prism::HashNode
        node.elements.each_with_object({}) do |el, h|
          next unless el.is_a?(Prism::AssocNode)

          k = scalar_val(el.key)
          v = scalar_val(el.value)
          h[k] = v if k && v
        end
      end
    end
    private_class_method :expr_val
  end
end
