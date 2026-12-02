# frozen_string_literal: true

module AxumDsl
  # HTTP response helpers, `respond_to`, params/errors/expect, redirects, flash, and response metadata for AxumDsl::WebBody.
  class WebBody < R2rCore::Body
    # Rails' respond_to: `respond_to do |format| format.html { ... }; format.json { ... }; format.any { ... } end`.
    # One match on the request format (the `format=` query a :format_extension route carries, else the Accept
    # header by quality; no or `*/*` Accept takes the first branch): the branches in the order written. A format
    # nothing answers is `format.any`, else Rails' 406 with an empty body.
    RESPOND_FORMATS = %w[html json turbo_stream any].freeze

    def respond_to_call(node, args, env)
      bad(node, "`respond_to` takes no arguments; its block names the formats") unless args.empty?
      bad(node, "`respond_to` answers a request: use it in a route body") unless @route && !@helper && @kind == :route
      bad(node, "`respond_to` cannot nest: one block names every format") if @in_respond_to
      blk = node.block
      params = blk.is_a?(Prism::BlockNode) && blk.parameters
      unless params.is_a?(Prism::BlockParametersNode) && params.parameters&.requireds&.size == 1 &&
             params.parameters.requireds[0].is_a?(Prism::RequiredParameterNode) && params.parameters.optionals.empty? &&
             params.parameters.rest.nil? && params.parameters.posts.empty? && params.parameters.keywords.empty?
        bad(node, "`respond_to` takes one block parameter, the format collector: respond_to do |format| format.html { ... } end")
      end
      collector = params.parameters.requireds[0].name
      st = blk.body
      bad(blk, "empty `respond_to` block; name a format: format.html { ... }") unless st.is_a?(Prism::StatementsNode) && !st.body.empty?
      arms = {}
      st.body.each do |s|
        unless s.is_a?(Prism::CallNode) && s.receiver.is_a?(Prism::LocalVariableReadNode) && s.receiver.name == collector
          bad(s, "inside `respond_to` write `#{collector}.html { ... }`, one per format (html, json, turbo_stream, any)")
        end
        fmt = s.name.to_s
        unless RESPOND_FORMATS.include?(fmt)
          bad(s, "unknown format `#{fmt}`; `respond_to` knows #{RESPOND_FORMATS.join(', ')}", word: s.name, from: RESPOND_FORMATS.map(&:to_sym))
        end
        bad(s, "`#{collector}.#{fmt}` takes no arguments; its block is the answer") if s.arguments
        unless s.block.is_a?(Prism::BlockNode)
          bad(s, "`#{collector}.#{fmt}` needs a block with the answer: write `#{collector}.#{fmt} { render :name }`, or in this core `#{collector}.#{fmt} { html \"...\" }`")
        end
        bad(s.block, "`#{collector}.#{fmt}` block takes no parameters") if s.block.parameters
        bad(s, "`#{collector}.#{fmt}` is written twice in one `respond_to`") if arms.key?(fmt)
        bad(s.block, "empty `#{collector}.#{fmt}` block; end it in a response") unless s.block.body.is_a?(Prism::StatementsNode)
        outer = @in_respond_to
        @in_respond_to = true
        begin
          lets, code, type = branch(s.block.body, env, s.block)
        ensure
          @in_respond_to = outer
        end
        bad(s.block, "`#{collector}.#{fmt}` must end in a response (html, json, text, redirect_to, head, ...), got #{type}") unless %i[response never].include?(type)
        arms[fmt] = branch_block(lets, code)
      end
      request_only!(node, "respond_to")
      return [arms["any"], :response, false] if arms.keys == %w[any]

      need(:headers, :raw_query) # the raw query string; `__query` is a typed params group when the route declares one
      (@flags["builtins"] ||= {})["respond_to"] = true
      names = arms.keys
      any = arms.delete("any")
      chain = arms.map { |fmt, block| "if __format == Some(#{names.index(fmt)}) #{block}" }.join(" else ")
      tail = any || "{ #{INTO}((::axum::http::StatusCode::NOT_ACCEPTABLE, ())) }"
      ["{ let __format = axum_dsl_respond_format(&__headers, __raw_query.as_deref().unwrap_or(\"\"), &[#{names.map(&:inspect).join(', ')}]); #{chain} else #{tail} }", :response, false]
    end


    # `json(v)`, `text(s)`, `html(s)`, `halt(status, body)`, `redirect_to(path)` and `render(:name, locals: {})`
    # are values, and each lowers
    # to the definite Rust type :response (::axum::response::Response, what an axum handler returns). They are
    # built through IntoResponse, so each helper names its concrete type exactly once, in the emitted text.
    # `status(...)`, `content_type(...)` and `headers(...)` are statements (see status_stmt, content_type_stmt
    # and headers_stmt).
    def response_call(node, name, args, env)
      case name
      when :json then json_response(node, args, env)
      when :text then text_response(node, args, env, nil)
      when :html then text_response(node, args, env, "::axum::response::Html")
      when :redirect_to then redirect_response(node, args, env)
      when :halt then halt_response(node, args, env)
      when :head then head_response(node, args, env)
      when :render then render_response(node, args, env)
      when :send_file then send_file_response(node, args, env)
      when :send_data then send_data_response(node, args, env)
      end
    end

    # The optional `status:` and `content_type:` keywords of a response helper: the positional arguments
    # without the keyword hash, the StatusCode expression and the Content-Type literal (nil when the
    # keyword is absent). A status is an integer literal and a content type a string literal, so both are
    # known here, and both ride on the value the helper returns.
    # `extra` names keywords one helper takes beyond those two (send_file's `disposition:`): a hash the
    # caller passes, filled with each such keyword's value node.
    def response_args(node, what, args, extra = {})
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      return [rest, nil, nil] unless hash

      status = nil
      content_type = nil
      seen = {}
      hash.elements.each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in #{what} (write `status: 401` or `content_type: \"text/html\"`)")
        end
        key = el.key.unescaped.to_sym
        allowed = RESPONSE_KEYWORDS + extra.keys
        unless allowed.include?(key)
          bad(el, "unknown keyword `#{key}:` for #{what} (allowed: #{allowed.join(', ')})",
              word: key, from: allowed)
        end
        bad(el, "duplicate keyword `#{key}:`") if seen[key]
        seen[key] = true
        if extra.key?(key)
          extra[key] = el.value
        elsif key == :status
          status = status_literal(el.value, "#{what}'s status")
          helper_status(el.value, what)
        else
          content_type = content_type_literal(el.value, "#{what}'s content_type")
          helper_content_type(el.value, what)
        end
      end
      [rest, status, content_type]
    end

    # A helper's `status:` rides on the value it returns; `status(...)` (see status_stmt) is applied to the
    # final response. One body may not use both: which status answers the request would depend on the
    # path taken through the body. Record the helper's site, and refuse it when the statement is there.
    def helper_status(node, what)
      if @status_site
        bad(node, "this body uses `#{what}`'s `status:` here and `status(...)` at line #{@status_site.location.start_line}: use one; the statement applies to the final response, a helper's status: belongs to that value")
      end
      @helper_status ||= [node, what]
    end

    # A helper's `content_type:` rides on the value it returns, as `status:` does; `content_type(...)`
    # (see content_type_stmt) is the response default. One body may not use both: which type answers the
    # request would depend on the path taken through the body.
    def helper_content_type(node, what)
      if @content_type_site
        bad(node, "this body uses `#{what}`'s `content_type:` here and `content_type(...)` at line #{@content_type_site.location.start_line}: use one; the statement sets the response default for the routes that follow, a helper's content_type: belongs to that value")
      end
      @helper_content_type ||= [node, what]
    end

    # A `status:` value: an integer literal in 100..599 or a STATUS_CODES symbol (`status: :not_found`), as the
    # StatusCode expression a response wraps.
    def status_literal(arg, what)
      return status_symbol(arg) if arg.is_a?(Prism::SymbolNode)

      bad(arg, "#{what} is an integer literal between 100 and 599, such as `status: 401`, or a status symbol such as `status: :not_found`") unless arg.is_a?(Prism::IntegerNode)
      bad(arg, "a status must be between 100 and 599, got #{arg.value}") unless arg.value.between?(100, 599)
      "::axum::http::StatusCode::from_u16(#{arg.value}).unwrap()"
    end

    # A `content_type:` value: the MIME type the response carries, as the static header text a Response
    # is given. Only a string literal is accepted, so the type is written in the source and cannot carry
    # a byte the header would reject; a symbol would have to come from CONTENT_TYPES, a closed list.
    def content_type_literal(arg, what)
      bad(arg, "#{what} is a string literal, such as `content_type: \"text/html\"`") unless arg.is_a?(Prism::StringNode)
      value = arg.unescaped
      unless value.ascii_only? && value.match?(MEDIA_TYPE)
        bad(arg, "#{what} is a MIME type written `type/subtype`, such as `text/html` or `text/vnd.turbo-stream.html`")
      end
      AxumDsl.rstr(value)
    end

    # A helper's value with its `content_type:` header on it. The status (when written) and the body are
    # already a Response through IntoResponse; this binds that Response, replaces its Content-Type header
    # and yields it, so the value is still the body's own :response and a `return` carries it.
    def with_content_type(value, content_type)
      return value unless content_type

      "{ let mut __response = #{value}; " \
        "__response.headers_mut().insert(::axum::http::header::CONTENT_TYPE, " \
        "::axum::http::HeaderValue::from_static(#{content_type})); __response }"
    end

    # `params[:id]` (or `params["id"]`): the value the route's params declared for that field, at the type it
    # declared, so the rest of the body reads it like any other value. A symbol is preferred: it is the same
    # name the `params` block declares. A route body takes no block parameters; this is how it reads its inputs.
    def params_read(node, args, env)
      bad(node, "params[...] takes exactly one field name") unless args.size == 1
      arg = args[0]
      name = case arg
             when Prism::SymbolNode, Prism::StringNode then arg.unescaped
             else bad(arg, "params[...] takes a literal field name, as a symbol (:id) or a string (\"id\")")
             end
      unless @types.key?(name)
        bad(arg, "`#{name}` is not a field of this route's params (fields: #{@types.keys.join(', ')})", word: name, from: @types.keys)
      end
      if env.key?(name.to_sym) && !(@param_rebinds || {})[name]
        bad(node, "params[:#{name}] is hidden here by the local `#{name}` declared above (both are the Rust binding `#{name}`); " \
                  "rename the local", word: name)
      end
      note_type(node.location, "parameter", @types.fetch(name), name)
      [name, @types.fetch(name), true]
    end

    # `user_params = params.expect(user: [:name, :avatar])`: the reader added the keys to the route's params group (nil-able form
    # fields `user[name]`); the local stands for them, and the statement answers 400 when none of the form's fields came, as
    # Rails answers a missing envelope. It emits that guard by lowering the Ruby it stands for.
    def expect_stmt(n, env)
      bad(n, "`params.expect` reads a route's request; it is for a route body or an action def") unless @route && !@helper && @kind == :route
      info = (@expects || {})[n.value.object_id] or
        bad(n.value, "`params.expect` is read from the route's own body or action def (the compiler adds its keys to the route's params before the body is lowered)")
      @declared << [n.name, n, "local"]
      expect_guard(n.name, info, env)
    end

    # `user_params[:name]` where `def user_params` holds the `params.expect`: the call is the expect local, declared (and its
    # 400 guard emitted) before the first statement that names it, as Rails raises at the first call.
    def envelope_def_site?(n)
      n.is_a?(Prism::CallNode) && n.receiver.nil? && n.arguments.nil? && (@expects || {}).key?(n.object_id) && !Body.expect_call?(n)
    end

    def envelope_defs_guard(stmt, env)
      return [] if (@expects || {}).empty?

      lines = []
      walk = lambda do |n|
        next unless n.is_a?(Prism::Node)
        next if n.is_a?(Prism::DefNode)

        if envelope_def_site?(n) && env[n.name] != :params_envelope
          bad(n, "`#{n.name}` is also a local of this body; rename the local") if env.key?(n.name)
          lines.concat(expect_guard(n.name, @expects[n.object_id], env))
        end
        n.compact_child_nodes.each { |c| walk.call(c) }
      end
      walk.call(stmt)
      lines
    end

    def expect_guard(name, info, env)
      @param_envelopes ||= {}
      @param_envelopes[name] = info["keys"]
      env[name] = :params_envelope
      test = info["presence"].map { |f| "params[:#{f}].nil?" }.join(" && ")
      guard = Prism.parse("return halt(400, \"\") if #{test}").value.statements.body.first
      collector = @flags.delete("types") # the guard is generated text, not a place in the DSL file
      begin
        was = @synthetic_halt
        @synthetic_halt = true # generated text: no halt notice
        statement(guard, env)
      ensure
        @synthetic_halt = was
        @flags["types"] = collector if collector
      end
    end

    # `user_params[:name]`: the key's value, a nil-able field of the route's params (every key is nil-able; absent is nil).
    def envelope_read(n, args, env)
      keys = @param_envelopes[n.receiver.name]
      arg = args.size == 1 ? args[0] : nil
      bad(n, "#{n.receiver.name}[...] takes one key as a symbol, `#{n.receiver.name}[:#{keys.first}]`") unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)
      unless keys.include?(arg.unescaped)
        bad(arg, "`#{arg.unescaped}` is not a key of `params.expect(...)` in `#{n.receiver.name}` (keys: #{keys.join(", ")})", word: arg.unescaped, from: keys)
      end
      @read[n.receiver.name] = true
      read = params_read(n, args, env)
      # A key may be read any number of times (`.to_s` and `.unwrap_or_default()` consume an Option), so it is cloned like a local.
      clone_on_move?(read[1]) ? ["#{wrap(read)}.clone()", read[1], true] : read
    end

    # `errors[:name]` (or errors["name"]): the message the generated check() has for that field, and an
    # empty string when the request passed it (or that field had no violation), so a body interpolates it
    # with no conditional. The map is the handler's own, bound before the body runs (emit.rb:
    # errors_binding); a route has one only when it names `params:`, and the reader refuses one whose
    # group has no constraint the check() could report.
    def errors_read(node, args, env)
      bad(node, "errors[...] takes exactly one field name") unless args.size == 1
      unless @route && @params_name
        bad(node, "`errors` is the generated check()'s messages, so it is only there in a route that names `params:`")
      end
      arg = args[0]
      name = case arg
             when Prism::SymbolNode, Prism::StringNode then arg.unescaped
             else bad(arg, "errors[...] takes a literal field name, as a symbol (:name) or a string (\"name\")")
             end
      unless @types.key?(name)
        bad(arg, "`#{name}` is not a field of this route's params (fields: #{@types.keys.join(', ')})", word: name, from: @types.keys)
      end
      @errors_used = true
      note_type(node.location, "value", :string, "errors[:#{name}]")
      ["#{ERRORS_MAP}.get(#{AxumDsl.rstr(name)}).cloned().unwrap_or_default()", :string, true]
    end

    # `json(value)`: the value serialised as the response body. Anything a declared field or a literal can hold
    # is accepted, except the values the DSL will not put on the wire.
    def json_response(node, args, env)
      args, status, content_type = response_args(node, "json", args)
      bad(node, "json takes exactly one value") unless args.size == 1
      v = expr(args[0], env)
      bad(args[0], "a secret cannot be written into a response; pass it to a binding or rust_fn function") if v[1] == :secret
      bad(args[0], "a regex cannot be written into a response; use match? or read the string") if v[1] == :regex
      bad(args[0], "a content block cannot be written into a response; return it from the body") if %i[block blocks rcontent rcontents].include?(v[1])
      body = "::axum::Json(#{v[0]})"
      body = "(#{status}, #{body})" if status
      [with_content_type("#{INTO}(#{body})", content_type), :response, false]
    end

    def plain_keyword?(el)
      el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "plain"
    end

    # `render plain: EXPR, status: :created`: Rails' plain-text render, answered exactly as `text(EXPR, status: ...)`
    # (text_response). It names no view, so a view name, `locals:`, `layout:` and the view keywords are refused.
    def render_plain(node, args, env, plain)
      hash = args.last
      bad(node, "`render plain:` takes no view name; write `render plain: \"text\", status: :ok`") unless args.size == 1
      hash.elements.each do |el|
        next if el.equal?(plain)

        key = el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) ? el.key.unescaped.to_sym : nil
        unless RESPONSE_KEYWORDS.include?(key)
          bad(el, "`render plain:` takes only `status:` and `content_type:`, not `#{key ? "#{key}:" : nodename(el)}`")
        end
      end
      rest = hash.elements.reject { |el| el.equal?(plain) }
      text_args = [plain.value]
      text_args << hash.copy(elements: rest) unless rest.empty?
      text_response(node, text_args, env, nil)
    end

    # `text(s)` and `html(s)`: a string response. A body that ends in a plain string is text (Sinatra's rule),
    # so `text` is for saying so explicitly; either spells its own response type.
    def text_response(node, args, env, wrapper)
      what = wrapper ? "html" : "text"
      args, status, content_type = response_args(node, what, args)
      bad(node, "#{what} takes exactly one value") unless args.size == 1
      v = expr(args[0], env)
      bad(args[0], "a secret cannot be written into a response; pass it to a binding or rust_fn function") if v[1] == :secret
      unless %i[str string i32 i64 f64 bool].include?(v[1])
        bad(args[0], "#{what} writes a string or a number, got #{TypeNames.display(v[1])}")
      end
      body = "#{wrap(v)}.to_string()"
      body = "#{wrapper}(#{body})" if wrapper
      body = "(#{status}, #{body})" if status
      [with_content_type("#{INTO}(#{body})", content_type), :response, false]
    end

    # `send_file(path, content_type: "image/webp")`: a response whose body is the file at a path computed
    # while the request runs. The read is tokio's async fs, so the path need not be declared beside the DSL
    # file and the bytes are not copied into the crate. `content_type:` is required: a path's extension is
    # not a MIME type the compiler can trust. A read failure is a plain 500; a caller that wants a 404 checks
    # that the row exists first. `disposition: :inline` (or `:attachment`) is Rails' send_file: the response
    # also carries `Content-Disposition: inline; filename="<name>"; filename*=UTF-8''<name>` for the path's
    # last segment (ActionDispatch::Http::ContentDisposition.format: ASCII `filename=` with anything else
    # non-ASCII as `?`, the full name percent-encoded in `filename*=`) and `Content-Transfer-Encoding: binary`.
    def send_file_response(node, args, env)
      given = { disposition: nil }
      args, status, content_type = response_args(node, "send_file", args, given)
      disposition = given[:disposition]
      if disposition
        unless disposition.is_a?(Prism::SymbolNode) && %w[inline attachment].include?(disposition.unescaped)
          bad(disposition, "send_file's disposition: is :inline or :attachment")
        end
        disposition = disposition.unescaped
      end
      bad(node, "send_file takes exactly one path") unless args.size == 1
      bad(node, "send_file needs `content_type:` with a MIME type, such as `content_type: \"image/webp\"`") if content_type.nil?
      v = expr(args[0], env)
      bad(args[0], "send_file takes a path string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      (@flags["builtins"] ||= {})["send_file"] = true
      path = v[1] == :str ? "#{v[0]}.to_string()" : "#{wrap(v)}.clone()"
      status_code = status || "::axum::http::StatusCode::OK"
      disposition_code = disposition ? <<~RS.chomp : ""

                    let __name = ::std::path::Path::new(&__path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                    let (mut __plain, mut __star) = (String::new(), String::new());
                    for __c in __name.chars() {
                        if __c.is_ascii_alphanumeric() || " !#$+.^_`|~-".contains(__c) {
                            __plain.push(__c);
                        } else if !__c.is_ascii() {
                            __plain.push('?');
                        } else {
                            __plain.push_str(&format!("%{:02X}", __c as u32));
                        }
                        let mut __buf = [0u8; 4];
                        for __b in __c.encode_utf8(&mut __buf).bytes() {
                            if __b.is_ascii_alphanumeric() || b"!#$&+.^_`|~-".contains(&__b) {
                                __star.push(__b as char);
                            } else {
                                __star.push_str(&format!("%{:02X}", __b));
                            }
                        }
                    }
                    if let Ok(__value) = ::axum::http::HeaderValue::from_str(&format!("#{disposition}; filename=\\"{}\\"; filename*=UTF-8''{}", __plain, __star)) {
                        __response.headers_mut().insert(::axum::http::header::CONTENT_DISPOSITION, __value);
                    }
                    __response.headers_mut().insert(::axum::http::header::HeaderName::from_static("content-transfer-encoding"), ::axum::http::HeaderValue::from_static("binary"));
        RS
      code = <<~RS
        {
            let __path = #{path};
            match ::tokio::fs::read(&__path).await {
                Ok(__bytes) => {
                    let mut __response = ::axum::response::Response::new(::axum::body::Body::from(__bytes));
                    *__response.status_mut() = #{status_code};
                    __response.headers_mut().insert(::axum::http::header::CONTENT_TYPE, ::axum::http::HeaderValue::from_static(#{content_type}));#{disposition_code}
                    __response
                }
                Err(_) => ::axum::response::IntoResponse::into_response((::axum::http::StatusCode::INTERNAL_SERVER_ERROR, "")),
            }
        }
      RS
      [code.strip, :response, false]
    end

    # `send_data(data, content_type:, filename:, disposition:, status:)`: response helper for in-memory
    # strings/exports (CSV, JSON downloads, generated payloads). Emits `axum_dsl_send_data` (zero extra crates).
    def send_data_response(node, args, env)
      given = { disposition: nil, filename: nil }
      args, status, content_type = response_args(node, "send_data", args, given)
      disposition = given[:disposition]
      if disposition
        unless disposition.is_a?(Prism::SymbolNode) && SendFile::DISPOSITIONS.include?(disposition.unescaped)
          bad(disposition, "send_data's disposition: is :inline or :attachment")
        end
        disposition = disposition.unescaped
      end
      filename_expr = nil
      if given[:filename]
        fv = expr(given[:filename], env)
        bad(given[:filename], "send_data's filename: must be a string, got #{TypeNames.display(fv[1])}") unless %i[str string].include?(fv[1])
        filename_expr = fv[1] == :str ? fv[0] : "&#{wrap(fv)}"
      end
      bad(node, "send_data takes exactly one data string") unless args.size == 1
      v = expr(args[0], env)
      bad(args[0], "send_data takes a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      (@flags["builtins"] ||= {})["send_data"] = true
      data_expr = v[1] == :str ? v[0] : "#{wrap(v)}.as_str()"
      content_type_expr = content_type || '"application/octet-stream"'
      status_expr = status || "::axum::http::StatusCode::OK"
      [SendFile.send_data_call(
        data_expr: data_expr,
        content_type_expr: content_type_expr,
        disposition: disposition,
        filename_expr: filename_expr,
        status_expr: status_expr
      ), :response, false]
    end

    # Rails' redirect_to answers with an empty body that is still text/html.
    REDIRECT_CONTENT_TYPE = "__redirect.headers_mut().insert(::axum::http::header::CONTENT_TYPE, ::axum::http::HeaderValue::from_static(\"text/html; charset=utf-8\"));"

    # `redirect_to("/path")`: a 302 to that path, as Rails and Sinatra answer. `status:` names another
    # redirect status (301, 302, 303, 307 or 308). The path becomes the Location header, so it is written
    # in the source: a string literal, or a literal with only numbers, bools or a url_encode(...) call
    # interpolated. The value is still the body's own :response and can be returned.
    def redirect_response(node, args, env)
      args, status, flash, allow_other_host = redirect_args(node, args)
      r = location_redirect(node, args, status, env, allow_other_host: allow_other_host)
      flash ? flash_redirect(node, flash, r) : r
    end

    def location_redirect(node, args, status, env, allow_other_host: nil)
      bad(node, "redirect takes exactly one path") unless args.size == 1
      arg = args[0]
      unless allow_other_host.nil?
        v = expr(arg, env)
        bad(arg, "a redirect path must be a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
        (@flags["builtins"] ||= {})["safe_redirect"] = true
        raises!(:runtime, "redirect_to (line #{node.location.start_line})")
        code = status || "::axum::http::StatusCode::FOUND"
        target_val = v[1] == :str ? v[0] : "&#{wrap(v)}"
        checked = try_op("axum_dsl_safe_redirect(__target_raw, #{allow_other_host})")
        if REQUEST_KINDS.include?(@kind) && !@helper
          (@flags["builtins"] ||= {})["request_base_url"] = true
          need(:headers)
          loc_hdr = try_op("::axum::http::HeaderValue::from_str(&__location).map_err(|_| AppError::Runtime(\"UnsafeRedirectError: redirect target is not a valid Location header\".to_string()))")
          return ["{ let __target_owned = #{target_val}.to_string(); let __target_raw: &str = &__target_owned; " \
                  "let __target = #{checked}; " \
                  "let mut __redirect = #{INTO}((#{code}, ())); " \
                  "let __location = if __target.starts_with('/') { format!(\"{}{}\", axum_dsl_request_base_url(&__headers), __target) } else { __target.to_string() }; " \
                  "__redirect.headers_mut().insert(::axum::http::header::LOCATION, #{loc_hdr}); " \
                  "#{REDIRECT_CONTENT_TYPE} __redirect }", :response, false]
        end
        loc_hdr = try_op("::axum::http::HeaderValue::from_str(__target).map_err(|_| AppError::Runtime(\"UnsafeRedirectError: redirect target is not a valid Location header\".to_string()))")
        return ["{ let __target_owned = #{target_val}.to_string(); let __target_raw: &str = &__target_owned; " \
                "let __target = #{checked}; " \
                "let mut __redirect = #{INTO}((#{code}, ())); " \
                "__redirect.headers_mut().insert(::axum::http::header::LOCATION, #{loc_hdr}); " \
                "#{REDIRECT_CONTENT_TYPE} __redirect }", :response, false]
      end
      v = expr(arg, env, header: true)
      bad(arg, "a redirect path must be a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      unless arg.is_a?(Prism::StringNode) || arg.is_a?(Prism::InterpolatedStringNode)
        bad(arg, "a redirect path is written in the source, because it becomes the Location header: write a string literal (redirect_to(\"/rooms\")), interpolate a number or a bool (redirect_to(\"/rooms/\#{room_id}\")), or interpolate url_encode(text) (redirect_to(\"/x?q=\#{url_encode(text)}\")); a bare local, a params read, a method call or any other expression could carry a byte the header rejects")
      end
      redirect_literal_text(arg)
      path = v[1] == :str ? v[0] : "&#{wrap(v)}"
      code = status || "::axum::http::StatusCode::FOUND"
      # Rails' redirect_to writes an absolute URL: the request's scheme and host in front of a path. A literal
      # that is not a path (a full URL) is left as written, and a body with no request (a helper) has no host.
      first = arg.is_a?(Prism::InterpolatedStringNode) ? arg.parts.first : arg
      if first.is_a?(Prism::StringNode) && first.unescaped.start_with?("/") && REQUEST_KINDS.include?(@kind) && !@helper
        (@flags["builtins"] ||= {})["request_base_url"] = true
        need(:headers)
        return ["{ let mut __redirect = #{INTO}((#{code}, ())); " \
                "let __location = format!(\"{}{}\", axum_dsl_request_base_url(&__headers), #{path}); " \
                "__redirect.headers_mut().insert(::axum::http::header::LOCATION, " \
                "::axum::http::HeaderValue::from_str(&__location).expect(\"a redirect path must be a valid header value\")); " \
                "#{REDIRECT_CONTENT_TYPE} __redirect }", :response, false]
      end
      ["{ let mut __redirect = #{INTO}((#{code}, ())); " \
       "__redirect.headers_mut().insert(::axum::http::header::LOCATION, " \
       "::axum::http::HeaderValue::from_str(#{path}).expect(\"a redirect path must be a valid header value\")); " \
       "#{REDIRECT_CONTENT_TYPE} __redirect }", :response, false]
    end

    # The literal text of a redirect path: every byte is visible ASCII (0x20-0x7E) or a tab, because the path
    # becomes the Location header and HeaderValue refuses anything else. `interp` proves the embedded values;
    # this proves the text written around them.
    def redirect_literal_text(node)
      parts = node.is_a?(Prism::InterpolatedStringNode) ? node.parts.grep(Prism::StringNode) : [node]
      parts.each do |part|
        part.unescaped.b.each_byte.with_index do |b, i|
          next if b == 0x09 || b.between?(0x20, 0x7e)

          bad(part, "a redirect path becomes the Location header, whose value is visible ASCII (0x20-0x7E, or a tab); this literal contains #{byte_name(b)} at byte #{i}")
        end
      end
      if node.is_a?(Prism::InterpolatedStringNode)
        first = node.parts.first
        last = node.parts.last
        redirect_edge_whitespace(first, :first) if first.is_a?(Prism::StringNode)
        redirect_edge_whitespace(last, :last) if last.is_a?(Prism::StringNode)
      else
        redirect_edge_whitespace(node, :first)
        redirect_edge_whitespace(node, :last)
      end
    end

    # The Location header carries no leading or trailing whitespace: a literal that starts or ends with a
    # space or tab is refused, while interior spaces stay legal. An interpolation at either end contributes
    # a number or a bool, so only a literal part at that end is checked.
    def redirect_edge_whitespace(part, side)
      bytes = part.unescaped.b.bytes
      b = side == :first ? bytes.first : bytes.last
      return unless b == 0x20 || b == 0x09

      bad(part, "a redirect path becomes the Location header, which carries no leading or trailing whitespace; this literal #{side == :first ? 'starts' : 'ends'} with #{b == 0x20 ? 'a space' : 'a tab'}")
    end

    # The offending byte in that refusal: the escape where it has one, hex otherwise.
    def byte_name(b)
      named = { 0x00 => "\\0", 0x0a => "\\n", 0x0d => "\\r" }[b]
      named ? "`#{named}`" : format("`0x%02x`", b)
    end

    # The optional `status:` keyword of a redirect: one of REDIRECT_STATUSES, written as an integer literal.
    def redirect_args(node, args)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      return [rest, nil, nil, nil] unless hash

      allowed = REDIRECT_STATUSES.join(', ')
      status = nil
      flash = nil
      allow_other_host = nil
      hash.elements.each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in redirect (write `status: 302`)")
        end
        key = el.key.unescaped.to_sym
        unless %i[status notice alert allow_other_host].include?(key)
          bad(el, "unknown keyword `#{key}:` for redirect (allowed: status, notice, alert, allow_other_host)", word: key, from: %i[status notice alert allow_other_host])
        end
        if key == :allow_other_host
          bad(el, "duplicate keyword `allow_other_host:`") unless allow_other_host.nil?
          bad(el.value, "redirect `allow_other_host:` is true or false, written out") unless el.value.is_a?(Prism::TrueNode) || el.value.is_a?(Prism::FalseNode)
          allow_other_host = el.value.is_a?(Prism::TrueNode)
          next
        end
        if key != :status # Rails' redirect_to ..., notice: / alert:, one message of the `flash` declaration
          bad(el, "a redirect carries one flash message; give `notice:` or `alert:`") if flash
          flash = [key, el.value]
          next
        end
        bad(el, "duplicate keyword `status:`") if status
        arg = el.value
        if arg.is_a?(Prism::SymbolNode)
          bad(arg, "a redirect status symbol must be one of #{REDIRECT_SYMBOLS.join(", ")}, got #{arg.unescaped}") unless REDIRECT_SYMBOLS.include?(arg.unescaped.to_sym)
          status = status_symbol(arg)
          helper_status(arg, "redirect")
          next
        end
        bad(arg, "a redirect status must be one of #{allowed}") unless arg.is_a?(Prism::IntegerNode)
        bad(arg, "a redirect status must be one of #{allowed}, got #{arg.value}") unless REDIRECT_STATUSES.include?(arg.value)
        status = "::axum::http::StatusCode::from_u16(#{arg.value}).unwrap()"
        helper_status(arg, "redirect")
      end
      [rest, status, flash, allow_other_host]
    end

    # ---- flash: Rails' flash on a plain cookie (docs/sessions.md, "Flash") ------------------------------------------
    FLASH = "Flash::Message" # an opaque record's name is Module::Name, as Law::Response is
    FLASH_FIELDS = [%w[on bool], %w[alert bool], %w[key string], %w[text string]].freeze

    # The `flash` declaration a flash call needs, and the cookie runtime it reads and writes with.
    def flash_declared!(node, what)
      f = @flags["flash"] or
        bad(node, "#{what} needs a `flash cookie: \"_session\", notice: { saved: \"Saved\" }` declaration at the top level: it names the cookie and every message")
      cookie_scope!(node, what)
      need(:headers)
      use = (@flags["cookie_use"] ||= {})
      use["unsigned_read"] = true
      use["unsigned_write"] = true
      @cookies_written = true
      @flags["flash_used"] = true
      f
    end

    # The cookie's value without the flash suffix it carries, read through the flash runtime (Cookies.flash_lines).
    def flash_bare_token(f)
      "axum_dsl_flash_split(&axum_dsl_cookie_raw(&__headers, #{AxumDsl.rstr(f['cookie'])}).unwrap_or_default())"
    end

    # The Set-Cookie of the flash cookie with `value` (a Rust &str expression): what `set_cookie :name, value,
    # signed: false` writes, HttpOnly and SameSite=Lax with no lifetime.
    def flash_cookie_push(f, value)
      "__cookies.push(axum_dsl_set_cookie_raw(#{AxumDsl.rstr(f['cookie'])}, #{value}, true, #{AxumDsl.rstr(SAME_SITE.fetch(:lax))}, false, None));"
    end

    # take_flash: Rails reading the flash in the page a redirect landed on. The message the cookie's value ends in, as a
    # Flash (on, alert, key, text; all empty when there is none), and the bare token written back, so it shows once. A
    # route that never calls it leaves the cookie as it came (Rails keeps a flash nothing read).
    def take_flash_call(node, args)
      bad(node, "take_flash takes no arguments") unless args.empty?
      f = flash_declared!(node, "take_flash")
      CompositeTypes::Opaque.register(FLASH, "AxumDslFlash", nil, FLASH_FIELDS.map { |n, t| [n, t, nil] }) unless CompositeTypes::Opaque.entry(FLASH)
      ["{ let (__bare, __flash) = #{flash_bare_token(f)}; #{flash_cookie_push(f, '&__bare')} __flash }", CompositeTypes::Opaque.symbol(FLASH), false]
    end

    # no_flash and flash_now(alert: "text"): a Flash record that touches no cookie. `no_flash` is the empty one (`on` false), the
    # default a layout's `flash` view_local gives a page that never takes the flash; `flash_now(alert:/notice: "text")` is Rails'
    # flash.now, a message shown by this render only. A route that consumes the flash passes `flash: take_flash` instead.
    def flash_value_call(node, name, args)
      flash_declared_no_cookie!(node, name)
      if name == :no_flash
        bad(node, "no_flash takes no arguments") unless args.empty?
        rust = "AxumDslFlash::default()"
      else
        kw = args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0].elements : []
        ok = kw.size == 1 && kw[0].is_a?(Prism::AssocNode) && kw[0].key.is_a?(Prism::SymbolNode) &&
             %i[alert notice].include?(kw[0].key.unescaped.to_sym) && kw[0].value.is_a?(Prism::StringNode)
        bad(node, "flash_now takes one message as a string, `flash_now(alert: \"Too many requests\")` or `notice:`") unless ok
        alert = kw[0].key.unescaped.to_sym == :alert
        rust = "AxumDslFlash { on: true, alert: #{alert}, key: String::new(), text: #{AxumDsl.rstr(kw[0].value.unescaped)}.to_string() }"
      end
      CompositeTypes::Opaque.register(FLASH, "AxumDslFlash", nil, FLASH_FIELDS.map { |n, t| [n, t, nil] }) unless CompositeTypes::Opaque.entry(FLASH)
      [rust, CompositeTypes::Opaque.symbol(FLASH), name == :no_flash]
    end

    # The `flash` declaration the Flash record needs, without the cookie runtime a take_flash reads and writes with.
    def flash_declared_no_cookie!(node, what)
      @flags["flash"] or
        bad(node, "#{what} needs a `flash cookie: \"_session\", notice: { saved: \"Saved\" }` declaration at the top level: it names the Flash record's messages")
      @flags["flash_used"] = true
    end

    # redirect_to(path, notice: :key): the redirect, after writing `<bare token>.<key>` to the flash cookie. The key is a
    # symbol the `flash` declaration lists under that kind, so a typo is refused here rather than shown as nothing.
    def flash_redirect(node, flash, redirect)
      kind, value = flash
      f = flash_declared!(node, "redirect_to(..., #{kind}:)")
      bad(value, "redirect_to `#{kind}:` names a flash message with a symbol, such as `#{kind}: :saved`") unless value.is_a?(Prism::SymbolNode)
      key = value.unescaped
      declared = f["messages"].select { |m| m["alert"] == (kind == :alert) }.map { |m| m["key"] }
      unless declared.include?(key)
        bad(value, "`#{kind}: :#{key}` is not a flash #{kind} (declared #{kind}s: #{declared.empty? ? 'none' : declared.join(', ')})", word: key, from: declared)
      end
      code, type, = redirect
      ["{ #{flash_cookie_push(f, "&format!(\"{}.#{key}\", #{flash_bare_token(f)}.0)")} #{code} }", type, false]
    end

    # `halt(status, body)`: stop here with that status and that body. `halt(status)` sends the status with an
    # empty body, as Sinatra's `halt 404` does.
    def halt_response(node, args, env)
      bad(node, "halt takes a status, and optionally a body") unless args.size.between?(1, 2)
      code = status_code(args[0])
      halt_refusal(node, args) unless @synthetic_halt
      # Rails' `head :no_content` (and 205/304) writes no Content-Type: an empty body with one of these
      # statuses is a bare status, not an empty text/plain.
      empty = args.size == 1 || (args[1].is_a?(Prism::StringNode) && args[1].unescaped.empty?)
      if empty && bare_status?(args[0])
        return ["#{INTO}((#{code}, ()))", :response, false]
      end
      body =
        if args.size == 2
          v = expr(args[1], env)
          bad(args[1], "a secret cannot be written into a response; pass it to a binding or rust_fn function") if v[1] == :secret
          unless %i[str string i32 i64 f64 bool].include?(v[1])
            bad(args[1], "a halt body is written from a string or a number, got #{TypeNames.display(v[1])}")
          end
          "#{wrap(v)}.to_string()"
        else
          "String::new()"
        end
      ["{ let mut __halted = #{INTO}(#{body}); *__halted.status_mut() = #{code}; __halted }", :response, false]
    end

    # The refusal of `halt`: Rails has `head :status` (empty body) and `render plain: body,
    # status: :status`. The hint names the symbol when STATUS_CODES has one for the number.
    def halt_refusal(node, args)
      s = args[0]
      sym = s.is_a?(Prism::IntegerNode) ? STATUS_NUMBERS.key(s.value) : nil
      sym = s.unescaped.to_sym if s.is_a?(Prism::SymbolNode)
      shown = sym ? ":#{sym}" : s.slice
      empty = args.size == 1 || (args[1].is_a?(Prism::StringNode) && args[1].unescaped.empty?)
      hint = empty ? "`head #{shown}`" : "`render plain: #{args[1].slice}, status: #{shown}`"
      bad(node, "`halt` is now #{hint} (Rails' way)#{empty ? "; head answers text/html where halt answered text/plain" : ""}")
    end

    # `head(403)`: Rails' `head :forbidden` from a controller action -- an empty body with Content-Type text/html
    # (Rails' Mime[:html], the format of a browser request), unlike `halt(403, "")`'s text/plain. It went through a
    # controller, so the `x-rack-defaults: head` marker has :rack_defaults refresh the session cookies even on a 4xx,
    # which an exception page (PublicExceptions) does not get. 204, 205 and 304 carry no Content-Type, as halt's do.
    def head_response(node, args, env)
      bad(node, "head takes one status") unless args.size == 1
      code = status_code(args[0])
      if bare_status?(args[0])
        return ["#{INTO}((#{code}, ()))", :response, false]
      end
      ["{ let __head = #{INTO}((#{code}, [(::axum::http::header::CONTENT_TYPE, \"text/html\"), (::axum::http::HeaderName::from_static(\"x-rack-defaults\"), \"head\")])); __head }", :response, false]
    end

    # `render :signup, locals: { name: params[:name] }`: answer with views/signup.html (or the folder
    # `set :views` names), read here, at compile time, and compiled into the emitted Rust -- no template and
    # no `.html` file reaches the crate, which is what separates a view from `static` (which copies a file
    # for the running service to serve). `layout: :app` wraps the view in another view, which writes the
    # view's markup where its `{{ yield }}` is; `set :layout, :app` gives every render that layout, and
    # `layout: false` opts out of it.
    #
    # The locals are exactly the names the markers read, minus `yield`, in both directions: the markers are
    # right here, so a marker that reads no local and a local no marker reads are both refused, with the name.
    # A `{{ partial :name, ... }}` marker reads its call's arguments instead, and the call's arguments are
    # exactly the names the partial's own markers read (expand_partial): the two scopes stay separate.
    def render_response(node, args, env)
      plain = args.last.is_a?(Prism::KeywordHashNode) && args.last.elements.find { |el| plain_keyword?(el) }
      return render_plain(node, args, env, plain) if plain

      name, kw = render_args(node, args)
      status = kw.key?(:status) ? status_literal(kw[:status], "render's status") : nil
      helper_status(kw[:status], "render") if status
      content_type = kw.key?(:content_type) ? content_type_literal(kw[:content_type], "render's content_type") : nil
      helper_content_type(kw[:content_type], "render") if content_type
      dir = @flags["views"] || Views.default_dir(@path)
      folder = Views.folder(@path)
      report = ->(message) { bad(node, message) }
      view = view_file(name, dir, folder, report)
      layout = render_layout(kw, dir, folder, report)
      locals = render_locals(node, kw[:locals], env)
      rec, rec_lets = render_from(node, kw, env, view, layout)
      view_local_lets = rec_lets + bind_view_locals(node, view, layout, locals, env, rec) + bind_flash_locals(locals)
      view_defaults(node, view, locals, report)
      check_view_locals(node, view, layout, locals, implicit: true, rec: rec)
      check_view_yield(node, view, layout)
      markup = view_expr(node, view, layout, locals, dir, folder, report)
      markup = profile_view(markup, view, layout) if @flags["profile"]
      # A view is HTML, so a render answers through axum's Html like html(...) does. The markup is a String
      # either way -- a format!, or the block that binds the child when a layout wraps the view -- so it goes
      # to Html as it is: no `.to_string()`, and no parentheses around a block expression, which rustc would
      # report under -Dwarnings. A `status:` rides on the value as a (StatusCode, Html) pair, and a
      # `content_type:` as a CONTENT_TYPE header on the response the pair becomes; the status, the headers
      # and the errors 400 a body sets are applied by the emitter around whatever the body ended in
      # (emit.rb: response_expr).
      body = "::axum::response::Html(#{markup})"
      # set :turbo_frame_layout: turbo-rails renders a Turbo-Frame request's page in its frame layout (the page's
      # head region and the page; Rails drops the other regions), so a render that has another layout answers
      # either way on the header. `frame_layout: false` keeps the one layout: a Rails controller that declares its
      # own `layout ..., only:` replaces turbo-rails' layout lambda, so its other actions render in the application
      # layout whatever the header says.
      frame_opt_out = false
      if kw.key?(:frame_layout)
        unless kw[:frame_layout].is_a?(Prism::FalseNode)
          bad(kw[:frame_layout], "render's `frame_layout:` takes only `false` (the opt-out from `set :turbo_frame_layout`)")
        end
        bad(kw[:frame_layout], "render's `frame_layout: false` needs `set :turbo_frame_layout`") unless @flags["turbo_frame_layout"]
        frame_opt_out = true
      end
      if (frame_name = @flags["turbo_frame_layout"]) && layout && !frame_opt_out
        frame = view_file(frame_name, dir, folder, report)
        if frame.rel != layout.rel
          check_view_yield(node, view, frame)
          frame_markup = view_expr(node, view, frame, locals, dir, folder, report, drop_regions: true)
          frame_markup = profile_view(frame_markup, view, frame) if @flags["profile"]
          need(:headers)
          (@flags["builtins"] ||= {})["turbo_frame_request?"] = true
          body = "if axum_dsl_turbo_frame_request(&__headers) { ::axum::response::Html(#{frame_markup}) } else { #{body} }"
        end
      end
      body = "{ #{view_local_lets.join(" ")} #{body} }" unless view_local_lets.empty?
      body = "(#{status}, #{body})" if status
      [with_headers(with_content_type("#{INTO}(#{body})", content_type), render_headers(kw, env)), :response, false]
    end

    # `render :view, headers: { "X-Rack-Defaults" => "live" }`: header lines on that answer alone, so a `before` filter that
    # answers the request itself can mark it (the `headers(...)` statement of a filter applies to every response it passes on).
    # A value is a string literal or a string expression (a nil-able one leaves the header off, as in `headers(...)`).
    def render_headers(kw, env)
      return [] unless kw.key?(:headers)

      hash = kw[:headers]
      bad(hash, "render's `headers:` is a hash of literal names to strings, such as `headers: { \"Cache-Control\" => \"no-store\" }`") unless hash.is_a?(Prism::HashNode) && !hash.elements.empty?
      seen = []
      hash.elements.map do |el|
        bad(el, "unsupported #{nodename(el)} in render's `headers:` (use `\"Name\" => \"value\"`)") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::StringNode)
        name = el.key.unescaped
        bad(el.key, "#{name.inspect} is not a header name") unless name.match?(HEADER_NAME)
        bad(el, "duplicate header #{name.inspect}") if seen.any? { |s| s.casecmp?(name) }
        seen << name
        value = el.value
        if value.is_a?(Prism::StringNode)
          bad(value, "the value of header #{name.inspect} cannot carry a control character") unless value.unescaped.match?(HEADER_VALUE)
          [name, "Some(#{AxumDsl.rstr(value.unescaped)}.to_string())"]
        else
          code, type = expr(value, env)
          bad(value, "the value of header #{name.inspect} is a string (or a nil-able one, left off when nil), got #{TypeNames.display(type)}") unless %i[str string ostr].include?(type)
          [name, type == :ostr ? "(#{code}).clone()" : "Some(#{code}.to_string())"]
        end
      end
    end

    # A value with the render's `headers:` inserted; a value no header may carry is left off rather than failing the request.
    def with_headers(value, headers)
      return value if headers.empty?

      inserts = headers.each_with_index.map do |(name, code), i|
        "let __header_#{i}: Option<String> = #{code}; if let Some(Ok(__hv)) = __header_#{i}.as_deref().map(::axum::http::HeaderValue::from_str) { " \
          "__response.headers_mut().insert(::axum::http::HeaderName::from_static(#{AxumDsl.rstr(name.downcase)}), __hv); }"
      end
      "{ let mut __response = #{value}; #{inserts.join(" ")} __response }"
    end

    # `set :profile, true`: the markup of a render, and the bytes it wrote, inside a `view` span named by the page and its layout.
    def profile_view(markup, view, layout)
      "{ let __vspan = ::tracing::info_span!(target: \"profile\", \"view\", template = #{AxumDsl.rstr(view.rel)}, " \
        "layout = #{AxumDsl.rstr(layout ? layout.rel : "")}, bytes = ::tracing::field::Empty); let __vguard = __vspan.enter(); " \
        "let __html: String = #{markup}; __vspan.record(\"bytes\", __html.len() as u64); __html }"
    end

    # `set :profile, true`: an inlined partial is a block that records the bytes it wrote into the render's buffer in a
    # `view.partial` span of its own, so a loop over a partial gives one span per row.
    def profile_partial(pieces, partial)
      code, bytes, vals = view_flatten(pieces)
      return pieces if code.empty?

      [[:code, "{ let __pstart = __out.len(); let __pspan = ::tracing::info_span!(target: \"profile\", \"view.partial\", template = #{AxumDsl.rstr(partial.rel)}, " \
               "bytes = ::tracing::field::Empty); let __pguard = __pspan.enter(); #{code} __pspan.record(\"bytes\", (__out.len() - __pstart) as u64); }", bytes, vals]]
    end

    # A `locals: { flash: take_flash }` entry is bound once, ahead of the markup: a view reads the Flash through several
    # fields (`flash.on`, `flash.alert`, `flash.text`), and each read would otherwise repeat the expression, which for
    # take_flash is a cookie read and a Set-Cookie. Returns the `let` lines; the entry then reads the variable.
    def bind_flash_locals(locals)
      return [] unless CompositeTypes::Opaque.entry(FLASH)

      flash_type = CompositeTypes::Opaque.symbol(FLASH)
      lets = []
      locals.each do |name, (node, (rust, type, atomic))|
        next unless type == flash_type && !atomic

        var = "__lv_#{name}"
        lets << "let #{var} = #{unparen(rust)};"
        locals[name] = [node, [var, type, true]]
      end
      lets
    end

    # The arguments of a render: the view's name, then the optional `locals:`, `layout:`, `status:`,
    # `content_type:` and `frame_layout:` keywords.
    def render_args(node, args)
      rest = args.dup
      hash = rest.last.is_a?(Prism::KeywordHashNode) ? rest.pop : nil
      positional = rest.last.is_a?(Prism::HashNode) ? rest.pop : nil
      bad(positional, "`render` takes its keywords, not a positional hash: write `locals: { ... }`") if positional
      bad(node, "render takes the view's name, as in `render :signup`") unless rest.size == 1
      name = rest[0]
      unless name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)
        bad(name, "render names a view with a symbol (:signup) or a string (\"signup\"), not #{nodename(name)}")
      end
      kw = {}
      (hash ? hash.elements : []).each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in render (write `locals: { ... }`, `layout: :app`, `status: 401` or `content_type: \"text/html\"`)")
        end
        key = el.key.unescaped.to_sym
        unless RENDER_KEYWORDS.include?(key)
          bad(el, "unknown keyword `#{key}:` for render (allowed: #{RENDER_KEYWORDS.join(', ')})",
              word: key, from: RENDER_KEYWORDS)
        end
        bad(el, "duplicate keyword `#{key}:`") if kw.key?(key)
        bad(el, "`layout: nil` is `layout: false` here, as in Rails") if key == :layout && el.value.is_a?(Prism::NilNode)
        kw[key] = el.value
      end
      [name.unescaped, kw]
    end

    # One view file, read and parsed. Every view the compiler reads is an input of the compile, so a driver

    # A status as axum's StatusCode: an integer literal, or one of the Sinatra symbols in STATUS_CODES.
    def status_code(arg)
      case arg
      when Prism::IntegerNode
        bad(arg, "a status must be between 100 and 599, got #{arg.value}") unless arg.value.between?(100, 599)
        "::axum::http::StatusCode::from_u16(#{arg.value}).unwrap()"
      when Prism::SymbolNode
        status_symbol(arg)
      else
        bad(arg, "a status is an integer (404) or a symbol (:not_found)")
      end
    end

    # Whether a status argument (integer or symbol) is one Rails answers bare: no body, no Content-Type.
    def bare_status?(arg)
      case arg
      when Prism::IntegerNode then BARE_STATUSES.include?(arg.value)
      when Prism::SymbolNode then BARE_STATUSES.include?(STATUS_NUMBERS[arg.unescaped.to_sym])
      else false
      end
    end

    # The axum StatusCode enum variant a Sinatra status symbol names.
    def status_symbol(arg)
      name = arg.unescaped.to_sym
      unless STATUS_CODES.key?(name)
        bad(arg, "`#{name}` is not a status symbol (use one of #{STATUS_CODES.keys.join(', ')})", word: name.to_s, from: STATUS_CODES.keys.map(&:to_s))
      end
      "::axum::http::StatusCode::#{STATUS_CODES.fetch(name)}"
    end

    # `etag(value)` as a statement: the ETag of the response this route returns, a string computed at run
    # time (a helper, an interpolation, a query field). The emitter sets it on the final response and, when
    # the request's If-None-Match lists it, answers 304 with no body. Route bodies only; `headers` stays
    # literal by design, and the body may set this once.
    def etag_stmt(node, args, env)
      bad(node, "etag takes one string value, such as `etag(\"\\\"v1\\\"\")`") unless args.size == 1
      bad(node, "`etag(...)` is a statement of a route body") unless @kind == :route
      bad(node, "a body sets `etag(...)` once") if @etag
      bad(node, "a body cannot combine `etag(...)` and `fresh_when(...)`") if @fresh_when
      v = expr(args[0], env)
      bad(args[0], "etag's value is a string, got #{TypeNames.display(v[1])}") unless %i[str string].include?(v[1])
      @etag = "#{v[0]}.to_string()"
      need(:headers)
      []
    end

    def freshness_args(node, args, env, what)
      unless args.size == 1 && args[0].is_a?(Prism::KeywordHashNode)
        bad(node, "#{what} takes keyword arguments: `#{what}(etag: ..., last_modified: ...)`")
      end
      etag_expr = nil
      lm_expr = nil
      seen = {}
      args[0].elements.each do |el|
        unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
          bad(el, "unsupported #{nodename(el)} in #{what}")
        end
        key = el.key.unescaped.to_sym
        unless %i[etag last_modified].include?(key)
          bad(el, "unknown keyword `#{key}:` for #{what} (allowed: etag, last_modified)", word: key, from: %i[etag last_modified])
        end
        bad(el, "duplicate keyword `#{key}:`") if seen[key]
        seen[key] = true
        v = expr(el.value, env)
        if key == :etag
          case v[1]
          when :str then etag_expr = "Some(#{v[0]}.to_string())"
          when :string then etag_expr = "Some(#{wrap(v)}.clone())"
          when :ostr then etag_expr = "(#{v[0]}).clone()"
          when :nil then etag_expr = "None::<String>"
          else bad(el.value, "#{what} `etag:` must be a string (or nil), got #{TypeNames.display(v[1])}")
          end
        else
          case v[1]
          when :int, :i64 then lm_expr = "Some(#{v[0]})"
          when :i32 then lm_expr = "Some(#{wrap(v)} as i64)"
          when :oi64 then lm_expr = "(#{v[0]})"
          when :oi32 then lm_expr = "(#{v[0]}).map(|__v| __v as i64)"
          when :nil then lm_expr = "None::<i64>"
          else bad(el.value, "#{what} `last_modified:` must be a Unix timestamp integer (or nil), got #{TypeNames.display(v[1])}")
          end
        end
      end
      bad(node, "#{what} needs at least one of `etag:` or `last_modified:`") if seen.empty?
      [etag_expr || "None::<String>", lm_expr || "None::<i64>"]
    end

    def fresh_when_stmt(node, args, env)
      bad(node, "`fresh_when(...)` is a statement of a route body") unless @kind == :route
      bad(node, "a body sets `fresh_when(...)` once") if @fresh_when
      bad(node, "a body cannot combine `fresh_when(...)` and `etag(...)`") if @etag
      etag_expr, lm_expr = freshness_args(node, args, env, "fresh_when")
      @fresh_when = { "etag" => etag_expr, "last_modified" => lm_expr }
      (@flags["builtins"] ||= {})["fresh_when"] = true
      need(:headers, :method)
      []
    end

    def stale_call(node, args, env)
      request_only!(node, "stale?")
      etag_expr, lm_expr = freshness_args(node, args, env, "stale?")
      (@flags["builtins"] ||= {})["stale?"] = true
      need(:headers, :method)
      ["{ let __stale_etag: Option<String> = #{etag_expr}; let __stale_lm: Option<i64> = #{lm_expr}; axum_dsl_stale(&__method, &__headers, __stale_etag.as_deref(), __stale_lm) }", :bool, false]
    end

    # `status(201)` / `status(:created)` as a statement: the status of the response this body returns. It travels
    # in the IR ("status") and the emitter sets it on the response the body produced, whatever built it, so a
    # `status(...)` in a body that also ends in `halt(...)` overrides the status `halt` named.
    def status_stmt(node, args)
      bad(node, "status takes one argument, an integer (201) or a symbol (:created)") unless args.size == 1
      @status = status_code(args[0])
      if @helper_status
        hnode, hwhat = @helper_status
        bad(node, "this body uses `status(...)` here and `#{hwhat}`'s `status:` at line #{hnode.location.start_line}: use one; the statement applies to the final response, a helper's status: belongs to that value")
      end
      @status_site = node
      []
    end

    # `content_type(:json)` as a statement: the content type of the response. It is only meaningful inside a
    # `before do ... end` filter, where it is the default for every route that filter precedes (the reader
    # refuses it anywhere else); the type it names travels in the compiled body, for the emitter to apply.
    # A helper's `content_type:` (see helper_content_type) may not meet it in one body, as with status.
    def content_type_stmt(node, args)
      bad(node, "content_type takes one argument") unless args.size == 1
      arg = args[0]
      unless arg.is_a?(Prism::SymbolNode) || arg.is_a?(Prism::StringNode)
        bad(arg, "content_type names a type with a symbol (:json) or a string")
      end
      name = arg.unescaped.to_sym
      unless CONTENT_TYPES.key?(name)
        bad(arg, "`#{name}` is not a content type the DSL knows (use one of #{CONTENT_TYPES.keys.join(', ')})", word: name.to_s, from: CONTENT_TYPES.keys.map(&:to_s))
      end
      @content_type = name
      if @helper_content_type
        hnode, hwhat = @helper_content_type
        bad(node, "this body uses `content_type(...)` here and `#{hwhat}`'s `content_type:` at line #{hnode.location.start_line}: use one; the statement sets the response default for the routes that follow, a helper's content_type: belongs to that value")
      end
      @content_type_site = node
      []
    end

    # A header name is an HTTP token: letters, digits and the punctuation below. The generated crate
    # lowercases it, because http's HeaderName::from_static wants a lowercase name.
    HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    # A header value may carry any octet except the control characters; a tab may appear, but a space or a
    # tab at either end may not (see headers_stmt).
    HEADER_VALUE = /\A[^\x00-\x08\x0A-\x1F\x7F]*\z/

    # `headers "Cache-Control" => "public, max-age=60"` as a statement: header lines the response this body
    # produces carries, beside `status(...)` and `content_type(...)`. A name and a value are written out, so
    # the generated crate carries them as static text (HeaderName::from_static and HeaderValue::from_static)
    # and inserting one cannot fail while the service runs; a name or a value that no HTTP header may carry
    # is refused here instead. In a `before` filter that passes the request on, the headers go on the
    # response the route (or the file service mounted beside it) answers with. A route body may also write a
    # header's value as a string expression (`headers "Link" => "<#{url}>; rel=\"next\""`): it is computed before
    # the response is built, as `etag(value)` is, and a value no header may carry is dropped at run time.
    def headers_stmt(node, args, env)
      unless args.size == 1
        bad(node, "headers takes one hash of header names and values, such as `headers \"Cache-Control\" => \"no-store\"`")
      end
      hash = args[0]
      # A braceless `headers "A" => "b"` is a KeywordHashNode; only `headers({"A" => "b"})` is a HashNode.
      unless hash.is_a?(Prism::HashNode) || hash.is_a?(Prism::KeywordHashNode)
        bad(hash, "headers takes a hash written `headers \"Cache-Control\" => \"no-store\", \"X-Content-Type-Options\" => \"nosniff\"`; a header name is a string literal, not a symbol or a variable")
      end
      bad(node, "headers takes at least one header") if hash.elements.empty?
      given = []
      found_computed = []
      hash.elements.each do |el|
        bad(el, "unsupported #{nodename(el)} in headers (use `\"Name\" => \"value\"`)") unless el.is_a?(Prism::AssocNode)
        name = el.key
        value = el.value
        bad(name, "a header name is a string literal, such as \"Cache-Control\"") unless name.is_a?(Prism::StringNode)
        unless value.is_a?(Prism::StringNode) || @kind == :route
          bad(value, "the value of header #{name.unescaped.inspect} is a string literal")
        end
        n = name.unescaped
        unless n.match?(HEADER_NAME)
          bad(name, "#{n.inspect} is not a header name; a name is letters, digits and !#$%&'*+-.^_`|~")
        end
        unless value.is_a?(Prism::StringNode)
          # A route's header may be computed, like `etag(value)`: a string expression evaluated before the response is built.
          computed = expr(value, env)
          # A nil-able value leaves the header off when it is nil, as Rails omits a header set to nil.
          bad(value, "the value of header #{n.inspect} is a string (or a nil-able one, left off when nil), got #{TypeNames.display(computed[1])}") unless %i[str string ostr].include?(computed[1])
          bad(el, "duplicate header #{n.inspect}") if (given + found_computed).any? { |g| g[0].casecmp?(n) }
          found_computed << [n, computed[1] == :ostr ? "(#{computed[0]}).clone()" : "Some(#{computed[0]}.to_string())"]
          next
        end
        v = value.unescaped
        bad(value, "the value of header #{n.inspect} cannot carry a control character") unless v.match?(HEADER_VALUE)
        if v.start_with?(" ", "\t") || v.end_with?(" ", "\t")
          bad(value, "the value of header #{n.inspect} cannot start or end with a space or a tab")
        end
        bad(el, "duplicate header #{n.inspect}") if (given + found_computed).any? { |g| g[0].casecmp?(n) }
        given << [n, v]
      end
      @headers = given
      @computed_headers = found_computed
      []
    end

    # --- sessions: cookies, current, request values and Bcrypt (docs/sessions.md) -------------------------------


    # which only a statement position allows and only a response body may write?
    def route_stmt?(node, name = nil)
      @route && node.is_a?(Prism::CallNode) && node.receiver.nil? && node.block.nil? &&
        (name ? node.name == name : %i[status content_type headers etag fresh_when].include?(node.name))
    end

    # The arguments of a call node, or none.
    def args_of(node) = node.arguments ? node.arguments.arguments : []

  end
end
