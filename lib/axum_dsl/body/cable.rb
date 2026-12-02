# frozen_string_literal: true

module AxumDsl
  # Action Cable broadcasts, Turbo Streams, and channel callback lowering for AxumDsl::WebBody.
  class WebBody < R2rCore::Body
    # ---- Action Cable broadcasts (docs/cable.md) ---------------------------------------------------------------
    # `close_remote_connections` closes one user's connections. `broadcast`, `broadcast_to` and `broadcast_turbo` hand one message to the in-process hub the `cable`
    # declaration writes into the crate; every live subscription on that broadcasting name gets a frame, and the
    # call never waits for a socket. `render_to_string` is the Turbo payload's markup: a view rendered to a String.

    # `broadcast_<action>_to` is `broadcast_turbo` with the action in its name (turbo-rails' own spelling).
    TURBO_SUGAR = { broadcast_append_to: "append", broadcast_prepend_to: "prepend", broadcast_replace_to: "replace",
                    broadcast_update_to: "update", broadcast_remove_to: "remove" }.freeze
    CABLE_CALLS = (%i[broadcast broadcast_to broadcast_turbo close_remote_connections cable_subscribers?] + TURBO_SUGAR.keys).freeze
    # The Turbo Stream actions `broadcast_turbo` writes (turbo-rails' broadcast_<action>_to); only `remove` has no template.
    TURBO_ACTIONS = %i[append prepend replace update remove before after].freeze

    def cable_call?(node)
      node.is_a?(Prism::CallNode) && node.receiver.nil? && CABLE_CALLS.include?(node.name)
    end

    # Where a broadcast may be written: a route, a filter, or a channel's callback. The reader refuses the file when
    # no `cable` is declared (Reader#check_broadcast_sites), because the hub is part of that declaration.
    def broadcast_site!(node, what)
      unless @route || %i[cable job].include?(@kind)
        bad(node, "`#{what}` sends to the Action Cable subscribers: write it in a route, a filter or a channel's block, not in a helper, a `current` or a binding")
      end
      (@flags["broadcast_sites"] ||= []) << node
    end

    # A def that broadcasts runs in the route that calls it, but it is a model method: the request is not ambient in it.
    # What it needs of the request (the base URL for a rendered view, the current user) comes in as an argument.
    def broadcasting_def?(name, seen = [])
      return false if seen.include?(name) || !@defs.to_h.key?(name)

      seen << name
      walk = lambda do |n|
        next false unless n.is_a?(Prism::Node)
        next true if cable_call?(n)
        next true if n.is_a?(Prism::CallNode) && n.receiver.nil? && broadcasting_def?(n.name.to_s, seen)

        n.compact_child_nodes.any? { |c| walk.call(c) }
      end
      walk.call(@defs[name].body)
    end

    # A Rust &str for a string value: a literal is one already, an owned String borrows.
    def str_ref(r) = r[1] == :str ? r[0] : "#{wrap(r)}.as_str()"

    # broadcast "user_#{user.id}_reads", "room_id" => room.id: `ActionCable.server.broadcast name, { room_id: ... }`.
    # The message is a JSON object whose keys keep the order they are written in, as a Ruby hash does.
    def broadcast_call(node, args, env)
      broadcast_site!(node, "broadcast")
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) || rest.last.is_a?(Prism::HashNode) ? rest.pop : nil
      bad(node, 'broadcast takes the broadcasting name and the message\'s pairs, as in `broadcast "reads", "room_id" => room_id`') unless rest.size == 1 && hash
      name = expr(rest[0], env)
      bad(rest[0], "broadcast's name is a string, got #{TypeNames.display(name[1])}") unless %i[str string].include?(name[1])
      ["axum_dsl_cable_broadcast(#{str_ref(name)}, #{broadcast_object(hash, env)})", :unit, true]
    end

    # broadcast_to "action" => "start", "user" => json_object("id" => user.id, "name" => user.name): `broadcast_to @room, ...`
    # in a channel: the message goes to the subscription's own `stream_for` name.
    def broadcast_to_call(node, args, env)
      bad(node, "`broadcast_to` sends to the channel's own `stream_for` stream, so it is written inside a `channel` block") unless @kind == :cable
      bad(node, "`broadcast_to` sends to the channel's `stream_for` stream, and this channel declares none (or this callback runs before it is known); use `broadcast` with a name") unless @cable_stream_for
      hash = args.size == 1 && (args[0].is_a?(Prism::KeywordHashNode) || args[0].is_a?(Prism::HashNode)) ? args[0] : nil
      bad(node, 'broadcast_to takes the message\'s pairs, as in `broadcast_to "action" => "start"`') unless hash
      broadcast_site!(node, "broadcast_to")
      @cable_uses_stream_for = true
      ["axum_dsl_cable_broadcast(__stream_for, #{broadcast_object(hash, env)})", :unit, true]
    end

    # The JSON text of a message's `"key" => value` pairs, as a Rust String expression. Values are strings, numbers
    # and bools, or a `json_object("key" => value)` that nests; the keys stay in the order written.
    def broadcast_object(hash, env)
      bad(hash, 'a message is `"key" => value` pairs') unless hash.is_a?(Prism::KeywordHashNode) || hash.is_a?(Prism::HashNode)
      bad(hash, "a message needs at least one pair") if hash.elements.empty?
      pairs = hash.elements.map do |el|
        bad(el, 'a message is `"key" => value` pairs') unless el.is_a?(Prism::AssocNode)
        bad(el.key, "a message key is a string literal") unless el.key.is_a?(Prism::StringNode)
        key = AxumDsl.rstr(JSON.generate(el.key.unescaped))
        v = el.value
        value =
          if v.is_a?(Prism::CallNode) && v.name == :json_object && v.receiver.nil?
            inner = args_of(v)
            unless inner.size == 1 && (inner[0].is_a?(Prism::KeywordHashNode) || inner[0].is_a?(Prism::HashNode))
              bad(v, 'json_object takes `"key" => value` pairs')
            end
            broadcast_object(inner[0], env)
          else
            broadcast_value(v, env)
          end
        "format!(\"{}:{}\", #{key}, #{value})"
      end
      "format!(\"{{{}}}\", [#{pairs.join(', ')}].join(\",\"))"
    end

    # One message value as JSON text (a Rust String expression).
    def broadcast_value(node, env)
      v = expr(node, env)
      bad(node, "a message value cannot be nil; use `|| default`") if OPT.key?(v[1])
      code =
        case v[1]
        when :str then "::serde_json::Value::from(#{v[0]})"
        when :string then "::serde_json::Value::from(#{wrap(v)}.clone())"
        when :int, :i64 then "::serde_json::Value::from(#{wrap(v)} as i64)"
        when :i32 then "::serde_json::Value::from(i64::from(#{wrap(v)}))"
        when :f64, :bool then "::serde_json::Value::from(#{wrap(v)})"
        else bad(node, "a message value is a string, number or bool, got #{TypeNames.display(v[1])}")
        end
      "#{code}.to_string()"
    end

    # broadcast_turbo :rooms, action: :append, target: "messages", html: render_to_string(:message, locals: {...}):
    # turbo-rails' `Turbo::StreamsChannel.broadcast_append_to`. The positional parts are the stream's name, joined with
    # ":" as turbo-rails' stream_name_from does (a record is spelled with global_id_param). The subscribers get the
    # `<turbo-stream>` tag as a JSON string; `remove` carries no template.
    #
    # broadcast_remove_to room, :messages, target: "message_1", app: "campfire" (`sugar` is the action, "remove"): turbo-rails'
    # `broadcast_remove_to room, :messages, target: ...`, the same lowering as `broadcast_turbo` with `action: :remove`. Its first
    # positional is anything `broadcast_turbo` takes as a part, or a record with `class_name` and `id` fields: the stream part is
    # then `global_id_param(rec.class_name, rec.id, app: <app>)`, and the call needs `app:` since no declaration names the app.
    def broadcast_turbo_call(node, args, env, sugar = nil)
      who = sugar ? "broadcast_#{sugar}_to" : "broadcast_turbo"
      broadcast_site!(node, who)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      example = sugar ? "#{who}(room, :messages, target: \"messages\"#{sugar == "remove" ? "" : ", html: render_to_string(:message, locals: { ... })"}, app: \"campfire\")" :
                        'broadcast_turbo(:rooms, action: :append, target: "messages", html: render_to_string(:message, locals: { ... }))'
      if sugar
        bad(node, "#{who} takes the streamable, the stream name's other parts and `target:`#{sugar == "remove" ? "" : " and `html:`"}, as in `#{example}`") if rest.empty? || hash.nil?
      else
        bad(node, "broadcast_turbo takes the stream name's parts and `action:`, `target:` and `html:`, as in `#{example}`") if rest.empty? || hash.nil?
      end
      found = signing_keywords(who, hash, sugar ? %i[target html maintain_scroll app] : %i[action target html maintain_scroll], example)
      record_part = false
      parts = rest.each_with_index.map do |part, i|
        if part.is_a?(Prism::SymbolNode)
          AxumDsl.rstr(part.unescaped)
        else
          value = expr(part, env)
          if sugar && i.zero? && streamable_record?(value[1])
            record_part = true
            next str_ref(streamable_gid(who, part, value, found, node))
          end
          bad(part, sugar && i.zero? ? "#{who}'s streamable is a string, a symbol or a record, got #{TypeNames.display(value[1])}" :
                                   "a #{who} stream part is a string or a symbol, got #{TypeNames.display(value[1])}") unless %i[str string].include?(value[1])
          str_ref(value)
        end
      end
      bad(found[:app], "#{who}'s `app:` names the GlobalID app of a record streamable, and the first argument is not a record") if found.key?(:app) && !record_part
      bad(node, "#{who} needs `target:`") if sugar && !found.key?(:target)
      bad(node, "broadcast_turbo needs `action:` and `target:`") unless sugar || (found.key?(:action) && found.key?(:target))
      if sugar
        action = sugar
      else
        action = found[:action]
        unless action.is_a?(Prism::SymbolNode) && TURBO_ACTIONS.include?(action.unescaped.to_sym)
          bad(action, "broadcast_turbo's `action:` is one of #{TURBO_ACTIONS.map { |a| ":#{a}" }.join(', ')}")
        end
        action = action.unescaped
      end
      target = expr(found[:target], env)
      bad(found[:target], "#{who}'s `target:` is a string, got #{TypeNames.display(target[1])}") unless %i[str string].include?(target[1])
      if action == "remove"
        bad(found[:html], "a `remove` action carries no template, so it takes no `html:`") if found.key?(:html)
        html = "None"
      else
        bad(node, "#{sugar ? who : "broadcast_turbo `action: :#{action}`"} needs `html:`, the template's markup (`render_to_string(:view, locals: { ... })`)") unless found.key?(:html)
        markup = expr(found[:html], env)
        bad(found[:html], "#{who}'s `html:` is a string, got #{TypeNames.display(markup[1])}") unless %i[str string].include?(markup[1])
        html = "Some(#{str_ref(markup)})"
      end
      scroll = found[:maintain_scroll]
      if scroll && !(scroll.is_a?(Prism::TrueNode) || scroll.is_a?(Prism::FalseNode))
        bad(scroll, "#{who}'s `maintain_scroll:` is true or false")
      end
      call = "axum_dsl_cable_broadcast_turbo(&[#{parts.join(', ')}], #{AxumDsl.rstr(action)}, #{str_ref(target)}, #{html}, #{scroll.is_a?(Prism::TrueNode)})"
      # A template rendered only for subscribers: with no listeners the message is not built at all. This is
      # the common case for a POST from a benchmark or a client with no open socket.
      if found[:html].is_a?(Prism::CallNode) && [:render_string, :render_to_string].include?(found[:html].name)
        call = "if axum_dsl_cable_listening(&[#{parts.join(', ')}]) { #{call}; }"
      end
      [call, :unit, true]
    end

    # A record (a declared `record` or a params/output struct) can be a `broadcast_<action>_to` streamable.
    def streamable_record?(type) = type.to_s.start_with?("struct:") || record?(type)

    # The stream part for a record streamable: `global_id_param(rec.class_name, rec.id, app: <app>)`, lowered by the same code.
    def streamable_gid(who, part, value, found, node)
      bad(node, "#{who} with a record needs `app:`, the GlobalID app name (Rails.application's `app` in `gid://<app>/...`)") unless found.key?(:app)
      app = signing_literal(who, "`app:`", found[:app])
      field = ->(name) { value[1].to_s.start_with?("struct:") ? struct_field(part, name, value) : record_field(part, name, value) }
      model = field.call(:class_name)
      bad(part, "#{who}'s record `class_name` is a string, got #{TypeNames.display(model[1])}") unless %i[str string].include?(model[1])
      id = field.call(:id)
      bad(part, "#{who}'s record `id` is an integer, got #{TypeNames.display(id[1])}") unless %i[i64 i32].include?(id[1])
      global_id_lowering(app, model, id)
    end

    # cable_subscribers?: whether any Action Cable subscription is active (or AXUM_DSL_CABLE_LOG is enabled).
    def cable_subscribers_call(node, args)
      broadcast_site!(node, "cable_subscribers?")
      bad(node, "cable_subscribers? takes no arguments") unless args.empty?
      ["axum_dsl_cable_has_subscribers()", :bool, true]
    end

    # close_remote_connections(user.id, reconnect: true): `User#close_remote_connections`, Rails'
    # `ActionCable.server.remote_connections.where(current_user: user).disconnect(reconnect:)`. Every open connection whose
    # signed-in user has that id sends `{"type":"disconnect","reason":"remote","reconnect":true}` and closes; the call never
    # waits for a socket. `reconnect:` is a literal true (the default, as in Rails) or false.
    def close_remote_connections_call(node, args, env)
      broadcast_site!(node, "close_remote_connections")
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      example = "close_remote_connections(user.id, reconnect: true)"
      bad(node, "close_remote_connections takes the user's id and, optionally, `reconnect:`, as in `#{example}`") unless rest.size == 1
      found = signing_keywords("close_remote_connections", hash, %i[reconnect], example)
      reconnect = found[:reconnect]
      if reconnect && !(reconnect.is_a?(Prism::TrueNode) || reconnect.is_a?(Prism::FalseNode))
        bad(reconnect, "close_remote_connections's `reconnect:` is true or false")
      end
      id = expr(rest[0], env)
      bad(rest[0], "close_remote_connections takes the user's id (an :i64) or, for a string current, its name, got #{TypeNames.display(id[1])}") unless %i[int i64 i32 str string].include?(id[1])
      (@flags["close_sites"] ||= []) << [node, id[1]] # the reader checks the type against the cable's current
      ["axum_dsl_cable_close_remote(&format!(\"{}\", #{wrap(id)}), #{!reconnect.is_a?(Prism::FalseNode)})", :unit, true]
    end

    # render_to_string(:message, locals: { message: message }): a view rendered to a String and not answered, with no layout:
    # `ApplicationController.render(partial:, locals:)`, the markup a Turbo broadcast carries. The view is read at
    # compile time and compiled into the crate, as `render`'s is, and its locals follow the same rule.
    def render_to_string_call(node, args, env)
      unless @route || @kind == :cable
        bad(node, "`render_to_string` renders a view to a string in a route, a filter or a channel's block, not in a helper, a `current` or a binding")
      end
      name, kw = render_args(node, args)
      if (extra = kw.keys - %i[locals from]).any?
        bad(node, "render_to_string takes `locals:` and `from:` only, not `#{extra.first}:` (a string has no status, content type or layout)")
      end
      dir = @flags["views"] || Views.default_dir(@path)
      folder = Views.folder(@path)
      report = ->(message) { bad(node, message) }
      view = view_file(name, dir, folder, report)
      locals = render_locals(node, kw[:locals], env)
      rec, rec_lets = render_from(node, kw, env, view, nil)
      view.names.each { |name| locals[name] = [node, from_field(node, name, rec)] if rec && !locals.key?(name) && record_field?(rec, name) }
      view_defaults(node, view, locals, report)
      check_view_locals(node, view, nil, locals, rec: rec)
      check_view_yield(node, view, nil)
      markup = view_expr(node, view, nil, locals, dir, folder, report)
      markup = "{ #{rec_lets.join(" ")} #{markup} }" unless rec_lets.empty?
      [markup, :string, false]
    end

    # The body of a `stream_from`, `stream_for`, `after_subscribe`, `on_unsubscribe` or `perform` block of a channel
    # (docs/cable.md). `vars` is what the callback may take as block parameters, { name => [type, Rust type] } in the
    # order they are offered; the block names the ones it wants (`{ |user, room_id| ... }`) and the emitter passes
    # exactly those. A `stream_*` callback ends in the string it names; the others end in anything and answer
    # nothing, and may leave early with a bare `return` in a guard clause. `stream_for` says whether `broadcast_to` has
    # a stream of its own to send to.
    def lower_cable(blk, vars, ret, stream_for)
      @body_line = blk.location.start_line
      @ret = ret
      @cable_stream_for = stream_for
      env = {}
      params = []
      ps = blk.parameters
      reqs = []
      if ps
        bad(ps, "unsupported #{nodename(ps)} as a channel callback's parameters") unless ps.is_a?(Prism::BlockParametersNode)
        bad(ps, "block-local variables are not allowed") unless ps.locals.empty?
        pn = ps.parameters
        if pn
          extra = [pn.optionals, pn.posts, pn.keywords].any? { |x| !x.empty? } || pn.rest || pn.keyword_rest || pn.block
          bad(pn, "only plain parameters are allowed in a channel callback") if extra
          reqs = pn.requireds
        end
      end
      reqs.each do |r|
        bad(r, "unsupported #{nodename(r)} as a channel callback's parameter") unless r.is_a?(Prism::RequiredParameterNode)
        name = r.name.to_s
        var = vars[name] or
          bad(r, "`#{name}` is not available to this callback (it can take: #{vars.keys.join(', ')})", word: name, from: vars.keys)
        bad(r, "duplicate parameter `#{name}`") if env.key?(name.to_sym)
        env[name.to_sym] = var[0]
        params << [name, var[1]]
        @declared << [name.to_sym, r, "parameter"]
        note_decl(r.location, name.to_sym, "parameter", var[0])
      end
      st = blk.body
      bad(blk, "empty channel callback") unless st.is_a?(Prism::StatementsNode)
      lets, e, t, = stmts(st, env)
      bad(st, "a channel callback cannot end in `raise` or `return`; end it in a value or a call") if t == :never
      if ret == :string
        code = coerce(unparen(e), t, :string) or
          bad(st, "this callback names a stream, so it ends in a string, got #{TypeNames.display(t)}")
      else
        code = unparen(e)
      end
      reject_unused
      { "params" => params, "locals" => lets, "expr" => code, "ret" => ret.to_s, "stream_for" => @cable_uses_stream_for ? true : false }
    end

    # turbo_signed_stream_name("<global_id_param>", :messages, secret: :secret_key): turbo-rails'
    # `Turbo::StreamsChannel.signed_stream_name`. The parts are strings or symbols, joined with ":" as
    # turbo-rails' stream_name_from does; a record is spelled with global_id_param.
    def turbo_signed_stream_name_call(node, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "turbo_signed_stream_name takes the stream name's parts, such as `turbo_signed_stream_name(global_id_param(\"Rooms::Open\", room.id, app: \"campfire\"), :messages, secret: :secret_key)`") if rest.empty?
      parts = rest.map do |part|
        if part.is_a?(Prism::SymbolNode)
          AxumDsl.rstr(part.unescaped)
        else
          value = expr(part, env)
          bad(part, "a turbo_signed_stream_name part is a string or a symbol, got #{TypeNames.display(value[1])}") unless %i[str string].include?(value[1])
          value[1] == :str ? value[0] : "#{wrap(value)}.as_str()"
        end
      end
      found = signing_keywords("turbo_signed_stream_name", hash, %i[secret], "secret: :secret_key")
      secret = signing_secret("turbo_signed_stream_name", found, node)
      signed_secret!(node, "turbo_signed_stream_name", secret, "turbo_signed_stream_name")
      ["axum_dsl_turbo_signed_stream_name(settings().#{secret}.as_bytes(), &[#{parts.join(', ')}].join(\":\"))", :string, true]
    end

    # global_id_param("Rooms::Open", room.id, app: "campfire"): `record.to_gid_param`, the url-safe base64
    # (unpadded) of "gid://<app>/<Model>/<id>". The model name is a string (it is the class name Rails writes,
    # `Rooms::Open` for an STI subclass), the id an integer and the app the GlobalID app name.
    def global_id_param_call(node, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "global_id_param takes a model name and an id") unless rest.size == 2
      model = expr(rest[0], env)
      bad(rest[0], "global_id_param's model is a string, got #{TypeNames.display(model[1])}") unless %i[str string].include?(model[1])
      id = expr(rest[1], env)
      bad(rest[1], "global_id_param's id is an integer, got #{TypeNames.display(id[1])}") unless %i[i64 i32].include?(id[1])
      found = signing_keywords("global_id_param", hash, %i[app], 'app: "campfire"')
      bad(node, "global_id_param needs `app:`, the GlobalID app name (Rails.application's `app` in `gid://<app>/...`)") unless found.key?(:app)
      app = signing_literal("global_id_param", "`app:`", found[:app])
      global_id_lowering(app, model, id)
    end

    # The Rust of a global_id_param over a typed model and id: shared by the call and by `broadcast_<action>_to` with a record.
    def global_id_lowering(app, model, id)
      (@flags["builtins"] ||= {})["global_id_param"] = true
      model_arg = model[1] == :str ? model[0] : "#{wrap(model)}.as_str()"
      id_arg = id[1] == :i32 ? "i64::from(#{id[0]})" : wrap(id)
      ["axum_dsl_global_id_param(#{AxumDsl.rstr(app)}, #{model_arg}, #{id_arg})", :string, true]
    end

  end
end
