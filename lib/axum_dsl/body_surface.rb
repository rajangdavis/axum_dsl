# frozen_string_literal: true

module AxumDsl
  # Transpiles one body block (route, filter, helper, current, channel, record method, law) onto R2rCore::Body.
  # Plain-Ruby expressions, operators, strings, lists, maps, narrowing, regexes, bindings, and rescue machinery
  # live in R2rCore::Body; axum's web built-ins arrive via BODY_SURFACE and the focused files under lib/axum_dsl/body/.
  class WebBody < R2rCore::Body
    ALLOWED_METHODS = R2rCore::Body::BASE_METHODS

    # The calls a body makes by name. bin/gen_rbi declares exactly these for Sorbet, and test/test_body_surface.rb
    # holds the two lists equal so the rbi cannot drift from what the compiler accepts.
    BODY_CALLS = %i[params errors text json html halt head redirect_to status content_type headers etag setting rust
                    file_text file_path entry entry_args h raw render send_file send_data fresh_when stale? find_signed find_signed! rails_signed_id_for
                    turbo_signed_stream_name global_id_param rails_signed_global_id json_object json_array urlsafe_base64 urlsafe_decode64 qr_code_svg opengraph_unfurl web_push webhook_post later active_storage_disk_path active_storage_verified_id active_storage_verified_key active_storage_direct_upload_url active_storage_disk_upload active_storage_key active_storage_blob_id rate_limited? respond cookie_header inline_disposition crc32 url_encode plain_text action_text_html request_body request_upload image_variant
                    cookie set_cookie delete_cookie random_token utc_now utc_ago request_ip request_base_url request_path request_query request_method user_agent request_referrer turbo_frame_request? turbo_stream_request? request current take_flash no_flash flash_now transaction respond_to t
                    broadcast broadcast_to broadcast_turbo broadcast_append_to broadcast_prepend_to broadcast_replace_to broadcast_update_to broadcast_remove_to
                    close_remote_connections cable_subscribers? render_string render_to_string attach purge
                    perform_later perform_later_in mail].freeze

    RESPONSE_BODY_KINDS = %i[route before not_found error].freeze
    RESPONSE_HELPERS = %i[json text html halt head redirect_to render send_file send_data respond_to].freeze
    INTO = "::axum::response::IntoResponse::into_response"
    RENDER_KEYWORDS = %i[status content_type headers locals from layout frame_layout].freeze
    RESPONSE_KEYWORDS = %i[status content_type].freeze
    REDIRECT_STATUSES = [301, 302, 303, 307, 308].freeze
    HEADER_SCALARS = %i[i32 i64 f64 bool int].freeze
    ERRORS_MAP = "__errors"

    UPLOAD_STRUCT = { "name" => "Upload", "fields" => [{ "name" => "filename", "type" => "string" },
                                                      { "name" => "content_type", "type" => "string" },
                                                      { "name" => "size", "type" => "i64" },
                                                      { "name" => "checksum", "type" => "string" },
                                                      { "name" => "metadata", "type" => "string" }] }.freeze
    STORED_STRUCT = { "name" => "StoredFile", "fields" => [{ "name" => "key", "type" => "string" },
                                                          { "name" => "filename", "type" => "string" },
                                                          { "name" => "content_type", "type" => "string" },
                                                          { "name" => "size", "type" => "i64" },
                                                          { "name" => "checksum", "type" => "string" },
                                                          { "name" => "metadata", "type" => "string" }] }.freeze

    STATUS_NUMBERS = {
      continue: 100, switching_protocols: 101, processing: 102,
      ok: 200, created: 201, accepted: 202, non_authoritative_information: 203, no_content: 204, reset_content: 205,
      partial_content: 206, multi_status: 207, already_reported: 208, im_used: 226,
      multiple_choices: 300, moved_permanently: 301, found: 302, see_other: 303, not_modified: 304, use_proxy: 305,
      temporary_redirect: 307, permanent_redirect: 308,
      bad_request: 400, unauthorized: 401, payment_required: 402, forbidden: 403, not_found: 404,
      method_not_allowed: 405, not_acceptable: 406, proxy_authentication_required: 407, request_timeout: 408,
      conflict: 409, gone: 410, length_required: 411, precondition_failed: 412, payload_too_large: 413,
      uri_too_long: 414, unsupported_media_type: 415, range_not_satisfiable: 416, expectation_failed: 417,
      misdirected_request: 421, unprocessable_entity: 422, locked: 423, failed_dependency: 424, upgrade_required: 426,
      precondition_required: 428, too_many_requests: 429, request_header_fields_too_large: 431,
      unavailable_for_legal_reasons: 451,
      internal_server_error: 500, not_implemented: 501, bad_gateway: 502, service_unavailable: 503,
      gateway_timeout: 504, http_version_not_supported: 505, variant_also_negotiates: 506, insufficient_storage: 507,
      loop_detected: 508, not_extended: 510, network_authentication_required: 511
    }.freeze
    STATUS_CODES = STATUS_NUMBERS.to_h { |name, _| [name, name.to_s.upcase] }.freeze
    BARE_STATUSES = [204, 205, 304].freeze
    REDIRECT_SYMBOLS = %i[moved_permanently found see_other temporary_redirect permanent_redirect].freeze

    CONTENT_TYPES = { json: "application/json", html: "text/html", text: "text/plain", xml: "application/xml",
                      csv: "text/csv", form: "application/x-www-form-urlencoded" }.freeze
    MEDIA_TYPE = %r{\A[!\#$%&'*+\-.^_`|~0-9A-Za-z]+/[!\#$%&'*+\-.^_`|~0-9A-Za-z]+(?:[ \t]*;[ \t]*[!\#$%&'*+\-.^_`|~0-9A-Za-z]+[ \t]*=[ \t]*(?:[!\#$%&'*+\-.^_`|~0-9A-Za-z]+|"[^"\\\x00-\x1f\x7f]*"))*\z}

    # :time stays in axum_dsl rather than the kernel. Extending OPT_FIXED here gives R2rCore::Body's opt/opt_of full
    # nil-narrowing and Option support for :otime without leaking :time into the kernel.
    OPT_FIXED = R2rCore::Body::OPT_FIXED.merge(otime: :time).freeze
    OPT = CompositeTypes::OptTable.new(OPT_FIXED)
    OPT_OF = CompositeTypes::OptOfTable.new(OPT_FIXED.invert)

    RAISE_KINDS = { record_not_unique: "RecordNotUnique", record_not_found: "RecordNotFound",
                    invalid_signature: "InvalidSignature", record_invalid: "RecordInvalid",
                    key_error: "KeyError", runtime: "Runtime", other: "Other" }.freeze

    attr_writer :controller, :controller_provides, :action, :expects, :preludes
    attr_reader :route, :preludes

    def initialize(surface, path, params, regexes = [], externs = {}, flags = {}, tool = nil, bindings = {},
                   helpers = {}, structs = [], outputs = [], mime_type: nil, kind: nil, skip: [], guard: nil)
      super(surface, path, params, regexes, externs, flags, tool, bindings, helpers, structs, outputs, mime_type: mime_type)
      @guard = guard
      @record_types = structs.filter_map { |s| :"struct:#{s['name']}" if s["kind"] == "record" }
      @later_raises = {}
      @kind = kind
      @skips = skip
      @currents_read = []
      @route = RESPONSE_BODY_KINDS.include?(kind)
      @status = nil
      @status_site = nil
      @helper_status = nil
      @content_type_site = nil
      @helper_content_type = nil
      @content_type = nil
      @headers = nil
      @etag = nil
      @fresh_when = nil
      @computed_headers = []
      @needs = {}
      @cookies_written = false
      @in_transaction = false
      @in_header = false
      @params_name = params["name"]
      @errors_used = false
    end

    def expr(n, env, header: false, want: nil, keep_enum: false)
      saved = @in_header
      @in_header = header
      super(n, env, want: want, keep_enum: keep_enum)
    ensure
      @in_header = saved
    end

    def expr_node(n, env, want = nil)
      case n
      when Prism::RetryNode
        bad(n, "`retry` is deferred; write the retry as data, `a = attempt(x); b = if a == \"\" then attempt(y) else \"\" end`")
      when Prism::RescueModifierNode
        bad(n, "the `x rescue y` modifier is not supported; write `begin x rescue Kind y end`")
      else
        super
      end
    end

    def read_local(n, env)
      @read[n.name] = true
      bad(n, "`#{n.name}` holds `params.expect(...)`; read a key with `#{n.name}[:key]`") if env[n.name] == :params_envelope
      bad(n, "`#{n.name}` is the rescued error; it has `#{n.name}.message` and `#{n.name}.class.name`, nothing else") if env[n.name] == :rescued_error
      [n.name.to_s, env.fetch(n.name) { bad(n, "undefined local `#{n.name}`") }, true]
    end

    def read_ivar(n, env)
      @read[n.name] = true
      [rust_name(n.name), env.fetch(n.name) { bad(n, "`#{n.name}` is read before it is assigned; write `#{n.name} = ...` earlier in the route") }, true]
    end

    def interp_value(part, v)
      if @in_header
        node = part.statements.body[0]
        encoded = node.is_a?(Prism::CallNode) && node.name == :url_encode && node.receiver.nil?
        unless HEADER_SCALARS.include?(v[1]) || encoded
          bad(node, 'a redirect path can interpolate only a number (i32, i64 or f64), a bool, or a url_encode(...) call, because the path becomes the Location header and any other string value could carry a byte the header rejects; write redirect_to("/rooms/#{room_id}") with an integer, redirect_to("/x?q=#{url_encode(text)}") with an encoded query value, or a literal path')
        end
      end
      super
    end

    def clone_on_move?(t)
      super || @record_types.to_a.include?(t) ||
        %i[struct:Upload opt<struct:Upload> struct:StoredFile opt<struct:StoredFile>].include?(t)
    end

    def serde_json_crate = "serde_json"
    def opt_str_type?(t) = %i[ostr otime].include?(t)
    def top_level_decl?(name) = !AxumDsl.sig_variants(name).empty?
    def async_context? = @tool.to_s.start_with?("tool ", "helper ", "prompt ", "resource ", "current ") || @kind == :job

    def each_stmt_allowed?(n)
      route_stmt?(n) || cookie_stmt?(n) || each_call?(n) || job_or_mailer_call?(n) || n.is_a?(Prism::LocalVariableWriteNode) || guard_clause?(n)
    end

    def statement(n, env)
      reject_in_record_method(n) if @record_method
      super
    end

    def statement_handler(n)
      return nil unless n.is_a?(Prism::CallNode) && n.receiver.nil?
      return @surface.statements[n.name] if route_stmt?(n) || cookie_stmt?(n)
      return @surface.statements[:later] if n.name == :later && n.block

      nil
    end

    def statement_extra(n, env)
      return query_stmt(n, env) if bare_query_call?(n) || cable_call?(n) || job_or_mailer_call?(n)
      return query_stmt(n, env) if n.is_a?(Prism::CallNode) && n.receiver.nil? && n.name == :transaction && n.block

      nil
    end

    def binop(n, op, l, r)
      if op == :+ && l[1] == :str && %i[str string].include?(r[1])
        bad(n, "a string literal cannot be prepended with `+` (write `s + \"...\"` instead)")
      end
      super
    end

    def send_expr(n, env)
      args = call_args(n)
      name = n.name
      if n.receiver.nil? && args.empty? && n.block.nil? && n.opening_loc.nil? &&
         ((@provided_names || {}).key?(name.to_s) || (@layout_context_names || {}).key?(name.to_s) || (@method_names || {}).key?(name.to_s)) && env.key?(name)
        @read[name] = true
        return [name.to_s, env.fetch(name), true]
      end
      reject_in_record_method(n) if @record_method
      return envelope_read(n, args, env) if name == :[] && (n.receiver.is_a?(Prism::LocalVariableReadNode) || envelope_def_site?(n.receiver)) && env[n.receiver.name] == :params_envelope
      return inline_relation_call(n, env) if inline_relation_for(n)
      return mailer_delivery_expr(n, args, env) if mailer_delivery_call?(n)

      super
    end

    def const_call(n, args, env)
      if (cp = @flags.dig("class_predicates", "#{n.receiver.slice}.#{n.name}"))
        return query_call(n, args, env, lookup: statement_named(cp), positional: true)
      end
      if AxumDsl::RelationQueries::FINDERS.include?(n.name) &&
         (cols = AxumDsl::RelationQueries.finder_columns(n)) &&
         (fs = AxumDsl::RelationQueries.finder_statement(n.receiver.slice, cols)) && @flags.dig("finders", fs)
        return query_call(n, args, env, lookup: statement_named(fs), positional: n.name == :find, bang: n.name != :find_by)
      end
      if n.receiver.is_a?(Prism::ConstantReadNode)
        return bcrypt_call(n, args, env) if n.receiver.name == :Bcrypt
        return job_enqueue_call(n, n.receiver.name.to_s, args, env, delayed: n.name == :perform_later_in) if %i[perform_later perform_later_in].include?(n.name)
        if (@flags["mailers"] || {}).key?(n.receiver.name.to_s)
          bad(n, "mailer call `#{n.receiver.name}.#{n.name}(...)` must end with `.deliver_now` or `.deliver_later`")
        end
        return record_new_call(n, args, env) if n.name == :new && @record_types.to_a.include?(:"struct:#{n.receiver.name}")
        return super if n.receiver.name == :Rust || @bindings.key?(n.receiver.name.to_s)

        known_consts = @bindings.keys + %w[Rust Bcrypt] + (@flags["jobs"] || {}).keys + (@flags["mailers"] || {}).keys
        bad(n.receiver, "unknown constant `#{n.receiver.name}`; bindings are loaded with use_bindings :name#{@bindings.empty? ? '' : " (loaded: #{@bindings.keys.join(', ')})"}",
            word: n.receiver.name, from: known_consts)
      end
      bad(n.receiver, "unknown constant `#{n.receiver.slice}`")
    end

    def bare_call_fallback(n, name, args, env)
      return current_reader_call(n, args) if (@flags["current_readers"] || {}).key?(name.to_s)
      return authenticate_call(n, args, env) if (@flags["secure_lookups"] || {}).key?(name.to_s)
      return query_call(n, args, env) if statement_named(name)
      return path_helper_call(n, args, env) if (@flags["path_helpers"] || {}).key?(name.to_s)

      super
    end

    def value_handler(tag)
      return @surface.values[:struct_is_a] if tag.to_s.start_with?("struct:") && tag != :"struct:Upload"

      super
    end

    def pre_opt_call(n, name, args, recv, env)
      if EQ.include?(name) && args.size == 1 && @tool.to_s.start_with?("law `") &&
         (opt.key?(recv[1]) || struct_list?(recv[1]) || recv[1].to_s.start_with?("struct:"))
        return law_equality(n, name, args[0], recv, env)
      end
      nil
    end

    # Short alias for `rust_name`.
    def rname(name) = rust_name(name)
  end

  # Alias kept for constants and tests referencing AxumDsl::Body (Body::ALLOWED_METHODS, Body::BODY_CALLS, Body::INTO, ...).
  Body = WebBody
end

require_relative "body/lowering"
require_relative "body/queries"
require_relative "body/cable"
require_relative "body/responses"
require_relative "body/views"
require_relative "body/web_builtins"
require_relative "body_rescue"

module AxumDsl
  # The axum_dsl BodySurface passed to every WebBody.new(BODY_SURFACE, ...): request/params/errors receivers,
  # all web built-in calls, route/cookie/later statements, :time and Upload value methods, and Upload/StoredFile structs.
  BODY_SURFACE = begin
    calls = {
      transaction: R2rCore::BodySurface.handler { |body, n, env| body.transaction_expr(n, body.call_args(n), env) },
      respond_to: R2rCore::BodySurface.handler { |body, n, env| body.respond_to_call(n, body.call_args(n), env) },
      result: R2rCore::BodySurface.handler { |body, n, env| body.output_new(n, body.call_args(n), env) },
      setting: R2rCore::BodySurface.handler { |body, n, _env| body.setting_call(n, body.call_args(n)) },
      find_signed: R2rCore::BodySurface.handler { |body, n, env| body.rails_signed_id_call(n, body.call_args(n), env, "find_signed") },
      find_signed!: R2rCore::BodySurface.handler { |body, n, env| body.rails_signed_id_call(n, body.call_args(n), env, "find_signed!") },
      rails_signed_id_for: R2rCore::BodySurface.handler { |body, n, env| body.rails_signed_id_for_call(n, body.call_args(n), env) },
      turbo_signed_stream_name: R2rCore::BodySurface.handler { |body, n, env| body.turbo_signed_stream_name_call(n, body.call_args(n), env) },
      global_id_param: R2rCore::BodySurface.handler { |body, n, env| body.global_id_param_call(n, body.call_args(n), env) },
      rails_signed_global_id: R2rCore::BodySurface.handler { |body, n, env| body.rails_signed_global_id_call(n, body.call_args(n), env) },
      json_object: R2rCore::BodySurface.handler { |body, n, env| body.json_object_call(n, body.call_args(n), env) },
      json_array: R2rCore::BodySurface.handler { |body, n, env| body.json_array_call(n, body.call_args(n), env) },
      broadcast: R2rCore::BodySurface.handler { |body, n, env| body.broadcast_call(n, body.call_args(n), env) },
      broadcast_to: R2rCore::BodySurface.handler { |body, n, env| body.broadcast_to_call(n, body.call_args(n), env) },
      broadcast_turbo: R2rCore::BodySurface.handler { |body, n, env| body.broadcast_turbo_call(n, body.call_args(n), env) },
      close_remote_connections: R2rCore::BodySurface.handler { |body, n, env| body.close_remote_connections_call(n, body.call_args(n), env) },
      cable_subscribers?: R2rCore::BodySurface.handler { |body, n, _env| body.cable_subscribers_call(n, body.call_args(n)) },
      render_to_string: R2rCore::BodySurface.handler { |body, n, env| body.render_to_string_call(n, body.call_args(n), env) },
      urlsafe_base64: R2rCore::BodySurface.handler { |body, n, env| body.urlsafe_base64_call(n, body.call_args(n), env) },
      active_storage_direct_upload_url: R2rCore::BodySurface.handler { |body, n, env| body.direct_upload_url_call(n, body.call_args(n), env) },
      active_storage_disk_upload: R2rCore::BodySurface.handler { |body, n, env| body.disk_upload_call(n, body.call_args(n), env) },
      active_storage_key: R2rCore::BodySurface.handler { |body, n, _env| body.active_storage_key_call(n, body.call_args(n)) },
      active_storage_blob_id: R2rCore::BodySurface.handler { |body, n, env| body.blob_id_call(n, body.call_args(n), env) },
      rate_limited?: R2rCore::BodySurface.handler { |body, n, _env| body.rate_limited_call(n, body.call_args(n)) },
      respond: R2rCore::BodySurface.handler { |body, n, env| body.respond_call(n, body.call_args(n), env) },
      cookie_header: R2rCore::BodySurface.handler { |body, n, env| body.cookie_header_call(n, body.call_args(n), env) },
      inline_disposition: R2rCore::BodySurface.handler { |body, n, env| body.inline_disposition_call(n, body.call_args(n), env) },
      urlsafe_decode64: R2rCore::BodySurface.handler { |body, n, env| body.urlsafe_decode64_call(n, body.call_args(n), env) },
      qr_code_svg: R2rCore::BodySurface.handler { |body, n, env| body.qr_code_svg_call(n, body.call_args(n), env) },
      opengraph_unfurl: R2rCore::BodySurface.handler { |body, n, env| body.opengraph_unfurl_call(n, body.call_args(n), env) },
      web_push: R2rCore::BodySurface.handler { |body, n, env| body.web_push_call(n, body.call_args(n), env) },
      webhook_post: R2rCore::BodySurface.handler { |body, n, env| body.webhook_post_call(n, body.call_args(n), env) },
      crc32: R2rCore::BodySurface.handler { |body, n, env| body.crc32_call(n, body.call_args(n), env) },
      url_encode: R2rCore::BodySurface.handler { |body, n, env| body.url_encode_call(n, body.call_args(n), env) },
      plain_text: R2rCore::BodySurface.handler { |body, n, env| body.plain_text_call(n, body.call_args(n), env) },
      action_text_html: R2rCore::BodySurface.handler { |body, n, env| body.action_text_html_call(n, body.call_args(n), env) },
      request_body: R2rCore::BodySurface.handler { |body, n, _env| body.request_body_call(n, body.call_args(n)) },
      request_upload: R2rCore::BodySurface.handler { |body, n, _env| body.request_upload_call(n, body.call_args(n)) },
      image_variant: R2rCore::BodySurface.handler { |body, n, env| body.image_variant_call(n, body.call_args(n), env) },
      utc_now: R2rCore::BodySurface.handler { |body, n, _env| body.utc_now_call(n, body.call_args(n)) },
      utc_ago: R2rCore::BodySurface.handler { |body, n, env| body.utc_ago_call(n, body.call_args(n), env) },
      cookie: R2rCore::BodySurface.handler { |body, n, _env| body.cookie_call(n, body.call_args(n)) },
      stale?: R2rCore::BodySurface.handler { |body, n, env| body.stale_call(n, body.call_args(n), env) },
      current: R2rCore::BodySurface.handler { |body, n, _env| body.current_call(n, body.call_args(n)) },
      take_flash: R2rCore::BodySurface.handler { |body, n, _env| body.take_flash_call(n, body.call_args(n)) },
      no_flash: R2rCore::BodySurface.handler { |body, n, _env| body.flash_value_call(n, :no_flash, body.call_args(n)) },
      flash_now: R2rCore::BodySurface.handler { |body, n, _env| body.flash_value_call(n, :flash_now, body.call_args(n)) },
      t: R2rCore::BodySurface.handler { |body, n, env| body.t_call(n, body.call_args(n), env) },
      h: R2rCore::BodySurface.handler { |body, n, env| body.html_escape_call(n, :h, body.call_args(n), env) },
      raw: R2rCore::BodySurface.handler { |body, n, env| body.html_escape_call(n, :raw, body.call_args(n), env) },
      file_text: R2rCore::BodySurface.handler { |body, n, _env| body.file_text_call(n, body.call_args(n)) },
      file_path: R2rCore::BodySurface.handler { |body, n, _env| body.file_path_call(n, body.call_args(n)) },
      entry: R2rCore::BodySurface.handler { |body, n, _env| body.entry_call(n, body.call_args(n)) },
      entry_args: R2rCore::BodySurface.handler { |body, n, env| body.entry_args_call(n, body.call_args(n), env) },
      attach: R2rCore::BodySurface.handler { |body, n, env| body.statement_named(n.name) ? nil : body.attach_call(n, body.call_args(n), env) },
      purge: R2rCore::BodySurface.handler { |body, n, env| body.statement_named(n.name) ? nil : body.purge_call(n, body.call_args(n), env) },
      perform_later: R2rCore::BodySurface.handler { |body, n, env| body.bare_job_enqueue_call(n, body.call_args(n), env, delayed: false) },
      perform_later_in: R2rCore::BodySurface.handler { |body, n, env| body.bare_job_enqueue_call(n, body.call_args(n), env, delayed: true) },
      mail: R2rCore::BodySurface.handler { |body, n, _env| body.mail_call_outside_email(n) }
    }

    (WebBody::RESPONSE_HELPERS - %i[respond_to]).each do |name|
      calls[name] = R2rCore::BodySurface.handler do |body, n, env|
        if body.route
          body.response_call(n, name, body.call_args(n), env)
        elsif name == :render
          body.bad(n, "`render` answers an HTTP request: a view is rendered in a route or a filter body, not in a helper or a binding")
        elsif name == :text
          body.resource_body? ? body.resource_content_call(n, body.call_args(n), env) : body.content_call(n, body.call_args(n), env)
        end
      end
    end

    WebBody::TURBO_SUGAR.each do |name, action|
      calls[name] = R2rCore::BodySurface.handler { |body, n, env| body.broadcast_turbo_call(n, body.call_args(n), env, action) }
    end

    WebBody::STORAGE_CALLS.each_key do |name|
      calls[name] = R2rCore::BodySurface.handler { |body, n, env| body.active_storage_call(n, name, body.call_args(n), env) }
    end

    WebBody::REQUEST_VALUES.each do |name|
      calls[name] = R2rCore::BodySurface.handler { |body, n, _env| body.request_value_call(n, body.call_args(n)) }
    end

    WebBody::RESOURCE_CONTENT.each_key do |name|
      next if name == :text

      calls[name] = R2rCore::BodySurface.handler do |body, n, env|
        if body.resource_body?
          body.resource_content_call(n, body.call_args(n), env)
        else
          body.bad(n, "`blob` builds an MCP resource content, which an axum service has no equivalent for")
        end
      end
    end

    WebBody::CONTENT_SHAPE.each_key do |name|
      next if name == :text

      calls[name] = R2rCore::BodySurface.handler { |body, n, env| body.content_call(n, body.call_args(n), env) }
    end

    R2rCore::BodySurface.build(
      host: self,
      refused: {
        params: "`params` holds the route's inputs; read one field with params[:name]",
        errors: "`errors` holds the generated check()'s messages; read one field with errors[:name]",
        request: "`request` is read as `request.get?`, `request.head?` or `request.remote_ip`; the other request values are `request_method`, `request_ip`, ...",
        redirect: "`redirect` is `redirect_to` here, as in Rails",
        rails_signed_id: "`rails_signed_id` is Rails' `find_signed` (nil when the token does not verify) or `find_signed!` (raises ActiveSupport::MessageVerifier::InvalidSignature); write one of those",
        render_string: "`render_string` is now `render_to_string` (Rails' name)"
      },
      receivers: {
        "params" => R2rCore::BodySurface.handler { |body, n, env| body.params_read(n, body.call_args(n), env) },
        "errors" => R2rCore::BodySurface.handler { |body, n, env| body.errors_read(n, body.call_args(n), env) },
        "request" => R2rCore::BodySurface.handler { |body, n, _env| body.request_rails_call(n, body.call_args(n)) }
      },
      calls: calls,
      statements: {
        status: R2rCore::BodySurface.handler { |body, n, _env| body.status_stmt(n, body.call_args(n)) },
        content_type: R2rCore::BodySurface.handler { |body, n, _env| body.content_type_stmt(n, body.call_args(n)) },
        headers: R2rCore::BodySurface.handler { |body, n, env| body.headers_stmt(n, body.call_args(n), env) },
        etag: R2rCore::BodySurface.handler { |body, n, env| body.etag_stmt(n, body.call_args(n), env) },
        fresh_when: R2rCore::BodySurface.handler { |body, n, env| body.fresh_when_stmt(n, body.call_args(n), env) },
        set_cookie: R2rCore::BodySurface.handler { |body, n, env| body.set_cookie_stmt(n, body.call_args(n), env) },
        delete_cookie: R2rCore::BodySurface.handler { |body, n, _env| body.delete_cookie_stmt(n, body.call_args(n)) },
        later: R2rCore::BodySurface.handler { |body, n, env| body.later_stmt(n, env) }
      },
      values: {
        time: R2rCore::BodySurface.handler { |body, n, env, recv| body.time_call(n, n.name, body.call_args(n), recv, env) },
        :"struct:Upload" => R2rCore::BodySurface.handler do |body, n, env, recv|
          if n.name == :store
            body.upload_store_call(n, body.call_args(n), recv, env)
          elsif n.name == :store_file
            body.upload_store_file_call(n, body.call_args(n), recv, env)
          elsif n.name == :is_a?
            body.is_a_call(n, body.call_args(n), recv)
          end
        end,
        struct_is_a: R2rCore::BodySurface.handler do |body, n, _env, recv|
          body.is_a_call(n, body.call_args(n), recv) if n.name == :is_a?
        end
      },
      structs: [WebBody::UPLOAD_STRUCT, WebBody::STORED_STRUCT],
      ivars: R2rCore::BodySurface.handler { |_body, _n, _env| nil }
    )
  end
end
