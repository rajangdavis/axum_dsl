# frozen_string_literal: true

module AxumDsl
  # Database queries, transactions, callbacks, `later` blocks, and record methods for AxumDsl::WebBody.
  class WebBody < R2rCore::Body
    # `later do ... end`: work that runs after the response, as Rails' `perform_later` jobs and thread pools do (a
    # webhook, a push delivery): a spawned tokio task. Its statements are a route body's statements -- locals, queries
    # and transactions, broadcasts, `each` loops, conditional calls -- with no response of their own, so a guard or a
    # response helper is refused. The task owns what it reads: each outer local, params field and request value it
    # names is cloned in first. A failure in it is logged with the block's line; the response has already gone.
    LATER_REQUEST_VALUES = %w[__headers __peer __path __method __currents __body].freeze

    # The params fields a `later` block reads (`params[:x]`), which are the Rust bindings of those names.
    def later_params_read(blk)
      found = []
      walk = lambda do |n|
        next unless n.is_a?(Prism::Node)
        if n.is_a?(Prism::CallNode) && n.name == :[] && n.receiver.is_a?(Prism::CallNode) && n.receiver.name == :params &&
           n.receiver.receiver.nil? && (arg = n.arguments&.arguments&.first).respond_to?(:unescaped)
          found << arg.unescaped if @types.key?(arg.unescaped) && !found.include?(arg.unescaped)
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(blk.body)
      found
    end

    def later_stmt(n, env)
      blk = n.block
      bad(n, "`later` takes no arguments; its block is the work") if n.arguments
      bad(blk.parameters, "a `later` block takes no parameters") if blk.parameters
      bad(n, "`later` runs work after a route answers, so it is for a route body") unless @route && !@helper && @kind == :route
      bad(n, "`later` cannot nest") if @in_later
      st = blk.body
      bad(blk, "empty `later` block") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      st.body.each do |s|
        if guard_clause?(s) && !conditional_statement?(s) || s.is_a?(Prism::ReturnNode)
          bad(s, "a `later` block has no response to return; its work runs after the route answered")
        end
        bad(s, "a `later` block has no response: `#{s.name}` belongs to the route body") if s.is_a?(Prism::CallNode) && s.receiver.nil? && (RESPONSE_HELPERS + %i[status content_type headers etag set_cookie delete_cookie]).include?(s.name)
      end
      inner_env = env.dup
      @in_later = true
      outer_raises = @raises
      @raises = {}
      begin
        lines = st.body.flat_map do |s|
          if bare_query_call?(s) || job_or_mailer_call?(s) || (s.is_a?(Prism::CallNode) && s.receiver.nil? && (cable_call?(s) || s.name == :transaction)) ||
             s.is_a?(Prism::LocalVariableWriteNode) || each_call?(s) || conditional_statement?(s) || route_stmt?(s) || cookie_stmt?(s)
            statement(s, inner_env)
          else
            e, = expr(s, inner_env)
            ["let _ = #{unparen(e)};"]
          end
        end
      ensure
        @in_later = false
        # What a `later` block raises is logged, not answered: kept apart from the request's own.
        @raises.each_key { |kind| ((@later_raises[kind] ||= []) << "later (line #{n.location.start_line})").uniq! }
        @raises = outer_raises
      end
      code = lines.join(" ")
      outer = transaction_captures(blk, env).map { |v| rname(v) }
      fields = later_params_read(blk) - outer
      # The request values the compiled statements name, as whole tokens (a view's markup holds `message__body`).
      request = LATER_REQUEST_VALUES.select { |v| code.match?(/(?<![A-Za-z0-9_])#{Regexp.escape(v)}(?![A-Za-z0-9_])/) }
      clones = (outer + fields + request).uniq.map { |v| "let #{v} = #{v}.clone();" }.join(" ")
      @uses_async = true
      @async_reason ||= "runs a `later` block (line #{n.location.start_line})"
      line = n.location.start_line
      ["{ #{clones} ::tokio::spawn(async move { let __later: Result<(), AppError> = async move { #{code} Ok(()) }.await; " \
       "if let Err(__e) = __later { eprintln!(\"later (line #{line}): {__e}\"); } }); }"]
    end

    # A bare `execute`/`query` call in statement position: run it for its effect and drop its value. It
    # declares no local, so nothing can be left unread; the call itself still refuses where it may not run.
    def inline_relation_for(node)
      node.is_a?(Prism::CallNode) && @flags["inline_relations"]&.[](node)
    end

    def inline_relation_call(node, env)
      info = inline_relation_for(node)
      query_call(node, [], env, lookup: statement_named(info[:name]), bang: info[:bang], given_args: info[:args])
    end

    def bare_query_call?(node)
      return true if inline_relation_for(node)

      node.is_a?(Prism::CallNode) && node.receiver.nil? && (statement_named(node.name) || %i[attach purge].include?(node.name))
    end

    def query_stmt(node, env)
      e, = expr(node, env)
      ["#{unparen(e)};"]
    end


    # a UNIQUE or PRIMARY KEY index is RecordNotUnique (Db::Unique reads that from the migrations).
    def statement_raises!(query, source)
      raises!(:record_not_unique, source) if Db::Unique.risk?(query, @flags["migration_sql"])
      raises!(:record_invalid, source) if query["validate_password"]
      if query["restrict_checks"]
        modes = query["restrict_checks"].map { |c| (c["mode"] || c[:mode]).to_s }
        raises!(:record_invalid, source) if modes.include?("restrict_with_error")
        raises!(:runtime, source) if modes.include?("restrict_with_exception")
      end
      raises!(:other, source)
    end

    def statements_raise!(names, source)
      names.each { |name| statement_raises!(@flags["queries"].fetch(name), source) }
    end

    def raises_ir = kinds_ir(@raises)
    def later_raises_ir = kinds_ir(@later_raises)

    def kinds_ir(raises) = RAISE_KINDS.each_with_object({}) { |(kind, name), out| out[name] = raises[kind] if raises.key?(kind) }


    # A record method (docs/database.md, "Record methods"): a `def` in a `record` block, compiled to `fn name(&self)`
    # of the row. It reads the row's columns and the record's other methods by bare name, which are bound as locals
    # first (`let name = self.name.clone();`, one for each name the body reads); the rest is the body language of a
    # helper. It is pure: reject_in_record_method refuses whatever reads or changes anything outside the row.
    RECORD_METHOD_TYPES = { str: :string, string: :string, int: :i64, i64: :i64, f64: :f64, bool: :bool,
                            ostr: :ostr, oi64: :oi64, of64: :of64, obool: :obool }.freeze

    # The names (of `names`) that `node`'s body reads bare, in the order they first appear.
    def self.bare_reads(node, names)
      found = []
      walk = lambda do |n|
        next unless n.is_a?(Prism::Node)

        if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && n.block.nil? && names.include?(n.name.to_s) && !found.include?(n.name.to_s)
          found << n.name.to_s
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(node.body)
      found
    end

    # `siblings` is the other methods this one reads, name => type (compiled first, by the reader).
    def lower_record_method(node, rec, siblings, helper_names)
      mname = node.name.to_s
      @record_method = "record method `#{mname}` of #{rec['name']}"
      @record_helper_names = helper_names
      @body_line = node.location.start_line
      @helper = true
      @ret = :string
      env = rec["fields"].reject { |f| f["from"] }.to_h { |f| [f["name"].to_sym, field_type(f)] }
      siblings.each { |n, t| env[n.to_sym] = t }
      @method_names = env.keys.to_h { |k| [k.to_s, true] }
      body = node.body
      body = Prism::StatementsNode.new(body.send(:source), body.node_id, body.location, 0, [body]) unless body.is_a?(Prism::StatementsNode)
      lets, e, t, = stmts(body, env)
      type = RECORD_METHOD_TYPES[t] or
        bad(body, "#{@record_method} ends in #{TypeNames.display(t)}, and a record method returns a string, an integer, a number or a bool (or one of them nil-able); end it in one of those")
      code = coerce(unparen(e), t, type) or bad(body, "#{@record_method} ends in #{TypeNames.display(t)}, which does not fit its result")
      reject_unused
      binds = Body.bare_reads(node, @method_names.keys).map do |n|
        copy = siblings.key?(n) || %i[i32 i64 f64 bool oi32 oi64 of64 obool].include?(env[n.to_sym])
        "let #{n} = self.#{n}#{siblings.key?(n) ? '()' : (copy ? '' : '.clone()')};"
      end
      m = { "name" => mname, "type" => (OPT[type] || type).to_s, "locals" => binds + lets, "expr" => code }
      m["optional"] = true if OPT.key?(type)
      m
    end

    # What a record method may not use: it runs wherever a field is read (a view, a body), so it cannot query, read
    # the session, a setting or the request, call a helper or a binding, or answer or leave the request.
    def reject_in_record_method(n)
      what =
        if n.is_a?(Prism::ReturnNode) then "`return`"
        elsif inline_relation_for(n) then "a relation query (`#{n.slice}`)"
        elsif n.is_a?(Prism::CallNode) && n.receiver.is_a?(Prism::ConstantReadNode) then "a binding or Rust call (`#{n.receiver.name}.#{n.name}`)"
        elsif n.is_a?(Prism::CallNode) && n.receiver.nil?
          nm = n.name.to_s
          if statement_named(nm) then "a statement call (`#{nm}`)"
          elsif @record_helper_names.to_a.include?(nm) then "a helper (`#{nm}`)"
          elsif n.name == :current || (@flags["current_readers"] || {}).key?(nm) then "`current`"
          elsif (@flags["path_helpers"] || {}).key?(nm) then "a path helper (`#{nm}`)"
          elsif REQUEST_VALUES.include?(n.name) then "`#{nm}`, which reads the request"
          elsif (RESPONSE_HELPERS + %i[params errors setting rust raise render respond transaction later cookie set_cookie delete_cookie status content_type headers etag broadcast broadcast_to broadcast_turbo]).include?(n.name) then "`#{nm}`"
          end
        end
      return unless what

      bad(n, "#{@record_method} cannot use #{what}: a record method is pure, it reads the row's fields and calls the record's other methods, so that it can run in a view")
    end


    # recent_notes(limit: 20): a call of a declared `query` or `execute` (docs/database.md). Keyword arguments
    # only, every declared argument given once and none extra, each fitting its scalar type. It awaits the
    # statement and propagates a failure the way `raise` does (the `error` filter, or a plain 500), so the body
    # is async and can fail. A route or a filter body may call one; a helper or a binding body may not, for the
    # reason `setting(:x)` is not there either: those bodies compute a value, they do not answer a request.
    # The `error` filter may not: it answers a request that already failed, in a function that cannot await.
    #
    # `name!(...)` is Rails' `find_by!` / `find`: the same call on a statement that returns a nilable row, but the row
    # itself, and a nil raises ActiveRecord::RecordNotFound (answered by a `rescue_from`, else Rails' default 404).
    def query_call(node, args, env, lookup: nil, skip: nil, positional: false, bang: false, given_args: nil)
      q = lookup || statement_named(node.name) or bad(node, "no statement `#{node.name}`")
      bang ||= !lookup && node.name.to_s.end_with?("!") # a finder (`Room.find`, `Room.find_by!`) passes `bang:` with its lookup
      what = "#{q['kind']} `#{q['name']}`"
      callbacks = @flags.dig("callbacks", q["name"])
      if callbacks && !(@callback_sites&.key?(node))
        bad(node, "#{what} has callbacks (#{callbacks.map { |c| "#{c['kind']} :#{c['name']}" }.join(", ")}) that run at the end of the `transaction` it is called in, so it is a top-level statement of a " \
                  "`transaction` block and not its final expression: `id = #{q['name']}(...)` (not in a conditional, and not outside a `transaction`)")
      end
      extras = callbacks ? callbacks.flat_map { |c| c["args"].values.filter_map { |src| src[1] if src[0] == "extra" } }.uniq : []
      if bang
        bad(node, "`#{node.name}` raises RecordNotFound when #{what} finds no row, but #{what} returns #{q['rtype']}, which is never nil; call `#{q['name']}`") unless OPT.key?(q["rtype"].to_sym)
        bad(node, "`#{node.name}` cannot run inside a `transaction` or a law; call `#{q['name']}` and answer a nil yourself") if @in_transaction || @tool.to_s.start_with?("law `")
      end
      law = @tool.to_s.start_with?("law `")
      bad(node, "#{what} writes to the database; a law may call `query` statements only (it runs against the service's own database, which every law shares)") if law && q["kind"] != "query"
      bad(node, "#{what} runs in a route, a filter or a `current` body, not in a helper or a binding") unless @route || law || %i[current cable job].include?(@kind)
      bad(node, "#{what} cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      shape = "#{q['name']}(#{q['args'].map { |n, _| "#{n}: ..." }.join(', ')})"
      # A destroy with dependents is several DELETEs that stand or fall together, so only a transaction may run it.
      if q["sqls"] && !@in_transaction
        bad(node, "#{what} destroys a row and what depends on it with #{q['sqls'].size} statements that must run as one unit, so it is called inside a transaction: " \
                  "`transaction do #{shape} end` (the notice N-DESTROY at its declaration lists the statements)")
      end
      names = q["args"].map(&:first)
      if given_args
        given = given_args
      else
        kwn = positional ? nil : (args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0] : nil)
        bad(node, "#{what} takes keyword arguments only; write `#{shape}`") unless positional || args.empty? || kwn
        given = {}
        if positional # a class predicate: `Ban.banned?(ip)`, the arguments in the order of the def's parameters
          unless args.size == names.size && args.none? { |a| a.is_a?(Prism::KeywordHashNode) || a.is_a?(Prism::SplatNode) }
            bad(node, "`#{node.receiver.slice}.#{node.name}` takes #{names.size} argument#{names.size == 1 ? "" : "s"} (#{names.join(", ")}), got #{args.size}")
          end
          names.zip(args) { |n, a| given[n] = a }
        end
        (kwn ? kwn.elements : []).each do |el|
          bad(el, "#{what}: arguments are written `name: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          key = el.key.unescaped
          next if key == skip # authenticate_call lowers this one itself
          if extras.include?(key) # a keyword a callback takes (docs/database.md, "Callbacks"); callback_lines reads it
            bad(el, "duplicate `#{key}:`") if given.key?(key)
            given[key] = el.value
            next
          end
          bad(el, "#{what} has no argument `#{key}:`#{names.empty? ? ' (it takes none)' : " (it takes: #{names.join(', ')})"}", word: key, from: names) unless names.include?(key)
          bad(el, "duplicate `#{key}:`") if given.key?(key)
          given[key] = el.value
        end
      end
      parts = q["args"].map do |aname, atype|
        arg = given[aname]
        if arg.nil? && q.dig("current_defaults", aname)
          next helper_arg(node, current_default_arg(node, q["current_defaults"][aname], what, aname), atype.to_sym, q["name"], aname, what)
        end
        arg or bad(node, "#{what} is missing its argument `#{aname}:`; write `#{shape}`")
        en = q.dig("enum_args", aname)
        r = transaction_arg_value(arg, env, what, aname, want: en && CompositeTypes::Enum.symbol(atype.to_sym, en["column"], en["values"]))
        helper_arg(arg, r, atype.to_sym, q["name"], aname, what)
      end
      hashed = q["hashed_args"].to_a # has_secure_password: bcrypt before the bind (docs/database.md, "Models")
      (@flags["used_queries"] ||= {})[q["name"]] = true
      statement_raises!(q, what)
      if @in_transaction
        (@flags["queries_in_tx"] ||= {})[q["name"]] = true
        unless hashed.empty?
          (@flags["builtins"] ||= {})["bcrypt_digest"] = true
          blank = q["validate_password"] ? AxumDsl.rstr(Db.blank_message(q["validate_password"])) : nil
          parts = parts.each_with_index.map { |p, i| hashed.include?(names[i]) ? "axum_dsl_bcrypt_digest(&(#{p}), #{blank ? "Some(#{blank})" : "None"})?" : p }
        end
        call = parts.empty? ? "#{Db.on_name(q)}(__tx)" : "#{Db.on_name(q)}(__tx, #{parts.join(', ')})"
        suffix = @flags["database_adapter"] == "mysql" ? ".await?" : "?"
        return ["#{call}#{suffix}", q["rtype"].to_sym, true]
      end

      (@flags["queries_outside"] ||= {})[q["name"]] = true
      (@flags["builtins"] ||= {})["bcrypt_hash"] = true unless hashed.empty?
      if law # a law is synchronous: it runs the pooled statement on the laws' runtime, after the service's own startup
        @flags["route_laws"] = true
        return ["{ axum_dsl_law_started(); law_runtime().block_on(#{Db.fn_name(q)}(#{parts.join(', ')}))? }", q["rtype"].to_sym, true]
      end

      @uses_async = true
      @async_reason ||= "calls #{what} (line #{node.location.start_line})"
      row = try_op("#{Db.fn_name(q)}(#{parts.join(', ')}).await")
      return [row, q["rtype"].to_sym, true] unless bang

      raises!(:record_not_found, "#{node.name} (line #{node.location.start_line})")
      [try_op("(#{row}).ok_or(AppError::RecordNotFound { query: #{AxumDsl.rstr(q['name'])} })"), OPT.fetch(q["rtype"].to_sym), true]
    end

    # `belongs_to :creator, default: -> { current(:user) }` (docs/database.md, "Callbacks"): a call that leaves `creator_id:` out reads it
    # from the current's id. The current must read non-nil here, and a `transaction` cannot read it (the read is async and fallible).
    def current_default_arg(node, name, what, aname)
      why = "#{what}: `#{aname}:` is left out, so it defaults to `current(:#{name}).id` (the model's `belongs_to default:`)"
      request_only!(node, why)
      bad(node, "#{why}; compute it before the `transaction` block (`#{aname} = current(:#{name}).id`) and pass `#{aname}: #{aname}`") if @in_transaction
      bad(node, "#{why}, but no current `#{name}` is declared") unless @flags["currents"]&.key?(name)
      read = current_read(node, name)
      unless read[1].to_s.start_with?("struct:")
        bad(node, "#{why}, but `current(:#{name})` can be nil here: declare it `required: :<filter>` (the `before` filter that stops the request when it is nil) " \
                  "and do not skip that filter, or `missing: \"message\"`; or pass `#{aname}:`")
      end
      struct_field(node, "id", read)
    end

    # authenticate_user_by(email_address: e, password: p) (`has_secure_password lookup: :by_email`, docs/database.md "Secure passwords"): runs the
    # lookup query and exactly one bcrypt verify, against a dummy digest when no row is found (the time does not tell whether the row exists, as
    # Rails' authenticate_by). The row (a Record?) or nil.
    DUMMY_BCRYPT_DIGEST = "$2a$12$FiKmSp4UhLvSB4Sd/ZUjQunyKP6.NjDRHdr5LnKUVk.BUn4Mq12WS"
    def authenticate_call(node, args, env)
      sl = @flags["secure_lookups"].fetch(node.name.to_s)
      q = statement_named(sl["lookup"])
      attr = sl["attribute"]
      what = "#{node.name}"
      bad(node, "`#{what}` cannot run inside a `transaction` or a law; call it before the transaction") if @in_transaction || @tool.to_s.start_with?("law `")
      names = q["args"].map(&:first)
      shape = "#{what}(#{(names + [attr]).map { |n| "#{n}: ..." }.join(', ')})"
      kwn = args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0] : nil
      bad(node, "`#{what}` takes keyword arguments only; write `#{shape}`") unless kwn
      kwn.elements.each do |el|
        bad(el, "`#{what}`: arguments are written `name: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped
        bad(el, "`#{what}` has no argument `#{key}:` (it takes: #{(names + [attr]).join(', ')})", word: key, from: names + [attr]) unless (names + [attr]).include?(key)
      end
      pw = kwn.elements.find { |el| el.key.unescaped == attr } or bad(node, "`#{what}` is missing its argument `#{attr}:`; write `#{shape}`")
      plain = expr(pw.value, env)
      bad(pw, "`#{what}`: `#{attr}:` is a string, got #{TypeNames.display(plain[1])}") unless %i[str string].include?(plain[1])
      plain_code = plain[1] == :str ? "#{plain[0]}.to_string()" : "#{wrap(plain)}.clone()"
      row = query_call(node, args, env, lookup: q, skip: attr)
      (@flags["builtins"] ||= {})["bcrypt_verify"] = true
      code = "{ let __row = #{row[0]}; let __digest = match &__row { Some(r) => r.#{sl['digest']}.clone(), None => #{AxumDsl.rstr(DUMMY_BCRYPT_DIGEST)}.to_string() }; " \
             "if axum_dsl_bcrypt_verify(#{plain_code}, __digest).await { __row } else { None } }"
      [code, q["rtype"].to_sym, true]
    end

    # The declared `query`/`execute` a call name stands for: `name`, or `name!` (the raising form of a query that returns a nilable row).
    def statement_named(name) = @flags.dig("queries", name.to_s.delete_suffix("!"))

    # `transaction do ... end`: one pooled connection, one SQLite transaction, and a value. A body with a
    # database writes it wherever a statement call may run. Inside the block only a `query`/`execute` call
    # may stand: `name = statement(...)` declares a local, a bare call runs for its effect, and the final
    # expression (a statement call or a local) is the block's value. The calls use their sync `_on` cores
    # on the transaction's connection, and a database error (the `?` on each call) drops the transaction,
    # which rolls back; success commits before the value comes back.

    def transaction_expr(node, args, env)
      bad(node, "`transaction` takes no arguments; its block is the work") unless args.empty?
      bad(node, "`transaction` is a body form: write `transaction do ... end`") unless node.block
      bad(node, "a `transaction` cannot nest: the outer transaction already holds the connection; do the work in one block") if @in_transaction
      bad(node, "`transaction` needs a database; add `database :sqlite, path: \"app.sqlite3\"` (see docs/database.md)") unless @flags["database"]
      bad(node, "`transaction` runs in a route, a filter or a `current` body, not in a helper or a binding") unless @route || %i[current job].include?(@kind)
      bad(node, "`transaction` cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      blk = node.block
      bad(blk.parameters, "a `transaction` block takes no parameters") if blk.parameters
      st = blk.body
      bad(blk, "empty `transaction` block; end it in a value") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      @flags["transactions"] = true # the crate gets db_tx only when a body opens one
      body_env = env.dup
      outer = @in_transaction
      @in_transaction = true
      begin
        sites = callback_sites(st.body[0...-1])
        lets = st.body[0...-1].map { |n| transaction_statement(n, body_env) }
        lets.concat(sites.flat_map { |call, local| callback_lines(call, local, body_env) })
        final, type = transaction_final(st.body.last, body_env)
      ensure
        @in_transaction = outer
      end
      raises!(:other, "transaction (line #{node.location.start_line})")
      @uses_async = true
      @async_reason ||= "opens a `transaction` (line #{node.location.start_line})"
      # The closure is `move` (db_tx runs it on the connection's thread), so it takes each outer local it reads; a
      # clone per local keeps the body's own binding readable after the block (a session token both stored here
      # and set as a cookie afterwards).
      # A string literal local (:str, a `&'static str`) is Copy: the closure takes a copy, and a clone would be a no-op.
      captured = transaction_captures(blk, env).reject { |name| %i[str i64 i32 f64 bool int].include?(env[name]) }
      clones = captured.map { |name| "let #{rname(name)} = #{rname(name)}.clone();" }.join(" ")
      tx_body =
        if @flags["database_adapter"] == "mysql"
          "db_tx(\"transaction\", move |__tx: &mut DbTxConn| Box::pin(async move { #{lets.join(' ')} Ok(#{final}) })).await"
        else
          "db_tx(\"transaction\", move |__tx| { #{lets.join(' ')} Ok(#{final}) }).await"
        end
      tx = try_op(tx_body)
      ["{ #{clones}#{clones.empty? ? '' : ' '}let __out = #{tx}; __out }", type, true]
    end

    # The statements of a `transaction` block that call an insert with callbacks (`id = create_message(...)`, or bare), registered so
    # query_call lets them stand: [call, the local it is assigned to or nil].
    def callback_sites(stmts)
      @callback_sites ||= {}.compare_by_identity
      stmts.filter_map do |n|
        local = n.is_a?(Prism::LocalVariableWriteNode) ? n.name : nil
        call = local ? n.value : n
        next unless call.is_a?(Prism::CallNode) && call.receiver.nil? && transaction_call?(call) && (q = statement_named(call.name)) && @flags.dig("callbacks", q["name"])

        @callback_sites[call] = true
        [call, local]
      end
    end

    # The calls of the callbacks of an insert (reader check_callbacks decided how each argument is bound), made at the end of its
    # `transaction`, before the final expression, in declaration order.
    def callback_lines(call, local, env)
      q = statement_named(call.name)
      kwn = call.arguments&.arguments&.last
      given = kwn.is_a?(Prism::KeywordHashNode) ? kwn.elements.to_h { |el| [el.key.unescaped, el.value] } : {}
      @flags.dig("callbacks", q["name"]).map do |cb|
        cq = @flags["queries"].fetch(cb["name"])
        what = "#{cb["kind"]} `#{cb["name"]}` of `#{q["name"]}`"
        parts = cq["args"].map do |aname, atype|
          src = cb["args"].fetch(aname.to_s)
          if src[0] == "id"
            bad(call, "#{what} takes the new row's id as `#{aname}`, so the call is assigned to a local: `id = #{q["name"]}(...)`") unless local
            @read[local] = true
            next rname(local)
          end
          arg = given[src[1]] or bad(call, "#{what} takes `#{src[1]}:`; give it on the call: `#{q["name"]}(..., #{src[1]}: ...)`")
          helper_arg(arg, transaction_arg_value(arg, env, what, aname), atype.to_sym, cq["name"], aname, what)
        end
        (@flags["used_queries"] ||= {})[cq["name"]] = true
        (@flags["queries_in_tx"] ||= {})[cq["name"]] = true
        statement_raises!(cq, what)
        suffix = @flags["database_adapter"] == "mysql" ? ".await?" : "?"
        "#{Db.on_name(cq)}(__tx#{parts.empty? ? "" : ", #{parts.join(", ")}"})#{suffix};"
      end
    end

    # The outer locals a `transaction` block reads, in first-read order.
    def transaction_captures(blk, env)
      found = []
      walk = lambda do |n|
        next unless n.is_a?(Prism::Node)
        found << n.name if var_read?(n) && env.key?(n.name) && !found.include?(n.name)
        # a value a filter provided is a `let` of the route like a local, so the closure takes it too
        if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && n.block.nil? && n.opening_loc.nil? &&
           (@provided_names || {}).key?(n.name.to_s) && env.key?(n.name) && !found.include?(n.name)
          found << n.name
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(blk.body)
      found
    end

    # One statement before the final expression of a `transaction` block: `name = query/execute call`, or a
    # bare call. Everything else is refused here rather than lowering to Rust that has no rollback.
    def transaction_statement(n, env)
      return [transaction_conditional(n, env)] if conditional_statement?(n)

      refusal = transaction_refusal(n)
      bad(n, refusal) if refusal
      if n.is_a?(Prism::LocalVariableWriteNode)
        if (refusal = transaction_refusal(n.value))
          bad(n.value, refusal)
        end
        bad(n.value, transaction_non_sql(n.value, "be assigned")) unless transaction_call?(n.value)
        return let_stmt(n, env)
      end
      return query_stmt(n, env) if transaction_call?(n)

      bad(n, transaction_non_sql(n, "stand"))
    end



    # A conditional statement inside a transaction: its body must be transaction statements (sync
    # query/execute calls on the transaction connection), not the async pooled calls a route uses.
    def transaction_conditional(n, env)
      c = expr(n.predicate, env)
      bad(n.predicate, "condition must be bool, got #{c[1]}") unless c[1] == :bool
      st = n.statements
      bad(n, "a conditional statement needs a body") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      lines = st.body.flat_map { |s| transaction_statement(s, env) }
      test = n.is_a?(Prism::UnlessNode) ? "!#{wrap(c)}" : c[0]
      "if #{test} { #{lines.join(' ')} }"
    end

    # The final expression of a `transaction` block: a statement call, or a local (the block's value).
    def transaction_final(n, env)
      refusal = transaction_refusal(n)
      bad(n, refusal) if refusal
      if var_read?(n)
        @read[n.name] = true
        return [rname(n.name), env.fetch(n.name) { bad(n, "undefined local `#{n.name}`") }]
      end
      return expr(n, env)[0..1] if transaction_call?(n)

      bad(n, transaction_non_sql(n, "end"))
    end

    # A bare call of a declared query or execute: the only call a transaction block may hold.
    def transaction_call?(n)
      return true if inline_relation_for(n) && n.block.nil?

      n.is_a?(Prism::CallNode) && n.receiver.nil? && n.block.nil? && bare_query_call?(n)
    end

    # What makes a node illegal inside a transaction block, if anything: the control flow that would skip the
    # rollback and the work that is not SQL. Nil when the node is one of the forms allowed there.
    def transaction_refusal(n)
      case n
      when Prism::ReturnNode
        "`return` inside a `transaction` block would bypass the rollback; end the block in a value instead, and keep non-SQL work out of a retried/rolled-back unit"
      when Prism::IfNode, Prism::UnlessNode
        "a guard clause cannot stand inside a `transaction` block: a `return` inside would bypass the rollback, and non-SQL work does not belong in a retried/rolled-back unit"
      when Prism::CallNode
        if n.receiver.nil? && n.name == :raise
          "`raise` inside a `transaction` block is non-SQL work: a `return` inside would bypass the rollback, and non-SQL work does not belong in a retried/rolled-back unit"
        elsif n.receiver.nil? && n.name == :transaction && n.block
          "a `transaction` cannot nest: the outer transaction already holds the connection; do the work in one block"
        end
      end
    end

    def transaction_non_sql(n, verb)
      what = n.is_a?(Prism::CallNode) ? "`#{n.name}`" : nodename(n)
      "#{what} cannot #{verb} inside a `transaction` block: only a `query`/`execute` call may run there; " \
        "a `return` inside would bypass the rollback, and non-SQL work does not belong in a retried/rolled-back unit"
    end

    # What is wrong with a statement argument inside a `transaction` block: the value is lowered inside the
    # block's `move` closure, after BEGIN, so it may only read what already exists. Nil when the node is one
    # of the allowed forms -- a literal, a local, `params[:field]`, a field read, a list/hash literal or an
    # interpolation of those -- otherwise a phrase for transaction_arg_message.
    def transaction_arg_refusal(n, want = nil)
      case n
      when Prism::IntegerNode, Prism::FloatNode, Prism::StringNode,
           Prism::TrueNode, Prism::FalseNode, Prism::NilNode, Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode
        nil
      when Prism::SymbolNode
        # an enum symbol is a literal once enum_symbol lowers it; anywhere else it is no value
        CompositeTypes::Enum.symbol?(want) ? nil : "is a #{nodename(n)}, not a value computed from what is already in scope"
      when Prism::ParenthesesNode
        st = n.body
        return "is a grouping, not a value" unless st.is_a?(Prism::StatementsNode) && st.body.size == 1

        transaction_arg_refusal(st.body[0], want)
      when Prism::ArrayNode
        n.elements.each do |e|
          r = transaction_arg_refusal(e)
          return r if r
        end
        nil
      when Prism::HashNode
        n.elements.each do |el|
          return "uses a splat, not a hash literal" unless el.is_a?(Prism::AssocNode)
          return "uses a computed hash key" unless el.key.is_a?(Prism::SymbolNode) || el.key.is_a?(Prism::StringNode)

          r = transaction_arg_refusal(el.value)
          return r if r
        end
        nil
      when Prism::InterpolatedStringNode
        n.parts.each do |part|
          next if part.is_a?(Prism::StringNode)
          return "interpolates #{nodename(part)}, not a value" unless part.is_a?(Prism::EmbeddedStatementsNode)

          st = part.statements
          return "interpolates more than one value" unless st && st.body.size == 1

          r = transaction_arg_refusal(st.body[0])
          return r if r
        end
        nil
      when Prism::CallNode
        transaction_arg_call_refusal(n)
      else
        "is a #{nodename(n)}, not a value computed from what is already in scope"
      end
    end

    # A call in a transaction statement's argument: `params[:field]` and a field read (`x.id`, `x.id.to_s`)
    # read values the block was given; every other call either runs code after BEGIN or can fail where the
    # closure cannot propagate it.
    def transaction_arg_call_refusal(n)
      name = n.name
      args = n.arguments ? n.arguments.arguments : []
      if n.receiver.nil?
        # A value a filter provided is already computed before the action runs: reading it is not a call.
        return nil if args.empty? && !n.block && n.opening_loc.nil? && (@provided_names || {}).key?(name.to_s)
        return "calls helper `#{name}`" if @helpers.key?(name.to_s)
        return "calls `rust(...)`" if name == :rust
        return "calls statement `#{name}`" if statement_named(name)
        return "reads `current(...)`" if name == :current
        return "reads `file_text(...)`" if name == :file_text
        return "calls `raise`" if name == :raise

        return "calls `#{n.slice}`"
      end
      pr = n.receiver
      if name == :[] && args.size == 1 && [Prism::SymbolNode, Prism::StringNode].any? { |k| args[0].is_a?(k) } &&
         pr.is_a?(Prism::CallNode) && pr.name == :params && pr.receiver.nil? && pr.arguments.nil? && pr.block.nil?
        return nil
      end
      return "calls `#{n.slice}`, a constant's method" if pr.is_a?(Prism::ConstantReadNode) || pr.is_a?(Prism::ConstantPathNode)
      return "calls `#{n.slice}`, a call with a block" if n.block
      if (ARITH + ORDER + EQ).include?(name) && args.size == 1
        r = transaction_arg_refusal(pr)
        return r if r

        return transaction_arg_refusal(args[0])
      end
      return "calls `#{n.slice}`, a call with arguments" unless args.empty?

      transaction_arg_refusal(pr)
    end

    # `what` names the statement, `aname` the argument. The message names the fix: the value is computed in
    # the closure, where a fallible call's `?` cannot become the closure's `rusqlite::Result` and non-SQL
    # work would run after BEGIN, so compute it before the block and pass the local.
    def transaction_arg_message(what, aname, reason)
      "#{what}: argument `#{aname}` #{reason} inside the `transaction` block; compute it before the block " \
        "(`#{aname} = ...` above `transaction do`, then pass `#{aname}: #{aname}`): a fallible call's error " \
        "cannot cross the SQL closure's `rusqlite::Result`, and non-SQL work must not run after BEGIN"
    end

    # One statement argument inside a `transaction` block: refuse a non-value before lowering it, then lower
    # it and refuse anything that turned out fallible or async. The check is conservative on purpose: a
    # refusal costs a local, while a `?` of another error type or an `.await` in the sync closure costs the
    # build.
    def transaction_arg_value(arg, env, what, aname, want: nil)
      return expr(arg, env, want: want) unless @in_transaction

      if (reason = transaction_arg_refusal(arg, want))
        bad(arg, transaction_arg_message(what, aname, reason))
      end
      # The block already made the body fallible and async, so lower the argument against a clean slate:
      # anything it sets itself is a `?` or `.await` that would land in the closure.
      saved_fallible = @fallible
      saved_raises = @raises
      saved_async = @uses_async
      @fallible = false
      @raises = {}
      @uses_async = false
      r = expr(arg, env, want: want)
      made_fallible = @fallible
      made_async = @uses_async
      @raises = saved_raises.merge(@raises) { |_, a, b| a | b }
      @fallible = saved_fallible || made_fallible
      @uses_async = saved_async || made_async
      bad(arg, transaction_arg_message(what, aname, "computes a value that can fail")) if made_fallible || made_async
      r
    end
    # ---- RR5 Solid Batteries: durable background jobs & declarative mailers ----

    def job_or_mailer_call?(node)
      return false unless node.is_a?(Prism::CallNode)
      return true if mailer_delivery_call?(node)
      return true if node.receiver.nil? && %i[perform_later perform_later_in mail].include?(node.name)

      return true if node.receiver.is_a?(Prism::ConstantReadNode) && %i[perform_later perform_later_in].include?(node.name)

      node.receiver.is_a?(Prism::ConstantReadNode) && (@flags["mailers"] || {}).key?(node.receiver.name.to_s)
    end

    def mailer_delivery_call?(node)
      node.is_a?(Prism::CallNode) &&
        %i[deliver_now deliver_later].include?(node.name) &&
        node.receiver.is_a?(Prism::CallNode) &&
        node.receiver.receiver.is_a?(Prism::ConstantReadNode)
    end

    def solid_battery_site!(node, what)
      bad(node, "#{what} cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      bad(node, "#{what} cannot run inside a `transaction` block: enqueue or deliver outside the transaction") if @in_transaction
      return if (@route || %i[cable job].include?(@kind)) && !@helper

      bad(node, "#{what} runs in a route, `before`/`not_found` filter, `later`, `cable`, or `job` body, not in #{@helper ? 'a helper' : "a #{@kind || 'plain'} body"}")
    end

    def bare_job_enqueue_call(node, args, env, delayed:)
      verb = delayed ? "perform_later_in" : "perform_later"
      bad(node, "`#{verb}` takes a job symbol as its first argument, e.g. `#{verb}(:SendDigest, ...)`") if args.empty? || !args[0].is_a?(Prism::SymbolNode)
      job_enqueue_call(node, args[0].unescaped, args[1..], env, delayed: delayed)
    end

    def job_enqueue_call(node, job_name, args, env, delayed:)
      verb = delayed ? "perform_later_in" : "perform_later"
      what = "job `#{job_name}` (`#{verb}`)"
      solid_battery_site!(node, what)
      jobs = @flags["jobs"] || {}
      spec = jobs[job_name] or
        bad(node, "unknown job `#{job_name}`#{jobs.empty? ? '' : " (declared: #{jobs.keys.join(', ')})"}", word: job_name, from: jobs.keys)
      rest = args.dup
      if delayed
        bad(node, "`#{verb}` requires a delay in seconds as its first argument") if rest.empty? || rest[0].is_a?(Prism::KeywordHashNode)
        delay_node = rest.shift
        delay_val = expr(delay_node, env)
        delay_code = helper_arg(delay_node, delay_val, :i64, job_name, "delay_secs", what)
      else
        delay_code = "0_i64"
      end
      kwn = rest.size == 1 && rest[0].is_a?(Prism::KeywordHashNode) ? rest[0] : nil
      bad(node, "#{what} takes keyword arguments only matching its `args:`") unless rest.empty? || kwn
      parts = validate_solid_kwargs!(node, what, job_name, spec["args"].to_a, kwn, env)
      parts << delay_code
      @uses_async = true
      @async_reason ||= "enqueues #{what} (line #{node.location.start_line})"
      @fallible = true
      raises!(:other, what)
      fn = Jobs.enqueue_fn_name(job_name)
      ["#{fn}(#{parts.join(', ')}).await?", :i64, true]
    end

    def mailer_delivery_expr(node, args, env)
      mode = node.name
      bad(node, "`#{mode}` takes no arguments") unless args.empty? && node.block.nil?
      call_node = node.receiver
      mname = call_node.receiver.name.to_s
      ename = call_node.name.to_s
      what = "mailer `#{mname}.#{ename}.#{mode}`"
      solid_battery_site!(node, what)
      mailers = @flags["mailers"] || {}
      mspec = mailers[mname] or
        bad(call_node.receiver, "unknown mailer `#{mname}`#{mailers.empty? ? '' : " (declared: #{mailers.keys.join(', ')})"}", word: mname, from: mailers.keys)
      emails = mspec["emails"] || {}
      espec = emails[ename] or
        bad(call_node, "mailer `#{mname}` has no email `#{ename}`#{emails.empty? ? '' : " (declared: #{emails.keys.join(', ')})"}", word: ename, from: emails.keys)
      call_args_list = call_args(call_node)
      bad(call_node, "mailer `#{mname}.#{ename}` takes no block") if call_node.block
      kwn = call_args_list.size == 1 && call_args_list[0].is_a?(Prism::KeywordHashNode) ? call_args_list[0] : nil
      bad(call_node, "#{what} takes keyword arguments only matching its `args:`") unless call_args_list.empty? || kwn
      parts = validate_solid_kwargs!(call_node, what, "#{mname}.#{ename}", espec["args"].to_a, kwn, env)
      @uses_async = true
      @async_reason ||= "delivers #{what} (line #{node.location.start_line})"
      @fallible = true
      raises!(:other, what)
      if mode == :deliver_now
        fn = Mailers.deliver_now_fn_name(mname, ename)
        ["(#{fn}(#{parts.join(', ')}).await? as i64)", :i64, true]
      else
        fn = Mailers.deliver_later_fn_name(mname, ename)
        ["#{fn}(#{parts.join(', ')}).await?", :unit, true]
      end
    end

    def validate_solid_kwargs!(node, what, fn_label, spec_args, kwn, env)
      names = spec_args.map { |a| a["name"] }
      given = {}
      (kwn ? kwn.elements : []).each do |el|
        bad(el, "#{what}: arguments are written `name: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped
        unless names.include?(key)
          bad(el, "#{what} has no argument `#{key}:`#{names.empty? ? ' (it takes none)' : " (it takes: #{names.join(', ')})"}", word: key, from: names)
        end
        bad(el, "duplicate `#{key}:` in #{what}") if given.key?(key)
        given[key] = el.value
      end
      spec_args.map do |a|
        aname = a["name"]
        atype = a["type"]
        arg = given[aname] or bad(node, "#{what} is missing required argument `#{aname}:`")
        r = expr(arg, env)
        helper_arg(arg, r, atype.to_sym, fn_label, aname, what)
      end
    end

    def mail_call_outside_email(node)
      bad(node, "`mail(...)` can only be called inside a `mailer`'s `email` block")
    end

    # Lowers a `mailer` `email` block: binds block parameters (or declared args), lowers any pure
    # local variable statements, and compiles the final `mail(to:, subject:, text:, html:, from:)` call.
    def lower_email(blk, default_from = nil)
      @body_line = blk.location.start_line
      names = block_params(blk.parameters)
      env = names.to_h { |n| [n.to_sym, @types.fetch(n)] }
      names.each_with_index do |n, i|
        @declared << [n.to_sym, blk.parameters.parameters.requireds[i], "parameter"]
        note_decl(blk.parameters.parameters.requireds[i].location, n.to_sym, "parameter", env[n.to_sym])
      end
      if blk.parameters.nil? && !@types.empty?
        @method_names = (@method_names || {}).dup
        @types.each do |aname, atype|
          env[aname.to_sym] = atype
          @method_names[aname] = true
        end
      end
      st = blk.body
      bad(blk, "empty `email` block; end it with `mail(to:, subject:, text: ...)`") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      init = st.body[0...-1]
      lets = init.flat_map { |s| statement(s, env) }
      last = st.body.last
      unless last.is_a?(Prism::CallNode) && last.receiver.nil? && last.name == :mail && last.block.nil?
        bad(last, "an `email` block must end with `mail(to:, subject:, text: ..., html: ...)`")
      end
      margs = call_args(last)
      kwn = margs.size == 1 && margs[0].is_a?(Prism::KeywordHashNode) ? margs[0] : nil
      bad(last, "`mail(...)` takes keyword arguments: `to:`, `subject:`, and `text:` and/or `html:` (optional `from:`)") unless kwn
      allowed = %w[to subject text html from]
      given = {}
      kwn.elements.each do |el|
        bad(el, "`mail(...)` arguments are written `key: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        k = el.key.unescaped
        bad(el, "`mail(...)` has no option `#{k}:` (allowed: #{allowed.join(', ')})", word: k, from: allowed) unless allowed.include?(k)
        bad(el, "duplicate `#{k}:` in `mail(...)`") if given.key?(k)
        given[k] = el.value
      end
      bad(last, "`mail(...)` requires `to:`") unless given.key?("to")
      bad(last, "`mail(...)` requires `subject:`") unless given.key?("subject")
      bad(last, "`mail(...)` requires at least one of `text:` or `html:`") unless given.key?("text") || given.key?("html")
      compiled = {}
      given.each do |k, vnode|
        r = expr(vnode, env)
        bad(vnode, "`mail(#{k}:)` must be a string, got #{TypeNames.display(r[1])}") unless %i[str string].include?(r[1])
        e = unparen(r[0])
        e = "(#{e}).clone()" if r[1] == :string
        compiled[k] = lets.empty? ? e : "{ #{lets.join(' ')} #{e} }"
      end
      if !compiled.key?("from") && default_from && !default_from.empty?
        compiled["from"] = AxumDsl.rstr(default_from)
      end
      bad(last, "an `email` block cannot be async or fallible") if @uses_async || @fallible
      reject_unused
      {
        "to_expr" => compiled["to"],
        "subject_expr" => compiled["subject"],
        "text_expr" => compiled["text"],
        "html_expr" => compiled["html"],
        "from_expr" => compiled["from"]
      }
    end

  end
end
