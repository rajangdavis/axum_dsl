# frozen_string_literal: true

module AxumDsl
  # Axum route, action, filter, and helper lowering on top of R2rCore::Body.
  class WebBody < R2rCore::Body
    # `params.expect(...)` with no receiver arguments on `params`: Rails' strong-params envelope (apply_expect in the reader).
    def self.expect_call?(v)
      return false unless v.is_a?(Prism::CallNode)

      # `params.require(:user).permit(:name, ...)` is the same envelope, in Rails' older spelling
      if v.name == :permit && v.receiver.is_a?(Prism::CallNode) && v.receiver.name == :require
        v = v.receiver
        args = v.arguments&.arguments
        return false unless args&.size == 1 && args[0].is_a?(Prism::SymbolNode) && v.block.nil?
      else
        return false unless v.name == :expect
      end
      v.receiver.is_a?(Prism::CallNode) && v.receiver.name == :params &&
        v.receiver.receiver.nil? && v.receiver.arguments.nil? && v.receiver.block.nil?
    end
    # `def user_params` (zero parameters, its one statement a `params.expect(...)` or `params.require(:x).permit(...)`):
    # Rails' private strong-params method. Returns that call, or nil for any other def.
    def self.envelope_def_call(d)
      return nil unless d.is_a?(Prism::DefNode) && d.parameters.nil?

      stmts = d.body.is_a?(Prism::StatementsNode) ? d.body.body : []
      stmts.size == 1 && expect_call?(stmts[0]) ? stmts[0] : nil
    end


    attr_reader :preludes
    attr_writer :preludes

    # The layout_locals a controller declares (global + this controller), and the `let` lines an action that reads
    # one needs. A layout local is readable in the action body (a page local is not): the pre-scan finds the reads
    # before lowering, so only the entries the action uses are emitted, once, at the top of the route.
    def layout_context_lets(st, env)
      global = @flags["layout_view_locals"] || {}
      scoped = (@flags["controller_layout_view_locals"] || {})[@controller] || {}
      context = global.merge(scoped)
      return [] if context.empty?

      reads = []
      writes = []
      walk = lambda do |n|
        if n.is_a?(Prism::LocalVariableReadNode) && context.key?(n.name.to_s)
          reads << n.name.to_s
        elsif n.is_a?(Prism::LocalVariableWriteNode) && context.key?(n.name.to_s)
          writes << n.name.to_s
        elsif n.is_a?(Prism::CallNode) && n.receiver.nil? && n.block.nil? && n.opening_loc.nil? &&
              (n.arguments.nil? || n.arguments.arguments.empty?) && context.key?(n.name.to_s)
          # A bare name in an action is a method call to Ruby (no local is assigned here); it is a local read when
          # it names a layout local, which send_expr resolves.
          reads << n.name.to_s
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(st)
      lets = []
      @layout_context_names = {}
      (reads.uniq - writes).each do |name|
        next if env.key?(name.to_sym)

        entry = context[name]
        e, t, = expr(entry["value"], {})
        if %i[never unit nil response].include?(t)
          bad(entry["node"], "layout local `#{name}` must end in a value a view can write, not #{TypeNames.display(t)}")
        end
        env[name.to_sym] = t
        @layout_context_names[name] = true
        @declared << [name.to_sym, entry["node"], "layout local"]
        lets << "let #{name} = #{unparen(e)};"
      end
      lets
    end

    def lower(blk, output = nil)
      @body_line = blk.location.start_line
      names = block_params(blk.parameters)
      env = names.to_h { |n| [n.to_sym, @types.fetch(n)] }
      names.each_with_index do |n, i|
        @declared << [n.to_sym, blk.parameters.parameters.requireds[i], "parameter"]
        note_decl(blk.parameters.parameters.requireds[i].location, n.to_sym, "parameter", env[n.to_sym])
      end
      if @kind == :job && blk.parameters.nil? && !@types.empty?
        @method_names = (@method_names || {}).dup
        @types.each do |aname, atype|
          env[aname.to_sym] = atype
          @method_names[aname] = true
        end
      end
      lower_body(blk.body, env, names, blk, output)
    end

    # A route whose `action:` names a controller def: the def's body is the route body, with the route's preludes and
    # a fresh env. The def takes no parameters; `params[...]` and the request are read the same way.
    def lower_action_def(def_node, output = nil)
      bad(def_node, "an action def takes no parameters; read the request with params[...]") if def_node.parameters
      @body_line = def_node.location.start_line
      st = def_node.body
      bad(def_node, "empty action def") unless st
      st = Prism::StatementsNode.new(st.send(:source), st.node_id, st.location, 0, [st]) unless st.is_a?(Prism::StatementsNode)
      lower_body(st, {}, [], def_node, output)
    end

    def lower_body(st, env, names, node, output)
      @ret = :"struct:#{output}" if output
      @ret = :unit if @kind == :job
      bad(node, "empty body") unless st
      bad(st, "unsupported #{nodename(st)} as body") unless st.is_a?(Prism::StatementsNode)
      first = []
      @provided_names = {}
      @preludes.to_a.each do |name, prelude_node, provides, cond|
        if provides
          e, t, = def_value(prelude_node, name, [], env, context: env)
          if %i[never unit nil response].include?(t)
            bad(prelude_node, "`before :#{name}` provides `#{provides}`, so its def must end in a value, not #{TypeNames.display(t)}")
          end
          first << "let #{provides} = #{unparen(e)};"
          env[provides.to_sym] = t
          @provided_names[provides.to_s] = true
          @declared << [provides.to_sym, prelude_node, "provided by `before :#{name}`"]
        else
          inline = inline_def_stmt(prelude_node, name, [], env, filter: true)
          first.concat(cond ? ["if #{filter_condition(cond, prelude_node, env)} {", *inline, "}"] : inline)
        end
      end
      first += layout_context_lets(st, env)
      lets, e, t, = stmts(st, env)
      lets = first + lets
      e = unparen(e)
      bad(st, "a body cannot end in `raise` or `return`; end it in a string value") if t == :never
      if @guard
        bad(st, "a filter with `#{@guard[0]}:` ends in a plain value (`\"continue\"`) and answers with `return ...`; a body ending in #{TypeNames.display(t)} would answer every request the condition lets in") if t == :response
        e = "#{e}.to_string()" if t == :str
        lets = ["if #{filter_condition(@guard, st, env)} {", *lets, "let _ = #{e};", "}"]
        e = "String::new()"
        t = :string
      end
      if output
        bad(st, "this tool returns #{output}; end the body with result(:#{output}, ...), got #{t}") unless t == @ret
      elsif t == :secret
        bad(st, "a secret cannot be returned; pass it to a binding or rust_fn function and return what that gives back")
      elsif %i[block blocks].include?(t)
        e = "vec![#{e}]" if t == :block
      elsif %i[rcontent rcontents].include?(t)
        e = "vec![#{e}]" if t == :rcontent
      elsif @kind == :job
        bad(st, "a job body cannot return an HTTP response") if t == :response
        e = "#{e}.to_string()" if t == :str
      else
        built = resource_body? ? "text(...) or blob(...)" : "text(...) or image(...)"
        ok = %i[string str unit].include?(t) || (@route && t == :response)
        bad(st, "body must return a string, got #{TypeNames.display(t)}; use .to_s, or end it in a content block such as #{built}") unless ok
        e = "#{e}.to_string()" if t == :str
      end
      reject_unused
      type = if output then "struct:#{output}"
             elsif %i[block blocks].include?(t) then "blocks"
             elsif %i[rcontent rcontents].include?(t) then "rcontents"
             elsif t == :response then "response"
             elsif t == :unit || @kind == :job then "unit"
             else "string"
             end
      body = { "args" => names, "locals" => lets, "expr" => e, "type" => type, "fallible" => @fallible,
               "raises" => raises_ir, "later_raises" => later_raises_ir, "rescued" => rescued_ir, "uses_async" => @uses_async, "async_reason" => @async_reason, "uses_uri" => @used_read_uri,
               "content_type" => @content_type&.to_s, "status" => @status, "headers" => @headers, "etag" => @etag }
      body["fresh_when"] = @fresh_when if @fresh_when
      body["computed_headers"] = @computed_headers unless @computed_headers.empty?
      body["errors"] = true if @errors_used
      body["request"] = @needs.keys.map(&:to_s).sort unless @needs.empty?
      body["currents"] = @currents_read.uniq unless @currents_read.empty?
      body["cookies"] = true if @cookies_written
      body
    end


    # Rust would warn about these, so the DSL refuses them: the compiled code stays warning-free
    # and the DSL file says exactly what the implementation does.
    def reject_unused
      name, node, what = @declared.find { |n, _, w| w == "instance variable" ? !(@ivar_rendered || {})[n] : !@read[n] }
      return unless name

      hint = if what == "instance variable" then "no render in this action reads it as `{{ #{name} }}`; make it a plain local (`#{name.to_s.delete_prefix("@")} = ...`) or remove it"
             elsif what == "local" then "remove it, or use it"
             elsif what.to_s.start_with?("provided by") then "remove `provides:` from the filter, or read it in the action or a later filter"
             elsif @helper then "remove it from the helper's `args:` and its |...| list"
             elsif %i[cable job email].include?(@kind) then "remove it from the |...| list"
             else "remove it from the |...| list (callers still send that field)"
             end
      bad(node, "#{what} `#{name}` is never read; #{hint}")
    end

    def block_params(ps)
      return [] unless ps
      bad(ps, "a route body takes no block parameters; read an input with params[:name]") if @route
      bad(ps, "unsupported #{nodename(ps)} as body parameters") unless ps.is_a?(Prism::BlockParametersNode)
      bad(ps, "block-local variables are not allowed") unless ps.locals.empty?
      pn = ps.parameters
      return [] unless pn
      extra = [pn.optionals, pn.posts, pn.keywords].any? { |x| !x.empty? } || pn.rest || pn.keyword_rest || pn.block
      bad(pn, "only plain required parameters are allowed") if extra
      pn.requireds.each_with_object([]) do |r, acc|
        bad(r, "unsupported #{nodename(r)} as a body parameter") unless r.is_a?(Prism::RequiredParameterNode)
        unless @types.key?(r.name.to_s)
          bad(r, "`#{r.name}` is not a field of the tool's params (fields: #{@types.keys.join(', ')})", word: r.name, from: @types.keys)
        end
        bad(r, "duplicate parameter `#{r.name}`") if acc.include?(r.name.to_s)
        acc << r.name.to_s
      end
    end

    # [let-lines, final expr, type, atomic]; only `name = expr`, a guard clause, `status(...)`,
    # `content_type(...)`, `headers(...)` or `.each { ... }` may precede the last expression.
    def stmts(st, env, want = nil)
      outer = @after.to_a # what follows the enclosing statement, which also follows every statement here
      init = st.body[0...-1]
      double_render!(st.body)
      lets = init.each_with_index.flat_map do |n, i|
        @after = st.body[(i + 1)..] + outer # what follows, so a narrowing guard knows whether the local is read again
        envelope_defs_guard(n, env) + statement(n, env)
      end
      @after = outer
      lets += envelope_defs_guard(st.body.last, env)
      last = expr(st.body.last, env, want: want)
      @after = outer
      [lets, *last]
    end

    # A receiver-less response helper (`head`, `render`, `redirect_to`, `halt`, `json`, ...) written as a statement.
    def response_stmt?(n)
      n.is_a?(Prism::CallNode) && n.receiver.nil? && RESPONSE_HELPERS.include?(n.name)
    end

    # Rails' DoubleRenderError: a route statement that answered the request cannot be followed by another statement.
    def double_render!(body)
      return unless @route && !@in_later

      body.each_cons(2) do |a, b|
        next unless response_stmt?(a)

        bad(b, "`#{a.name}` already answered this request at line #{a.location.start_line}, so this line would never run " \
               "(Rails' DoubleRenderError); write `return #{a.name} ...` or make it the last statement")
      end
    end

    # In a before-filter def, a bare response helper (last statement, or a guard body) stops the chain as in Rails:
    # it compiles as `return <response>`.
    def filter_stop(n, env)
      v = expr(n, env)
      bad(n, "`#{n.name}` does not answer a response here") unless v[1] == :response
      @fallible = true
      "return Ok(#{v[0]})"
    end


    # `@name = expr` in a route body: the value a render hands to its view as `{{ @name }}` (docs/views.md, "Instance
    # variables"). It lowers to the `let name = ...;` a plain local does, so the emitted Rust is the same; what it adds
    # is the contract: assigned once, one writer per request path (a `layout_locals`/`page_locals` entry of the same
    # name is refused), and read by a render of this action (reject_unused).
    def ivar_stmt(n, env)
      sym = n.name
      name = sym.to_s.delete_prefix("@")
      bad(n, "`@#{name}` is a view input of a route; assign it in a route body (a helper or filter returns a value instead)") unless @route && !@helper && @kind == :route
      bad(n, "`@#{name}` is already assigned (no reassignment)") if env.key?(sym)
      bad(n, "`@#{name}` would share its Rust name with the local `#{name}`; rename one of them") if env.key?(name.to_sym)
      bad(n, "`@#{name}` must be snake_case and not a Rust keyword") if !name.match?(SNAKE) || RUST_KW.include?(name)
      vl = ((@flags["layout_view_locals"] || {}).merge((@flags["controller_layout_view_locals"] || {})[@controller] || {}))["#{Views::IVAR_PREFIX}#{name}"] ||
           ((@flags["view_locals"] || {}).merge((@flags["controller_view_locals"] || {})[@controller] || {}))["#{Views::IVAR_PREFIX}#{name}"]
      if vl
        bad(n, "`@#{name}` has two writers on one request path: this action (line #{n.location.start_line}) and the " \
               "`#{vl["kind"]}` entry at line #{vl["node"].location.start_line}; keep one")
      end
      e, t, = kept(n.value, expr(n.value, env))
      env[sym] = t
      @declared << [sym, n, "instance variable"]
      note_decl(n.name_loc, sym, "local", t)
      @flags["graph"]&.declare("ivar:#{@controller}##{@action}.#{name}", at: n, type: TypeNames.display(t))
      ["let #{name} = #{unparen(e)};"]
    end

    # `name = expr` as a statement. The local is declared once and may not be reassigned.
    def let_stmt(n, env)
      return ivar_stmt(n, env) if n.is_a?(Prism::InstanceVariableWriteNode)

      bad(n, "unsupported #{nodename(n)} as a statement (only `name = expr`, a guard clause, `status(...)`, `content_type(...)`, `headers(...)`, a bare `execute`/`query` call or `.each { ... }` before the last expression)#{top_level_hint(n)}") unless n.is_a?(Prism::LocalVariableWriteNode)
      bad(n, "`#{n.name}` is already defined (no reassignment)") if env.key?(n.name)
      bad(n, "local `#{n.name}` would share its Rust name with `@#{n.name}`; rename one of them") if env.key?(:"@#{n.name}")
      # params[:x] compiles to the Rust binding `x`, so a local named `x` hides it from every params[:x] after it
      # (params_read refuses those reads); `x = params[:x]` only rebinds the same value.
      rebind = n.value.is_a?(Prism::CallNode) && n.value.name == :[] && n.value.receiver.is_a?(Prism::CallNode) &&
               n.value.receiver.name == :params && n.value.arguments&.arguments&.first.respond_to?(:unescaped) &&
               n.value.arguments.arguments.first.unescaped == n.name.to_s
      (@param_rebinds ||= {})[n.name.to_s] = true if rebind
      bad(n, "local `#{n.name}` must be snake_case and not a Rust keyword") if !n.name.to_s.match?(SNAKE) || RUST_KW.include?(n.name.to_s)
      return expect_stmt(n, env) if Body.expect_call?(n.value)
      e, t, = kept(n.value, expr(n.value, env))
      env[n.name] = t
      @declared << [n.name, n, "local"]
      note_decl(n.name_loc, n.name, "local", t)
      # A value such as `xs.length` carries its own parens (`(xs.len() as i64)`); rustc warns on them here.
      ["let #{n.name} = #{unparen(e)};"]
    end



    # A non-guard conditional in statement position: an `if`/`unless` with no else whose body is only
    # effectful statements (queries, executes, another conditional or a local assignment). The body is
    # emitted as a Rust block and the route continues after it.
    def conditional_statement?(n)
      return false unless guard_clause?(n)

      st = n.statements
      st.is_a?(Prism::StatementsNode) && !st.body.empty? &&
        st.body.all? do |s|
          bare_query_call?(s) || s.is_a?(Prism::LocalVariableWriteNode) || conditional_statement?(s) || each_call?(s) || def_call?(s) ||
            (s.is_a?(Prism::CallNode) && s.receiver.nil? && (cable_call?(s) || ((s.name == :transaction || s.name == :later) && s.block)))
        end
    end

    def conditional(n, env)
      c = expr(n.predicate, env)
      bad(n.predicate, "condition must be bool, got #{c[1]}") unless c[1] == :bool
      st = n.statements
      bad(n, "a conditional statement needs a body") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      # A local declared in the branch lives in its Rust block only, so it is not visible after the `if`.
      inner = env.dup
      lines = st.body.flat_map { |s| statement(s, inner) }
      test = n.is_a?(Prism::UnlessNode) ? "!#{wrap(c)}" : c[0]
      # A def's opening line ends in a `//` comment: joined on one line it would swallow the rest of the block.
      "if #{test} { #{lines.join(lines.any? { |l| l.include?("// def ") } ? "\n" : ' ')} }"
    end


    # `return value` ends the tool call with that string. It has no value of its own, so like `raise` it
    # fits wherever any type does (`cond ? (return "x") : y`). It returns from the whole tool, even from
    # inside a list block. A body cannot end in `return`: end it in the value itself.
    def return_expr(node, env)
      reject_in_record_method(node) if @record_method
      args = node.arguments ? node.arguments.arguments : []
      # A channel callback that does not answer a value leaves with a bare `return`, as a guard clause does.
      return ["return Ok(())", :never, false] if %i[cable job].include?(@kind) && @ret == :unit && args.empty?

      bad(node, "`return` needs exactly one string value") unless args.size == 1
      v = expr(args[0], env)
      # A route answers with a response: `return halt(404) if note.nil?` leaves with it.
      code = @route && v[1] == :response ? v[0] : coerce(v[0], v[1], @ret)
      code or bad(args[0], "`return` needs a #{@ret == :string ? "string" : @ret} value, got #{v[1]}")
      @fallible = true
      ["return Ok(#{code})", :never, false]
    end

    # A guard clause before the last expression: `return "x" if cond`, `raise "msg" unless cond`, or the
    # block form without an else. Anything else as a statement is refused.
    def guard(node, env)
      other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
      bad(node, "only a guard clause is allowed as a statement: `return x if cond` or `raise \"msg\" if cond` (no else)") if other
      c = expr(node.predicate, env)
      bad(node.predicate, "condition must be bool, got #{c[1]}") unless c[1] == :bool
      st = node.statements
      bad(node, "a guard clause needs a body") unless st.is_a?(Prism::StatementsNode) && st.body.size == 1
      if @in_filter_def && response_stmt?(st.body[0])
        e = filter_stop(st.body[0], env)
        t = :never
      else
        e, t, = expr(st.body[0], env)
      end
      if t != :never
        hint = response_stmt?(st.body[0]) ? "; write `return #{st.body[0].name} ... #{node.is_a?(Prism::IfNode) ? "if" : "unless"} ...` (only a before filter stops the chain with a bare `#{st.body[0].name}`)" : ""
        bad(st.body[0], "a guard clause must end with `return` or `raise`#{hint}")
      end
      plain = narrowing(node.predicate, env)
      # `return x if x.nil? || rest` narrows like the plain test: when the guard does not fire, x is not nil.
      nar = plain || (node.predicate.is_a?(Prism::OrNode) ? or_narrowing(node.predicate.left, env) : nil)
      # `return x if x.nil?` / `raise "m" if x.nil?`: past the guard the local is non-nil, so a later read shadows it.
      if nar && (node.is_a?(Prism::IfNode) == nar[1]) && (@in_each || 0).zero? && reads_local?(@after, nar[0])
        name = nar[0]
        env[name] = OPT.fetch(env.fetch(name))
        narrowed = "let #{rname(name)} = match #{rname(name)} { Some(__v) => __v, None => #{e} };"
        # the plain test is the match itself; with `|| rest` the guard still has to run `rest`, then the match unwraps
        return plain ? narrowed : "if #{c[0]} { #{e}; } #{narrowed}"
      end
      test = node.is_a?(Prism::UnlessNode) ? "!#{wrap(c)}" : c[0]
      "if #{test} { #{e}; }"
    end

    # `x.nil?` or `!x.nil?` on a nil-able local: [name, whether the condition being true means x is nil].

    # obj&.field for a field of an optional nested object. Ruby safe navigation answers nil when the
    # object is nil, so the result is nil-able. The receiver is an owned params field, so as_ref()
    # borrows it and the object can be read again.
    def safe_nav_call(node, env)
      recv = expr(node.receiver, env)
      inner = OPT[recv[1]] or
        bad(node, "`&.` is only for a value that may be nil, but `#{node.receiver.slice}` is always present")
      unless inner.to_s.start_with?("struct:") || record?(inner)
        bad(node, "`&.` is only supported on an optional nested object or record so far, not on #{TypeNames.display(recv[1])}")
      end
      args = node.arguments ? node.arguments.arguments : []
      return upload_store_file_call(node, args, recv, env, optional: true) if node.name == :store_file && inner == :"struct:Upload"
      bad(node, "`&.` on a nested object takes no arguments") unless args.empty?
      name = node.name
      return ["#{wrap(recv)}.is_none()", :bool, true] if name == :nil?

      # A record method of the optional record: it returns an owned value, so the Option is mapped, not cloned.
      if (meth = (@structs + @outputs).find { |p| p["name"] == inner.to_s.delete_prefix("struct:") }&.dig("methods")&.find { |x| x["name"] == name.to_s })
        mt = field_type(meth)
        return ["#{wrap(recv)}.as_ref().and_then(|__o| __o.#{name}())", mt, false] if OPT.key?(mt)

        return ["#{wrap(recv)}.as_ref().map(|__o| __o.#{name}())", OPT_OF.fetch(mt), false]
      end

      t =
        if record?(inner)
          record_field_type(node, opaque_name(inner), name)
        else
          sname = inner.to_s.delete_prefix("struct:")
          st = (@structs + @outputs).find { |p| p["name"] == sname } or bad(node, "unknown params `#{sname}`")
          f = st["fields"].find { |x| x["name"] == name.to_s } or
            bad(node, "#{sname} has no field `#{name}` (it has: #{st["fields"].map { |x| x["name"] }.join(", ")})", word: name, from: st["fields"].map { |x| x["name"] })
          field_type(f)
        end
      copy = %i[i32 i64 f64 bool oi32 oi64 of64 obool].include?(t)
      suffix = copy ? "" : ".clone()"
      if OPT.key?(t)
        ["#{wrap(recv)}.as_ref().and_then(|__o| __o.#{name}.clone())", t, false]
      else
        ["#{wrap(recv)}.as_ref().map(|__o| __o.#{name}#{suffix})", OPT_OF.fetch(t), false]
      end
    end

    # The type a field has inside a body. Lists are lists of strings, integers or floats, a nested object is a
    # struct value (read with `obj.field`), and an optional field is nil-able. A field with a default is
    # always present, so it is not.
    def field_type(f)
      TypeNames.field_symbol(f)
    end

    # obj.name for a nested object field. Strings and lists are cloned so the object can be read again.
    # A field read from an enum column is typed as the enum when `keep_enum:` (send_expr, which `expr` strips again unless the
    # value is the left of a comparison); the other callers read the scalar.
    def struct_field(node, name, recv, keep_enum: false)
      sname = recv[1].to_s.delete_prefix("struct:")
      st = (@structs + @outputs).find { |p| p["name"] == sname } or bad(node, "unknown params `#{sname}`")
      # A record method is read like a field and returns an owned value (its body clones what it reads).
      if (m = st["methods"].to_a.find { |x| x["name"] == name.to_s })
        return ["#{wrap(recv)}.#{name}()", field_type(m), true]
      end
      names = st["fields"].map { |x| x["name"] } + st["methods"].to_a.map { |x| x["name"] }
      # `row.bot?`: the field read from an enum column holding the value (Rails' `administrator?`)
      # The name carries the enum's `prefix:` (`row.involved_in_mentions?`), and a prefixed enum does not answer the bare one.
      if name.to_s.end_with?("?") && (ef = st["fields"].find { |x| !x["optional"] && enum_predicate_value(x, name) })
        value = ef["enum_values"].fetch(enum_predicate_value(ef, name))
        return ["#{wrap(recv)}.#{ef["name"]} == #{value.is_a?(String) ? AxumDsl.rstr(value) : value}", :bool, false]
      end
      f = st["fields"].find { |x| x["name"] == name.to_s } or
        bad(node, "#{sname} has no field `#{name}` (it has: #{names.join(', ')})", word: name, from: names)
      type = field_type(f)
      copy = %i[i32 i64 f64 bool oi32 oi64 of64 obool].include?(type)
      type = CompositeTypes::Enum.symbol(type, name.to_s, f["enum_values"]) if keep_enum && f["enum_values"] && !f["optional"] # `row.role == :bot` (send_expr)
      ["#{wrap(recv)}.#{name}#{copy ? '' : '.clone()'}", type, true]
    end

    # `row.is_a?(Rooms::Open)` (Rails): the record's field read from the `type` column of an inheritance family (relation_queries.rb
    # mark_enum_fields) holds the child's full name. The parent is every row of the table, so `is_a?(Room)` is `true`.
    def is_a_call(node, args, recv)
      sname = recv[1].to_s.delete_prefix("struct:")
      st = (@structs + @outputs).find { |p| p["name"] == sname } or bad(node, "unknown params `#{sname}`")
      bad(node, "`is_a?` takes one model: `row.is_a?(Rooms::Open)`") unless args.size == 1 && [Prism::ConstantReadNode, Prism::ConstantPathNode].include?(args[0].class)
      field = st["fields"].find { |x| x["sti"] && !x["optional"] } or
        bad(node, "#{sname} has no field read from the `type` column of an inheritance family; select :type to ask is_a?")
      family = field["sti"]
      target = args[0].slice
      unless family.include?(target)
        bad(args[0], "`is_a?` takes #{family[0]} or one of its `inherits_from: :#{family[0]}` models (#{family.drop(1).join(', ')}), not #{target}",
            word: target, from: family)
      end
      return ["true", :bool, false] if target == family[0]

      ["#{wrap(recv)}.#{field["name"]} == #{AxumDsl.rstr(target)}", :bool, false]
    end

    # The value an enum predicate name (`bot?`, `involved_in_mentions?`) asks for on a record field, nil when the field answers no such name.
    def enum_predicate_value(field, name)
      values = field["enum_values"] or return nil
      value = name.to_s.chomp("?")
      if (prefix = field["enum_prefix"])
        return nil unless value.start_with?("#{prefix}_")

        value = value.delete_prefix("#{prefix}_")
      end
      value if values.key?(value)
    end

    # A helper body: its parameters have the declared types and its last expression must fit the declared
    # result. `return` and `raise` inside it leave the helper, and the caller sees an error result.
    def lower_helper(blk, names, types, ret, kw_params = nil)
      @body_line = blk.location.start_line
      @ret = ret
      @helper = true
      env = {}
      reqs = blk.parameters&.parameters&.requireds || []
      names.each_with_index do |n, i|
        env[n.to_sym] = types[i]
        @declared << [n.to_sym, reqs[i], "parameter"]
        note_decl(reqs[i].location, n.to_sym, "parameter", types[i])
      end
      (kw_params || []).each do |kname, ktype, knode|
        env[kname.to_sym] = ktype.to_sym
        @declared << [kname.to_sym, knode, "parameter"]
        note_decl(name_span(knode, kname), kname.to_sym, "parameter", ktype.to_sym)
      end
      st = blk.body
      bad(blk, "empty helper body") unless st.is_a?(Prism::StatementsNode)
      lets, e, t, = stmts(st, env)
      bad(st, "a helper cannot end in `raise` or `return`; end it in a value") if t == :never
      code = coerce(unparen(e), t, ret) or bad(st, "the helper returns #{ret} but its body ends in #{t}")
      reject_unused
      { "locals" => lets, "expr" => code, "fallible" => @fallible, "raises" => raises_ir, "uses_async" => @uses_async, "async_reason" => @async_reason }
    end


    # ---- defs: private methods expanded inline ------------------------------------------------------------------
    # A def's statements compile where it is called, in a Rust block of their own: its locals stay inside it, its
    # parameters are bound from the call's arguments first, and a `return` in it (a guard's `head(403)`) answers the
    # request, as a Rails before_action's head halts the action. As a value (`bot = set_bot`) the block's last
    # expression is the def's value; as a statement, or as a controller's filter, it is run for its effect.
    MAX_DEF_DEPTH = 8

    def def_call?(n)
      n.is_a?(Prism::CallNode) && n.receiver.nil? && n.block.nil? && @defs.to_h.key?(n.name.to_s)
    end

    def def_frame(node, name, args, env, context: {})
      d = @defs.fetch(name)
      bad(node, "`#{name}` holds `params.expect(...)`; read a key with `#{name}[:key]`") if Body.envelope_def_call(d)
      stack = (@def_stack ||= [])
      bad(node, "def `#{name}` calls itself (#{(stack + [name]).join(' -> ')}); a def is expanded inline, so it cannot recurse") if stack.include?(name)
      bad(node, "defs nest more than #{MAX_DEF_DEPTH} deep") if stack.size >= MAX_DEF_DEPTH
      params = d.parameters ? d.parameters.requireds.map { |r| r.name.to_s } : []
      unless args.size == params.size
        bad(node, "def `#{name}` takes #{params.size} argument#{params.size == 1 ? '' : 's'} (#{params.join(', ')}), got #{args.size}")
      end
      # A def sees its parameters, params[...] and the request, not the caller's locals (a method, not a block). A
      # controller filter passes the values an earlier filter provided (and the route params) as its context.
      inner = context.dup
      binds = params.zip(args).map do |pname, arg|
        # A local passed to a def is cloned as `a = b` clones it: Ruby does not consume it, so the caller reads it after.
        v = kept(arg, expr(arg, env))
        # A filter-provided value (`room`) parses as a receiverless call but is a bare Rust binding the caller reads after.
        v = ["#{v[0]}.clone()", v[1], true] if v[0].to_s.match?(/\A[a-z_][a-z0-9_]*\z/) && clone_on_move?(v[1])
        inner[pname.to_sym] = v[1]
        @read[pname.to_sym] = true
        "let #{pname} = #{wrap(v)};"
      end
      body = d.body
      bad(d, "def `#{name}` is empty") unless body
      body = Prism::StatementsNode.new(body.send(:source), body.node_id, body.location, 0, [body]) unless body.is_a?(Prism::StatementsNode)
      [d, inner, binds, body]
    end

    def inline_def_stmt(node, name, args, env, filter: false)
      d, inner, binds, body = def_frame(node, name, args, env, context: filter ? env : {})
      reject_unprovided_reads(d, name, body, inner) if filter
      @def_stack << name
      saved_filter_def = @in_filter_def
      @in_filter_def = filter
      begin
        double_render!(body.body)
        lines = body.body.each_with_index.flat_map do |s, i|
          @after = body.body[(i + 1)..]
          if filter && i == body.body.size - 1 && response_stmt?(s)
            ["#{filter_stop(s, inner)};"]
          elsif i == body.body.size - 1 && !statement_form?(s)
            e, t, = expr(s, inner)
            t == :never ? ["#{unparen(e)};"] : ["let _ = #{unparen(e)};"]
          else
            statement(s, inner)
          end
        end
      ensure
        @in_filter_def = saved_filter_def
        @def_stack.pop
        @after = nil
      end
      ["{ // def #{name}#{filter ? ' (before filter)' : ''}, #{(f = AxumDsl.file_of(d)) && f != @path ? f : File.basename(@path.to_s)}:#{d.location.start_line}", *binds, *lines, "}"]
    end

    # A guard-only filter sees the values the filters declared before it provided. One that reads a name another
    # filter of the controller provides, but not to this action (its `only:`/`except:`, or declared after the guard),
    # is refused here, rather than as an unknown call.
    def reject_unprovided_reads(d, fname, body, seen)
      walk = lambda do |n|
        next unless n.is_a?(Prism::Node)

        if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && n.block.nil? && !seen.key?(n.name) &&
           (@controller_provides || {}).key?(n.name.to_s)
          bad(n, "`before :#{fname}` reads `#{n.name}`, which `before :#{@controller_provides[n.name.to_s]}` provides, but not to " \
                 "#{@action ? "the action `#{@action}`" : @tool} here (its `only:`/`except:` skips it, or it is declared after `before :#{fname}`)")
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(body)
    end

    # The Rust condition of a filter's `if:`/`unless:` ([kind, def name or lambda]): a predicate def, or a one-expression lambda,
    # which must be a boolean.
    def filter_condition(cond, node, env)
      kind, what = cond
      if what.is_a?(String)
        bad(node, "`#{kind}: :#{what}` names no def (defs: #{@defs.to_h.keys.join(", ")})", word: what, from: @defs.to_h.keys) unless @defs.to_h.key?(what)
        e, t, = def_value(node, what, [], env, context: env)
      else
        bad(what, "`#{kind}:` takes a lambda of one expression, `-> { request.get? }`") if what.parameters || what.body.nil? || !what.body.is_a?(Prism::StatementsNode) || what.body.body.size != 1
        e, t, = expr(what.body.body.first, env)
      end
      bad(node, "`#{kind}:` must be true or false, got #{TypeNames.display(t)}") unless t == :bool
      kind == :unless ? "!(#{unparen(e)})" : unparen(e)
    end

    def def_value(node, name, args, env, context: {})
      d, inner, binds, body = def_frame(node, name, args, env, context: context)
      @def_stack << name
      begin
        lets, e, t, = stmts(body, inner)
      ensure
        @def_stack.pop
      end
      bad(d, "def `#{name}` is used as a value but ends in `return` or `raise`") if t == :never
      ["{ #{(binds + lets).join("\n")}\n#{unparen(e)} }", t, true]
    end

    # A statement the statement compiler takes as it is: a local, a guard, a loop, a query or cookie call.
    def statement_form?(s)
      s.is_a?(Prism::LocalVariableWriteNode) || s.is_a?(Prism::IfNode) || s.is_a?(Prism::UnlessNode) || each_call?(s) ||
        bare_query_call?(s) || route_stmt?(s) || cookie_stmt?(s) || def_call?(s) ||
        (s.is_a?(Prism::CallNode) && s.receiver.nil? && %i[transaction later].include?(s.name) && s.block)
    end

  end
end
