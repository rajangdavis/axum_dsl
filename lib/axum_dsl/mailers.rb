# frozen_string_literal: true

module AxumDsl
  # Declarative Mailers + Dev Inbox & Previews (RR5 Solid Batteries).
  #
  # Emits a self-contained, zero-new-crate Rust mailer runtime using std, axum, tokio, serde,
  # serde_json, and already-vetted `reqwest = "0.12"` (`rustls-tls-native-roots`).
  #
  # Transport precedence inside `axum_dsl_mail_deliver_now`:
  # 1. `MAIL_WEBHOOK_URL` (optional `Authorization: Bearer <MAIL_API_KEY>`): HTTP JSON POST
  # 2. `MAIL_LOG_DIR`: writes `mail_<id>.json` into that directory
  # 3. In-memory fallback (`transport = "memory"`)
  # When `axum_dsl_mail_dev_enabled()` is true, deliveries are also recorded into the bounded
  # in-memory ring buffer (`INBOX_LIMIT = 200`) for `/rails/mails` inspection.
  #
  # Dev routes (`/rails/mails`, `/rails/mails/{id}`, `/rails/mailers`,
  # `/rails/mailers/{mailer}/{email}`) fail closed with `404 Not Found` unless
  # `ir["dev_mail_inbox"] == true` OR runtime `AXUM_ENV` / `RAILS_ENV` is `development` or `test`.
  #
  # `deliver_later` hook for Stage 2 (`AxumDsl::Jobs` integration):
  # Pass `use_jobs_queue: true` to `runtime_items(ir, use_jobs_queue: true)`, set
  # `ir["mailers_use_jobs"] = true`, or register synthetic `Deliver<Mailer><Email>` jobs in
  # `ir["jobs"]` alongside `ir["database"]` to route `deliver_later` through
  # `synthetic_job_enqueue_fn_name(mailer, email)`. Otherwise `deliver_later` spawns a
  # `tokio::spawn` task calling `axum_dsl_mail_deliver_now`.
  #
  # Note for `emit.rb`: include `Mailers.used?(ir)` in `app_error_used?(ir, plan)` so `AppError`
  # is emitted whenever mailers are declared.
  #
  # TODO(RR5-SMTP): add optional raw SMTP transport (e.g. lettre) once vetted into lib/axum_dsl/vetted/Cargo.lock.
  module Mailers
    ALLOWED_TYPES = %w[string i64 f64 bool].freeze
    INBOX_LIMIT = 200
    MAILER_NAME_RE = /\A[A-Z][A-Za-z0-9]*\z/
    SNAKE_NAME_RE = /\A[a-z][a-z0-9_]*\z/
    CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/
    RUST_KEYWORDS = %w[
      as async await break const continue crate dyn else enum extern false fn for if impl in
      let loop match mod move mut pub ref return self Self static struct super trait true
      type unsafe use where while abstract become box do final macro override priv try typeof
      unsized virtual yield
    ].freeze
    DEV_ROUTE_SPECS = [
      ["get", "/rails/mails", "axum_dsl_rails_mails_index"],
      ["get", "/rails/mails/{id}", "axum_dsl_rails_mails_show"],
      ["get", "/rails/mailers", "axum_dsl_rails_mailers_index"],
      ["get", "/rails/mailers/{mailer}/{email}", "axum_dsl_rails_mailers_preview"]
    ].freeze

    module_function

    def used?(ir)
      return false unless ir.is_a?(Hash)

      !ir["mailers"].to_a.empty?
    end

    # Routes are mounted whenever mailers exist and fail closed at runtime with 404 unless
    # `ir["dev_mail_inbox"] == true` or `AXUM_ENV`/`RAILS_ENV` is "development" or "test".
    def dev_routes_enabled?(ir) = used?(ir)

    def deps(ir)
      return "" unless used?(ir)

      "\nreqwest = { version = \"0.12\", default-features = false, features = [\"rustls-tls-native-roots\"] }"
    end

    def underscore(name)
      name.to_s
          .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z\d])([A-Z])/, '\1_\2')
          .tr("-", "_")
          .downcase
    end

    def camelize(name)
      name.to_s.split("_").reject(&:empty?).map { |part| part[0].upcase + part[1..] }.join
    end

    def build_fn_name(mailer_name, email_name)
      "axum_dsl_mailer_#{underscore(mailer_name)}_#{email_name}"
    end

    def deliver_now_fn_name(mailer_name, email_name)
      "axum_dsl_mailer_deliver_now_#{underscore(mailer_name)}_#{email_name}"
    end

    def deliver_later_fn_name(mailer_name, email_name)
      "axum_dsl_mailer_deliver_later_#{underscore(mailer_name)}_#{email_name}"
    end

    def synthetic_job_name(mailer_name, email_name)
      "Deliver#{mailer_name}#{camelize(email_name)}"
    end

    def synthetic_job_enqueue_fn_name(mailer_name, email_name)
      "axum_dsl_job_enqueue_#{underscore(synthetic_job_name(mailer_name, email_name))}"
    end

    def jobs_queue_enabled?(ir, use_jobs_queue: false)
      return true if use_jobs_queue
      return true if ir.is_a?(Hash) && ir["mailers_use_jobs"] == true
      return false unless ir.is_a?(Hash) && ir["database"] && ir["jobs"].is_a?(Array)
      return false if ir["mailers_use_jobs"] == false

      job_names = ir["jobs"].map { |j| j.is_a?(Hash) ? (j["name"] || j[:name]).to_s : "" }
      ir["mailers"].to_a.all? do |m|
        m["emails"].to_a.all? { |e| job_names.include?(synthetic_job_name(m["name"], e["name"])) }
      end
    end

    def validate_mailer_spec!(name:, from:, emails:)
      unless name.is_a?(String) && MAILER_NAME_RE.match?(name)
        raise ArgumentError, "invalid mailer name #{name.inspect}: expected CamelCase (e.g. WelcomeMailer)"
      end

      unless from.is_a?(String) && !from.strip.empty? && !CONTROL_CHAR_RE.match?(from)
        raise ArgumentError, "invalid mailer `from` #{from.inspect}: must be non-empty without control characters"
      end

      unless emails.is_a?(Array)
        raise ArgumentError, "invalid mailer `emails` for #{name}: expected an Array"
      end

      seen_emails = {}
      emails.each do |email|
        unless email.is_a?(Hash)
          raise ArgumentError, "invalid email entry in #{name}: expected a Hash"
        end

        ename = email["name"] || email[:name]
        unless ename.is_a?(String) && SNAKE_NAME_RE.match?(ename)
          raise ArgumentError, "invalid email name #{ename.inspect} in #{name}: expected snake_case"
        end
        if seen_emails[ename]
          raise ArgumentError, "duplicate email #{ename.inspect} in mailer #{name}"
        end
        seen_emails[ename] = true

        efrom = email.key?("from") ? email["from"] : email[:from]
        if !efrom.nil? && (!efrom.is_a?(String) || efrom.strip.empty? || CONTROL_CHAR_RE.match?(efrom))
          raise ArgumentError, "invalid email `from` #{efrom.inspect} in #{name}##{ename}: must be non-empty without control characters"
        end

        args = email.key?("args") ? email["args"] : email[:args]
        args = [] if args.nil?
        unless args.is_a?(Array)
          raise ArgumentError, "invalid args for #{name}##{ename}: expected an Array"
        end

        seen_args = {}
        args.each do |arg|
          unless arg.is_a?(Hash)
            raise ArgumentError, "invalid arg entry in #{name}##{ename}: expected a Hash"
          end
          aname = arg["name"] || arg[:name]
          atype = (arg["type"] || arg[:type]).to_s
          unless aname.is_a?(String) && SNAKE_NAME_RE.match?(aname) && !RUST_KEYWORDS.include?(aname)
            raise ArgumentError, "invalid arg name #{aname.inspect} in #{name}##{ename}: expected snake_case non-keyword identifier"
          end
          if seen_args[aname]
            raise ArgumentError, "duplicate arg #{aname.inspect} in #{name}##{ename}"
          end
          seen_args[aname] = true
          unless ALLOWED_TYPES.include?(atype)
            raise ArgumentError, "unsupported arg type #{atype.inspect} for #{name}##{ename}(#{aname}); allowed: #{ALLOWED_TYPES.join(', ')}"
          end
        end
      end

      true
    end

    def router_lines(ir)
      return [] unless dev_routes_enabled?(ir)

      DEV_ROUTE_SPECS.map { |_m, path, handler| ".route(\"#{path}\", axum::routing::get(#{handler}))" }
    end

    def skip_entries(ir)
      return [] unless dev_routes_enabled?(ir)

      DEV_ROUTE_SPECS.map { |method, path, _handler| [method, path] }
    end

    def runtime_items(ir, use_jobs_queue: false)
      return [] unless used?(ir)

      mailers = ir["mailers"].to_a
      mailers.each do |m|
        validate_mailer_spec!(name: m["name"], from: m["from"], emails: m["emails"])
      end

      dev_inbox_const = ir["dev_mail_inbox"] == true ? "true" : "false"
      queued = jobs_queue_enabled?(ir, use_jobs_queue: use_jobs_queue)

      out = []
      out << "// Declarative mailers + dev inbox & previews: written by the compiler"
      out << "#[derive(Debug, Clone, ::serde::Serialize, ::serde::Deserialize)]"
      out << "#[allow(dead_code)]"
      out << "struct AxumDslMailMessage {"
      out << "    id: u64,"
      out << "    mailer: String,"
      out << "    email: String,"
      out << "    from: String,"
      out << "    to: String,"
      out << "    subject: String,"
      out << "    text: Option<String>,"
      out << "    html: Option<String>,"
      out << "    sent_at: i64,"
      out << "    transport: String,"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "const AXUM_DSL_MAIL_INBOX_LIMIT: usize = #{INBOX_LIMIT};"
      out << "#[allow(dead_code)]"
      out << "const AXUM_DSL_DEV_MAIL_INBOX: bool = #{dev_inbox_const};"
      out << "#[allow(dead_code)]"
      out << "static AXUM_DSL_MAIL_INBOX: ::std::sync::OnceLock<::std::sync::RwLock<::std::collections::VecDeque<AxumDslMailMessage>>> = ::std::sync::OnceLock::new();"
      out << "#[allow(dead_code)]"
      out << "static AXUM_DSL_MAIL_SEQ: ::std::sync::atomic::AtomicU64 = ::std::sync::atomic::AtomicU64::new(1);"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_inbox() -> &'static ::std::sync::RwLock<::std::collections::VecDeque<AxumDslMailMessage>> {"
      out << "    AXUM_DSL_MAIL_INBOX.get_or_init(|| ::std::sync::RwLock::new(::std::collections::VecDeque::new()))"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_dev_enabled() -> bool {"
      out << "    if AXUM_DSL_DEV_MAIL_INBOX {"
      out << "        return true;"
      out << "    }"
      out << '    let env_val = ::std::env::var("AXUM_ENV")'
      out << "        .ok()"
      out << "        .filter(|v| !v.trim().is_empty())"
      out << '        .or_else(|| ::std::env::var("RAILS_ENV").ok().filter(|v| !v.trim().is_empty()));'
      out << "    let lower = env_val.map(|v| v.trim().to_ascii_lowercase());"
      out << '    matches!(lower.as_deref(), Some("development" | "test"))'
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_html_escape(s: &str) -> String {"
      out << "    let mut out = String::with_capacity(s.len());"
      out << "    for c in s.chars() {"
      out << "        match c {"
      out << '            \'&\' => out.push_str("&amp;"),'
      out << '            \'<\' => out.push_str("&lt;"),'
      out << '            \'>\' => out.push_str("&gt;"),'
      out << '            \'"\' => out.push_str("&quot;"),'
      out << "            '\\'' => out.push_str(\"&#39;\"),"
      out << "            _ => out.push(c),"
      out << "        }"
      out << "    }"
      out << "    out"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_strip_crlf(s: &str) -> String {"
      out << "    s.chars().filter(|&c| c != '\\r' && c != '\\n' && c != '\\0').collect()"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "trait AxumDslMailOptString {"
      out << "    fn into_mail_opt(self) -> Option<String>;"
      out << "}"
      out << "impl AxumDslMailOptString for Option<String> {"
      out << "    fn into_mail_opt(self) -> Option<String> { self }"
      out << "}"
      out << "impl AxumDslMailOptString for String {"
      out << "    fn into_mail_opt(self) -> Option<String> { Some(self) }"
      out << "}"
      out << "impl AxumDslMailOptString for &str {"
      out << "    fn into_mail_opt(self) -> Option<String> { Some(self.to_string()) }"
      out << "}"
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_opt_string(v: impl AxumDslMailOptString) -> Option<String> {"
      out << "    v.into_mail_opt()"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_now_epoch() -> i64 {"
      out << "    ::std::time::SystemTime::now()"
      out << "        .duration_since(::std::time::UNIX_EPOCH)"
      out << "        .map(|d| d.as_secs() as i64)"
      out << "        .unwrap_or(0)"
      out << "}"
      out << ""
      out.concat(deliver_now_core_items)
      out << ""

      mailers.each do |mailer|
        out.concat(mailer_items(mailer, queued: queued))
      end

      out.concat(dev_handlers_items(mailers))
      out
    end

    def deliver_now_core_items
      [
        '#[allow(dead_code)]',
        'async fn axum_dsl_mail_deliver_now(mut msg: AxumDslMailMessage) -> Result<u64, AppError> {',
        '    msg.from = axum_dsl_mail_strip_crlf(&msg.from);',
        '    msg.to = axum_dsl_mail_strip_crlf(&msg.to);',
        '    msg.subject = axum_dsl_mail_strip_crlf(&msg.subject);',
        '    if msg.to.trim().is_empty() {',
        '        return Err(AppError::Runtime("mailer recipient `to` cannot be empty".to_string()));',
        '    }',
        '    let id = AXUM_DSL_MAIL_SEQ.fetch_add(1, ::std::sync::atomic::Ordering::Relaxed);',
        '    msg.id = id;',
        '    msg.sent_at = axum_dsl_mail_now_epoch();',
        '    let webhook_url = ::std::env::var("MAIL_WEBHOOK_URL").ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty());',
        '    let log_dir = ::std::env::var("MAIL_LOG_DIR").ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty());',
        '    if let Some(url) = webhook_url {',
        '        msg.transport = "webhook".to_string();',
        '        let payload = ::serde_json::to_string(&msg).map_err(|e| AppError::Runtime(format!("mail serialize error: {e}")))?;',
        '        let timeout = ::std::time::Duration::from_secs(10);',
        '        let client = ::reqwest::Client::builder()',
        '            .connect_timeout(timeout)',
        '            .timeout(timeout)',
        '            .build()',
        '            .map_err(|e| AppError::Runtime(format!("mail HTTP client error: {e}")))?;',
        '        let mut req = client.post(&url).header("Content-Type", "application/json").body(payload);',
        '        if let Some(api_key) = ::std::env::var("MAIL_API_KEY").ok().map(|v| axum_dsl_mail_strip_crlf(v.trim())).filter(|v| !v.is_empty()) {',
        '            req = req.header("Authorization", format!("Bearer {api_key}"));',
        '        }',
        '        let res = req.send().await.map_err(|e| AppError::Runtime(format!("mail webhook error: {e}")))?;',
        '        if !res.status().is_success() {',
        '            return Err(AppError::Runtime(format!("mail webhook HTTP {}", res.status().as_u16())));',
        '        }',
        '    } else if let Some(dir) = log_dir {',
        '        msg.transport = "file".to_string();',
        '        let payload = ::serde_json::to_string_pretty(&msg).map_err(|e| AppError::Runtime(format!("mail serialize error: {e}")))?;',
        '        ::std::fs::create_dir_all(&dir).map_err(|e| AppError::Runtime(format!("mail log dir error: {e}")))?;',
        '        let file_path = ::std::path::Path::new(&dir).join(format!("mail_{id}.json"));',
        '        ::std::fs::write(&file_path, payload).map_err(|e| AppError::Runtime(format!("mail log write error: {e}")))?;',
        '    } else {',
        '        msg.transport = "memory".to_string();',
        '    }',
        '    if axum_dsl_mail_dev_enabled() {',
        '        if let Ok(mut inbox) = axum_dsl_mail_inbox().write() {',
        '            while inbox.len() >= AXUM_DSL_MAIL_INBOX_LIMIT {',
        '                inbox.pop_front();',
        '            }',
        '            inbox.push_back(msg);',
        '        }',
        '    }',
        '    Ok(id)',
        '}'
      ]
    end

    def mailer_items(mailer, queued:)
      mname = mailer["name"]
      default_from = mailer["from"]
      out = []

      mailer["emails"].to_a.each do |email|
        ename = email["name"]
        args = email["args"].to_a
        params = rust_param_list(args)
        pass_args = args.map { |a| a["name"] }.join(", ")
        b_fn = build_fn_name(mname, ename)
        now_fn = deliver_now_fn_name(mname, ename)
        later_fn = deliver_later_fn_name(mname, ename)

        from_expr = email["from_expr"] && !email["from_expr"].to_s.strip.empty? ? "String::from(#{email['from_expr']})" : "#{rust_string(default_from)}.to_string()"
        to_expr = email["to_expr"] && !email["to_expr"].to_s.strip.empty? ? "String::from(#{email['to_expr']})" : "String::new()"
        subject_expr = email["subject_expr"] && !email["subject_expr"].to_s.strip.empty? ? "String::from(#{email['subject_expr']})" : "String::new()"
        text_raw = email["text_expr"].to_s.strip
        html_raw = email["html_expr"].to_s.strip
        text_expr = text_raw.empty? || text_raw == "None" ? "None" : "axum_dsl_mail_opt_string(#{text_raw})"
        html_expr = html_raw.empty? || html_raw == "None" ? "None" : "axum_dsl_mail_opt_string(#{html_raw})"

        out << "#[allow(dead_code, unused_variables)]"
        out << "fn #{b_fn}(#{params}) -> AxumDslMailMessage {"
        string_arg_bindings(args).each { |line| out << line }
        out << "    let __from_raw = #{from_expr};"
        out << "    let __to_raw = #{to_expr};"
        out << "    let __subject_raw = #{subject_expr};"
        out << "    AxumDslMailMessage {"
        out << "        id: 0,"
        out << "        mailer: #{rust_string(mname)}.to_string(),"
        out << "        email: #{rust_string(ename)}.to_string(),"
        out << "        from: axum_dsl_mail_strip_crlf(&__from_raw),"
        out << "        to: axum_dsl_mail_strip_crlf(&__to_raw),"
        out << "        subject: axum_dsl_mail_strip_crlf(&__subject_raw),"
        out << "        text: #{text_expr},"
        out << "        html: #{html_expr},"
        out << "        sent_at: 0,"
        out << '        transport: "memory".to_string(),'
        out << "    }"
        out << "}"
        out << ""

        out << "#[allow(dead_code, unused_variables)]"
        out << "async fn #{now_fn}(#{params}) -> Result<u64, AppError> {"
        out << "    let msg = #{b_fn}(#{pass_args});"
        out << "    axum_dsl_mail_deliver_now(msg).await"
        out << "}"
        out << ""

        out << "#[allow(dead_code, unused_variables)]"
        out << "async fn #{later_fn}(#{params}) -> Result<(), AppError> {"
        if queued
          string_arg_bindings(args).each { |line| out << line }
          enqueue_fn = synthetic_job_enqueue_fn_name(mname, ename)
          enqueue_args = pass_args.empty? ? "0_i64" : "#{pass_args}, 0_i64"
          out << "    #{enqueue_fn}(#{enqueue_args}).await.map(|_| ())"
        else
          out << "    let msg = #{b_fn}(#{pass_args});"
          out << "    ::tokio::spawn(async move {"
          out << "        if let Err(err) = axum_dsl_mail_deliver_now(msg).await {"
          out << '            eprintln!("mailer deliver_later error: {err}");'
          out << "        }"
          out << "    });"
          out << "    Ok(())"
        end
        out << "}"
        out << ""
      end

      out
    end

    def dev_handlers_items(mailers)
      out = []
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_wants_json(headers: &::axum::http::HeaderMap, query: &::std::collections::HashMap<String, String>) -> bool {"
      out << '    if query.get("format").map(|s| s.as_str()) == Some("json") {'
      out << "        return true;"
      out << "    }"
      out << "    headers"
      out << "        .get(::axum::http::header::ACCEPT)"
      out << "        .and_then(|v| v.to_str().ok())"
      out << '        .map(|s| s.contains("application/json"))'
      out << "        .unwrap_or(false)"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "fn axum_dsl_mail_render_detail_html(msg: &AxumDslMailMessage, title: &str, back_href: &str, back_label: &str) -> String {"
      out << "    let mut html = String::new();"
      out << '    html.push_str("<!doctype html><html><head><meta charset=\"utf-8\"><title>");'
      out << "    html.push_str(&axum_dsl_mail_html_escape(title));"
      out << '    html.push_str("</title><style>body{font-family:system-ui,sans-serif;max-width:960px;margin:24px auto;padding:0 16px}table{border-collapse:collapse;width:100%;margin:12px 0}th,td{border:1px solid #ddd;padding:8px;text-align:left}pre{background:#f6f6f6;padding:12px;overflow:auto}</style></head><body>");'
      out << '    html.push_str(&format!("<p><a href=\"{}\">{}</a></p>", axum_dsl_mail_html_escape(back_href), axum_dsl_mail_html_escape(back_label)));'
      out << '    html.push_str(&format!("<h1>{}</h1>", axum_dsl_mail_html_escape(title)));'
      out << '    html.push_str("<table><tbody>");'
      out << '    html.push_str(&format!("<tr><th>Mailer</th><td>{}#{}</td></tr>", axum_dsl_mail_html_escape(&msg.mailer), axum_dsl_mail_html_escape(&msg.email)));'
      out << '    html.push_str(&format!("<tr><th>From</th><td>{}</td></tr>", axum_dsl_mail_html_escape(&msg.from)));'
      out << '    html.push_str(&format!("<tr><th>To</th><td>{}</td></tr>", axum_dsl_mail_html_escape(&msg.to)));'
      out << '    html.push_str(&format!("<tr><th>Subject</th><td>{}</td></tr>", axum_dsl_mail_html_escape(&msg.subject)));'
      out << '    html.push_str(&format!("<tr><th>Transport</th><td>{}</td></tr>", axum_dsl_mail_html_escape(&msg.transport)));'
      out << '    html.push_str(&format!("<tr><th>Sent At</th><td>{}</td></tr>", msg.sent_at));'
      out << '    html.push_str("</tbody></table>");'
      out << "    if let Some(ref html_body) = msg.html {"
      out << '        html.push_str("<h2>HTML</h2>");'
      out << "        let escaped_srcdoc = axum_dsl_mail_html_escape(html_body);"
      out << '        html.push_str(&format!("<iframe sandbox=\"\" srcdoc=\"{escaped_srcdoc}\" style=\"width:100%;min-height:420px;border:1px solid #ccc;\"></iframe>"));'
      out << "    }"
      out << "    if let Some(ref text_body) = msg.text {"
      out << '        html.push_str("<h2>Text</h2><pre>");'
      out << "        html.push_str(&axum_dsl_mail_html_escape(text_body));"
      out << '        html.push_str("</pre>");'
      out << "    }"
      out << '    html.push_str("</body></html>");'
      out << "    html"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "async fn axum_dsl_rails_mails_index("
      out << "    headers: ::axum::http::HeaderMap,"
      out << "    ::axum::extract::Query(query): ::axum::extract::Query<::std::collections::HashMap<String, String>>,"
      out << ") -> ::axum::response::Response {"
      out << "    if !axum_dsl_mail_dev_enabled() {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND);"
      out << "    }"
      out << "    let items: Vec<AxumDslMailMessage> = axum_dsl_mail_inbox()"
      out << "        .read()"
      out << "        .map(|g| g.iter().rev().cloned().collect())"
      out << "        .unwrap_or_default();"
      out << "    if axum_dsl_mail_wants_json(&headers, &query) {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::Json(items));"
      out << "    }"
      out << "    let mut html = String::new();"
      out << '    html.push_str("<!doctype html><html><head><meta charset=\"utf-8\"><title>Dev Mail Inbox</title><style>body{font-family:system-ui,sans-serif;max-width:960px;margin:24px auto;padding:0 16px}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ddd;padding:8px;text-align:left}</style></head><body>");'
      out << '    html.push_str("<h1>Dev Mail Inbox</h1><p><a href=\"/rails/mailers\">Mailer Previews</a> | <a href=\"/rails/mails?format=json\">JSON</a></p>");'
      out << "    if items.is_empty() {"
      out << '        html.push_str("<p>No messages sent yet.</p>");'
      out << "    } else {"
      out << '        html.push_str("<table><thead><tr><th>ID</th><th>Mailer</th><th>To</th><th>Subject</th><th>Transport</th></tr></thead><tbody>");'
      out << "        for m in &items {"
      out << '            html.push_str(&format!('
      out << '                "<tr><td><a href=\"/rails/mails/{}\">#{}</a></td><td>{}#{}</td><td>{}</td><td><a href=\"/rails/mails/{}\">{}</a></td><td>{}</td></tr>",'
      out << "                m.id,"
      out << "                m.id,"
      out << "                axum_dsl_mail_html_escape(&m.mailer),"
      out << "                axum_dsl_mail_html_escape(&m.email),"
      out << "                axum_dsl_mail_html_escape(&m.to),"
      out << "                m.id,"
      out << "                axum_dsl_mail_html_escape(&m.subject),"
      out << "                axum_dsl_mail_html_escape(&m.transport),"
      out << "            ));"
      out << "        }"
      out << '        html.push_str("</tbody></table>");'
      out << "    }"
      out << '    html.push_str("</body></html>");'
      out << "    ::axum::response::IntoResponse::into_response(::axum::response::Html(html))"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "async fn axum_dsl_rails_mails_show("
      out << "    ::axum::extract::Path(id): ::axum::extract::Path<u64>,"
      out << "    headers: ::axum::http::HeaderMap,"
      out << "    ::axum::extract::Query(query): ::axum::extract::Query<::std::collections::HashMap<String, String>>,"
      out << ") -> ::axum::response::Response {"
      out << "    if !axum_dsl_mail_dev_enabled() {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND);"
      out << "    }"
      out << "    let found = axum_dsl_mail_inbox()"
      out << "        .read()"
      out << "        .ok()"
      out << "        .and_then(|g| g.iter().find(|m| m.id == id).cloned());"
      out << "    let Some(msg) = found else {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND);"
      out << "    };"
      out << "    if axum_dsl_mail_wants_json(&headers, &query) {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::Json(msg));"
      out << "    }"
      out << '    let title = format!("Mail #{}: {}", msg.id, msg.subject);'
      out << '    let html = axum_dsl_mail_render_detail_html(&msg, &title, "/rails/mails", "Back to Inbox");'
      out << "    ::axum::response::IntoResponse::into_response(::axum::response::Html(html))"
      out << "}"
      out << ""
      out << "#[allow(dead_code)]"
      out << "async fn axum_dsl_rails_mailers_index() -> ::axum::response::Response {"
      out << "    if !axum_dsl_mail_dev_enabled() {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND);"
      out << "    }"
      out << "    let mut html = String::new();"
      out << '    html.push_str("<!doctype html><html><head><meta charset=\"utf-8\"><title>Mailer Previews</title><style>body{font-family:system-ui,sans-serif;max-width:960px;margin:24px auto;padding:0 16px}</style></head><body>");'
      out << '    html.push_str("<h1>Mailer Previews</h1><p><a href=\"/rails/mails\">Dev Mail Inbox</a></p>");'
      mailers.each do |m|
        mname = m["name"]
        mslug = underscore(mname)
        out << "    html.push_str(#{rust_string("<h2>#{html_escape_ruby(mname)}</h2><ul>")});"
        m["emails"].to_a.each do |e|
          ename = e["name"]
          href = "/rails/mailers/#{mslug}/#{ename}"
          out << "    html.push_str(#{rust_string("<li><a href=\"#{href}\">#{html_escape_ruby(ename)}</a></li>")});"
        end
        out << '    html.push_str("</ul>");'
      end
      out << '    html.push_str("</body></html>");'
      out << "    ::axum::response::IntoResponse::into_response(::axum::response::Html(html))"
      out << "}"
      out << ""
      out << "#[allow(dead_code, unused_variables)]"
      out << "async fn axum_dsl_rails_mailers_preview("
      out << "    ::axum::extract::Path((mailer_slug, email_slug)): ::axum::extract::Path<(String, String)>,"
      out << "    ::axum::extract::Query(params): ::axum::extract::Query<::std::collections::HashMap<String, String>>,"
      out << ") -> ::axum::response::Response {"
      out << "    if !axum_dsl_mail_dev_enabled() {"
      out << "        return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND);"
      out << "    }"
      out << "    let msg = match (mailer_slug.as_str(), email_slug.as_str()) {"
      mailers.each do |m|
        mname = m["name"]
        mslug = underscore(mname)
        m["emails"].to_a.each do |e|
          ename = e["name"]
          b_fn = build_fn_name(mname, ename)
          call_args = e["args"].to_a.map { |a| preview_arg_expr(a) }.join(", ")
          out << "        (#{rust_string(mslug)}, #{rust_string(ename)}) => #{b_fn}(#{call_args}),"
        end
      end
      out << "        _ => return ::axum::response::IntoResponse::into_response(::axum::http::StatusCode::NOT_FOUND),"
      out << "    };"
      out << '    let title = format!("Preview: {}#{}", msg.mailer, msg.email);'
      out << '    let html = axum_dsl_mail_render_detail_html(&msg, &title, "/rails/mailers", "All Mailers");'
      out << "    ::axum::response::IntoResponse::into_response(::axum::response::Html(html))"
      out << "}"
      out << ""
      out
    end

    def rust_param_list(args)
      args.map do |arg|
        aname = arg["name"]
        case arg["type"].to_s
        when "string" then "#{aname}: impl Into<String>"
        when "i64"    then "#{aname}: i64"
        when "f64"    then "#{aname}: f64"
        when "bool"   then "#{aname}: bool"
        else raise ArgumentError, "unsupported mailer arg type #{arg['type'].inspect}"
        end
      end.join(", ")
    end

    def string_arg_bindings(args)
      args.select { |a| a["type"].to_s == "string" }.map do |a|
        "    let #{a['name']}: String = #{a['name']}.into();"
      end
    end

    def preview_arg_expr(arg)
      aname = arg["name"]
      key_lit = rust_string(aname)
      case arg["type"].to_s
      when "string"
        default_val = aname == "to" ? "preview@example.com" : "example"
        "params.get(#{key_lit}).cloned().unwrap_or_else(|| #{rust_string(default_val)}.to_string())"
      when "i64"
        "params.get(#{key_lit}).and_then(|v| v.parse::<i64>().ok()).unwrap_or(1_i64)"
      when "f64"
        "params.get(#{key_lit}).and_then(|v| v.parse::<f64>().ok()).unwrap_or(1.0_f64)"
      when "bool"
        'params.get(' + key_lit + ').map(|v| matches!(v.to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on")).unwrap_or(true)'
      else
        raise ArgumentError, "unsupported mailer arg type #{arg['type'].inspect}"
      end
    end

    def rust_string(str)
      escaped = str.to_s
                   .gsub("\\") { '\\\\' }
                   .gsub('"') { '\\"' }
                   .gsub("\n") { '\\n' }
                   .gsub("\r") { '\\r' }
                   .gsub("\t") { '\\t' }
                   .gsub("\0") { '\\0' }
      "\"#{escaped}\""
    end

    def html_escape_ruby(str)
      str.to_s
         .gsub("&", "&amp;")
         .gsub("<", "&lt;")
         .gsub(">", "&gt;")
         .gsub('"', "&quot;")
         .gsub("'", "&#39;")
    end
  end
end
