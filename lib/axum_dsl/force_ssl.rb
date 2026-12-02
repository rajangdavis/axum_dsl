# frozen_string_literal: true

module AxumDsl
  # `use_layer :force_ssl` (docs/sessions.md): Rails `config.force_ssl` / ActionDispatch::SSL parity.
  #
  # Detects HTTPS via `X-Forwarded-Proto: https` (first comma-separated proxy hop), `X-Forwarded-Ssl: on`,
  # or an `https` request URI scheme:
  # - On plain HTTP requests (unless exempted by `except_paths:` or disabled at runtime via `FORCE_SSL=0`/`false`),
  #   redirects GET/HEAD with `301 Moved Permanently` and non-GET/HEAD writes with `308 Permanent Redirect`
  #   to `https://<Host><path_and_query>`. Refuses missing or unsafe Host headers with 400.
  # - On HTTPS responses, attaches `Strict-Transport-Security` (default `max-age=63072000; includeSubDomains`,
  #   2 years, configurable via `hsts_max_age:`, `subdomains:`, `preload:`).
  # - Defaults `except_paths: ["/up"]` so container healthchecks over plain HTTP always succeed.
  #
  # Zero extra crates: std + axum only.
  module ForceSsl
    DEFAULT_HSTS_MAX_AGE = 63_072_000 # 2 years in seconds
    DEFAULT_SUBDOMAINS = true
    DEFAULT_PRELOAD = false
    DEFAULT_EXCEPT_PATHS = ["/up"].freeze
    DEFAULT_ENABLED_ENV = "FORCE_SSL"
    KEYS = %w[hsts_max_age subdomains preload except_paths enabled_env].freeze

    module_function

    def used?(ir) = ir["layers"].to_a.any? { |l| l["name"] == "force_ssl" }

    def entry(ir) = ir["layers"].to_a.find { |l| l["name"] == "force_ssl" }

    def layer_expr = "::axum::middleware::from_fn(axum_dsl_force_ssl)"

    def layer_line(ir) = used?(ir) ? ".layer(#{layer_expr})" : nil

    # Computes the Strict-Transport-Security header value from a layer IR entry, or nil when HSTS is disabled
    # (`hsts_max_age: false`).
    def hsts_header_value(e)
      return nil if e["hsts_max_age"] == false

      max_age = e.key?("hsts_max_age") && !e["hsts_max_age"].nil? ? e["hsts_max_age"].to_i : DEFAULT_HSTS_MAX_AGE
      subdomains = e.key?("subdomains") ? e["subdomains"] : DEFAULT_SUBDOMAINS
      preload = e.key?("preload") ? e["preload"] : DEFAULT_PRELOAD
      parts = ["max-age=#{max_age}"]
      parts << "includeSubDomains" if subdomains
      parts << "preload" if preload
      parts.join("; ")
    end

    def except_paths(e)
      e.key?("except_paths") ? e["except_paths"].to_a : DEFAULT_EXCEPT_PATHS
    end

    def enabled_env(e)
      e["enabled_env"] || DEFAULT_ENABLED_ENV
    end

    def runtime_lines(ir)
      e = entry(ir)
      return [] unless e

      s = ->(text) { AxumDsl.rstr(text) }
      env_name = enabled_env(e)
      except = except_paths(e)
      hsts = hsts_header_value(e)

      out = [
        "// use_layer :force_ssl (HTTPS redirect + HSTS): written by the compiler",
        "const AXUM_DSL_FORCE_SSL_ENV: &str = #{s.(env_name)};",
        "const AXUM_DSL_FORCE_SSL_EXCEPT: &[&str] = &[#{except.map { |p| s.(p) }.join(', ')}];"
      ]
      out << "const AXUM_DSL_FORCE_SSL_HSTS: &str = #{s.(hsts)};" if hsts
      out << ""
      out.concat([
        'fn axum_dsl_force_ssl_env_enabled(raw: Option<&str>) -> bool {',
        '    match raw.map(str::trim) {',
        '        Some(v) if v.eq_ignore_ascii_case("0") || v.eq_ignore_ascii_case("false") || v.eq_ignore_ascii_case("no") || v.eq_ignore_ascii_case("off") => false,',
        '        _ => true,',
        '    }',
        '}',
        '',
        'fn axum_dsl_force_ssl_enabled() -> bool {',
        '    static ENABLED: ::std::sync::OnceLock<bool> = ::std::sync::OnceLock::new();',
        '    *ENABLED.get_or_init(|| axum_dsl_force_ssl_env_enabled(::std::env::var(AXUM_DSL_FORCE_SSL_ENV).ok().as_deref()))',
        '}',
        '',
        'fn axum_dsl_force_ssl_exempt(path: &str) -> bool {',
        '    AXUM_DSL_FORCE_SSL_EXCEPT.iter().any(|prefix| {',
        '        path == *prefix || path.strip_prefix(*prefix).is_some_and(|rest| rest.starts_with(\'/\'))',
        '    })',
        '}',
        '',
        'fn axum_dsl_force_ssl_is_https(request: &::axum::extract::Request) -> bool {',
        '    if request.uri().scheme_str().is_some_and(|s| s.eq_ignore_ascii_case("https")) {',
        '        return true;',
        '    }',
        '    if let Some(proto) = request.headers().get("x-forwarded-proto").and_then(|v| v.to_str().ok()) {',
        '        if proto.split(\',\').next().is_some_and(|hop| hop.trim().eq_ignore_ascii_case("https")) {',
        '            return true;',
        '        }',
        '    }',
        '    if let Some(ssl) = request.headers().get("x-forwarded-ssl").and_then(|v| v.to_str().ok()) {',
        '        if ssl.trim().eq_ignore_ascii_case("on") {',
        '            return true;',
        '        }',
        '    }',
        '    false',
        '}',
        '',
        'fn axum_dsl_force_ssl_valid_host(host: &str) -> bool {',
        '    !host.is_empty()',
        '        && !host.bytes().any(|b| b <= 0x20 || b >= 0x7f || b == b\'/\' || b == b\'\\\\\' || b == b\'@\' || b == b\'?\' || b == b\'#\')',
        '}',
        '',
        'fn axum_dsl_force_ssl_host(headers: &::axum::http::HeaderMap, uri: &::axum::http::Uri) -> Option<String> {',
        '    let raw = headers',
        '        .get("x-forwarded-host")',
        '        .and_then(|v| v.to_str().ok())',
        '        .and_then(|v| v.split(\',\').next())',
        '        .map(str::trim)',
        '        .filter(|v| !v.is_empty())',
        '        .or_else(|| headers.get(::axum::http::header::HOST).and_then(|v| v.to_str().ok()).map(str::trim))',
        '        .or_else(|| uri.authority().map(|a| a.as_str()));',
        '    let host = raw?;',
        '    if axum_dsl_force_ssl_valid_host(host) {',
        '        Some(host.to_string())',
        '    } else {',
        '        None',
        '    }',
        '}',
        '',
        'fn axum_dsl_force_ssl_redirect_status(method: &::axum::http::Method) -> ::axum::http::StatusCode {',
        '    if matches!(*method, ::axum::http::Method::GET | ::axum::http::Method::HEAD) {',
        '        ::axum::http::StatusCode::MOVED_PERMANENTLY',
        '    } else {',
        '        ::axum::http::StatusCode::PERMANENT_REDIRECT',
        '    }',
        '}',
        '',
        'fn axum_dsl_force_ssl_redirect_url(host: &str, path_and_query: &str) -> String {',
        '    if path_and_query.starts_with(\'/\') {',
        '        format!("https://{host}{path_and_query}")',
        '    } else {',
        '        format!("https://{host}/{path_and_query}")',
        '    }',
        '}',
        '',
        'async fn axum_dsl_force_ssl(request: ::axum::extract::Request, next: ::axum::middleware::Next) -> ::axum::response::Response {',
        '    if !axum_dsl_force_ssl_enabled() || axum_dsl_force_ssl_exempt(request.uri().path()) {',
        '        return next.run(request).await;',
        '    }',
        '    if axum_dsl_force_ssl_is_https(&request) {',
        *(if hsts
            [
              '        let mut response = next.run(request).await;',
              '        response.headers_mut().insert(',
              '            ::axum::http::header::STRICT_TRANSPORT_SECURITY,',
              '            ::axum::http::HeaderValue::from_static(AXUM_DSL_FORCE_SSL_HSTS),',
              '        );',
              '        return response;'
            ]
          else
            [
              '        return next.run(request).await;'
            ]
          end),
        '    }',
        '    let Some(host) = axum_dsl_force_ssl_host(request.headers(), request.uri()) else {',
        '        let mut bad = ::axum::response::IntoResponse::into_response("missing or invalid Host header");',
        '        *bad.status_mut() = ::axum::http::StatusCode::BAD_REQUEST;',
        '        return bad;',
        '    };',
        '    let pq = request.uri().path_and_query().map(|pq| pq.as_str()).unwrap_or("/");',
        '    let location = axum_dsl_force_ssl_redirect_url(&host, pq);',
        '    let Ok(header_val) = ::axum::http::HeaderValue::from_str(&location) else {',
        '        let mut bad = ::axum::response::IntoResponse::into_response("invalid redirect target");',
        '        *bad.status_mut() = ::axum::http::StatusCode::BAD_REQUEST;',
        '        return bad;',
        '    };',
        '    let mut response = ::axum::response::Response::new(::axum::body::Body::empty());',
        '    *response.status_mut() = axum_dsl_force_ssl_redirect_status(request.method());',
        '    response.headers_mut().insert(::axum::http::header::LOCATION, header_val);',
        '    response',
        '}',
        ''
      ])
      out
    end

    alias items runtime_lines
  end
end
