# frozen_string_literal: true

module AxumDsl
  # Compile-time HTML view template lowering, partials, and sanitizer renderers for AxumDsl::WebBody.
  class WebBody < R2rCore::Body
    # review greps for by name. Either takes any value a string interpolation takes and gives a string, so
    # both compose inside text(...), html(...) and interpolation. h is the only one that needs the escaper.
    def html_escape_call(node, name, args, env)
      bad(node, "#{name} takes exactly one value") unless args.size == 1
      [html_value(args[0], expr(args[0], env), name), :string, true]
    end

    # The Rust text of one value written into HTML by a body: the escaped form `h(value)` uses or the
    # unescaped one `raw(value)` uses; `what` is the name a refusal reads. A view writes the same two forms
    # (and `sanitize`) straight into its buffer instead (view_value), by the same rules.
    def html_value(node, v, what)
      bad(node, "a secret cannot be written into HTML; pass it to a binding or rust_fn function") if v[1] == :secret
      bad(node, "#{what} takes a string or a number, got #{TypeNames.display(v[1])}") unless HTML_VALUE_TYPES.include?(v[1])
      # raw is the value as it is; a stored string is copied so the local stays readable afterwards.
      return "#{wrap(v)}.to_string()" if what == :raw

      @flags["html_escape"] = true # the emitter writes the escaper only into a crate whose bodies use h
      borrowed =
        case v[1]
        when :str then v[0]             # a string literal is already a &str
        when :string, :time then "&#{wrap(v)}" # borrow the String, so nothing is copied before the escape
        else "&#{wrap(v)}.to_string()"  # a number: format it, then escape the text
        end
      # into_owned, because a body string is an owned String; the escaper itself returns the input borrowed
      # when there is nothing to escape (emit.rb: HTML_ESCAPE).
      "axum_dsl_html_escape(#{borrowed}).into_owned()"
    end

    # What `h`, `raw` and a view's markers write: a string or a number.
    HTML_VALUE_TYPES = %i[str string time i32 i64 f64 bool int].freeze
    HTML_ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;", "'" => "&#39;" }.freeze
    RUST_STR_LITERAL = /\A"((?:[^"\\]|\\.)*)"\z/m
    RUST_STR_ESCAPES = { "\\\\" => "\\", "\\\"" => "\"", "\\n" => "\n", "\\r" => "\r", "\\t" => "\t", "\\0" => "\0" }.freeze

    # The text of a value known when the compiler runs -- a string literal (as AxumDsl.rstr writes one), an
    # integer or true/false -- or nil for a value only the running service has.
    def view_literal_text(v)
      return v[0] if %i[i32 i64 int bool].include?(v[1]) && v[0].match?(/\A(?:-?(?:0|[1-9]\d*)|true|false)\z/)
      return nil unless v[1] == :str && (m = RUST_STR_LITERAL.match(v[0]))

      known = true
      text = m[1].gsub(/\\./m) { |e| RUST_STR_ESCAPES.fetch(e) { known = false; e } }
      known ? text : nil
    end

    # One value a view's marker writes, as a piece (see view_parts): the escaped form of `{{ x }}`, the
    # unescaped one of `{{ x|raw }}`, or the cleaned one of `{{ x|sanitize }}`, each appended to the render's
    # buffer `__out` rather than built as a String first. A value known at compile time is written as literal
    # text, escaped here with the five replacements axum_dsl_html_escape_into makes; a string is escaped
    # straight into the buffer, and a number is written with its Display (it has nothing to escape).
    def view_value(node, v, what, profile = nil, host = nil, mentions = nil)
      bad(node, "a secret cannot be written into HTML; pass it to a binding or rust_fn function") if v[1] == :secret
      if %i[sanitize editable].include?(what) && profile
        # `{{ x|sanitize :profile }}`: the file's `sanitizer :profile` allowlist; its builder is emitted with the crate.
        # `{{ x|editable :profile, ... }}` reads the same sanitizer's attachment partials, to draw the editor's value.
        declared = (@flags["sanitizers"] || {}).keys
        unless declared.include?(profile)
          known = declared.empty? ? "the file declares no sanitizer" : "declared: #{declared.join(", ")}"
          bad(node, "`|#{what} :#{profile}` names no `sanitizer :#{profile}` (#{known}); declare it at the top of the file")
        end
        (@flags["sanitize_profiles"] ||= {})[profile] = true
        attachments = @flags["sanitizers"][profile]["attachments"]
        if what == :editable
          unless attachments&.key?(Sanitize::MENTION_TYPE) && attachments.key?("application/vnd.actiontext.opengraph-embed")
            bad(node, "`|editable :#{profile}` rebuilds the attachments of a body, so sanitizer `#{profile}` must list both `attachments:` partials (the opengraph embed and #{Sanitize::MENTION_TYPE})")
          end
          (@flags["editable_profiles"] ||= {})[profile] = true
        end
        if attachments && host.nil?
          bad(node, "sanitizer `#{profile}` renders attachments, which need the request host to keep a preview off this server; write `{{ x|#{what} :#{profile}, host: base_url }}`")
        end
        bad(node, "`host:` is for a sanitizer that renders `attachments:`; `#{profile}` has none") if host && !attachments
        draws_mentions = attachments&.key?(Sanitize::MENTION_TYPE)
        if draws_mentions && mentions.nil?
          bad(node, "sanitizer `#{profile}` draws mentions, which need the users they name; write `{{ x|#{what} :#{profile}, host: base_url, mentions: users }}`, with `users` a list of records with the fields id, name, title and version")
        end
        bad(node, "`mentions:` is for a sanitizer whose `attachments:` draw #{Sanitize::MENTION_TYPE}; `#{profile}` has none") if mentions && !draws_mentions
        fn_name = what == :editable ? Sanitize.editable_fn_name(profile) : Sanitize.fn_name(profile)
        return [:code, "#{fn_name}(&mut __out, #{v[1] == :str ? wrap(v) : "&#{wrap(v)}"}#{host ? ", #{host}" : ""}#{mentions ? ", #{mentions}" : ""});", 0, 1]
      end
      if what == :sanitize
        # The emitter writes the sanitiser and its dependency only into a crate whose views clean a value.
        @flags["sanitize"] = true
        return [:code, "axum_dsl_sanitize_into(&mut __out, #{v[1] == :str ? wrap(v) : "&#{wrap(v)}"});", 0, 1]
      end
      bad(node, "#{what} takes a string or a number, got #{TypeNames.display(v[1])}") unless HTML_VALUE_TYPES.include?(v[1])
      text = view_literal_text(v)
      return [:lit, what == :raw || v[1] != :str ? text : text.gsub(/[&<>"']/, HTML_ESCAPES)] if text

      if %i[str string time].include?(v[1])
        source = v[1] == :str ? v[0] : "&#{wrap(v)}"
        return [:code, "__out.push_str(#{source});", 0, 1] if what == :raw

        @flags["html_escape_into"] = true # the emitter writes the buffer escaper only into a crate whose views use it
        return [:code, "axum_dsl_html_escape_into(&mut __out, #{source});", 0, 1]
      end
      [:code, "let _ = ::std::fmt::Write::write_fmt(&mut __out, format_args!(\"{}\", #{wrap(v)}));", 0, 1]
    end


    # can print it (--print-inputs) and watch it like any other source of the build. `report` raises in the
    # DSL file, at the declaration that named the view.
    def view_file(name, dir, folder, report)
      view = Views.load(name, dir, folder, bad: report)
      (@flags["view_inputs"] ||= {})[view.real] = true
      view
    end

    # The layout a render gets: `layout:` when it is written (`layout: false` is the opt-out), the one
    # `set :layout` declared otherwise. The reader read and checked the declared one when it was declared,
    # so its file is known to be a layout; a `layout:` written here is read now.
    def render_layout(kw, dir, folder, report)
      if kw.key?(:layout)
        return nil if kw[:layout].is_a?(Prism::FalseNode)

        arg = kw[:layout]
        unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)
          bad(arg, "`layout:` names a view with a symbol (:app) or a string, or `false` to render with no layout")
        end
        return view_file(arg.unescaped, dir, folder, report)
      end
      declared = @flags["layout"]
      declared && view_file(declared, dir, folder, report)
    end

    # The `locals:` hash: one entry per name a marker reads. A value is any expression the body language
    # allows, written by html_value's own rules, so there is nothing new to learn to pass one: a local takes
    # what h(...) or an interpolation takes.
    def render_locals(node, hash, env)
      return {} if hash.nil?
      unless hash.is_a?(Prism::HashNode) || hash.is_a?(Prism::KeywordHashNode)
        bad(hash, "`locals:` takes a hash of names and values, such as `locals: { name: params[:name] }`")
      end
      locals = {}
      hash.elements.each do |el|
        bad(el, "unsupported #{nodename(el)} in `locals:` (write `name: value`)") unless el.is_a?(Prism::AssocNode)
        key = el.key
        name = case key
               when Prism::SymbolNode, Prism::StringNode then key.unescaped
               else bad(key, "a local is named by the marker that reads it, so its name is a symbol or a string literal")
               end
        unless name.match?(Views::NAME)
          bad(key, "`#{name}` cannot be a local's name: a marker spells it literally, so the name is letters, " \
                   "digits and _, and does not start with a digit")
        end
        bad(el, "duplicate local `#{name}`") if locals.key?(name)
        if el.value.is_a?(Prism::NilNode)
          bad(el.value, "`#{name}: nil` gives the view nothing to write; a marker writes a string, a number or true/false")
        end
        locals[name] = [el.value, expr(el.value, env)]
      end
      locals
    end

    # `from: record`: the record whose fields fill the view's names that `locals:`, a local variable and a
    # `page_locals`/`layout_locals`/`view_local` entry do not give (docs/views.md, "Locals from a record"). Returns the
    # record as an expression and the `let` that binds it once when it is not already a local variable; [nil, []]
    # without `from:`. bind_view_locals (a render) and render_to_string_call read the fields.
    def render_from(node, kw, env, view, layout)
      return [nil, []] unless kw.key?(:from)

      from = kw[:from]
      if (view.names + (layout ? layout.names : [])).empty?
        bad(from, "`from:` fills the names a view reads, and #{view.rel} has no markers, so there is nothing for the record to fill")
      end
      e = expr(from, env)
      bad(from, "`from:` takes a record (a value of a declared `record`), not #{TypeNames.display(e[1])}") unless from_fields(e[1])
      return [e, []] if var_read?(from)

      [["__from", e[1], true], ["let __from = #{unparen(e[0])};"]]
    end

    # Whether the record `rec` (an expression triple) has a field called `name`.
    # A record is what `x.field` reads: a binding record, or a `struct:` a query returns (struct_field); `from_fields`
    # is nil for any other type.
    def record_field?(rec, name) = from_fields(rec[1])&.include?(name.to_s) || false

    def from_fields(t)
      if record?(t)
        CompositeTypes::Opaque.fields(opaque_name(t)).map(&:first)
      elsif t.to_s.start_with?("struct:")
        st = (@structs + @outputs).find { |p| p["name"] == t.to_s.delete_prefix("struct:") }
        st && (st["fields"].map { |x| x["name"] } + st["methods"].to_a.map { |x| x["name"] })
      end
    end

    def from_name(t) = record?(t) ? opaque_name(t) : t.to_s.delete_prefix("struct:")

    # The field read exactly as `rec.name` reads it.
    def from_field(node, name, rec) = rec[1].to_s.start_with?("struct:") ? struct_field(node, name, rec) : record_field(node, name, rec)

    # The names a view (or its layout) reads that the render's `locals:` does not give, bound without a `locals:`
    # entry (docs/views.md, "Locals without locals:"). For each such name, in this order: a local variable of the
    # The names a view (or its layout) reads that the render's `locals:` does not give, bound without a `locals:`
    # entry (docs/views.md, "Locals without locals:"). For each such name, in this order: a local variable of the
    # same name in the route body at the render, else a `view_local` of that name (a controller's entry winning over
    # a top-level one). A name that is both a local variable and a view_local is ambiguous and refused; a name that
    # is neither is left for check_view_locals to refuse. A local variable binds exactly as `locals: { name: name }`
    # would; a view_local's block (or a page_locals entry's value) is lowered here, in this route, into one
    # `let __vl_name = ...;` ahead of the markup, so it runs only for a render that reads the name, once, and the
    # markup reads it as it reads any local. Adds the bound names to `locals` and returns those `let` lines.
    def bind_view_locals(node, view, layout, locals, env, rec = nil)
      wanted = (view.names + (layout ? layout.names : [])).uniq
      # `{{ @x }}` is satisfied by an explicit `locals: { x: ... }` too; `locals:` overrides every other source.
      wanted.each do |nm|
        locals[nm] = locals[nm.delete_prefix(Views::IVAR_PREFIX)] if Views.ivar?(nm) && !locals.key?(nm) && locals.key?(nm.delete_prefix(Views::IVAR_PREFIX))
      end
      explicit = wanted & locals.keys
      global = (@flags["view_locals"] || {}).merge(@flags["layout_view_locals"] || {})
      scoped = ((@flags["controller_view_locals"] || {})[@controller] || {})
                 .merge((@flags["controller_layout_view_locals"] || {})[@controller] || {})
      declared = global.merge(scoped)
      layout_names = layout ? layout.names : []
      lets = []
      from = []
      (wanted - explicit).each do |name|
        ivar = Views.ivar?(name)
        rust = ivar ? name.delete_prefix(Views::IVAR_PREFIX) : name
        sym = ivar ? :"@#{rust}" : name.to_sym
        vl = declared[name]
        if rec && record_field?(rec, name) && (env.key?(sym) || vl)
          other = env.key?(sym) ? "a local variable of this route" : "the #{vl['kind'] == 'page_locals' ? '`page_locals`' : (vl['kind'] == 'layout_locals' ? '`layout_locals`' : '`view_local`')} entry `#{name}:`"
          bad(node, "#{view.rel} reads `#{name}`, which is both #{other} and a field of #{from_name(rec[1])} (the `from:` record); " \
                    "name the one you mean with `locals: { #{name}: ... }`, or rename the local")
        end
        if vl && vl["scope"] == "page" && layout_names.include?(name)
          bad(node, "`#{Views.show(name)}` is a `page_locals` entry, but the layout #{layout.rel} reads it; move it to `layout_locals`")
        end
        if env.key?(sym) && vl
          what = case vl["kind"]
                 when "page_locals" then "the `page_locals` entry `#{name}:`"
                 when "layout_locals" then "the `layout_locals` entry `#{name}:`"
                 else "the `view_local :#{name}`"
                 end
          bad(node, "`#{name}` is ambiguous here: it is a local variable of this route and #{what} declared at line " \
                    "#{vl['node'].location.start_line}; name the one you mean with `locals: { #{name}: ... }`")
        elsif env.key?(sym)
          @read[sym] = true
          (@ivar_rendered ||= {})[sym] = true if ivar
          locals[name] = [node, [rust, env.fetch(sym), true]]
          from << "#{name} (local variable)" unless ivar
          graph_view_input(view, layout, name, "ivar:#{@controller}##{@action}.#{rust}", env.fetch(sym), node) if ivar
        elsif vl
          var = "__vl_#{rust}"
          if vl["value"]
            e, t, = expr(vl["value"], {})
            value = unparen(e)
          else
            st = vl["block"].body
            pre, e, t, = stmts(st, {})
            value = pre.empty? ? unparen(e) : "{ #{pre.join("\n")}\n#{unparen(e)} }"
          end
          if %i[never unit nil response].include?(t)
            kind = vl["kind"] == "page_locals" ? "page local" : (vl["kind"] == "layout_locals" ? "layout local" : "view_local")
            bad(vl["node"], "#{kind} `#{Views.show(name)}` must end in a value a view can write, not #{TypeNames.display(t)}")
          end
          lets << "let #{var} = #{value};"
          locals[name] = [node, [var, t, true]]
          from << "#{name} (#{vl['kind'] || 'view_local'}, line #{vl['node'].location.start_line})" unless ivar
          if ivar
            src = "ivar:#{vl['kind']}.#{rust}"
            @flags["graph"]&.declare(src, at: vl["node"], type: TypeNames.display(t))
            graph_view_input(view, layout, name, src, t, node)
          end
        elsif rec && record_field?(rec, name)
          locals[name] = [node, from_field(node, name, rec)]
        end
      end
      unless from.empty?
        shown = explicit.empty? ? "" : "; locals: #{explicit.join(', ')}"
        Notify.add(@path, node, "N-VIEW-LOCALS", "#{view.rel} reads #{from.join(', ')}#{shown}")
      end
      lets
    end

    # The type graph edge of a bound `@x`: the template that reads it takes its input from the ivar (rule `view input`),
    # so a hover on the `@x` lists the views that read it. A no-op without a graph.
    def graph_view_input(view, layout, name, src, type, node)
      g = @flags["graph"]
      return unless g

      reader = view.names.include?(name) || layout.nil? ? view : layout
      g.derive("view:#{reader.rel}.#{name.delete_prefix(Views::IVAR_PREFIX)}", from: [src], rule: "view input", at: node, type: TypeNames.display(type))
    end

    # `{% args label:, count: 0 %}` in a page: a local with a default is the literal when the render gives no value, and
    # a render that gives one must give a value of the default's type (a string, an integer or a bool). A name
    # without a default stays required (check_view_locals).
    def view_defaults(node, view, locals, report)
      (view.args || []).each do |d|
        next unless d["default"]

        name = d["name"]
        lit = partial_arg(node, view, { "name" => name, "line" => 0 }, { "name" => name, "value" => d["default"] }, {}, report)
        given = locals[name]
        if given.nil?
          locals[name] = lit
        elsif COND_KIND[given[1][1]] != COND_KIND[lit[1][1]]
          report.call("#{view.rel}: the default of `#{name}:` in `{% args %}` is #{TypeNames.display(lit[1][1])}, but this render passes " \
                      "`#{name}` as #{TypeNames.display(given[1][1])}; a default has the type the view uses the local as, " \
                      "so pass #{TypeNames.display(lit[1][1])} or change the default")
        end
      end
    end

    # The locals rule: what a render passes is exactly the union of the view's and its layout's markers, minus
    # `yield`. Both directions are refused with the name -- a marker that reads nothing, and a value nothing
    # reads -- because either one is a mistake the compiler can see from here.
    def check_view_locals(node, view, layout, locals, implicit: false, rec: nil)
      if layout&.args
        bad(node, "#{layout.rel}: `{% args %}` declares the defaults of a partial or a page, and this file is a layout; " \
                  "a layout takes the locals of the page it wraps, so drop the `{% args %}`")
      end
      wanted = (view.names + (layout ? layout.names : [])).uniq
      if (missing = wanted - locals.keys).any?
        name = missing.first
        where = view.names.include?(name) ? view : layout
        at = view_name_line(where, name)
        if Views.ivar?(name)
          x = name.delete_prefix(Views::IVAR_PREFIX)
          bad(node, "#{at ? "#{where.rel}:#{at}" : where.rel}: `{{ @#{x} }}` reads an instance variable that nothing assigns; " \
                    "assign `@#{x}` in the action (before the render), declare `@#{x}` in `layout_locals`/`page_locals`, or pass `locals: { #{x}: ... }`")
        end
        reader = Views.flat(where.segments).find { |s| Views.reads(s).include?(name) }
        what =
          case reader["kind"]
          when "partial" then "a `{{ partial }}` argument reads the local `#{name}`"
          when "for" then "`{% for #{reader['var']} in #{name} %}` reads a list local"
          when "if" then reader["eq"] ? "an `{% if a == b %}` reads the local `#{name}`" : "`{% if #{name} %}` reads a local"
          else "`{{ #{name} }}` reads a local"
          end
        given = locals.empty? ? "" : " (this render passes #{locals.keys.join(', ')})"
        # A render binds a name it is not given from a local of the same name, or from a `view_local`.
        also = implicit ? "; or assign `#{name} = ...` in the route before the render, or declare `view_local :#{name} do ... end` (or a `#{name}:` entry in a `page_locals` block)" : ""
        also += "; `from:` does not have it either: #{from_name(rec[1])} has no field `#{name}`" if rec
        bad(node, "#{at ? "#{where.rel}:#{at}" : where.rel}: #{what}, so the render must pass it: " \
                  "`locals: { #{name}: ... }`#{given}#{also}")
      end
      extra = locals.keys - wanted - wanted.select { |w| Views.ivar?(w) }.map { |w| w.delete_prefix(Views::IVAR_PREFIX) }
      return if extra.empty?

      reads = wanted.empty? ? "has no markers, so this view takes no locals" : "reads #{wanted.map { |w| Views.show(w) }.join(', ')}"
      bad(node, "`#{extra.first}` is passed to this render but no marker reads it; #{view.rel} #{reads}")
    end

    # `{{ yield }}` is the layout's child output, already-built markup that is never re-escaped: a view
    # rendered directly has no child, so a yield in one is refused. A layout that never yields would drop the
    # view it wraps, which is refused too rather than silently answering a page without it.
    #
    # The named regions follow the same rule from both sides: `{{ yield :nav }}` and `{% content_for :nav %}`
    # need a layout, a layout fills no region (the page does), and a page's region the layout never writes
    # would be dropped, which view_expr refuses once the partials have been expanded.
    def check_view_yield(node, view, layout)
      if layout.nil?
        if view.yields
          line = view.segments.find { |s| s["kind"] == "yield" }["line"]
          bad(node, "#{view.rel}:#{line}: `{{ yield }}` is a layout's child output, and this render has no " \
                    "layout to put it in; name one (`set :layout, :app` or `layout: :app`), or drop the marker")
        end
        if (seg = view.region_yields.first)
          bad(node, "#{view.rel}:#{seg['line']}: `{{ yield :#{seg['name']} }}` is a layout's region, and this render has no " \
                    "layout to hold it; name one (`set :layout, :app` or `layout: :app`), or drop the marker")
        end
        if (seg = view.fills.first)
          bad(node, "#{view.rel}:#{seg['line']}: `{% content_for :#{seg['name']} %}` fills a region of a layout, and this " \
                    "render has no layout to put it in; name one (`set :layout, :app` or `layout: :app`), or drop the region")
        end
        return
      end
      if (seg = view.region_yields.first)
        bad(node, "#{view.rel}:#{seg['line']}: `{{ yield :#{seg['name']} }}` writes a region, and a region is written by " \
                  "the layout around a page, not by the page itself; the page fills it with `{% content_for :#{seg['name']} %}`")
      end
      if (seg = layout.fills.first)
        bad(node, "#{layout.rel}:#{seg['line']}: `{% content_for :#{seg['name']} %}` is in a layout, and a layout writes regions " \
                  "(`{{ yield :#{seg['name']} }}`) that the page fills; put the `{% content_for %}` in the page")
      end
      return if layout.yields

      bad(node, "#{layout.rel} has no `{{ yield }}`, so the layout would drop the view it wraps; a layout " \
                "writes the view where its `{{ yield }}` is")
    end

    # The Rust text of a render: one pre-sized `String` every part of the view writes into, as Askama's
    # generated code does. A layout is compiled around the view: the view's pieces are built first and are
    # written where the layout's `{{ yield }}` is, straight into the same buffer, so the child is no `String`
    # of its own. A partial is inlined into its caller (view_parts), so rendering one is not a call. The size
    # hint is the compiler-known literal bytes plus VIEW_VALUE_BYTES for each value a marker writes.
    def view_expr(node, view, layout, locals, dir, folder, report, drop_regions: false)
      # The page is built first, and a `{% content_for %}` in it (or in a partial it calls) collects its pieces
      # into @view_regions; the layout then writes them where its `{{ yield :name }}` is, as it does the page.
      @view_regions = {}
      @view_nest = 0
      @view_regions_open = true
      pieces = view_parts(node, view, locals, nil, [], dir, folder, report)
      @view_regions_open = false
      check_view_regions(view, layout, report) unless drop_regions
      pieces = view_parts(node, layout, locals, pieces, [], dir, folder, report) if layout
      code, bytes, vals = view_flatten(pieces)
      return "String::new()" if code.empty?

      "{ let mut __out = String::with_capacity(#{bytes + VIEW_VALUE_BYTES * vals}); #{code} __out }"
    end

    # A region the page filled and the layout never writes would be silently dropped (Rails drops it), which is
    # refused here, where partials are expanded and every region the page fills is known. `where` points at the
    # `{% content_for %}` when the page itself writes it, and at the view otherwise (a partial filled it).
    def check_view_regions(view, layout, report)
      written = layout ? layout.region_yields.map { |s| s["name"] } : []
      @view_regions.each_key do |name|
        next if written.include?(name)

        seg = view.fills.find { |s| s["name"] == name }
        where = seg ? "#{view.rel}:#{seg['line']}" : view.rel
        if layout.nil?
          report.call("#{where}: `{% content_for :#{name} %}` fills a region of a layout, and this render has no " \
                      "layout to put it in; name one (`set :layout, :app` or `layout: :app`), or drop the region")
        end
        regions = written.empty? ? "writes no region" : "writes #{written.uniq.map { |n| "`{{ yield :#{n} }}`" }.join(", ")}"
        report.call("#{where}: `{% content_for :#{name} %}` fills a region that #{layout.rel} never writes, so the " \
                    "markup would be dropped; #{layout.rel} #{regions}. Add `{{ yield :#{name} }}` to the layout")
      end
    end

    # Runs the block with one more open `{% for %}`, `{% if %}` or `{% content_for %}` around it. A region is
    # filled once at the top of the page, which the parser checks within one file; this counts the blocks a
    # partial is inlined into, which only the expansion can see.
    def nested
      @view_nest += 1
      yield
    ensure
      @view_nest -= 1
    end

    # The room one written value is given in a render's size hint: a modest guess, since only the literal
    # bytes are known when the compiler runs.
    VIEW_VALUE_BYTES = 16

    # A run of pieces as Rust statements: adjacent literal text is one `__out.push_str("...")`, every other
    # piece is its own statement. Returns the statements, the literal bytes they write (a piece that holds
    # statements of its own, a loop or an `{% if %}`, reports its body's) and the number of values written.
    def view_flatten(pieces)
      code = +""
      lit = +""
      bytes = 0
      vals = 0
      flush = lambda do
        next if lit.empty?

        code << "__out.push_str(#{AxumDsl.rstr(lit)}); "
        bytes += lit.bytesize
        lit = +""
      end
      pieces.each do |kind, text, b, n|
        if kind == :lit
          lit << text
        else
          flush.call
          code << text << " "
          bytes += b
          vals += n
        end
      end
      flush.call
      [code.rstrip, bytes, vals]
    end

    # The pieces of one view, before they are written as statements. A piece is `[:lit, text]` (bytes the view
    # writes as they are, already escaped where the value was known at compile time) or
    # `[:code, statement, literal bytes, values written]`. A partial's own pieces are spliced in place, its
    # markers resolved against the call's arguments. `chain` is the partials being expanded above this one,
    # so a partial that reaches itself is refused instead of expanded. `child` is the page's pieces when this
    # view is the layout around it.
    def view_parts(node, view, locals, child, chain, dir, folder, report)
      segment_parts(node, view, view.segments, locals, child, chain, dir, folder, report)
    end

    # The pieces of a run of segments: a view's own, or the body of one of its loops.
    def segment_parts(node, view, segments, locals, child, chain, dir, folder, report)
      pieces = []
      segments.each do |seg|
        case seg["kind"]
        when "text"
          pieces << [:lit, seg["text"]]
        when "yield"
          pieces.concat(child)
        when "yield_region"
          if @view_regions_open
            report.call("#{view.rel}:#{seg['line']}: `{{ yield :#{seg['name']} }}` is a layout's region, and this file is a page or a " \
                        "partial, not the layout; the page fills a region with `{% content_for :#{seg['name']} %}`")
          end
          pieces.concat(@view_regions.fetch(seg["name"], []))
        when "content_for"
          where = "#{view.rel}:#{seg['line']}"
          unless @view_regions_open
            report.call("#{where}: `{% content_for :#{seg['name']} %}` is in a layout, and a layout writes regions " \
                        "(`{{ yield :#{seg['name']} }}`) that the page fills; put the `{% content_for %}` in the page")
          end
          if @view_nest.positive?
            report.call("#{where}: `{% content_for :#{seg['name']} %}` is inlined inside a `{% for %}`, an `{% if %}` or another " \
                        "`{% content_for %}` of its caller; a region is filled once, so call the partial at the top level of the page")
          end
          body = nested { segment_parts(node, view, seg["body"], locals, nil, chain, dir, folder, report) }
          (@view_regions[seg["name"]] ||= []).concat(body)
        when "partial"
          pieces.concat(expand_partial(node, view, seg, locals, chain, dir, folder, report))
        when "for"
          piece = view_loop(node, view, seg, locals, chain, dir, folder, report)
          pieces << piece if piece
        when "if"
          piece = view_if(node, view, seg, locals, chain, dir, folder, report)
          pieces << piece if piece
        when "csrf"
          unless @flags["csrf"]
            report.call("#{view.rel}:#{seg['line']}: `{{ csrf_token }}` needs `use_layer :csrf` at the top " \
                        "level of the file: that layer mints the token and checks it on a write")
          end
          unless REQUEST_KINDS.include?(@kind)
            report.call("#{view.rel}:#{seg['line']}: `{{ csrf_token }}` reads the request, and the " \
                        "`#{@kind}` filter runs without one; render it from a route or a `before` filter")
          end
          need(:csrf)
          pieces << [:code, "__out.push_str(__csrf.0.as_str());", 0, 1]
        when "asset"
          mounts = @flags["asset_mounts"].to_a
          if mounts.empty?
            report.call("#{view.rel}:#{seg['line']}: `{{ asset_path #{seg['name'].inspect} }}` needs " \
                        "a `static \"/assets\", dir: \"public\", digest: true` mount: the digest is what the " \
                        "path names")
          end
          if mounts.size > 1
            report.call("#{view.rel}:#{seg['line']}: `asset_path` resolves against one fingerprinted mount, " \
                        "and this file has #{mounts.size} (#{mounts.map(&:inspect).join(', ')}); give the " \
                        "file one mount")
          end
          url = (@flags["asset_urls"] || {}).dig(mounts[0], seg["name"])
          unless url
            known = ((@flags["asset_urls"] || {})[mounts[0]] || {}).keys.sort
            report.call("#{view.rel}:#{seg['line']}: `asset_path #{seg['name'].inspect}` names no file " \
                        "under the #{mounts[0].inspect} mount (files: #{known.join(', ')}); only a copied file " \
                        "has a fingerprinted path")
          end
          pieces << [:lit, url]
        when "t"
          # `{{ t ".title" }}` / `{{ t "greeting", name: user_name }}`: the same lookup as a body's t(...), its text escaped as any
          # other string a view writes is. The lazy `.key` resolves against this file's path under the views folder.
          refuse = ->(m) { report.call("#{view.rel}:#{seg['line']}: #{m}") }
          refuse.call("`{{ t }}` is not available in a sanitizer's partial, which is compiled to a function of its own with no request; write the text in the partial, or translate it where the sanitized value is rendered") if @i18n_blocked
          key = seg["key"]
          key = "#{i18n_view_prefix(view)}#{key}" if key.start_with?(".")
          vals = seg["args"].transform_values do |a|
            (a["var"] ? loop_marker(view, a, locals, report) : (a["field"] ? record_marker(view, a, locals, report) : locals.fetch(a["name"])))[1]
          end
          pieces << view_value(node, i18n_call(node, key, vals, refuse), :h)
        when "signed_id"
          value_node, v = seg["var"] ? loop_marker(view, seg, locals, report) : locals.fetch(seg["name"])
          spelling = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          unless %i[i64 i32].include?(v[1])
            report.call("#{view.rel}:#{seg['line']}: `{{ rails_signed_id #{spelling} }}` needs an integer, got " \
                        "#{TypeNames.display(v[1])}; a signed id names a record by its integer id")
          end
          signed_secret!(value_node, "rails_signed_id", seg["secret"], "rails_signed_id_for")
          id_arg = v[1] == :i32 ? "i64::from(#{v[0]})" : wrap(v)
          pieces << [:code, "__out.push_str(&axum_dsl_rails_signed_id_for(settings().#{seg['secret']}.as_bytes(), #{id_arg}, #{AxumDsl.rstr(seg['purpose'])}));", 0, 1]
        when "signed_global_id"
          value_node, v = seg["var"] ? loop_marker(view, seg, locals, report) : locals.fetch(seg["name"])
          spelling = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          unless %i[int i64 i32].include?(v[1])
            report.call("#{view.rel}:#{seg['line']}: `{{ rails_signed_global_id #{spelling} }}` needs an integer, got #{TypeNames.display(v[1])}")
          end
          signed_secret!(value_node, "rails_signed_global_id", seg["secret"], "rails_signed_global_id")
          id_arg = v[1] == :i32 ? "i64::from(#{v[0]})" : wrap(v)
          pieces << [:code, "__out.push_str(&axum_dsl_rails_signed_global_id(settings().#{seg['secret']}.as_bytes(), #{AxumDsl.rstr(seg['model'])}, #{id_arg}, #{AxumDsl.rstr(seg['app'])}, #{AxumDsl.rstr(seg['purpose'])}));", 0, 1]
        when "blob_id"
          value_node, v = seg["var"] ? loop_marker(view, seg, locals, report) : locals.fetch(seg["name"])
          spelling = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          unless %i[i64 i32].include?(v[1])
            report.call("#{view.rel}:#{seg['line']}: `{{ active_storage_blob_id #{spelling} }}` needs an integer, got #{TypeNames.display(v[1])}")
          end
          signed_secret!(value_node, "active_storage_blob_id", seg["secret"], "active_storage_variation")
          id_arg = v[1] == :i32 ? "i64::from(#{v[0]})" : wrap(v)
          pieces << [:code, "__out.push_str(&axum_dsl_active_storage_blob_id(settings().#{seg['secret']}.as_bytes(), #{id_arg}));", 0, 1]
        when "variation"
          value_node, v = seg["var"] ? loop_marker(view, seg, locals, report) : locals.fetch(seg["name"])
          spelling = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          unless %i[str string].include?(v[1])
            report.call("#{view.rel}:#{seg['line']}: `{{ active_storage_variation #{spelling} }}` needs a string, got " \
                        "#{TypeNames.display(v[1])}; a variation names the format of the representation")
          end
          signed_secret!(value_node, "active_storage_variation", seg["secret"], "active_storage_variation")
          format_arg = v[1] == :str ? wrap(v) : "&#{wrap(v)}"
          pieces << [:code, "__out.push_str(&axum_dsl_active_storage_variation(settings().#{seg['secret']}.as_bytes(), #{format_arg}, #{seg['limit'][0]}, #{seg['limit'][1]}));", 0, 1]
        else
          value_node, v = seg["var"] ? loop_marker(view, seg, locals, report) : (seg["field"] ? record_marker(view, seg, locals, report) : locals.fetch(seg["name"]))
          spelling = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          if %w[sanitize editable].include?(seg["kind"]) && !%i[str string].include?(v[1])
            report.call("#{view.rel}:#{seg['line']}: `{{ #{spelling}|#{seg['kind']} }}` needs a string, got " \
                        "#{TypeNames.display(v[1])}; |#{seg['kind']} reads an HTML string (an Action Text body), and " \
                        "`{{ #{spelling} }}` or `{{ #{spelling}|raw }}` writes any other value")
          end
          what = { "raw" => :raw, "sanitize" => :sanitize, "editable" => :editable }.fetch(seg["kind"], :h)
          host = nil
          if seg["host"]
            host_v = locals.fetch(seg["host"])[1]
            unless %i[str string].include?(host_v[1])
              report.call("#{view.rel}:#{seg['line']}: `host: #{seg['host']}` is #{TypeNames.display(host_v[1])}; the request host is a string")
            end
            host = host_v[1] == :str ? wrap(host_v) : "&#{wrap(host_v)}"
          end
          mentions = nil
          if seg["mentions"]
            mentions_v = locals.fetch(seg["mentions"])[1]
            unless struct_list?(mentions_v[1])
              report.call("#{view.rel}:#{seg['line']}: `mentions: #{seg['mentions']}` is #{TypeNames.display(mentions_v[1])}; the mentioned users are a list of records with the fields id, name, title and version")
            end
            mentions = "&#{wrap(mentions_v)}.iter().map(|m| AxumDslMention { id: m.id, name: m.name.clone(), title: m.title.clone(), version: m.version.clone() }).collect::<Vec<_>>()"
          end
          sanitizer_renderers(value_node, seg["profile"], report) if seg["profile"]
          pieces << view_value(value_node, v, what, seg["profile"], host, mentions)
        end
      end
      pieces
    end

    # The arguments the compiler gives a sanitizer's partials, as [name, type]: what an `attachments:` partial and a
    # `sound_partials:` partial read (the partial's markers must name exactly these). A bool is a Rust `bool`, the rest `&str`.
    SANITIZER_PARTIALS = {
      "attachment" => [%w[href str], %w[title str], %w[description str], %w[image str], %w[twitter_avatar bool], %w[has_href bool], %w[has_image bool]],
      "mention" => [%w[id i64], %w[name str], %w[title str], %w[version str]],
      "text" => [%w[url str], %w[text str]],
      "image" => [%w[url str], %w[src str], %w[width str], %w[height str]]
    }.freeze

    # The Rust a declared `sanitizer`'s partials compile to, once per sanitizer: each `attachments:` and
    # `sound_partials:` view partial becomes a function over the arguments SANITIZER_PARTIALS lists (the partial is
    # read and compiled like any other, so its `{{ asset_path }}`, `{% if %}` and escaping are the view language's),
    # and `sounds:` becomes one `match` from a sound's name to its drawn markup, with the sound file and image
    # resolved to their fingerprinted paths here. The result is `{ "fns" => [...], "attachment" => bool, "sounds" => bool }`.
    # `need: :sounds` is a `{% if x|sound :profile %}`, which is refused for a sanitizer that declares none.
    def sanitizer_renderers(node, profile, report, need: nil)
      entry = (@flags["sanitizers"] || {})[profile]
      return unless entry # view_value refuses a sanitizer that is not declared

      report.call("`|sound :#{profile}` needs sanitizer `#{profile}` to declare `sounds:`") if need == :sounds && !entry["sounds"]
      done = (@flags["sanitize_renderers"] ||= {})
      return done[profile] if done.key?(profile)

      dir = @flags["views"] || Views.default_dir(@path)
      folder = Views.folder(@path)
      fns = []
      out = { "fns" => fns }
      if (partial = entry["attachments"]&.[]("application/vnd.actiontext.opengraph-embed"))
        fns << sanitizer_partial_fn(node, "axum_dsl_render_#{profile}_#{partial}", partial, SANITIZER_PARTIALS["attachment"], dir, folder, report)
        out["attachment"] = "axum_dsl_render_#{profile}_#{partial}"
      end
      if (partial = entry["attachments"]&.[](Sanitize::MENTION_TYPE))
        fns << sanitizer_partial_fn(node, "axum_dsl_render_#{profile}_#{partial}", partial, SANITIZER_PARTIALS["mention"], dir, folder, report)
        out["mention"] = "axum_dsl_render_#{profile}_#{partial}"
      end
      if entry["sounds"]
        text_fn = "axum_dsl_render_#{profile}_#{entry['sound_partials']['text']}"
        image_fn = "axum_dsl_render_#{profile}_#{entry['sound_partials']['image']}"
        fns << sanitizer_partial_fn(node, text_fn, entry["sound_partials"]["text"], SANITIZER_PARTIALS["text"], dir, folder, report)
        fns << sanitizer_partial_fn(node, image_fn, entry["sound_partials"]["image"], SANITIZER_PARTIALS["image"], dir, folder, report)
        arms = entry["sounds"].map do |sound|
          mp3 = sanitizer_asset(report, profile, "#{sound['name']}.mp3")
          call =
            if sound["image"]
              "#{image_fn}(#{AxumDsl.rstr(mp3)}, #{AxumDsl.rstr(sanitizer_asset(report, profile, sound['image']))}, #{AxumDsl.rstr(sound['width'].to_s)}, #{AxumDsl.rstr(sound['height'].to_s)})"
            else
              "#{text_fn}(#{AxumDsl.rstr(mp3)}, #{AxumDsl.rstr(sound['text'])})"
            end
          "        #{AxumDsl.rstr(sound['name'])} => Some(#{call}),"
        end
        fns << "fn axum_dsl_sound_#{profile}_render(name: &str) -> Option<String> {\n    match name {\n#{arms.join("\n")}\n        _ => None,\n    }\n}"
        out["sounds"] = true
      end
      done[profile] = out
    end

    # The fingerprinted URL of `file` under the one digest mount, for a sanitizer's sound (asset_path, resolved here).
    def sanitizer_asset(report, profile, file)
      mounts = @flags["asset_mounts"].to_a
      unless mounts.size == 1
        report.call("sanitizer `#{profile}` names the file #{file.inspect}, which needs one `static \"/assets\", dir: \"public\", digest: true` mount; the file has #{mounts.size}")
      end
      url = (@flags["asset_urls"] || {}).dig(mounts[0], file)
      return url if url

      known = ((@flags["asset_urls"] || {})[mounts[0]] || {}).keys.sort
      report.call("sanitizer `#{profile}` names #{file.inspect}, which is no file under the #{mounts[0].inspect} mount (files: #{known.join(', ')}); only a copied file has a fingerprinted path")
    end

    # One partial of a sanitizer as a Rust function: `fn name(_a: &str, _b: bool) -> String`, the partial's pieces flattened.
    def sanitizer_partial_fn(node, fname, partial_name, params, dir, folder, report)
      partial = view_file(partial_name, dir, folder, report)
      if partial.yields || partial.region_yields.any? || partial.fills.any?
        report.call("#{partial.rel} is drawn by a sanitizer, with no layout around it: it may not write `{{ yield }}` or use a region")
      end
      check_partial_locals(node, "sanitizer partial :#{partial_name}", partial, params.map(&:first))
      locals = params.to_h { |n, t| [n, [node, ["_#{n}", { "bool" => :bool, "i64" => :i64 }.fetch(t, :str), true]]] }
      saved = [@view_regions, @view_nest, @view_regions_open]
      @view_regions = {}
      @view_nest = 0
      @view_regions_open = true
      @i18n_blocked = true # the function has no `__locale`: `{{ t }}` in the partial is refused
      begin
        pieces = view_parts(node, partial, locals, nil, [partial.rel], dir, folder, report)
      ensure
        @view_regions, @view_nest, @view_regions_open = saved
        @i18n_blocked = false
      end
      code, = view_flatten(pieces)
      sig = params.map { |n, t| "_#{n}: #{{ 'bool' => 'bool', 'i64' => 'i64' }.fetch(t, '&str')}" }.join(", ")
      "fn #{fname}(#{sig}) -> String {\n    let mut __out = String::new();\n    #{code}\n    __out\n}"
    end

    # One `{% for x in xs %}`: a `for` statement that writes the body into the render's buffer for each
    # element, `for __it_x in &xs { ... }`; a body that writes nothing is no piece at all.
    # The loop's markers are the body's own (segment_parts), resolved against the locals plus the loop variable,
    # whose Rust name is dunder-prefixed so a body that never reads it is no unused-variable warning. The loop
    # variable is a third element on its local's pair -- the list's element type -- which is what tells a marker
    # of it from an ordinary local. It is a new name: a local or an outer loop variable of the same name is refused.
    def view_loop(node, view, seg, locals, chain, dir, folder, report)
      where = "#{view.rel}:#{seg['line']}"
      var = seg["var"]
      report.call("#{where}: the loop variable `#{var}` is already a local; a loop variable is a new name") if locals.key?(var)
      list, type, label = loop_list(where, seg, locals, report)
      elem = LISTS[type] || (struct_list?(type) ? list_elem(type) : nil)
      unless elem
        report.call("#{where}: `#{label}` is #{TypeNames.display(type)}, not a list; `{% for #{var} in #{label} %}` " \
                    "loops over a list of strings, integers, records or params objects")
      end
      item = "__it_#{var}"
      shown = elem == :string ? ["#{item}.as_str()", :str, true] : [item, elem, true]
      body = nested { segment_parts(node, view, seg["body"], locals.merge(var => [node, shown, elem]), nil, chain, dir, folder, report) }
      code, bytes, vals = view_flatten(body)
      return nil if code.empty?

      [:code, "for #{item} in &#{list} { #{code} }", bytes, vals]
    end

    # One `{% if name %}`: an `if` statement whose branches write into the render's buffer, as a loop does;
    # an if that writes nothing either way is no piece at all.
    # The condition is a bool, or a nil-able value with Ruby's truthiness (nil and false are false; for a
    # nil-able bool, `Some(false)` is false too). A nil-able name is narrowed inside the taken branch: the
    # branch is guarded by `if let Some(__if_name) = ...`, and the name resolves to that binding there, so a
    # `{{ name }}`, a `{{ name.field }}`, a `{% for x in name %}` or a partial argument reads the value and
    # never an `unwrap` that could panic. A field narrows the same way under its spelled key (`x.field`),
    # which is sound because a field has no binding of its own to shadow.
    def view_if(node, view, seg, locals, chain, dir, folder, report)
      where = "#{view.rel}:#{seg['line']}"
      sanitizer_renderers(node, seg["profile"], report, need: :sounds) if seg["test"] == "sound"
      cond, narrowed, key = if_condition(where, seg, locals, report)
      branch = narrowed ? locals.merge(key => [node, narrowed]) : locals
      taken, taken_bytes, taken_vals = view_flatten(nested { segment_parts(node, view, seg["then"], branch, nil, chain, dir, folder, report) })
      otherwise, other_bytes, other_vals = view_flatten(nested { segment_parts(node, view, seg["else"], locals, nil, chain, dir, folder, report) })
      return nil if taken.empty? && otherwise.empty?

      else_text = otherwise.empty? ? "" : " else { #{otherwise} }"
      [:code, "if #{cond} { #{taken} }#{else_text}", [taken_bytes, other_bytes].max, [taken_vals, other_vals].max]
    end

    # The Rust condition of an `{% if %}`, the pair the taken branch reads the name as (or nil), and the key
    # the branch resolves that name through: the local's own name, or `x.field` for a narrowed loop field.
    # The pair is [code, type, atomic], the shape segment_parts resolves a marker through; `__if_...` begins
    # with an underscore, so a branch that never reads it raises no unused-variable warning.
    def if_condition(where, seg, locals, report)
      return cond_expr(where, seg, locals, report) if seg["cond"]
      return if_equality(where, seg, locals, report) if seg["eq"]

      name = seg["name"]
      pair = locals.fetch(name)
      type, expr =
        if seg["var"]
          seg["field"] ? [loop_field_type(where, name, pair[2], seg["field"], report), loop_field_code(pair[2], pair[1][0], seg["field"])]
                       : [pair[2], pair[1][0]]
        elsif seg["field"]
          rec = record_pair(where, name, seg["field"], pair, report)
          [loop_field_type(where, name, rec[2], seg["field"], report), loop_field_code(rec[2], rec[1][0], seg["field"])]
        else
          [pair[1][1], pair[1][0]]
        end
      shown = seg["field"] ? "#{name}.#{seg['field']}" : name
      value = wrap([expr, type, seg["field"] ? true : pair[1][2]])
      if seg["test"] == "all_emoji"
        unless %i[str string].include?(type)
          report.call("#{where}: `{% if #{shown}|all_emoji %}` needs an HTML string, got #{TypeNames.display(type)}")
        end
        @flags["all_emoji"] = true # the emitter writes the predicate (and its regex dependency) only into a crate that uses it
        return ["axum_dsl_all_emoji(#{type == :str ? value : "&#{value}"})", nil, name]
      end
      if seg["test"] == "sound"
        unless %i[str string].include?(type)
          report.call("#{where}: `{% if #{shown}|sound :#{seg['profile']} %}` needs an HTML string, got #{TypeNames.display(type)}")
        end
        (@flags["sanitize_profiles"] ||= {})[seg["profile"]] = true
        return ["#{Sanitize.sound_fn_name(seg['profile'])}(#{type == :str ? value : "&#{value}"})", nil, name]
      end
      # The condition stands alone after `if`, so a comparison local keeps no parens (rustc: unused_parens).
      return [unparen(value), nil, name] if type == :bool

      inner = OPT[type]
      unless inner
        report.call("#{where}: `{% if #{shown} %}` reads #{TypeNames.display(type)}, and a condition is a `bool` " \
                    "or a nil-able value (nil is false, everything else true); a view writes one of two " \
                    "branches, so it has no comparison")
      end
      if inner == :bool
        # Ruby truthiness: Some(false) is false, so the branch tests the value, not only that it is there.
        return ["matches!(#{value}, Some(true))", ["true", :bool, true], shown]
      end
      guard = "#{value}.is_some()"
      binding = seg["field"] ? "__if_#{name}_#{seg['field']}" : "__if_#{name}"
      source =
        case inner
        when :string then "#{value}.as_deref()"
        when :strs, :i64s, :f64s then "#{value}.as_ref()"
        when :i64, :i32, :f64 then value
        else loop_fields(inner) ? "#{value}.as_ref()" : nil # a record narrows to a reference to it
        end
      return [guard, nil, shown] unless source

      shadow =
        case inner
        when :string then [binding, :str, true]
        when :strs, :i64s, :f64s then ["*#{binding}", inner, false]
        else [binding, inner, true]
        end
      ["let Some(#{binding}) = #{source}", shadow, shown]
    end

    # `{% if a == b %}`: the two names are compared by value without moving either. Both are an integer, a
    # string or a bool, and of one type; a string is compared as `&str` on both sides, an integer or bool
    # element of a list loop (a reference) is dereferenced. The condition narrows nothing.
    def if_equality(where, seg, locals, report)
      sides = [seg, seg["eq"]].map do |s|
        name = s["name"]
        pair = locals.fetch(name)
        shown = s["field"] ? "#{name}.#{s['field']}" : name
        if s["field"]
          rec = s["var"] ? pair : record_pair(where, name, s["field"], pair, report)
          [loop_field_code(rec[2], rec[1][0], s["field"]), loop_field_type(where, name, rec[2], s["field"], report), true, shown]
        elsif s["var"]
          type = pair[1][1]
          [type == :str || type == :string ? pair[1][0] : "*#{pair[1][0]}", type, true, shown]
        else
          [pair[1][0], pair[1][1], pair[1][2], shown]
        end
      end
      kinds = sides.map { |_, type, _, _| { i64: :i64, bool: :bool, string: :string, str: :string }[type] }
      if kinds[0].nil? || kinds[0] != kinds[1]
        report.call("#{where}: `{% if #{sides[0][3]} == #{sides[1][3]} %}` compares #{TypeNames.display(sides[0][1])} with " \
                    "#{TypeNames.display(sides[1][1])}; `a == b` is between two names of one type, two integers (i64), " \
                    "two strings or two bool")
      end
      codes = sides.map do |code, type, atomic, _|
        value = wrap([code, type, atomic])
        type == :string ? "#{value}.as_str()" : value
      end
      ["#{codes[0]} == #{codes[1]}", nil, sides[0][3]]
    end

    # A record local read with a dot (`page.name`) as a pair a loop variable's fields are read from: the
    # local's code, with its type where a loop variable has its element type. Refused when the local is
    # nil-able (read it inside `{% if page %}`, which narrows it) or has no fields.
    def record_pair(where, name, field, pair, report)
      type = pair[1][1]
      if OPT.key?(type) && loop_fields(OPT[type])
        report.call("#{where}: `#{name}.#{field}` reads a field of `#{name}`, which is #{TypeNames.display(type)} and may be nil; " \
                    "read it inside `{% if #{name} %}`, which narrows it to the record")
      end
      unless loop_fields(type)
        report.call("#{where}: `#{name}.#{field}`: `#{name}` is #{TypeNames.display(type)}, which has no fields; " \
                    "a dotted read is for a record local (or a loop variable of records)")
      end
      [pair[0], [wrap(pair[1]), type, true], type]
    end

    # `{{ page.name }}`: the field of a record local as a marker's value (loop_scalar's rules), or the narrowed
    # `page.name` an enclosing `{% if page.name %}` bound.
    def record_marker(view, seg, locals, report)
      where = "#{view.rel}:#{seg['line']}"
      key = "#{seg['name']}.#{seg['field']}"
      return locals[key] if locals.key?(key)

      pair = record_pair(where, seg["name"], seg["field"], locals.fetch(seg["name"]), report)
      loop_scalar(pair[0], where, seg["name"], pair, seg["field"], report)
    end

    COND_KIND = { i64: :int, i32: :int, int: :int, string: :string, str: :string, bool: :bool, f64: :float }.freeze

    # Whether `t` has a length: a string or a list.
    def sized?(t) = %i[str string].include?(t) || LISTS.key?(t) || struct_list?(t)

    # One operand of a compound condition as [code, type, atomic, how a message names it]: a literal, a local, a
    # loop variable or a field of either, followed by a method (`empty?`, `any?`, `length`, `size`).
    def cond_value(where, op, locals, report)
      case op["lit"]
      when "str" then return [AxumDsl.rstr(op["text"]), :str, true, "the string #{op['text'].inspect}"]
      when "int" then return [op["text"], :int, true, "the integer #{op['text']}"]
      when "bool" then return [op["text"], :bool, true, "`#{op['text']}`"]
      end
      name = op["name"]
      field = op["field"]
      method = op["method"]
      shown = "`#{[name, field, method].compact.join('.')}`"
      pair = locals.fetch(name)
      if field && (narrowed = locals["#{name}.#{field}"])
        base = narrowed[1]
      elsif op["var"]
        elem = pair[2]
        if field.nil? || (%w[length size].include?(field) && method.nil? && sized?(elem))
          field, method = nil, (field || method)
          if (rows = loop_fields(elem))
            report.call("#{where}: `#{name}` is a #{rows[1]} row, which a condition cannot read whole; read one of its fields (`#{name}.field`)")
          end
          base = pair[1][1] == :str ? pair[1] : ["*#{pair[1][0]}", pair[1][1], true]
        else
          base = [loop_field_code(elem, pair[1][0], field), loop_field_type(where, name, elem, field, report), true]
        end
      else
        if field && method.nil? && %w[length size].include?(field) && sized?(pair[1][1])
          field, method = nil, field
        end
        if field
          rec = record_pair(where, name, field, pair, report)
          base = [loop_field_code(rec[2], rec[1][0], field), loop_field_type(where, name, rec[2], field, report), true]
        else
          base = pair[1]
        end
      end
      return [base[0], base[1], base[2], shown] unless method

      code, type = base[0], base[1]
      target = "`#{[name, field].compact.join('.')}`"
      if OPT.key?(type)
        report.call("#{where}: #{target} is #{TypeNames.display(type)} and may be nil, so `.#{method}` has nothing to read; " \
                    "test it first (`{% if #{target.delete('`')} %}`)")
      end
      unless sized?(type)
        report.call("#{where}: #{target} is #{TypeNames.display(type)}, and `.#{method}` is for a string or a list " \
                    "(`.empty?`, `.length`, `.size`; `.any?` for a list)")
      end
      if method == "any?" && %i[str string].include?(type)
        report.call("#{where}: #{target} is a String, and `.any?` is for a list; test a string with `.empty?` (`!#{target.delete('`')}.empty?`)")
      end
      value = wrap([code, type, base[2]])
      case method
      when "empty?" then ["#{value}.is_empty()", :bool, true, shown]
      when "any?" then ["!#{value}.is_empty()", :bool, true, shown]
      else [%i[str string].include?(type) ? "(#{value}.chars().count() as i64)" : "(#{value}.len() as i64)", :i64, true, shown]
      end
    end

    # The whole condition of `{% if a != b %}`, `{% if !a %}`, `{% if n > 3 && ok %}`: each term a Rust boolean over
    # values already in scope, joined as written. Returns [code, nil, nil]: a compound condition narrows nothing.
    def cond_expr(where, seg, locals, report)
      cond = seg["cond"]
      codes = cond["terms"].map { |t| cond_term(where, seg["text"], t, locals, report) }
      [codes.join(cond["join"] ? " #{cond['join']} " : ""), nil, nil]
    end

    def cond_term(where, form, term, locals, report)
      a = cond_value(where, term["a"], locals, report)
      cond = "#{where}: `{% if #{form} %}`"
      unless term["t"] == "cmp"
        type = a[1]
        code = wrap([a[0], type, a[2]])
        unless type == :bool || OPT.key?(type)
          report.call("#{cond} tests #{a[3]}, which is #{term['a']['lit'] ? "a literal" : TypeNames.display(type)}; a condition is a `bool` or a nil-able " \
                      "value (nil is false, everything else true), or a comparison (`==`, `!=`, `<`, `<=`, `>`, `>=`)")
        end
        code = type == :bool ? unparen(code) : (OPT[type] == :bool ? "matches!(#{code}, Some(true))" : "#{code}.is_some()")
        return code unless term["t"] == "not"

        return code.start_with?("!") ? code.delete_prefix("!") : "!#{code}"
      end
      b = cond_value(where, term["b"], locals, report)
      op = term["op"]
      [a, b].each do |o|
        next unless OPT.key?(o[1])

        report.call("#{cond} compares #{o[3]}, which is #{TypeNames.display(o[1])} and may be nil; a comparison is between values " \
                    "that are there, so test it first (`{% if name %}...{% endif %}`)")
      end
      ka = COND_KIND[a[1]]
      kb = COND_KIND[b[1]]
      expected = { int: "an integer", string: "a string", bool: "true/false", float: "a float" }
      if ka.nil? || kb.nil? || ka == :float || kb == :float
        report.call("#{cond} compares #{a[3]} (#{TypeNames.display(a[1])}) with #{b[3]} (#{TypeNames.display(b[1])}); a comparison is between " \
                    "two strings, two integers or two bool (`<` `<=` `>` `>=` only integers)")
      end
      if ka != kb
        report.call("#{cond} compares #{a[3]} (#{TypeNames.display(a[1])}) with #{b[3]} (#{TypeNames.display(b[1])}); " \
                    "#{a[3]} is compared with #{expected[ka]}, not #{expected[kb]}")
      end
      if %w[< <= > >=].include?(op) && ka != :int
        report.call("#{cond}: `#{op}` orders integers, and #{a[3]} is #{TypeNames.display(a[1])}; strings and bool are compared with `==` and `!=`")
      end
      widen = ka == :int && [a[1], b[1]].include?(:i32) && [a[1], b[1]].include?(:i64)
      codes = [a, b].map do |o|
        value = wrap([o[0], o[1], o[2]])
        if ka == :string then o[1] == :string ? "#{value}.as_str()" : value
        elsif widen && o[1] == :i32 then "i64::from(#{value})"
        else value
        end
      end
      "#{codes[0]} #{op} #{codes[1]}"
    end

    # The list a loop runs over: [its Rust expression, its type, its name for a message]. A local is one of the
    # render's (or the partial's arguments); `x.field` is a field of the enclosing loop variable `x`.
    def loop_list(where, seg, locals, report)
      pair = locals.fetch(seg["over"])
      return [wrap(pair[1]), pair[1][1], seg["over"]] unless seg["over_field"]

      spelled = "#{seg['over']}.#{seg['over_field']}"
      return [wrap(narrowed[1]), narrowed[1][1], spelled] if (narrowed = locals[spelled])

      type = loop_field_type(where, seg["over"], pair[2], seg["over_field"], report)
      ["#{pair[1][0]}.#{seg['over_field']}", type, spelled]
    end

    # The fields of a loop variable's element, [[name, type]] and the name the element goes by in a message:
    # a record's or a params object's. Nil for a string or an integer, which has none.
    def loop_fields(elem)
      if record?(elem)
        name = opaque_name(elem)
        [CompositeTypes::Opaque.fields(name).map { |f| [f[0], f[1].to_sym] }, name]
      elsif elem.to_s.start_with?("struct:")
        name = elem.to_s.delete_prefix("struct:")
        st = (@structs + @outputs).find { |p| p["name"] == name } or return nil
        [st["fields"].map { |f| [f["name"], field_type(f)] } + st["methods"].to_a.map { |m| [m["name"], field_type(m)] }, name]
      end
    end

    # The Rust for `base.field` of a loop variable whose elements are `elem`: a record method is called.
    def loop_field_code(elem, base, field)
      st = elem.to_s.start_with?("struct:") && (@structs + @outputs).find { |p| p["name"] == elem.to_s.delete_prefix("struct:") }
      st && st["methods"].to_a.any? { |m| m["name"] == field.to_s } ? "#{base}.#{field}()" : "#{base}.#{field}"
    end

    # The type of `var.field` for a loop variable whose elements are `elem`, refused with the field list as
    # body field access is.
    def loop_field_type(where, var, elem, field, report)
      fields, owner = loop_fields(elem)
      if fields.nil?
        report.call("#{where}: `#{var}` is #{TypeNames.display(elem)}, which has no fields; write `{{ #{var} }}` " \
                    "for an element of a list of strings or integers, and `{{ #{var}.field }}` for a record's field")
      end
      found = fields.find { |n, _| n == field.to_s }
      unless found
        near = Suggest.nearest_n(field.to_s, fields.map(&:first))
        hint = near.empty? ? "" : "; did you mean #{near.map { |n| "`#{n}`" }.join(' or ')}?"
        report.call("#{where}: #{owner} has no field `#{field}` (its fields: #{fields.map(&:first).join(', ')})#{hint}")
      end
      found[1]
    end

    # A loop variable's marker: `{{ x }}` for a list of strings or integers, `{{ x.field }}` for a record or a
    # params object, as the [node, [code, type, atomic]] pair html_value writes.
    def loop_marker(view, seg, locals, report)
      where = "#{view.rel}:#{seg['line']}"
      return locals["#{seg['name']}.#{seg['field']}"] if seg["field"] && locals.key?("#{seg['name']}.#{seg['field']}")

      pair = locals.fetch(seg["name"])
      loop_scalar(pair[0], where, seg["name"], pair, seg["field"], report)
    end

    # The value of loop variable `var` (`field` nil) or of `var.field`, as html_value writes it: refused when the
    # element is not the kind this spelling reads, when the field is nil-able (a marker never writes a nil: the
    # body is where a missing value gets its default) and when it is not a string, a number or true/false.
    def loop_scalar(node, where, var, pair, field, report)
      elem = pair[2]
      if field.nil?
        unless LISTS.value?(elem)
          fields, owner = loop_fields(elem)
          shown = fields ? "a #{owner} row; write one of its fields: #{fields.map { |n, _| "{{ #{var}.#{n} }}" }.join(', ')}" : TypeNames.display(elem)
          report.call("#{where}: `#{var}` is #{shown}, which a marker cannot write")
        end
        return [pair[0], pair[1]]
      end
      type = loop_field_type(where, var, elem, field, report)
      if OPT.key?(type)
        report.call("#{where}: `#{var}.#{field}` is optional and may be nil, and a marker never writes a nil; " \
                    "supply a value for it in the body (`|| default`) before the list reaches the view, or make the field required")
      end
      unless %i[string time i32 i64 f64 bool].include?(type)
        report.call("#{where}: `#{var}.#{field}` is #{TypeNames.display(type)}; a marker writes a string, a number or true/false")
      end
      [node, [loop_field_code(elem, pair[1][0], field), type, true]]
    end

    # Inline one `{{ partial :name, ... }}`: read the partial (a compile-time input, like a view), check the
    # call against the names its markers read, resolve each argument's value in the caller's locals, then
    # splice the partial's own pieces into the caller's. `chain` catches a partial that reaches itself
    # directly or through a chain before the recursion can run away.
    def expand_partial(node, caller, seg, locals, chain, dir, folder, report)
      partial = view_file(seg["name"], dir, folder, report)
      where = "#{caller.rel}:#{seg['line']}"
      if chain.include?(partial.rel)
        report.call("#{where}: `{{ partial :#{seg['name']} }}` is a cycle: #{(chain + [partial.rel]).join(' -> ')}; " \
                    "a partial is inlined into its caller, so a partial that reaches itself would never finish expanding")
      end
      if partial.yields
        line = partial.segments.find { |s| s["kind"] == "yield" }["line"]
        report.call("#{where}: #{partial.rel}:#{line} writes `{{ yield }}`, but a partial is inlined into its " \
                    "caller and has no child of its own; `{{ yield }}` belongs only in a layout")
      end
      if (region = partial.region_yields.first)
        report.call("#{where}: #{partial.rel}:#{region['line']} writes `{{ yield :#{region['name']} }}`, but a partial is inlined into its " \
                    "caller and has no regions of its own; `{{ yield :name }}` belongs only in a layout")
      end
      args = seg["args"]
      arg_locals = {}
      args.each { |a| arg_locals[a["name"]] = partial_arg(node, caller, seg, a, locals, report) }
      check_partial_locals(node, where, partial, args.map { |a| a["name"] })
      # An omitted argument the partial's `{% args %}` defaults takes the default literal, in the shapes partial_arg builds.
      (partial.args || []).each do |d|
        next if d["default"].nil? || arg_locals.key?(d["name"])

        arg_locals[d["name"]] = partial_arg(node, caller, seg, { "name" => d["name"], "value" => d["default"] }, locals, report)
      end
      pieces = view_parts(node, partial, arg_locals, nil, chain + [partial.rel], dir, folder, report)
      @flags["profile"] ? profile_partial(pieces, partial) : pieces
    end

    # One partial argument's value, resolved in the caller's scope: a literal is its own Rust value, and a
    # bare name is one of the caller's locals -- the same value a caller marker of that name would write. The
    # partial's markers read only these, so a partial cannot reach any other local of its caller.
    def partial_arg(node, caller, seg, arg, locals, report)
      value = arg["value"]
      case value["kind"]
      when "string" then [node, [AxumDsl.rstr(value["text"]), :str, true]]
      when "int" then [node, [value["text"], :i64, !value["text"].start_with?("-")]]
      when "bool" then [node, [value["text"], :bool, true]]
      else
        spelled = "#{value['text']}.#{value['field']}"
        return locals[spelled] if value["field"] && locals.key?(spelled)

        pair = locals[value["text"]]
        unless pair
          report.call("#{caller.rel}:#{seg['line']}: `{{ partial :#{seg['name']}, #{arg['name']}: #{value['text']} }}` " \
                      "reads a local the render does not pass")
        end

        return pair unless value["var"] || value["field"]

        where = "#{caller.rel}:#{seg['line']}"
        pair = record_pair(where, value["text"], value["field"], pair, report) unless value["var"]
        # A list field of a loop variable (a record's `field :boosts, list(:Boost), from: ...`) is passed on as a list,
        # which the partial may loop over; any other field is a scalar the partial writes.
        if value["field"] && (type = loop_field_type(where, value["text"], pair[2], value["field"], report)) &&
           (LISTS[type] || struct_list?(type))
          return [node, ["#{pair[1][0]}.#{value['field']}", type, false]]
        end

        loop_scalar(node, where, value["text"], pair, value["field"], report)
      end
    end

    # The locals rule for one partial call: the arguments passed are exactly the names the partial's markers
    # read, refused in both directions with the name, as a render's `locals:` is against its view. A partial
    # is a second scope, so this is a rule of the call and not of the render around it.
    def check_partial_locals(node, where, partial, keys)
      wanted = partial.names
      defaulted = (partial.args || []).reject { |a| a["default"].nil? }.map { |a| a["name"] }
      if (missing = wanted - keys - defaulted).any?
        name = missing.first
        at = view_name_line(partial, name)
        given = keys.empty? ? "" : " (this call passes #{keys.join(', ')})"
        bad(node, "#{where}: #{at ? "#{partial.rel}:#{at}" : partial.rel}: `{{ #{name} }}` reads an argument, " \
                  "so the partial call must pass one: `#{name}: ...`#{given}")
      end
      extra = keys - wanted
      return if extra.empty?

      reads = wanted.empty? ? "has no markers, so it takes no arguments" : "reads #{wanted.join(', ')}"
      bad(node, "#{where}: `#{extra.first}` is passed to #{partial.rel} but no marker reads it; #{partial.rel} #{reads}")
    end

    # The line of the segment in `view` that reads `name`, for a refusal that points into the file. A partial
    # segment reads the name as one of its argument values, so it is found there too.
    def view_name_line(view, name)
      seg = Views.flat(view.segments).find { |s| Views.reads(s).include?(name) }
      seg && seg["line"]
    end

  end
end
