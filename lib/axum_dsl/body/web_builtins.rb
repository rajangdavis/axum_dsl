# frozen_string_literal: true

module AxumDsl
  # Web built-in calls and value methods (time, cookies, request, current, i18n, bcrypt, storage, signing, laws) for AxumDsl::WebBody.
  class WebBody < R2rCore::Body
    # The methods of a `:time` field (docs/database.md, "Time fields"): the stored text, read by three small generated
    # functions (emit.rb: TIME_NUMBER, TIME_ISO8601, TIME_MS), each written only into a crate whose bodies call it.
    TIME_METHODS = "to_fs(:number), iso8601, to_ms, to_s, == and !="

    def time_call(n, name, args, recv, env)
      if name == :to_fs
        ok = args.size == 1 && args[0].is_a?(Prism::SymbolNode) && args[0].unescaped == "number"
        bad(n, "`to_fs` on a time takes `:number` (the 14 digits YYYYMMDDHHMMSS); a time has: #{TIME_METHODS}") unless ok
        (@flags["helpers"] ||= {})["time_number"] = true
        return ["axum_dsl_time_number(&#{wrap(recv)})", :string, true]
      end
      if %i[iso8601 to_ms to_s].include?(name) && args.empty?
        return ["#{wrap(recv)}.to_string()", :string, true] if name == :to_s

        (@flags["helpers"] ||= {})[name == :to_ms ? "time_ms" : "time_iso8601"] = true
        return ["axum_dsl_time_#{name == :to_ms ? 'ms' : 'iso8601'}(&#{wrap(recv)})", name == :to_ms ? :i64 : :string, true]
      end
      if %i[== !=].include?(name) && args.size == 1
        other = expr(args[0], env)
        bad(args[0], "a time is compared with another time, got #{TypeNames.display(other[1])}") unless other[1] == :time
        return ["#{wrap(recv)} #{name} #{wrap(other)}", :bool, false]
      end
      bad(n, "unsupported method `#{name}` on a time; a time has: #{TIME_METHODS}")
    end

    # utc_now: current UTC wall-clock timestamp formatted as SQLite's strftime('%Y-%m-%d %H:%M:%f', 'now').
    def utc_now_call(n, args)
      bad(n, "`utc_now` takes no arguments") unless args.empty?
      (@flags["helpers"] ||= {})["utc_stamp"] = true
      ["axum_dsl_utc_stamp(0)", :time, true]
    end

    # utc_ago(secs): UTC wall-clock timestamp `secs` seconds ago, matching strftime('%Y-%m-%d %H:%M:%f', 'now', '-N seconds').
    def utc_ago_call(n, args, env)
      bad(n, "`utc_ago` takes one integer argument (seconds)") unless args.size == 1
      secs = expr(args[0], env)
      code = coerce(secs[0], secs[1], :i64) or
        bad(args[0], "`utc_ago` seconds must be an integer, got #{TypeNames.display(secs[1])}")
      (@flags["helpers"] ||= {})["utc_stamp"] = true
      ["axum_dsl_utc_stamp(-(#{code}))", :time, true]
    end

    # RecordName.new(field: value, ...) constructs a declared `record` struct in memory without a SQL query;
    # any `from:` list fields default to Vec::new().
    def record_new_call(n, args, env)
      sname = n.receiver.name.to_s
      st = @structs.find { |s| s["kind"] == "record" && s["name"] == sname } or
        bad(n, "unknown record `#{sname}`")
      scalar_fields = st["fields"].reject { |f| f["from"] }
      names = scalar_fields.map { |f| f["name"] }
      kw = args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0].elements : nil
      bad(n, "#{sname}.new(...) takes keyword arguments for each field: #{names.join(', ')}") unless kw
      given = {}
      kw.each do |el|
        bad(el, "unsupported #{nodename(el)} in #{sname}.new(...) (use `field: value`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped
        bad(el, "#{sname} has no field `#{key}` (it has: #{names.join(', ')})", word: key, from: names) unless names.include?(key)
        bad(el, "duplicate `#{key}:`") if given.key?(key)
        given[key] = el.value
      end
      missing = names - given.keys
      bad(n, "#{sname}.new is missing #{missing.map { |x| "`#{x}:`" }.join(', ')}") unless missing.empty?
      parts = st["fields"].map do |f|
        next "#{f['name']}: Vec::new()" if f["from"]

        node = given.fetch(f["name"])
        code, type, = expr(node, env)
        want = field_type(f)
        fits = coerce(code, type, want) or
          bad(node, "`#{f['name']}:` of #{sname} needs #{want == :string ? 'a string' : want}, got #{TypeNames.display(type)}")
        fits = "#{fits}.clone()" if var_read?(node) && (%i[string time strs i64s ostr otime].include?(want) || MAPS.key?(want))
        "#{f['name']}: #{fits}"
      end
      ["#{sname} { #{parts.join(', ')} }", :"struct:#{sname}", true]
    end


    # result(:Name, field: value, ...) builds a tool's structured result. Every field is given exactly once and
    # each value has to fit its field's type, so a result can never be missing or mistyped.
    def output_new(n, args, env)
      bad(n, "result(:Name, field: value, ...) starts with the output's name") unless args[0].is_a?(Prism::SymbolNode)
      sname = args[0].unescaped
      st = @outputs.find { |o| o["name"] == sname } or
        bad(args[0], "unknown output `#{sname}`; declare it with `output :#{sname} do ... end`" \
                     "#{@outputs.empty? ? '' : " (declared outputs: #{@outputs.map { |o| o['name'] }.join(', ')})"}", word: sname, from: @outputs.map { |o| o["name"] })
      names = st["fields"].map { |f| f["name"] }
      kw = args.size == 2 && args[1].is_a?(Prism::KeywordHashNode) ? args[1].elements : nil
      bad(n, "result(:#{sname}, ...) takes one keyword argument for each field: #{names.join(', ')}") unless kw
      given = {}
      kw.each do |el|
        bad(el, "unsupported #{nodename(el)} in result(:#{sname}, ...) (use `field: value`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped
        bad(el, "#{sname} has no field `#{key}` (it has: #{names.join(', ')})", word: key, from: names) unless names.include?(key)
        bad(el, "duplicate `#{key}:`") if given.key?(key)
        given[key] = el.value
      end
      missing = names - given.keys
      bad(n, "result(:#{sname}) is missing #{missing.map { |x| "`#{x}:`" }.join(', ')}") unless missing.empty?
      parts = st["fields"].map do |f|
        node = given.fetch(f["name"])
        code, type, = expr(node, env)
        want = field_type(f)
        fits = coerce(code, type, want) or
          bad(node, "`#{f['name']}:` of #{sname} needs #{want == :string ? 'a string' : want}, got #{type}")
        # a local or parameter is read again later, so the struct takes a copy
        fits = "#{fits}.clone()" if var_read?(node) && (%i[string strs i64s].include?(want) || MAPS.key?(want))
        "#{f['name']}: #{fits}"
      end
      ["#{sname} { #{parts.join(', ')} }", :"struct:#{sname}", true]
    end


    # caller can keep using them). A helper that can fail returns a Result: the call propagates it with `?`.
    # A resource's path helper (`room_path`, `rooms_url`, ...) formats the route table's path: the same
    # `format!` a hand-written interpolation compiles to, with request_base_url in front for the _url form.
    # A def, helper or query of the same name is matched first, so it can override the generated helper.
    def path_helper_call(node, args, env)
      entry = @flags["path_helpers"].fetch(node.name.to_s)
      caps = entry["captures"]
      unless args.size == caps.size
        bad(node, "`#{node.name}` takes #{caps.size} argument#{caps.size == 1 ? '' : 's'}#{caps.empty? ? '' : " (#{caps.join(', ')})"} for the path #{entry['path'].inspect}, got #{args.size}")
      end
      vals = args.map { |a| expr(a, env) }
      code = if vals.empty?
               AxumDsl.rstr(entry["path"])
             else
               fmt = entry["path"].gsub(/:([A-Za-z_][A-Za-z0-9_]*)/, "{}")
               "format!(#{AxumDsl.rstr(fmt)}, #{vals.map { |v| wrap(v) }.join(', ')})"
             end
      return [code, :string, false] unless entry["url"]

      (@flags["builtins"] ||= {})["request_base_url"] = true
      need(:headers)
      ["format!(\"{}{}\", axum_dsl_request_base_url(&__headers), #{code})", :string, false]
    end


    # In a law, `==`/`!=` on what a `query` returns (a record, a list of records, a nil-able value): both sides must be
    # the same type, and the records derive PartialEq, so two statements are compared field by field, rows in order.
    def law_equality(n, op, arg, l, env)
      r = expr(arg, env)
      unify(n, norm(l[1]), norm(r[1]))
      @flags["law_record_eq"] = true
      ["#{wrap(l)} #{op} #{wrap(r)}", :bool, false]
    end


    # `audience:` and `priority:`, the annotations of the spec (the same as on a resource).
    ANNOTATION_KW = { audience: :audience, priority: :priority }.freeze
    CONTENT_SHAPE = {
      text: { pos: %i[string], kw: ANNOTATION_KW },
      image: { pos: %i[data mime], kw: ANNOTATION_KW },
      audio: { pos: %i[data mime], kw: ANNOTATION_KW },
      resource_link: { pos: %i[uri], kw: { name: :string, title: :string, description: :string, mime_type: :mime, size: :size }.merge(ANNOTATION_KW), required: %i[name] },
      embedded_text: { pos: %i[uri string], kw: { mime_type: :mime }.merge(ANNOTATION_KW) },
      embedded_blob: { pos: %i[uri data], kw: { mime_type: :mime }.merge(ANNOTATION_KW) }
    }.freeze
    MIME = %r{\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*\z}
    BASE64 = %r{\A(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\z}
    URI_SCHEME = /\A[A-Za-z][A-Za-z0-9+.-]*:/
    # `text` and `blob` build a resource content (not a tool/prompt content block): a resource body may end
    # in one or an array of them, and they become the contents of the ReadResourceResult.
    RESOURCE_CONTENT = {
      text: { pos: %i[string], kw: { uri: :uri, mime_type: :mime } },
      blob: { pos: %i[data], kw: { uri: :uri, mime_type: :mime } }
    }.freeze

    def resource_body? = @tool.to_s.start_with?("resource ")

    # text(s, uri:, mime_type:) and blob(base64, uri:, mime_type:) build MCP resource contents (the contents of
    # a ReadResourceResult). An axum response has no such shape, and `rmcp`, the crate they came from, is not a
    # dependency of this crate: the call is checked against the content's own keywords, then refused by name.
    def resource_content_call(node, args, env)
      name = node.name
      shape = RESOURCE_CONTENT.fetch(name)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      unless args.size == shape[:pos].size
        bad(node, "#{name} takes #{shape[:pos].size} positional argument(s) (#{shape[:pos].join(', ')}), got #{args.size}")
      end
      given = content_keywords(node, kw, shape)
      args.zip(shape[:pos]).each { |arg, kind| content_arg(arg, kind, env, name) }
      given.each { |key, value| content_arg(value, shape[:kw].fetch(key), env, "#{name} #{key}:") }
      bad(node, "`#{name}` builds an MCP resource content, which an axum service has no equivalent for; " \
                "answer with text(...), json(...) or html(...)")
    end

    def content_call(node, args, env)
      name = node.name
      shape = CONTENT_SHAPE.fetch(name)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
      unless args.size == shape[:pos].size
        bad(node, "#{name} takes #{shape[:pos].size} positional argument(s) (#{shape[:pos].join(', ')}), got #{args.size}")
      end
      given = content_keywords(node, kw, shape)
      args.zip(shape[:pos]).each { |arg, kind| content_arg(arg, kind, env, name) }
      given.each { |key, value| content_arg(value, shape[:kw].fetch(key), env, "#{name} #{key}:") }
      # text/image/audio/resource_link/embedded_* build MCP content blocks (a tool result's `content`), which an
      # axum response has no shape for; `rmcp`, the crate they came from, is not a dependency of this crate. The
      # call is checked against the block's own keyword shape, then refused by name.
      bad(node, "`#{name}` builds an MCP content block, which an axum service has no equivalent for; " \
                "answer with text(...), json(...) or html(...)")
    end

    def content_keywords(node, kw, shape)
      given = {}
      (kw ? kw.elements : []).each do |el|
        bad(el, "unsupported #{nodename(el)} in #{node.name}(...) (use `keyword: value`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped.to_sym
        bad(el, "#{node.name} has no keyword `#{key}:` (it has: #{shape[:kw].keys.map { |k| "#{k}:" }.join(', ')})", word: key, from: shape[:kw].keys) unless shape[:kw].key?(key)
        bad(el, "duplicate `#{key}:`") if given.key?(key)
        given[key] = el.value
      end
      missing = (shape[:required] || []) - given.keys
      bad(node, "#{node.name} needs #{missing.map { |k| "`#{k}:`" }.join(', ')}") unless missing.empty?
      given
    end

    # One argument of a content block, as Rust. A literal is checked here (MIME type, base64, URI scheme, annotation
    # values); an expression only has to be a string.
    def content_arg(node, kind, env, what)
      case kind
      when :mime
        bad(node, "#{what}: the MIME type is written out, such as \"image/png\"") unless node.is_a?(Prism::StringNode)
        bad(node, "#{what}: `#{node.unescaped}` is not a MIME type (type/subtype, such as image/png)") unless node.unescaped.match?(MIME)
        AxumDsl.rstr(node.unescaped)
      when :size
        ok = node.is_a?(Prism::IntegerNode) && node.value >= 0
        bad(node, "#{what}: the size is a number of bytes written out, zero or more") unless ok
        "#{node.value}u64"
      when :audience
        ok = node.is_a?(Prism::ArrayNode) && !node.elements.empty? && node.elements.all? { |el| el.is_a?(Prism::SymbolNode) && %w[user assistant].include?(el.unescaped) }
        bad(node, "#{what}: a list of :user and/or :assistant, such as [:user]") unless ok
        node.elements.map(&:unescaped).uniq
      when :priority
        ok = (node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)) && (0..1).cover?(node.value)
        bad(node, "#{what}: a number from 0 to 1 written out (1 is the most important)") unless ok
        node.value.to_f
      else
        text_arg(node, kind, env, what)
      end
    end

    def text_arg(node, kind, env, what)
      if node.is_a?(Prism::StringNode)
        literal = node.unescaped
        bad(node, "#{what}: `#{literal.length > 24 ? "#{literal[0, 24]}..." : literal}` is not base64 text (A-Z a-z 0-9 + /, padded with =)") if kind == :data && !literal.match?(BASE64)
        bad(node, "#{what}: `#{literal}` is not a URI (it needs a scheme, such as file:///a.txt or notekit://guide)") if kind == :uri && !literal.match?(URI_SCHEME)
        return "#{AxumDsl.rstr(literal)}.to_string()"
      end
      e = expr(node, env)
      bad(node, "#{what}: needs a string, got #{TypeNames.display(e[1])}") unless %i[string str].include?(e[1])
      return "#{e[0]}.to_string()" if e[1] == :str

      # a local or parameter is read again later, so the block takes a copy
      var_read?(node) ? "#{wrap(e)}.clone()" : e[0]
    end

    # setting(:name): the value of a server setting, read from the environment when the server started. A required
    # setting is a string, an optional one a nil-able string, and a secret has the type :secret, which only a binding or
    # rust_fn function may take (see the checks where a string is expected). A `type: :i64`, `:f64` or `:bool` setting
    # has that type (nil-able when optional).
    def setting_call(node, args)
      bad(node, "setting(:name) takes the name of a setting declared with `setting :name, env: \"...\"`") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
      unless @route || %i[current job email].include?(@kind) || @tool.to_s.start_with?("tool ", "prompt ", "resource ")
        bad(node, "settings are read in a route or a filter body, not in a helper or a binding")
      end
      name = args[0].unescaped
      declared = @flags["settings"] || {}
      entry = declared[name] or
        bad(args[0], "no setting `#{name}` is declared#{declared.empty? ? '' : " (declared: #{declared.keys.join(', ')})"}; add `setting :#{name}, env: \"...\"` to the server",
            word: name, from: declared.keys)
      (@flags["used_settings"] ||= {})[name] = true
      if (typed = entry["type"])
        # A typed setting was parsed at startup; its Rust value is Copy, so it is read without a clone.
        base = typed.to_sym
        return ["settings().#{name}", entry["optional"] ? OPT_OF.fetch(base) : base, true]
      end
      type = entry["secret"] ? :secret : (entry["optional"] ? :ostr : :string)
      ["settings().#{name}.clone()", type, true]
    end

    # find_signed(token, purpose: "user/avatar", secret: :secret_key, check_expiry: false): the integer id
    # inside a Rails 8 signed ID, or nil when the token is not one this secret signed for this purpose;
    # `find_signed!` is the same id, or a raised ActiveSupport::MessageVerifier::InvalidSignature. The secret
    # names a required string setting (usually SECRET_KEY_BASE); the purpose is the full `"<model>/<purpose>"`
    # Rails composes, because the compiler cannot infer a model from a token. By default an `exp` in the envelope
    # is refused; `check_expiry: true` is Rails' `verified(token, purpose:)`, which accepts a token with no exp
    # and one whose exp is still in the future, and answers nil once it has passed.
    def rails_signed_id_call(node, args, env, call = "find_signed")
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "#{call} takes exactly one token") unless rest.size == 1
      token = expr(rest[0], env)
      bad(rest[0], "#{call} takes a token string, got #{TypeNames.display(token[1])}") unless %i[str string].include?(token[1])
      purpose = nil
      secret = nil
      check_expiry = false
      seen = {}
      hash&.elements&.each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in #{call} (write `purpose: \"user/avatar\", secret: :secret_key`)")
        end
        key = el.key.unescaped.to_sym
        unless %i[purpose secret check_expiry].include?(key)
          bad(el, "unknown keyword `#{key}:` for #{call} (allowed: purpose, secret, check_expiry)", word: key, from: %i[purpose secret check_expiry])
        end
        bad(el, "duplicate keyword `#{key}:`") if seen[key]
        seen[key] = true
        if key == :purpose
          bad(el.value, "#{call}'s `purpose:` is a string literal, such as \"user/avatar\"") unless el.value.is_a?(Prism::StringNode)
          purpose = el.value.unescaped
          bad(el.value, "#{call}'s `purpose:` must not be empty") if purpose.empty?
        elsif key == :check_expiry
          unless el.value.is_a?(Prism::TrueNode) || el.value.is_a?(Prism::FalseNode)
            bad(el.value, "#{call}'s `check_expiry:` is true or false, written out")
          end
          check_expiry = el.value.is_a?(Prism::TrueNode)
        else
          bad(el.value, "#{call}'s `secret:` is a setting name, such as :secret_key") unless el.value.is_a?(Prism::SymbolNode)
          secret = el.value.unescaped
        end
      end
      bad(node, "#{call} needs `purpose:` and `secret:`") if purpose.nil? || secret.nil?
      signed_secret!(node, call, secret, "rails_signed_id")
      token_arg = token[1] == :str ? token[0] : "&#{wrap(token)}"
      verify = "axum_dsl_rails_signed_id(settings().#{secret}.as_bytes(), #{token_arg}, #{AxumDsl.rstr(purpose)}, #{check_expiry})"
      return [verify, :oi64, true] unless call.end_with?("!")

      # find_signed!: the id, or ActiveSupport::MessageVerifier::InvalidSignature.
      raises!(:invalid_signature, "#{call} (line #{node.location.start_line})")
      [try_op("#{verify}.ok_or(AppError::InvalidSignature)"), :i64, true]
    end

    # The `secret:` of every signing call (rails_signed_id, rails_signed_id_for, turbo_signed_stream_name): a
    # required string setting that holds SECRET_KEY_BASE, the one secret a service derives its keys from. Marks
    # the setting used and the builtin's runtime needed. `who` is the call's name in a message.
    def signed_secret!(node, who, secret, builtin)
      declared = @flags["settings"] || {}
      entry = declared[secret] or
        bad(node, "no setting `#{secret}` is declared#{declared.empty? ? '' : " (declared: #{declared.keys.join(', ')})"}; " \
                  "#{who}'s `secret:` names the required string setting that holds SECRET_KEY_BASE",
            word: secret, from: declared.keys)
      if entry["type"] || entry["optional"]
        bad(node, "#{who}'s `secret:` must name a required string setting, not #{entry['type'] ? "a `type: :#{entry['type']}`" : 'an optional'} one")
      end
      if (earlier = @flags["signed_id_secret"]) && earlier != secret
        bad(node, "#{who} already uses setting `#{earlier}`; a service derives one signed-ID key per process, so every call must name the same `secret:`")
      end
      @flags["signed_id_secret"] = secret
      (@flags["used_settings"] ||= {})[secret] = true
      (@flags["builtins"] ||= {})[builtin] = true
    end

    # The keyword hash of a signing call, as { key => value node }: only the allowed keys, each once, each
    # written `key: value`. The caller checks the value nodes.
    def signing_keywords(who, hash, allowed, example)
      found = {}
      hash&.elements&.each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in #{who} (write `#{example}`)")
        end
        key = el.key.unescaped.to_sym
        bad(el, "unknown keyword `#{key}:` for #{who} (allowed: #{allowed.join(', ')})", word: key, from: allowed) unless allowed.include?(key)
        bad(el, "duplicate keyword `#{key}:`") if found.key?(key)
        found[key] = el.value
      end
      found
    end

    # A signing call's `secret:` as a setting name (a symbol literal), or a refusal.
    def signing_secret(who, found, node)
      bad(node, "#{who} needs `secret:`") unless found.key?(:secret)
      bad(found[:secret], "#{who}'s `secret:` is a setting name, such as :secret_key") unless found[:secret].is_a?(Prism::SymbolNode)
      found[:secret].unescaped
    end

    # A string literal argument or keyword of a signing call (no interpolation): its text, or a refusal.
    def signing_literal(who, what, node)
      bad(node, "#{who}'s #{what} is a string literal, such as \"user/avatar\"") unless node.is_a?(Prism::StringNode)
      bad(node, "#{who}'s #{what} must not be empty") if node.unescaped.empty?
      node.unescaped
    end

    # rails_signed_id_for(id, purpose: "user/avatar", secret: :secret_key): the token Rails' `signed_id(purpose:)`
    # writes for an integer id, which rails_signed_id and Rails verify. Its secret and purpose follow
    # rails_signed_id's rules.
    def rails_signed_id_for_call(node, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "rails_signed_id_for takes exactly one id") unless rest.size == 1
      id = expr(rest[0], env)
      bad(rest[0], "rails_signed_id_for takes an integer id, got #{TypeNames.display(id[1])}") unless %i[i64 i32].include?(id[1])
      found = signing_keywords("rails_signed_id_for", hash, %i[purpose secret expires_in], 'purpose: "user/avatar", secret: :secret_key')
      bad(node, "rails_signed_id_for needs `purpose:` and `secret:`") unless found.key?(:purpose) && found.key?(:secret)
      purpose = signing_literal("rails_signed_id_for", "`purpose:`", found[:purpose])
      secret = signing_secret("rails_signed_id_for", found, node)
      id_arg = id[1] == :i32 ? "i64::from(#{id[0]})" : wrap(id)
      if found.key?(:expires_in)
        seconds = found[:expires_in]
        bad(seconds, "rails_signed_id_for's `expires_in:` is a positive integer literal of seconds, such as 14400 (4.hours)") unless seconds.is_a?(Prism::IntegerNode) && seconds.value.positive?
        signed_secret!(node, "rails_signed_id_for", secret, "rails_signed_id_for_expiring")
        return ["axum_dsl_rails_signed_id_for_expiring(settings().#{secret}.as_bytes(), #{id_arg}, #{AxumDsl.rstr(purpose)}, #{seconds.value})", :string, true]
      end
      signed_secret!(node, "rails_signed_id_for", secret, "rails_signed_id_for")
      ["axum_dsl_rails_signed_id_for(settings().#{secret}.as_bytes(), #{id_arg}, #{AxumDsl.rstr(purpose)})", :string, true]
    end

    # rails_signed_global_id("User", user.id, app: "campfire", purpose: "attachable", secret: :secret_key):
    # `record.attachable_sgid`, the SignedGlobalID token over "gid://<app>/<model>/<id>?expires_in", which
    # Action Text's mention attachments and autocomplete prompt items carry. The app and purpose are string
    # literals; the purpose defaults to "attachable", the only one Action Text uses.
    def rails_signed_global_id_call(node, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "rails_signed_global_id takes a model name and an integer id") unless rest.size == 2
      model = expr(rest[0], env)
      bad(rest[0], "rails_signed_global_id's model is a string, got #{TypeNames.display(model[1])}") unless %i[str string].include?(model[1])
      id = expr(rest[1], env)
      bad(rest[1], "rails_signed_global_id's id is an integer, got #{TypeNames.display(id[1])}") unless %i[int i64 i32].include?(id[1])
      found = signing_keywords("rails_signed_global_id", hash, %i[app purpose secret], 'app: "campfire", secret: :secret_key')
      bad(node, "rails_signed_global_id needs `app:` and `secret:`") unless found.key?(:app) && found.key?(:secret)
      app = signing_literal("rails_signed_global_id", "`app:`", found[:app])
      purpose = found.key?(:purpose) ? signing_literal("rails_signed_global_id", "`purpose:`", found[:purpose]) : "attachable"
      secret = signing_secret("rails_signed_global_id", found, node)
      signed_secret!(node, "rails_signed_global_id", secret, "rails_signed_global_id")
      model_arg = model[1] == :str ? model[0] : "&#{wrap(model)}"
      id_arg = id[1] == :i32 ? "i64::from(#{id[0]})" : wrap(id)
      ["axum_dsl_rails_signed_global_id(settings().#{secret}.as_bytes(), #{model_arg}, #{id_arg}, #{AxumDsl.rstr(app)}, #{AxumDsl.rstr(purpose)})", :string, true]
    end

    # json_object("name" => value, ...): one JSON object as a string, serialized directly into a single
    # pre-sized String buffer in exact written key order (zero serde_json::Value / Map allocations).
    # Nested json_object values append straight into the same buffer.
    def json_object_call(node, args, env)
      (@flags["builtins"] ||= {})["json_object"] = true
      stmts = []
      cap = json_object_emit_into(node, args, env, stmts)
      if stmts.size == 1 && stmts[0] == '__j.push_str("{}")'
        ["\"{}\".to_string()", :string, true]
      else
        ["match String::with_capacity(#{cap}) { mut __j => { #{stmts.join('; ')}; __j } }", :string, true]
      end
    end

    # Borrows a :string / :ostr expression without a pointless `.clone()` right before `&...`
    # (e.g. `c.text.clone()` -> `&c.text`, `name.clone()` -> `&name`).
    def json_borrow_expr(v)
      code = wrap(v)
      if code.match?(/\A[A-Za-z_][A-Za-z0-9_]*(?:\(\))?(?:\.[A-Za-z_][A-Za-z0-9_]*)*\.clone\(\)\z/)
        "&#{code.delete_suffix('.clone()')}"
      else
        "&#{code}"
      end
    end

    # Appends one JSON object directly into `__j`, returning a static capacity estimate in bytes.
    def json_object_emit_into(node, args, env, stmts)
      hash = args[0]
      elements = (hash.is_a?(Prism::HashNode) || hash.is_a?(Prism::KeywordHashNode)) ? hash.elements : args
      bad(node, "json_object takes `\"key\" => value` pairs") unless elements.all? { |el| el.is_a?(Prism::AssocNode) }
      if elements.empty?
        stmts << '__j.push_str("{}")'
        return 2
      end
      cap = 1 # closing '}'
      elements.each_with_index do |el, idx|
        bad(el, "json_object is `\"key\" => value` pairs") unless el.is_a?(Prism::AssocNode)
        bad(el.key, "a json_object key is a string literal") unless el.key.is_a?(Prism::StringNode)
        prefix = "#{idx == 0 ? '{' : ','}#{JSON.generate(el.key.unescaped)}:"
        cap += prefix.bytesize
        stmts << "__j.push_str(#{AxumDsl.rstr(prefix)})"
        if el.value.is_a?(Prism::CallNode) && el.value.name == :json_object && el.value.receiver.nil?
          cap += json_object_emit_into(el.value, args_of(el.value), env, stmts)
          next
        end
        v = expr(el.value, env)
        # A nil-able string, number or bool is JSON's null when it is nil (Ruby's to_json writes nil as null).
        if OPT.key?(v[1])
          case OPT.fetch(v[1])
          when :string
            cap += 48
            stmts << "match #{json_borrow_expr(v)} { Some(__v) => axum_dsl_json_push_str(&mut __j, __v), None => __j.push_str(\"null\") }"
          when :i64
            cap += 8
            stmts << "match #{v[0]} { Some(__v) => axum_dsl_json_push_i64(&mut __j, __v), None => __j.push_str(\"null\") }"
          when :f64
            cap += 12
            stmts << "match #{v[0]} { Some(__v) => axum_dsl_json_push_f64(&mut __j, __v), None => __j.push_str(\"null\") }"
          when :bool
            cap += 5
            stmts << "__j.push_str(match #{v[0]} { Some(true) => \"true\", Some(false) => \"false\", None => \"null\" })"
          else
            bad(el.value, "a json_object value cannot be nil; use `|| default`")
          end
          next
        end
        case v[1]
        when :str
          cap += 48
          stmts << "axum_dsl_json_push_str(&mut __j, #{v[0]})"
        when :string
          cap += 48
          stmts << "axum_dsl_json_push_str(&mut __j, #{json_borrow_expr(v)})"
        when :int, :i64
          cap += 8
          stmts << "axum_dsl_json_push_i64(&mut __j, #{v[0]})"
        when :i32
          cap += 8
          stmts << "axum_dsl_json_push_i64(&mut __j, i64::from(#{v[0]}))"
        when :f64
          cap += 12
          stmts << "axum_dsl_json_push_f64(&mut __j, #{v[0]})"
        when :bool
          cap += 5
          stmts << "__j.push_str(if #{v[0]} { \"true\" } else { \"false\" })"
        else
          bad(el.value, "a json_object value is a string, number or bool, got #{TypeNames.display(v[1])}")
        end
      end
      stmts << "__j.push('}')"
      cap
    end

    # json_array(["{\"a\":1}", ...]): a JSON array of already-serialized objects; built in one exact-capacity
    # String buffer (zero intermediate join allocation).
    def json_array_call(node, args, env)
      bad(node, "json_array takes one list of JSON strings") unless args.size == 1
      v = expr(args[0], env)
      bad(args[0], "json_array takes a list of strings, got #{TypeNames.display(v[1])}") unless v[1] == :strs || LISTS[v[1]] == :string
      ["match &#{wrap(v)} { __items => { let __cap: usize = if __items.is_empty() { 2 } else { 1 + __items.iter().map(|__s| __s.len() + 1).sum::<usize>() }; let mut __j = String::with_capacity(__cap); __j.push('['); for (__i, __s) in __items.iter().enumerate() { if __i > 0 { __j.push(','); } __j.push_str(__s); } __j.push(']'); __j } }", :string, true]
    end


    # urlsafe_base64(text): Ruby's `Base64.urlsafe_encode64(text)`, the url-safe alphabet padded with `=`.
    def urlsafe_base64_call(node, args, env)
      bad(node, "urlsafe_base64 takes exactly one string") unless args.size == 1
      text = expr(args[0], env)
      bad(args[0], "urlsafe_base64 takes a string, got #{TypeNames.display(text[1])}") unless %i[str string].include?(text[1])
      (@flags["builtins"] ||= {})["urlsafe_base64"] = true
      text_arg = text[1] == :str ? text[0] : "#{wrap(text)}.as_str()"
      ["axum_dsl_urlsafe_base64(#{text_arg})", :string, true]
    end

    # url_encode(text): Ruby's `URI.encode_www_form_component(text)` (Rack::Utils.escape), the escaping Rails
    # uses when it appends a query parameter: `new_session_url(email_address:)` writes `%40` for the @. The kept set
    # is Ruby's form encoding, not RFC 3986's: `*` stays and `~` is written %7E.
    def url_encode_call(node, args, env)
      bad(node, "url_encode takes exactly one string") unless args.size == 1
      text = expr(args[0], env)
      bad(args[0], "url_encode takes a string, got #{TypeNames.display(text[1])}") unless %i[str string].include?(text[1])
      (@flags["builtins"] ||= {})["url_encode"] = true
      text_arg = text[1] == :str ? text[0] : "#{wrap(text)}.as_str()"
      ["axum_dsl_url_encode(#{text_arg})", :string, true]
    end

    # The Active Storage disk service calls, and how many strings each takes before `secret:`.
    STORAGE_CALLS = { active_storage_disk_path: 3, active_storage_verified_id: 1, active_storage_verified_key: 1 }.freeze

    # active_storage_disk_path(key, filename, content_type, secret: :secret_key): `blob.url` on the disk service, the
    # path `/rails/active_storage/disk/<signed blob_key>/<filename>` (inline, expiring in five minutes).
    # active_storage_verified_id(token, secret:): the id inside `blob.signed_id`, or nil.
    # active_storage_verified_key(token, secret:): the blob key inside a disk URL's signed key, or nil (bad
    # signature, wrong purpose, expired). `secret:` names the one SECRET_KEY_BASE setting, as every signing call does.
    def active_storage_call(node, name, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      want = STORAGE_CALLS.fetch(name)
      bad(node, "#{name} takes #{want} string#{want > 1 ? 's' : ''} and `secret: :secret_key`") unless rest.size == want
      strings = rest.map do |arg|
        v = expr(arg, env)
        bad(arg, "#{name} takes strings, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
        v[1] == :str ? v[0] : "&#{wrap(v)}"
      end
      found = signing_keywords(name.to_s, hash, %i[secret], "secret: :secret_key")
      secret = signing_secret(name.to_s, found, node)
      signed_secret!(node, name.to_s, secret, name.to_s)
      key = "settings().#{secret}.as_bytes()"
      case name
      when :active_storage_disk_path then ["axum_dsl_active_storage_disk_path(#{key}, #{strings.join(', ')})", :string, true]
      when :active_storage_verified_id then ["axum_dsl_active_storage_verified_id(#{key}, #{strings[0]})", :oi64, true]
      else ["axum_dsl_active_storage_verified_key(#{key}, #{strings[0]})", :ostr, true]
      end
    end

    # active_storage_direct_upload_url(key, content_type, byte_size, checksum, secret: :secret_key): the path of
    # DiskService#url_for_direct_upload, `/rails/active_storage/disk/<signed blob_token>` (five minutes), which
    # DirectUploadsController#create answers with (prefix request_base_url for Rails' absolute URL).
    def direct_upload_url_call(node, args, env)
      name = :active_storage_direct_upload_url
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "#{name} takes the key, the content type, the byte size, the checksum and `secret: :secret_key`") unless rest.size == 4
      vals = rest.map { |arg| expr(arg, env) }
      [0, 1, 3].each do |i|
        bad(rest[i], "#{name} takes strings for the key, the content type and the checksum, got #{TypeNames.display(vals[i][1])}") unless %i[str string].include?(vals[i][1])
      end
      bad(rest[2], "#{name}'s byte size is an integer, got #{TypeNames.display(vals[2][1])}") unless %i[i64 i32 int].include?(vals[2][1])
      found = signing_keywords(name.to_s, hash, %i[secret], "secret: :secret_key")
      secret = signing_secret(name.to_s, found, node)
      signed_secret!(node, name.to_s, secret, name.to_s)
      (@flags["builtins"] ||= {})[name.to_s] = true
      str = ->(v) { v[1] == :str ? v[0] : "#{wrap(v)}.as_str()" }
      ["axum_dsl_active_storage_direct_upload_url(settings().#{secret}.as_bytes(), #{str.(vals[0])}, #{str.(vals[1])}, (#{wrap(vals[2])}) as i64, #{str.(vals[3])})", :string, true]
    end

    # active_storage_disk_upload(token, root, secret: :secret_key): DiskController#update, the status it answers with
    # (204 written, 404 a token that does not verify, 422 a Content-Type, Content-Length or checksum that is not the
    # token's). It reads the request body, so it is for a route body, and the route's params stay in the path.
    def disk_upload_call(node, args, env)
      name = :active_storage_disk_upload
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "#{name} takes the token, the storage root and `secret: :secret_key`") unless rest.size == 2
      bad(node, "#{name} reads the request body, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @kind == :route && !@helper
      vals = rest.map { |arg| expr(arg, env) }
      vals.each_with_index do |v, i|
        bad(rest[i], "#{name} takes strings, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      end
      found = signing_keywords(name.to_s, hash, %i[secret], "secret: :secret_key")
      secret = signing_secret(name.to_s, found, node)
      signed_secret!(node, name.to_s, secret, name.to_s)
      (@flags["builtins"] ||= {})[name.to_s] = true
      need(:body)
      need(:headers)
      @uses_async = true
      @async_reason ||= "writes an uploaded file (line #{node.location.start_line})"
      str = ->(v) { v[1] == :str ? v[0] : "#{wrap(v)}.as_str()" }
      ["axum_dsl_active_storage_disk_upload(settings().#{secret}.as_bytes(), #{str.(vals[0])}, &__headers, &__body, #{str.(vals[1])}).await", :i64, true]
    end

    # active_storage_blob_id(id, secret: :secret_key): `blob.signed_id`, as the view marker of the same name writes it.
    def blob_id_call(node, args, env)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "active_storage_blob_id takes the blob's id and `secret: :secret_key`") unless rest.size == 1
      v = expr(rest[0], env)
      bad(rest[0], "active_storage_blob_id takes an integer, got #{TypeNames.display(v[1])}") unless %i[i64 i32 int].include?(v[1])
      found = signing_keywords("active_storage_blob_id", hash, %i[secret], "secret: :secret_key")
      secret = signing_secret("active_storage_blob_id", found, node)
      signed_secret!(node, "active_storage_blob_id", secret, "active_storage_variation")
      ["axum_dsl_active_storage_blob_id(settings().#{secret}.as_bytes(), (#{wrap(v)}) as i64)", :string, true]
    end

    # rate_limited?("name", to: 10, within: 180): Rails' `rate_limit to:, within:` as a check a filter or route makes
    # where Rails' before_action sits, so the callbacks before it (a ban check, say) decide first and uncounted. It
    # counts this request under "name" and the client address (`request_ip`'s), the count expiring `within` seconds
    # after its first request (the cache key's expires_in), and is true past `to`.
    def rate_limited_call(node, args)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      unless rest.size == 1 && rest[0].is_a?(Prism::StringNode) && hash
        bad(node, "rate_limited? takes a literal name, `to:` and `within:` (seconds): rate_limited?(\"sessions\", to: 10, within: 180)")
      end
      kws = hash.elements.to_h do |el|
        bad(el, "rate_limited? takes `to:` and `within:`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        [el.key.unescaped.to_sym, el.value]
      end
      bad(node, "rate_limited? takes only `to:` and `within:`, got #{(kws.keys - %i[to within]).join(', ')}") unless (kws.keys - %i[to within]).empty?
      to, within = %i[to within].map do |k|
        v = kws[k]
        bad(node, "rate_limited?'s `#{k}:` is a positive whole number") unless v.is_a?(Prism::IntegerNode) && v.value.positive?
        v.value
      end
      need(:headers, :peer)
      flags = (@flags["builtins"] ||= {})
      flags["request_ip"] = true
      flags["rate_limited?"] = true
      ["axum_dsl_rate_limited(#{AxumDsl.rstr(rest[0].unescaped)}, axum_dsl_request_ip(&__headers, __peer), #{to}, #{within})", :bool, true]
    end


    # respond(:get, "/path", body: "a=1", headers: { "Cookie" => c }): a law's request to this service, answered
    # in-process by the same router `main` serves (ConnectInfo 127.0.0.1), against the state the service started with.
    # The answer is a Law::Response record: status, body, location, content_type and headers ("name: value" lines,
    # names lowercase). Only a law may call it: a route asking itself would deadlock, and laws are the tests.
    LAW_RESPONSE = "Law::Response"
    LAW_RESPONSE_FIELDS = [%w[status i64], %w[body string], %w[location string], %w[content_type string], %w[headers string]].freeze
    RESPOND_METHODS = %w[get post put patch delete head options].freeze

    def respond_call(node, args, env)
      bad(node, "respond(...) is for a law's body: it sends this service a request, as a test does") unless @tool.to_s.start_with?("law `")
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      unless rest.size == 2 && rest[0].is_a?(Prism::SymbolNode) && RESPOND_METHODS.include?(rest[0].unescaped)
        bad(node, "respond takes a method (:#{RESPOND_METHODS.join(', :')}) and a path, then optional `body:` and `headers:`")
      end
      str = lambda do |n|
        v = expr(n, env)
        bad(n, "respond takes strings here, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
        v[1] == :str ? "#{v[0]}.to_string()" : wrap(v)
      end
      path = str.(rest[1])
      body = "String::new()"
      headers = []
      header_map = nil
      hash&.elements&.each do |el|
        bad(el, "respond takes `body:` and `headers:`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        case el.key.unescaped
        when "body" then body = str.(el.value)
        when "headers"
          unless el.value.is_a?(Prism::HashNode) # a map built earlier in the law: { "Cookie" => c }
            v = expr(el.value, env)
            bad(el.value, "respond's `headers:` is a hash of names to strings, got #{TypeNames.display(v[1])}") unless v[1].to_s == "map<string>"
            header_map = "#{wrap(v)}.iter().map(|(k, v)| (k.clone(), v.clone())).collect::<Vec<(String, String)>>()"
            next
          end
          el.value.elements.each do |h|
            unless h.is_a?(Prism::AssocNode) && h.key.is_a?(Prism::StringNode)
              bad(h, "respond's `headers:` is a hash of literal names to strings, or a map built earlier")
            end
            headers << "(#{AxumDsl.rstr(h.key.unescaped)}.to_string(), #{str.(h.value)})"
          end
        else bad(el, "respond takes `body:` and `headers:`, not `#{el.key.unescaped}:`")
        end
      end
      CompositeTypes::Opaque.register(LAW_RESPONSE, "AxumDslLawResponse", nil, LAW_RESPONSE_FIELDS.map { |n, t| [n, t, nil] }) unless CompositeTypes::Opaque.entry(LAW_RESPONSE)
      @flags["route_laws"] = true
      raises!(:other, "a law request (line #{node.location.start_line})")
      ["axum_dsl_law_respond(#{AxumDsl.rstr(rest[0].unescaped.upcase)}, &#{path}, #{body}, #{header_map || "vec![#{headers.join(', ')}]"})?",
       CompositeTypes::Opaque.symbol(LAW_RESPONSE), true]
    end

    # cookie_header(:session_token, token, format: :rails7): in a law, the `name=value` a browser sends back after
    # the service's `set_cookie :session_token, token` -- signed the same way (the cookie's format, or the
    # `cookies` declaration's), so respond(..., headers: { "Cookie" => cookie_header(...) }) is a signed-in request.
    def cookie_header_call(node, args, env)
      bad(node, "cookie_header(...) is for a law's body: it is the Cookie a browser would send") unless @tool.to_s.start_with?("law `")
      rest = args.dup
      kwn = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "cookie_header takes the cookie's name and its value, then optional `format:` or `signed: false`") unless rest.size == 2
      cookies_declared!(node, "cookie_header")
      name = cookie_name(rest[0], "cookie_header")
      v = expr(rest[1], env)
      bad(rest[1], "cookie_header takes a string value, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      o = cookie_options(kwn)
      value = v[1] == :str ? v[0] : "&#{wrap(v)}"
      use = (@flags["cookie_use"] ||= {})
      line = if o[:signed]
               use["set"] = true
               formats = (use["set_formats"] ||= [])
               formats << o[:format] unless formats.include?(o[:format])
               "#{AxumDsl::Cookies.set_fn(o[:format])}(#{AxumDsl.rstr(name)}, #{value}, true, \"Lax\", false, None)"
             else
               use["unsigned_write"] = true
               "axum_dsl_set_cookie_raw(#{AxumDsl.rstr(name)}, #{value}, true, \"Lax\", false, None)"
             end
      @flags["route_laws"] = true # the signature reads the settings, which the service's startup loads
      ["{ axum_dsl_law_started(); #{line}.split(';').next().unwrap_or_default().to_string() }", :string, true]
    end

    # active_storage_key: a fresh blob key, `has_secure_token :key, length: 28` (SecureRandom.base36).
    def active_storage_key_call(node, args)
      bad(node, "active_storage_key takes no arguments") unless args.empty?
      (@flags["builtins"] ||= {})["active_storage_key"] = true
      ["axum_dsl_active_storage_key()", :string, true]
    end

    # inline_disposition(filename): the `Content-Disposition` Active Storage's disk service serves a blob with,
    # `inline; filename="moon.jpg"; filename*=UTF-8''moon.jpg` (ActionDispatch::Http::ContentDisposition).
    def inline_disposition_call(node, args, env)
      bad(node, "inline_disposition takes exactly one filename") unless args.size == 1
      name = expr(args[0], env)
      bad(args[0], "inline_disposition takes a string, got #{TypeNames.display(name[1])}") unless %i[str string].include?(name[1])
      (@flags["builtins"] ||= {})["inline_disposition"] = true
      name_arg = name[1] == :str ? name[0] : "&#{wrap(name)}"
      ["axum_dsl_content_disposition(\"inline\", #{name_arg})", :string, true]
    end

    # urlsafe_decode64(text): Ruby's `Base64.urlsafe_decode64(text)` as UTF-8 text, or nil where Ruby raises
    # ArgumentError (malformed Base64) or the bytes are not UTF-8.
    def urlsafe_decode64_call(node, args, env)
      bad(node, "urlsafe_decode64 takes exactly one string") unless args.size == 1
      text = expr(args[0], env)
      bad(args[0], "urlsafe_decode64 takes a string, got #{TypeNames.display(text[1])}") unless %i[str string].include?(text[1])
      (@flags["builtins"] ||= {})["urlsafe_decode64"] = true
      text_arg = text[1] == :str ? text[0] : "#{wrap(text)}.as_str()"
      ["axum_dsl_urlsafe_decode64(#{text_arg})", :ostr, true]
    end

    # qr_code_svg(text): `RQRCode::QRCode.new(text).as_svg(viewbox: true, fill: :white, color: :black)`, byte for byte,
    # or nil where the text does not fit a version 40 code (rqrcode raises).
    # opengraph_unfurl(url): Campfire's `Opengraph::Metadata.from_url(url)` as UnfurlLinksController#create answers it, the
    # JSON when the metadata validates and nil otherwise (lib/axum_dsl/opengraph.rb). It fetches the URL, so it is async
    # and belongs to a route body.
    def opengraph_unfurl_call(node, args, env)
      bad(node, "opengraph_unfurl takes exactly one string, the URL") unless args.size == 1
      bad(node, "opengraph_unfurl fetches a URL, so it is for a route or job body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless (@route || @kind == :job) && !@helper && @kind != :error
      url = expr(args[0], env)
      bad(args[0], "opengraph_unfurl takes a string, got #{TypeNames.display(url[1])}") unless %i[str string].include?(url[1])
      (@flags["builtins"] ||= {})["opengraph_unfurl"] = true
      @uses_async = true
      @async_reason ||= "fetches a URL with opengraph_unfurl (line #{node.location.start_line})"
      url_arg = url[1] == :str ? url[0] : "#{wrap(url)}.as_str()"
      ["axum_dsl_opengraph_unfurl(#{url_arg}).await", :ostr, true]
    end

    # web_push(endpoint, p256dh, auth, payload, vapid_public, vapid_private, subject): one Web Push delivery
    # (lib/axum_dsl/web_push.rb), 1 when the subscription is to be invalidated, else 0. It sends a request, so it is
    # async and belongs to a route body, normally inside `later do ... end`.
    WEB_PUSH_ARGS = %w[endpoint p256dh auth payload vapid_public vapid_private subject].freeze

    def web_push_call(node, args, env)
      unless args.size == WEB_PUSH_ARGS.size
        bad(node, "web_push takes #{WEB_PUSH_ARGS.size} strings: #{WEB_PUSH_ARGS.join(', ')}")
      end
      bad(node, "web_push sends a request, so it is for a route or job body") unless (@route || @kind == :job) && !@helper && %i[route job].include?(@kind)
      parts = args.zip(WEB_PUSH_ARGS).map do |arg, label|
        v = expr(arg, env)
        ok = %i[str string].include?(v[1]) || (label == "vapid_private" && v[1] == :secret) # the signing key may be a secret setting
        bad(arg, "web_push's `#{label}` is a string, got #{TypeNames.display(v[1])}") unless ok
        v[1] == :str ? v[0] : "#{wrap(v)}.as_str()"
      end
      (@flags["builtins"] ||= {})["web_push"] = true
      @uses_async = true
      @async_reason ||= "sends a Web Push (line #{node.location.start_line})"
      ["axum_dsl_web_push(#{parts.join(', ')}).await", :i64, true]
    end

    # webhook_post(url, payload): Campfire's Webhook#deliver, the reply text a bot posts back or nil
    # (lib/axum_dsl/webhook.rb). It sends a request, so it is async and belongs to a route body, normally in `later`.
    def webhook_post_call(node, args, env)
      bad(node, "webhook_post takes two strings: the URL and the JSON payload") unless args.size == 2
      bad(node, "webhook_post sends a request, so it is for a route or job body") unless (@route || @kind == :job) && !@helper && %i[route job].include?(@kind)
      parts = args.zip(%w[url payload]).map do |arg, label|
        v = expr(arg, env)
        bad(arg, "webhook_post's `#{label}` is a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
        v[1] == :str ? v[0] : "#{wrap(v)}.as_str()"
      end
      (@flags["builtins"] ||= {})["webhook_post"] = true
      @uses_async = true
      @async_reason ||= "posts a bot webhook (line #{node.location.start_line})"
      ["axum_dsl_webhook_post(#{parts.join(', ')}).await", :ostr, true]
    end

    def qr_code_svg_call(node, args, env)
      bad(node, "qr_code_svg takes exactly one string") unless args.size == 1
      text = expr(args[0], env)
      bad(args[0], "qr_code_svg takes a string, got #{TypeNames.display(text[1])}") unless %i[str string].include?(text[1])
      (@flags["builtins"] ||= {})["qr_code_svg"] = true
      text_arg = text[1] == :str ? text[0] : "#{wrap(text)}.as_str()"
      ["axum_dsl_qr_code_svg(#{text_arg})", :ostr, true]
    end

    # upload.store(root): the Disk service's upload of an `:upload` field's file (multipart.rb): a fresh key, the file at
    # <root>/<key[0,2]>/<key[2,2]>/<key>, and the key as the value. The root is a string, such as setting(:storage). It
    # writes a file, so it runs in a route body and fails the request (the `error` filter, or a 500) when the write fails.
    def upload_store_call(node, args, recv, env)
      bad(node, "store takes the storage root, a string such as setting(:storage)") unless args.size == 1
      bad(node, "store writes a file, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @route && !@helper && @kind != :error
      root = expr(args[0], env)
      bad(args[0], "store takes the storage root as a string, got #{TypeNames.display(root[1])}") unless %i[str string].include?(root[1])
      (@flags["builtins"] ||= {})["upload_store"] = true
      raises!(:other, "store (line #{node.location.start_line})")
      @uses_async = true
      @async_reason ||= "stores an upload (line #{node.location.start_line})"
      root_arg = root[1] == :str ? root[0] : "&#{wrap(root)}"
      [try_op("axum_dsl_upload_store(&#{wrap(recv)}, #{root_arg}).await"), :string, true]
    end

    # upload.store_file(root), or upload&.store_file(root) for an upload that may be nil: `store`, and the file as a StoredFile
    # (its key and the fields of the blob row), the value `attach` takes. A nil upload gives nil. A file write must come before
    # the `transaction` that attaches it, so this is for a route body, like `store`.
    def upload_store_file_call(node, args, recv, env, optional: false)
      bad(node, "store_file takes the storage root, a string such as setting(:storage)") unless args.size == 1
      bad(node, "store_file writes a file, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @route && !@helper
      root = expr(args[0], env)
      bad(args[0], "store_file takes the storage root as a string, got #{TypeNames.display(root[1])}") unless %i[str string].include?(root[1])
      (@flags["builtins"] ||= {})["upload_store"] = true
      raises!(:other, "store_file (line #{node.location.start_line})")
      @uses_async = true
      @async_reason ||= "stores an upload (line #{node.location.start_line})"
      root_arg = root[1] == :str ? root[0] : "&#{wrap(root)}"
      return [try_op("axum_dsl_upload_store_file(&#{wrap(recv)}, #{root_arg}).await"), :"struct:StoredFile", true] unless optional

      stored = try_op("axum_dsl_upload_store_file(__u, #{root_arg}).await")
      ["match &#{wrap(recv)} { Some(__u) => Some(#{stored}), None => None }", :"opt<struct:StoredFile>", false]
    end

    # attach(:avatar, user_id, stored): what a `has_one_attached :avatar` makes (reader.rb add_attached_statements) run as one unit
    # inside a `transaction`: the blob row, the old attachment removed, the attachment row and the owner touched. `stored` is
    # `upload&.store_file(setting(:storage))`, and nil attaches nothing. `fresh: true` is for an owner created in the same
    # transaction: no old attachment to remove and no touch. The call is the statements it expands to, so the SQL does not
    # depend on how the owner is named: a loaded record would lower to the same call with its id.
    def attach_call(node, args, env)
      kwn = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
      pos = kwn ? args[0...-1] : args
      shape = "attach(:name, owner_id, stored)"
      bad(node, "attach takes the attachment name, the owner's id and the stored file: `#{shape}`") unless pos.size == 3
      attached = @flags["attached"] || {}
      bad(node, "no model declares a `has_one_attached`, so there is nothing to attach (`has_one_attached :avatar` in a `model`)") if attached.empty?
      bad(pos[0], "the attachment name is a symbol such as `:avatar`: `#{shape}`") unless pos[0].is_a?(Prism::SymbolNode)
      name = pos[0].unescaped
      info = attached[name] or
        bad(pos[0], "no model declares `has_one_attached :#{name}` (declared: #{attached.keys.map { |k| ":#{k}" }.join(', ')})", word: name, from: attached.keys)
      fresh = false
      replace = false
      (kwn ? kwn.elements : []).each do |el|
        key = el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) ? el.key.unescaped : nil
        if key == "replace"
          bad(el, "attach takes `replace: :purge`, the only way to replace the old attachment other than detaching it") unless el.value.is_a?(Prism::SymbolNode) && el.value.unescaped == "purge"
          replace = true
          next
        end
        ok = key == "fresh" && (el.value.is_a?(Prism::TrueNode) || el.value.is_a?(Prism::FalseNode))
        bad(el, "attach takes `fresh: true` or `fresh: false`, or `replace: :purge`, as its keywords") unless ok
        fresh = el.value.is_a?(Prism::TrueNode)
      end
      bad(node, "attach(:#{name}, ..., replace: :purge) purges the old attachment, which `fresh: true` has none of; leave one out") if fresh && replace
      what = "attach(:#{name})"
      unless @in_transaction
        bad(node, "#{what} runs #{info['statements'].size} statements that must stand or fall together, so it is called inside a transaction: `transaction do attach(:#{name}, ...) end`")
      end
      bad(node, "#{what} runs in a route, a filter or a `current` body, not in a helper or a binding") unless @route || %i[current cable job].include?(@kind)
      bad(node, "#{what} cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      owner = transaction_arg_value(pos[1], env, what, "owner id")
      owner_code = helper_arg(pos[1], owner, :i64, "attach", "owner id", what)
      stored = transaction_arg_value(pos[2], env, what, "stored")
      optional = stored[1] == :"opt<struct:StoredFile>"
      unless optional || stored[1] == :"struct:StoredFile"
        bad(pos[2], "#{what} takes the file `upload&.store_file(setting(:storage))` gives, got #{TypeNames.display(stored[1])}")
      end
      # `replace: :purge` runs the purge statements (and the detach) where the plain detach would run, before the new blob row.
      names = if replace
        [*info["replace_run"], *info["statements"].values_at("insert", "attach", "touch").compact]
      else
        info["statements"].reject { |role, _| fresh && %w[detach touch].include?(role) }.values
      end
      calls = attached_calls(names, info, owner_code, node, what)
      statements_raise!(names, what)
      body = calls.join(" ")
      code = optional ? "if let Some(__stored) = &#{wrap(stored)} { #{body} }" : "{ let __stored = &#{wrap(stored)}; #{body} }"
      ["{ #{code} 0i64 }", :i64, true]
    end

    # The calls of the generated statements `names` (attach_call, purge_call), in that order, each given the owner's id and, where it
    # takes a blob column, the stored file.
    def attached_calls(names, info, owner_code, node, what)
      names.map do |sname|
        q = @flags["queries"].fetch(sname)
        parts = q["args"].map do |aname, _type|
          case aname
          when info["owner_arg"] then owner_code
          when "ids" then "__ids_#{info['ids_from'].fetch(sname)}.clone()" # the blob ids a purge read before it deleted the rows that name them
          when "byte_size" then "__stored.size"
          when "key", "filename", "content_type", "metadata", "checksum" then "__stored.#{aname}.clone()"
          else bad(node, "#{what}: the statement `#{sname}` takes `#{aname}`, which attach does not give")
          end
        end
        (@flags["used_queries"] ||= {})[sname] = true
        (@flags["queries_in_tx"] ||= {})[sname] = true
        suffix = @flags["database_adapter"] == "mysql" ? ".await?" : "?"
        call = "#{Db.on_name(q)}(__tx, #{parts.join(', ')})#{suffix}"
        q["kind"] == "query" ? "let __ids_#{sname} = #{call};" : "#{call};"
      end
    end

    # purge(:avatar, user_id): Active Storage's `avatar.destroy` + PurgeJob for a `has_one_attached :avatar`, run as one unit inside a
    # `transaction`: the owner touched, the variants of the blob (their image attachments, records and blobs), the blob, then the
    # attachment (reader.rb add_attached_statements; the notice N-ATTACHED lists them). Files stay on disk. With no attachment it still
    # touches the owner, so a caller that must not guards with `attached(:avatar)`.
    def purge_call(node, args, env)
      shape = "purge(:name, owner_id)"
      bad(node, "purge takes the attachment name and the owner's id: `#{shape}`") unless args.size == 2
      attached = @flags["attached"] || {}
      bad(node, "no model declares a `has_one_attached`, so there is nothing to purge (`has_one_attached :avatar` in a `model`)") if attached.empty?
      bad(args[0], "the attachment name is a symbol such as `:avatar`: `#{shape}`") unless args[0].is_a?(Prism::SymbolNode)
      name = args[0].unescaped
      info = attached[name] or
        bad(args[0], "no model declares `has_one_attached :#{name}` (declared: #{attached.keys.map { |k| ":#{k}" }.join(', ')})", word: name, from: attached.keys)
      what = "purge(:#{name})"
      bad(node, "#{what} runs #{info['purge_run'].size} statements that must stand or fall together, so it is called inside a transaction: `transaction do purge(:#{name}, ...) end`") unless @in_transaction
      bad(node, "#{what} runs in a route, a filter or a `current` body, not in a helper or a binding") unless @route || %i[current cable job].include?(@kind)
      bad(node, "#{what} cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      owner = transaction_arg_value(args[1], env, what, "owner id")
      owner_code = helper_arg(args[1], owner, :i64, "purge", "owner id", what)
      calls = attached_calls(info["purge_run"], info, owner_code, node, what)
      statements_raise!(info["purge_run"], what)
      ["{ #{calls.join(' ')} 0i64 }", :i64, true]
    end

    # crc32(text): Ruby's `Zlib.crc32(text)`, the unsigned 32-bit CRC-32 the avatar palette indexes with.
    def crc32_call(node, args, env)
      bad(node, "crc32 takes exactly one string") unless args.size == 1
      text = expr(args[0], env)
      bad(args[0], "crc32 takes a string, got #{TypeNames.display(text[1])}") unless %i[str string].include?(text[1])
      (@flags["builtins"] ||= {})["crc32"] = true
      text_arg = text[1] == :str ? text[0] : "#{wrap(text)}.as_str()"
      ["axum_dsl_crc32(#{text_arg})", :i64, true]
    end

    # plain_text(html): Action Text's `to_plain_text` of a stored body (ActionText::PlainTextConversion, the
    # trailing newlines removed): the same conversion a sanitizer's `attachments:` uses.
    def plain_text_call(node, args, env)
      bad(node, "plain_text takes exactly one string, the Action Text HTML") unless args.size == 1
      html = expr(args[0], env)
      bad(args[0], "plain_text takes a string, got #{TypeNames.display(html[1])}") unless %i[str string].include?(html[1])
      (@flags["builtins"] ||= {})["plain_text"] = true
      html_arg = html[1] == :str ? html[0] : "#{wrap(html)}.as_str()"
      ["axum_dsl_action_text_plain_text(#{html_arg})", :string, true]
    end

    # action_text_html(html): the body Action Text stores when it is given html (ActionText::Content.new: stripped,
    # parsed as an HTML5 fragment and serialized; sanitize.rb ACTION_TEXT_HTML_CALL), as a raw bot post's body is.
    def action_text_html_call(node, args, env)
      bad(node, "action_text_html takes exactly one string") unless args.size == 1
      html = expr(args[0], env)
      bad(args[0], "action_text_html takes a string, got #{TypeNames.display(html[1])}") unless %i[str string].include?(html[1])
      (@flags["builtins"] ||= {})["action_text_html"] = true
      html_arg = html[1] == :str ? html[0] : "#{wrap(html)}.as_str()"
      ["axum_dsl_action_text_html(#{html_arg})", :string, true]
    end

    # request_body: Rails' `request.body.read.force_encoding("UTF-8")`, the whole request body as text (bytes that are
    # not UTF-8 become U+FFFD). Route bodies only; the emitter takes the body as the handler's last extractor, so
    # the reader refuses a route that also reads its params from a JSON or form body (Reader#route_decl).
    def request_body_call(node, args)
      bad(node, "request_body takes no arguments") unless args.empty?
      bad(node, "request_body reads the request body, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @kind == :route && !@helper
      (@flags["builtins"] ||= {})["request_body"] = true
      need(:body)
      ["::std::string::String::from_utf8_lossy(&__body).into_owned()", :string, true]
    end

    # request_upload(:name): the file part of that name in a multipart request body, as an `:upload` field's value
    # (nil when the body is not multipart, is malformed, or has no file part of that name; a part whose filename is
    # empty is no file, as Rack drops it). It is for a route that also reads `request_body`, such as the bot API's
    # `params[:attachment]` beside its `raw_request_body`: the two read the same bytes, so the body is taken once.
    def request_upload_call(node, args)
      bad(node, "request_upload takes the file part's name, a symbol such as :attachment") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
      bad(node, "request_upload reads the request body, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @kind == :route && !@helper
      (@flags["builtins"] ||= {})["request_upload"] = true
      need(:body)
      need(:headers)
      ["axum_dsl_request_upload(&__headers, &__body, #{AxumDsl.rstr(args[0].unescaped)})", :"opt<struct:Upload>", true]
    end

    # image_variant(path, filename, width, height): Active Storage's `variant(resize_to_limit: [width, height])` of the
    # image at path, made with libvips as ImageProcessing::Vips makes it (lib/axum_dsl/image_variant.rb), as an Upload
    # named filename (whose extension is the format), or nil. It reads and writes files, so it is for a route body.
    def image_variant_call(node, args, env)
      bad(node, "image_variant takes the source path, the variant's filename (its extension is the format), the width and the height") unless args.size == 4
      bad(node, "image_variant reads and writes files, so it is for a route body, not #{@helper ? 'a helper' : "a #{@kind} body"}") unless @route && !@helper && @kind != :error
      path, filename, width, height = args.map { |a| expr(a, env) }
      bad(args[0], "image_variant's path is a string, got #{TypeNames.display(path[1])}") unless %i[str string].include?(path[1])
      bad(args[1], "image_variant's filename is a string, got #{TypeNames.display(filename[1])}") unless %i[str string].include?(filename[1])
      [[args[2], width, "width"], [args[3], height, "height"]].each do |arg, v, what|
        bad(arg, "image_variant's #{what} is an integer, got #{TypeNames.display(v[1])}") unless %i[i64 i32 int].include?(v[1])
      end
      (@flags["builtins"] ||= {})["image_variant"] = true
      @uses_async = true
      @async_reason ||= "makes an image variant (line #{node.location.start_line})"
      str = ->(v) { v[1] == :str ? v[0] : "#{wrap(v)}.as_str()" }
      int = ->(v) { "(#{wrap(v)}) as i64" }
      ["axum_dsl_image_variant(#{str.(path)}, #{str.(filename)}, #{int.(width)}, #{int.(height)}).await", :"opt<struct:Upload>", true]
    end

    # h(value) escapes a value for HTML; raw(value) gives the same value with no escaping, the XSS door a

    # file_text(:name): the text of a file declared with `file "path", as: :name`, read from disk on this call, so
    # an edit to the file needs no rebuild. The read can fail, so the call is fallible. A helper may use it.
    def file_text_call(node, args)
      unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        bad(node, "file_text(:name) takes the `as:` name of a file declared with `file \"path\", as: :name`")
      end
      f = declared_file(args[0], "file_text")
      bad(node, "`#{f["name"]}` is a `binary: true` file: send it by its path with file_path(:#{f["name"]}), it has no text") if f["binary"]
      (@flags["used_files"] ||= {})[f["name"]] = true
      (@flags["file_texts"] ||= {})[f["name"]] = true # the emitter writes file_text_<name> only for these
      raises!(:other, "file_text(:#{f['name']})")
      [try_op("file_text_#{f['name']}()"), :string, true]
    end

    # file_path(:name): the path the server reads a `file` from (the `env:` variable when it is set, else where the
    # compiler found it), for a message or a traceback that should name the file. It does not read the file.
    def file_path_call(node, args)
      unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        bad(node, "file_path(:name) takes the `as:` name of a file declared with `file \"path\", as: :name`")
      end
      f = declared_file(args[0], "file_path")
      (@flags["used_files"] ||= {})[f["name"]] = true
      ["file_path_#{f['name']}().display().to_string()", :string, true]
    end

    # entry(:file, :name): the string "name", refused unless :name is one of that file's `entries:`, so a
    # function the server names is one the compiler found in the file.
    def entry_call(node, args)
      unless args.size == 2 && args.all?(Prism::SymbolNode)
        bad(node, "entry(:file, :name) takes the file's `as:` name and one of its entries: names")
      end
      f = declared_file(args[0], "entry")
      e = declared_entry(f, args[1], "entry")
      mark_entry(f, e, node)
      [AxumDsl.rstr(e), :str, true]
    end

    # entry_args(:file, :name, key: value, ...): the JSON text of a call's arguments, written by the compiler from
    # typed values (nil is null) and checked against what `def name` declares: the fields of its one TypedDict
    # parameter, or its plain parameters. With `unchecked: %i[args]` on the file the keys and types are not checked.
    def entry_args_call(node, args, env)
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
      heads = kw ? args[0...-1] : args
      unless heads.size == 2 && heads.all?(Prism::SymbolNode)
        bad(node, "entry_args(:file, :name, key: value, ...) takes the file's `as:` name, one of its entries: names and the arguments as keywords")
      end
      f = declared_file(heads[0], "entry_args")
      e = declared_entry(f, heads[1], "entry_args")
      mark_entry(f, e, node)
      (@flags["built_entries"] ||= {})["#{f['name']}.#{e}"] = true
      sig = f["sigs"].fetch(e)
      call = "entry_args(:#{f['name']}, :#{e})"
      fields = sig["checked"] ? sig["fields"] : nil
      given = {}
      pairs = (kw ? kw.elements : []).map do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && !el.value.is_a?(Prism::ImplicitNode)
          bad(el, "#{call} takes `key: value` arguments")
        end
        key = el.key.unescaped
        bad(el, "#{call}: duplicate `#{key}:`") if given.key?(key)
        given[key] = true
        field = fields&.find { |x| x["name"] == key }
        if fields && field.nil?
          names = fields.map { |x| x["name"] }
          bad(el.key, "#{call}: `#{key}` is not a field of #{sig['of']} (#{names.join(', ')})", word: key, from: names)
        end
        "#{AxumDsl.rstr(key)}: #{entry_arg_value(el.value, field, call, sig['of'], env)}"
      end
      fields&.each do |x|
        next if !x["required"] || given.key?(x["name"])

        bad(node, "#{call}: #{sig['of']} requires `#{x['name']}` (#{f['path']}:#{x['line']})")
      end
      ["serde_json::json!({#{pairs.join(', ')}}).to_string()", :string, true]
    end

    # One entry_args value, as an expression json! serialises by reference (so a local is not moved). With a
    # field, its type must match the field's annotation, and a nil-able value needs a field that allows None.
    def entry_arg_value(vnode, field, call, of, env)
      nil_ok = field.nil? || field["nilable"]
      return "serde_json::Value::Null" if vnode.is_a?(Prism::NilNode) && nil_ok

      r = vnode.is_a?(Prism::NilNode) ? ["None", :nil, true] : expr(vnode, env)
      t = RINT.fetch(r[1], r[1])
      bad(vnode, "#{call}: a secret cannot be sent as an argument; pass it to a binding or rust_fn function") if t == :secret
      return "(#{wrap(r)})" unless field

      key = field["name"]
      if t == :nil || (OPT.key?(t) && !nil_ok)
        bad(vnode, "#{call}: `#{key}` may be nil here, but #{of} declares `#{key}: #{field['text']}`; use `|| default`")
      end
      inner = OPT.key?(t) ? OPT.fetch(t) : t
      want = field["base"].to_sym
      ok = case want
           when :string then %i[str string].include?(inner)
           when :int then %i[int i32 i64].include?(inner)
           when :f64 then %i[f64 int i32 i64].include?(inner)
           else inner == want
           end
      bad(vnode, "#{call}: `#{key}` is `#{key}: #{field['text']}` in #{of}, got #{TypeNames.display(r[1])}") unless ok
      entry_literal(vnode, field, call, of) if field["literals"]
      "(#{wrap(r)})"
    end

    # A `Literal["a", "b"]` field takes a string literal from its list, or a tool parameter whose `enum:` lists
    # only those values. Any other string could carry a value the callee does not accept, so it is refused.
    def entry_literal(vnode, field, call, of)
      allowed = field["literals"]
      key = field["name"]
      shown = allowed.map(&:inspect).join(", ")
      if vnode.is_a?(Prism::StringNode)
        return if allowed.include?(vnode.unescaped)

        bad(vnode, "#{call}: #{vnode.unescaped.inspect} is not one of `#{key}: #{field['text']}` in #{of}",
            word: vnode.unescaped, from: allowed)
      end
      enum = var_read?(vnode) ? @enums[rname(vnode.name)] : nil
      bad(vnode, "#{call}: `#{key}` is `#{key}: #{field['text']}` in #{of}; pass one of #{shown}, or a parameter declared with enum:") unless enum
      extra = enum.compact - allowed
      return if extra.empty?

      bad(vnode, "#{call}: `#{vnode.name}` allows #{extra.map(&:inspect).join(', ')} (its enum:), which `#{key}: #{field['text']}` in #{of} does not")
    end

    # The `file` a call names, refused with the declared names when there is none.
    def declared_file(sym, call)
      name = sym.unescaped
      files = @flags["files"] || {}
      files[name] or
        bad(sym, "#{call}(:#{name}): no file has as: :#{name}#{files.empty? ? "; declare it with `file \"path\", as: :#{name}`" : " (declared: #{files.keys.join(', ')})"}",
            word: name, from: files.keys)
    end

    def declared_entry(f, sym, call)
      e = sym.unescaped
      return e if f["entries"].include?(e)

      listed = f["entries"].empty? ? "it lists none; add entries: %i[#{e}] to the file" : f["entries"].join(", ")
      bad(sym, "#{call}(:#{f['name']}, :#{e}): not in the entries of :#{f['name']} (#{listed})", word: e, from: f["entries"])
    end

    # Records that a body named an entry; the first call's node is kept for W-FILE-ARGS-UNCHECKED.
    def mark_entry(f, e, node)
      (@flags["used_files"] ||= {})[f["name"]] = true
      (@flags["used_entries"] ||= {})["#{f['name']}.#{e}"] ||= node
    end

    # The response helpers: the surface of a route body, where Sinatra's spelling meets axum's semantics.

    # The calls that make a value from no arguments.
    REQUEST_VALUES = %i[random_token request_ip request_base_url request_path request_query request_method user_agent request_referrer turbo_frame_request? turbo_stream_request?].freeze
    # The bodies that see the request: a route, a `before` filter and a `current`. `not_found` and `error` run
    # without it, and a helper or a binding computes a value from its arguments.
    REQUEST_KINDS = %i[route before current].freeze
    SAME_SITE = { lax: "Lax", strict: "Strict", none: "None" }.freeze
    # The keywords set_cookie takes: the attributes, then `signed:`/`format:` (a plain cookie has no format).
    COOKIE_KEYWORDS = %i[http_only same_site secure permanent max_age signed format encrypted].freeze
    # The keywords cookie (a read) takes. `format:` applies only to a signed/encrypted cookie.
    COOKIE_READ_KEYWORDS = %i[signed format encrypted].freeze
    # Rails' `permanent` cookie: twenty years (a Rails year is 365.2425 days), as a Max-Age in seconds.
    PERMANENT_MAX_AGE = 20 * 31_556_952
    # The functions of the built-in Bcrypt module, and how many arguments each takes.
    BCRYPT_FNS = { verify: 2, hash: 1 }.freeze

    # The request values a body reads are bound by the emitter under fixed names (__headers, __peer, __currents);
    # what a body used travels in the IR ("request"), so a route adds exactly the extractors it needs.
    def need(*what) = what.each { |w| @needs[w] = true }

    # A read of the request: refused where there is no request to read.
    def request_only!(node, what)
      if (d = @def_stack.to_a.find { |n| broadcasting_def?(n) })
        bad(node, "#{what} reads the request, and def `#{d}` broadcasts: pass it to the def as an argument (`#{d}(...)`) instead of reading it inside")
      end
      return if REQUEST_KINDS.include?(@kind)

      place = if @helper then "a helper"
              elsif %i[not_found error].include?(@kind) then "the `#{@kind}` filter, which runs without the request"
              else "a binding"
              end
      bad(node, "#{what} reads the request: use it in a route, a `before` filter or a `current` body, not in #{place}")
    end

    def cookies_declared!(node, what)
      return if @flags["cookies"]

      bad(node, "#{what} needs `cookies secret: :setting_name` at the top level of the file: it names the key the cookies are signed with")
    end

    # A cookie name may start with one underscore, as Rails' own `_campfire_session` does.
    UNDERSCORE_COOKIE = /\A_[a-z][a-z0-9_]*\z/

    def cookie_name(arg, what)
      bad(arg, "#{what} names the cookie with a symbol, such as :session_token") unless arg.is_a?(Prism::SymbolNode)
      name = arg.unescaped
      bad(arg, "#{what}: the cookie name `#{name}` must be snake_case") unless name.match?(SNAKE) || name.match?(UNDERSCORE_COOKIE)
      name
    end

    # cookie(:session_token): the cookie's value, or nil when it is absent, malformed or its signature does not
    # verify. `signed: false` reads a plain value (no MAC); `format:` picks the wire format of a signed cookie
    # (:hmac, the declaration's default, or :rails).
    def cookie_call(node, args)
      request_only!(node, "cookie(:name)")
      cookies_declared!(node, "cookie(:name)")
      rest = args.dup
      kwn = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      bad(node, "cookie takes the cookie's name, as in cookie(:session_token)") unless rest.size == 1
      name = cookie_name(rest[0], "cookie")
      o = cookie_read_options(kwn)
      need(:headers)
      use = (@flags["cookie_use"] ||= {})
      if o[:signed]
        use["read"] = true
        formats = (use["read_formats"] ||= [])
        formats << o[:format] unless formats.include?(o[:format])
        ["#{AxumDsl::Cookies.read_fn(o[:format])}(&__headers, #{AxumDsl.rstr(name)})", :ostr, true]
      else
        use["unsigned_read"] = true
        ["axum_dsl_cookie_raw(&__headers, #{AxumDsl.rstr(name)})", :ostr, true]
      end
    end

    # The format a cookie call names: a literal `:hmac`, `:rails` or `:rails7`; the declaration's format
    # when it says nothing. Cookies::FORMATS is the runtime registry; schema.rb's COOKIE_FORMATS is the
    # declaration-level list and has to name every format this seam emits.
    def default_cookie_format = @flags["cookie_format"] || "hmac"

    def cookie_format_value(value, what)
      formats = AxumDsl::Cookies::ALL_FORMATS.keys
      unless value.is_a?(Prism::SymbolNode) && formats.include?(value.unescaped)
        bad(value, "#{what} `format:` is #{formats.map { |format| ":#{format}" }.join(', ')}, written out")
      end
      value.unescaped
    end

    # A read's keywords: `signed:` (true or false, default true) and `format:` (a symbol, default the
    # declaration's). `format:` on an unsigned cookie is refused: there is no signature to format.
    def cookie_read_options(kwn)
      o = { signed: true, format: default_cookie_format, encrypted: false }
      seen = {}
      (kwn ? kwn.elements : []).each do |el|
        bad(el, "unsupported #{nodename(el)} in cookie (write `signed: false`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped.to_sym
        unless COOKIE_READ_KEYWORDS.include?(key)
          bad(el, "cookie has no keyword `#{key}:` (it has: #{COOKIE_READ_KEYWORDS.join(', ')})", word: key.to_s, from: COOKIE_READ_KEYWORDS.map(&:to_s))
        end
        bad(el, "duplicate `#{key}:`") if seen[key]
        seen[key] = true
        v = el.value
        case key
        when :signed
          bad(v, "cookie `signed:` is true or false, written out") unless v.is_a?(Prism::TrueNode) || v.is_a?(Prism::FalseNode)
          o[:signed] = v.is_a?(Prism::TrueNode)
        when :encrypted
          bad(v, "cookie `encrypted:` is true or false, written out") unless v.is_a?(Prism::TrueNode) || v.is_a?(Prism::FalseNode)
          o[:encrypted] = v.is_a?(Prism::TrueNode)
        when :format
          o[:format] = cookie_format_value(v, "cookie")
        end
      end
      if o[:encrypted] && !o[:signed]
        bad(kwn, "cookie: `encrypted: true` cannot be combined with `signed: false`")
      end
      if o[:encrypted] && seen[:format] && o[:format] != "encrypted"
        bad(kwn, "cookie: `encrypted: true` cannot be combined with `format: :#{o[:format]}`")
      end
      o[:format] = "encrypted" if o[:encrypted]
      if seen[:format] && !o[:signed]
        bad(kwn, "cookie: `format:` applies to a signed cookie, and `signed: false` reads no signature")
      end
      o
    end

    def cookie_stmt?(node, name = nil)
      node.is_a?(Prism::CallNode) && node.receiver.nil? && node.block.nil? &&
        (name ? node.name == name : %i[set_cookie delete_cookie].include?(node.name))
    end

    # A cookie is written on the response a route answers with.
    def cookie_scope!(node, what)
      bad(node, "`#{what}` is a statement of a route body: a cookie goes on the response a route answers with") unless @kind == :route
      cookies_declared!(node, what)
    end

    # `set_cookie :session_token, token, http_only: true, same_site: :lax, permanent: true` as a statement. The
    # value is signed when the response is built. The attributes are written out: http_only defaults to true,
    # same_site to :lax, secure and permanent to false, and the cookie has no lifetime unless `permanent: true`
    # (Rails' twenty years) or `max_age:` (seconds) says so.
    def set_cookie_stmt(node, args, env)
      cookie_scope!(node, "set_cookie")
      rest = args.dup
      kwn = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      unless rest.size == 2
        bad(node, "set_cookie takes the cookie's name and its value: `set_cookie :session_token, token, http_only: true`")
      end
      name = cookie_name(rest[0], "set_cookie")
      v = expr(rest[1], env)
      bad(rest[1], "a secret cannot be written into a cookie; pass it to a binding or rust_fn function") if v[1] == :secret
      bad(rest[1], "set_cookie writes a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      o = cookie_options(kwn)
      value = v[1] == :str ? v[0] : "&#{wrap(v)}"
      use = (@flags["cookie_use"] ||= {})
      @cookies_written = true
      attributes = "#{o[:http_only]}, #{AxumDsl.rstr(SAME_SITE.fetch(o[:same_site]))}, #{o[:secure]}, #{o[:max_age] ? "Some(#{o[:max_age]})" : 'None'}"
      if o[:signed]
        use["set"] = true
        formats = (use["set_formats"] ||= [])
        formats << o[:format] unless formats.include?(o[:format])
        ["__cookies.push(#{AxumDsl::Cookies.set_fn(o[:format])}(#{AxumDsl.rstr(name)}, #{value}, #{attributes}));"]
      else
        use["unsigned_write"] = true
        ["__cookies.push(axum_dsl_set_cookie_raw(#{AxumDsl.rstr(name)}, #{value}, #{attributes}));"]
      end
    end

    # The keywords of set_cookie, each a literal: [defaults, then what the call wrote]. A cookie is signed
    # unless `signed: false`; `format:` picks the signature's wire format and is refused on a plain cookie.
    def cookie_options(kwn)
      o = { http_only: true, same_site: :lax, secure: false, permanent: false, max_age: nil, signed: true, format: nil, encrypted: false }
      seen = {}
      (kwn ? kwn.elements : []).each do |el|
        bad(el, "unsupported #{nodename(el)} in set_cookie (write `http_only: true`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        key = el.key.unescaped.to_sym
        unless COOKIE_KEYWORDS.include?(key)
          bad(el, "set_cookie has no keyword `#{key}:` (it has: #{COOKIE_KEYWORDS.join(', ')})", word: key.to_s, from: COOKIE_KEYWORDS.map(&:to_s))
        end
        bad(el, "duplicate `#{key}:`") if seen[key]
        seen[key] = true
        v = el.value
        case key
        when :same_site
          unless v.is_a?(Prism::SymbolNode) && SAME_SITE.key?(v.unescaped.to_sym)
            bad(v, "set_cookie `same_site:` is :lax, :strict or :none, written out")
          end
          o[:same_site] = v.unescaped.to_sym
        when :max_age
          bad(v, "set_cookie `max_age:` is a number of seconds written out, such as 3600") unless v.is_a?(Prism::IntegerNode) && !v.value.negative?
          o[:max_age] = v.value
        when :format
          o[:format] = cookie_format_value(v, "set_cookie")
        else
          bad(v, "set_cookie `#{key}:` is true or false, written out") unless v.is_a?(Prism::TrueNode) || v.is_a?(Prism::FalseNode)
          o[key] = v.is_a?(Prism::TrueNode)
        end
      end
      if o[:encrypted] && !o[:signed]
        bad(kwn, "set_cookie: `encrypted: true` cannot be combined with `signed: false`")
      end
      if o[:encrypted] && seen[:format] && o[:format] != "encrypted"
        bad(kwn, "set_cookie: `encrypted: true` cannot be combined with `format: :#{o[:format]}`")
      end
      o[:format] = "encrypted" if o[:encrypted]
      if seen[:format] && !o[:signed]
        bad(kwn, "set_cookie: `format:` applies to a signed cookie, and `signed: false` writes no signature")
      end
      if o[:permanent] && o[:max_age]
        bad(kwn, "set_cookie: `permanent: true` is a lifetime of twenty years and `max_age:` another; give one")
      end
      o[:max_age] = PERMANENT_MAX_AGE if o[:permanent]
      o[:format] ||= default_cookie_format if o[:signed]
      o
    end

    # `delete_cookie :session_token` as a statement: the response tells the browser to drop the cookie (Max-Age=0).
    def delete_cookie_stmt(node, args)
      cookie_scope!(node, "delete_cookie")
      bad(node, "delete_cookie takes the cookie's name, as in delete_cookie :session_token") unless args.size == 1
      name = cookie_name(args[0], "delete_cookie")
      (@flags["cookie_use"] ||= {})["delete"] = true
      @cookies_written = true
      ["__cookies.push(axum_dsl_delete_cookie(#{AxumDsl.rstr(name)}));"]
    end

    # random_token, request_ip, request_base_url and user_agent: values with no arguments. request_base_url is
    # Rails' request.base_url: the scheme and host (with any port) the client asked for, no trailing slash. A token is 24 base58 characters from the
    # system's random source; the address is the peer's (the first X-Forwarded-For entry when `use_layer :trace,
    # forwarded: true` says a proxy is trusted) and the agent is the User-Agent header, empty when it is absent.
    # request_query is the raw query string (Rails' request.query_string, "" without one), for a `before` filter too.
    # request_path is the URI path (no query string), for a `before` filter: the one place that has no params, yet must tell which
    # request it is running for (a bot key in the path, Authentication#bot_authentication). request_method is the
    # method in upper case ("GET", "POST", ...), for a route or a `before` filter (Rails' request.get?/request.head?);
    # a `use_layer :method_override` has already rewritten it.
    # request_referrer is Rails' request.referrer: the Referer header, "" when it is absent (link_back's destination).
    # turbo_frame_request? is Rails' (turbo-rails) turbo_frame_request?: whether the request has a non-blank Turbo-Frame header.
    # turbo_stream_request? is Rails' `request.format.turbo_stream?` without a format parameter: whether the Accept
    # header lists text/vnd.turbo-stream.html (a route that also takes `?format=` reads that through `params`).
    def request_value_call(node, args, name: node.name)
      bad(node, "#{name} takes no arguments") unless args.empty?
      request_only!(node, name) unless name == :random_token
      bad(node, "request_path is the path a `before` filter is running for; a route reads its path through `params`") if name == :request_path && @kind != :before
      bad(node, "request_query is the query string a `before` filter is running for; a route reads it through `params`") if name == :request_query && @kind != :before
      if name == :request_method && !%i[route before].include?(@kind)
        bad(node, "request_method reads the request: use it in a route or a `before` filter")
      end
      (@flags["builtins"] ||= {})[name.to_s] = true
      case name
      when :random_token then ["axum_dsl_random_token()", :string, true]
      when :request_ip
        need(:headers, :peer)
        ["axum_dsl_request_ip(&__headers, __peer)", :string, true]
      when :request_base_url
        need(:headers)
        ["axum_dsl_request_base_url(&__headers)", :string, true]
      when :request_path
        need(:path)
        ["__path.to_owned()", :string, true]
      when :request_query
        need(:query)
        ["__query.to_owned()", :string, true]
      when :request_method
        need(:method)
        ["__method.as_str().to_string()", :string, true]
      when :turbo_frame_request?
        need(:headers)
        ["axum_dsl_turbo_frame_request(&__headers)", :bool, true]
      when :turbo_stream_request?
        need(:headers)
        ["axum_dsl_turbo_stream_request(&__headers)", :bool, true]
      when :request_referrer
        need(:headers)
        ["axum_dsl_request_referrer(&__headers)", :string, true]
      else
        need(:headers)
        ["axum_dsl_user_agent(&__headers)", :string, true]
      end
    end

    # `request.get?` / `request.head?` / `request.remote_ip` (Rails): `request_method == "GET"`, `== "HEAD"` and `request_ip`.
    def request_rails_call(node, args)
      case node.name
      when :remote_ip then request_value_call(node, args, name: :request_ip)
      when :get?, :head?
        request_only!(node, "request_method")
        bad(node, "request.#{node.name} takes no arguments") unless args.empty?
        need(:method)
        ["(__method.as_str() == \"#{node.name.to_s.delete_suffix("?").upcase}\")", :bool, true]
      else
        bad(node, "`request.#{node.name}` is not supported; use `request.get?`, `request.head?` or `request.remote_ip`")
      end
    end

    # current(:user): a per-request value declared with `current`, computed on its first read and kept for the
    # rest of the request (a tokio OnceCell the compiled service holds in the request's extensions). An error in
    # its block behaves like a `raise` in this body.
    def current_call(node, args)
      request_only!(node, "current(:name)")
      bad(node, "current takes the name of a `current`, as in current(:user)") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
      name = args[0].unescaped
      table = @flags["currents"] || {}
      table[name] or
        bad(args[0], "no current `#{name}` is declared#{table.empty? ? '; declare one with `current :name, returns: :Record? do ... end`' : " (declared: #{table.keys.join(', ')})"}",
            word: name, from: table.keys)
      current_read(node, name)
    end

    # current_user: the bare call a `current :user, reader: :current_user` declares, read exactly as current(:user) is.
    def current_reader_call(node, args)
      name = @flags["current_readers"].fetch(node.name.to_s)
      request_only!(node, node.name.to_s)
      bad(node, "#{node.name} takes no arguments: it is current(:#{name})") unless args.empty?
      current_read(node, name)
    end

    def current_read(node, name)
      cur = @flags["currents"].fetch(name)
      (@flags["used_currents"] ||= {})[name] = true
      @currents_read << name
      need(:headers, :peer, :currents)
      raises!(:other, "current(:#{name})")
      raises!(:runtime, "current(:#{name})") if cur["missing"]
      @uses_async = true
      @async_reason ||= "reads current `#{name}` (line #{node.location.start_line})"
      read = try_op("__currents.#{name}.get_or_try_init(|| axum_dsl_current_#{name}(&__headers, __peer, &__currents)).await")
      if cur["required"] && @kind == :route
        if @skips.include?(cur["required"])
          bad(node, "`current(:#{name})` is non-nil only after `before :#{cur['required']}`, but this route skips `:#{cur['required']}`; " \
                    "drop `:#{cur['required']}` from the route's `skip:`, or handle the nil-able current with `||`/`.nil?`")
        end
        @flags["required_current"] = true
        return [try_op("axum_dsl_require_current(#{read}.clone(), #{AxumDsl.rstr(name)})"), cur["rtype_required"].to_sym, true]
      end
      ["#{read}.clone()", cur["rtype"].to_sym, true]
    end

    # t("bots.index.title", name: user_name): Rails's translation lookup, in a route or a `before` filter. The key is a string
    # literal, found in the locale files at compile time (a key the default locale lacks is refused here, at this call); the
    # call lowers to a generated function over the request's locale (`__locale`, which the handler binds from the `locale`
    # query parameter), and the keywords must be exactly the `%{name}`s of the text. The value is a String, not escaped:
    # write h(t(...)) into HTML, as for any other string (a view's `{{ t "key" }}` escapes it itself).
    def t_call(node, args, env)
      refuse = ->(m) { bad(node, m) }
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      unless rest.size == 1 && rest[0].is_a?(Prism::StringNode)
        bad(node, "t takes the key as a string literal and the interpolation as keywords, as in t(\"greeting\", name: user_name)")
      end
      key = rest[0].unescaped
      if key.start_with?(".")
        bad(rest[0], "t(#{key.inspect}) is the lazy form, which resolves against the view it is written in; a route writes the whole key, such as t(\"bots.index.title\")")
      end
      vals = {}
      hash&.elements&.each do |el|
        bad(el, "unsupported #{nodename(el)} in t (write `name: value`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        name = el.key.unescaped
        bad(el, "duplicate interpolation argument `#{name}:`") if vals.key?(name)
        vals[name] = expr(el.value, env)
      end
      i18n_call(node, key, vals, refuse)
    end

    # The lookup t and `{{ t }}` share: `vals` is name => [code, type, atomic] of each keyword, `refuse` raises in the
    # position of the call (the DSL line, or the view's own line).
    def i18n_call(node, key, vals, refuse)
      unless %i[route before].include?(@kind)
        refuse.call("`t` reads the request's locale: use it in a route or a `before` filter (or a view rendered from one), not in a helper, a `current`, a binding or the `not_found`/`error` filters")
      end
      table = i18n_table(refuse)
      default = table.texts.fetch(table.default)
      text = default[key]
      unless text
        near = Suggest.nearest_n(key, default.keys)
        near = default.keys.select { |k| Suggest.distance(key.downcase, k.downcase) <= 2 }.sort_by { |k| [Suggest.distance(key.downcase, k.downcase), k] }.first(3) if near.empty?
        hint = near.empty? ? "" : "; did you mean #{near.map { |n| "`#{n}`" }.join(" or ")}?"
        refuse.call("t(#{key.inspect}): the key `#{key}` is missing from the default locale `#{table.default}` (#{table.sources[table.default].join(", ")})#{hint}")
      end
      params = Locales.placeholders(text)
      file = table.origin[[table.default, key]]
      if (name = (params - vals.keys).first)
        refuse.call("t(#{key.inspect}) is missing the interpolation argument `#{name}:`; the text in #{file} is #{text.inspect}")
      end
      if (name = (vals.keys - params).first)
        refuse.call("t(#{key.inspect}) passes `#{name}:`, but the text in #{file} (#{text.inspect}) has no `%{#{name}}`")
      end
      (table.locales - [table.default]).each do |locale|
        other = table.texts[locale][key] or next
        next if Locales.placeholders(other).sort == params.sort

        refuse.call("t(#{key.inspect}): the #{locale} text in #{table.origin[[locale, key]]} interpolates #{Locales.placeholders(other).map { |p| "%{#{p}}" }.join(", ").then { |s| s.empty? ? "nothing" : s }}, " \
                    "but the default text in #{file} interpolates #{params.map { |p| "%{#{p}}" }.join(", ").then { |s| s.empty? ? "nothing" : s }}; every locale's text takes the same arguments")
      end
      need(:locale)
      used = (@flags["i18n_used"] ||= {})
      used[key] ||= { "index" => used.size, "params" => params }
      codes = params.map { |p| i18n_arg(vals.fetch(p), refuse, p) }
      ["axum_dsl_t_#{used[key]["index"]}(__locale#{codes.map { |c| ", #{c}" }.join})", :string, true]
    end

    # A keyword's value as the `&str` the generated function takes: a string as is, a number or bool as its text.
    def i18n_arg(v, refuse, name)
      return (v[1] == :str ? v[0] : "&#{wrap(v)}") if %i[str string].include?(v[1])

      refuse.call("t argument `#{name}:` is #{TypeNames.display(v[1])}; interpolate a string or a number") unless %i[i32 i64 f64 bool int].include?(v[1])
      "&#{wrap(v)}.to_string()"
    end

    # The locale files, read once on the first `t` (a file that never calls `t` never looks for them).
    def i18n_table(refuse)
      @flags["i18n_table"] ||= Locales.load(Views.folder(@path), @flags["locales_dir"] || Locales::DIR, @flags["default_locale"], bad: refuse)
    end

    # What Rails' lazy `t(".title")` is relative to: the view's path under the views folder, a leading `_` of the file
    # dropped, with dots: bots/index.html is "bots.index", a partial bots/_form.html is "bots.form".
    def i18n_view_prefix(view)
      dir = @flags["views"] || Views.default_dir(@path)
      parts = view.rel.delete_prefix("#{dir}/").delete_suffix(".html").split("/")
      parts[-1] = parts[-1].delete_prefix("_")
      parts.join(".")
    end

    # The body of a `current`, lowered like a helper that takes nothing: it ends in a value of the declared type,
    # and `return` and `raise` leave it (the reader of the current then fails the way a `raise` would).
    def lower_current(blk, name, ret)
      @body_line = blk.location.start_line
      @ret = ret
      bad(blk.parameters, "a `current` block takes no parameters") if blk.parameters
      st = blk.body
      bad(blk, "empty current body") unless st.is_a?(Prism::StatementsNode)
      lets, e, t, = stmts(st, {})
      bad(st, "a current cannot end in `raise` or `return`; end it in a value") if t == :never
      code = coerce(unparen(e), t, ret) or
        bad(st, "current `#{name}` returns #{TypeNames.display(ret)} but its body ends in #{TypeNames.display(t)}")
      reject_unused
      { "locals" => lets, "expr" => code, "uses_async" => true, "async_reason" => @async_reason }
    end

    # Bcrypt.verify(plain, digest) -> bool (false on a malformed digest, never an error) and Bcrypt.hash(plain) ->
    # string (cost 12, Rails' default). A compiler built-in, not a binding. Both run on a blocking thread, since
    # bcrypt is CPU-heavy, so the body is async.
    def bcrypt_call(node, args, env)
      arity = BCRYPT_FNS[node.name] or
        bad(node, "Bcrypt has no method `#{node.name}`; the built-in Bcrypt has verify(plain, digest) and hash(plain)",
            word: node.name.to_s, from: BCRYPT_FNS.keys.map(&:to_s))
      what = "Bcrypt.#{node.name}"
      bad(node, "#{what} runs in a route, a filter, a `current` or a helper body, not in a binding") if @tool.nil?
      bad(node, "#{what} cannot run in the `error` filter: it answers a request that already failed") if @kind == :error
      unless args.size == arity
        bad(node, "#{what} takes #{arity} argument#{arity == 1 ? '' : 's'}, got #{args.size}; expected `#{node.name == :verify ? 'Bcrypt.verify(plain, digest)' : 'Bcrypt.hash(plain)'}`")
      end
      parts = args.each_with_index.map do |arg, i|
        r = expr(arg, env)
        label = i.zero? ? "plain" : "digest"
        bad(arg, "#{what}: `#{label}` is a string, got #{TypeNames.display(r[1])}") unless %i[str string].include?(r[1])
        r[1] == :str ? "#{r[0]}.to_string()" : "#{wrap(r)}.clone()"
      end
      (@flags["builtins"] ||= {})["bcrypt_#{node.name}"] = true
      @uses_async = true
      @async_reason ||= "calls #{what} (line #{node.location.start_line}), which runs on a blocking thread"
      return ["axum_dsl_bcrypt_verify(#{parts.join(', ')}).await", :bool, true] if node.name == :verify

      raises!(:other, "Bcrypt.hash (line #{node.location.start_line})")
      [try_op("axum_dsl_bcrypt_hash(#{parts[0]}).await"), :string, true]
    end
    # Is this node a bare `status(...)`/`content_type(...)`/`headers(...)` call (with `name`, that one),
  end
end
