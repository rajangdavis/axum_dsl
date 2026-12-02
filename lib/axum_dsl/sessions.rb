# frozen_string_literal: true

module AxumDsl
  # The compiler's own runtime for sessions (docs/sessions.md) beyond cookies (cookies.rb): random_token, request_ip,
  # user_agent, the built-in Bcrypt, the `current` values and the :fetch_metadata layer. Every piece is Rust written
  # here, emitted only when a body or a `use_layer` uses it, so a service that does not use a piece has none of it
  # (and no unused item for rustc to warn about). The emitter reaches this through `deps`, `items`, `currents_lines`
  # and `current_fn`.
  module Sessions
    # The base58 alphabet Rails' has_secure_token draws from (no 0, O, I or l), 24 characters from the system's
    # random source: rand's thread generator is a ChaCha generator seeded from the operating system.
    RANDOM_TOKEN = <<~'RS'
      fn axum_dsl_random_token() -> String {
          use ::rand::Rng;
          const ALPHABET: &[u8] = b"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
          let mut rng = ::rand::rng();
          (0..24)
              .map(|_| char::from(ALPHABET.get(rng.random_range(0..ALPHABET.len())).copied().unwrap_or(b'1')))
              .collect()
      }
    RS

    # request_ip: the peer's address; with `use_layer :trace, forwarded: true` or `set :trust_forwarded_for, true`
    # the first X-Forwarded-For entry first. Rails' ActionDispatch::RemoteIp trusts the header from a private or
    # loopback proxy, so request.remote_ip is the visitor's address rather than the proxy's.
    REQUEST_IP_FORWARDED = <<~'RS'
      fn axum_dsl_request_ip(headers: &::axum::http::HeaderMap, peer: Option<::std::net::SocketAddr>) -> String {
          let forwarded = headers
              .get("x-forwarded-for")
              .and_then(|value| value.to_str().ok())
              .and_then(|value| value.split(',').next())
              .map(|entry| entry.trim().to_string())
              .filter(|entry| !entry.is_empty());
          forwarded
              .or_else(|| peer.map(|addr| addr.ip().to_string()))
              .unwrap_or_default()
      }
    RS

    REQUEST_IP_PEER = <<~'RS'
      fn axum_dsl_request_ip(_headers: &::axum::http::HeaderMap, peer: Option<::std::net::SocketAddr>) -> String {
          peer.map(|addr| addr.ip().to_string()).unwrap_or_default()
      }
    RS

    USER_AGENT = <<~'RS'
      fn axum_dsl_user_agent(headers: &::axum::http::HeaderMap) -> String {
          headers
              .get(::axum::http::header::USER_AGENT)
              .and_then(|value| value.to_str().ok())
              .unwrap_or_default()
              .to_string()
      }
    RS

    # rate_limited?: Rails' rate_limit (ActionController::RateLimiting) on a memory cache: `increment(key, 1,
    # expires_in: within)` keeps the first request's expiry, and past `to` the callback rejects.
    RATE_LIMITED = <<~'RS'
      static AXUM_DSL_RATE_LIMITED: ::std::sync::OnceLock<::std::sync::Mutex<::std::collections::HashMap<(String, String), (u64, u64)>>> =
          ::std::sync::OnceLock::new();

      fn axum_dsl_rate_limited(name: &str, client: String, to: u64, within: u64) -> bool {
          let now = ::std::time::SystemTime::now()
              .duration_since(::std::time::UNIX_EPOCH)
              .map(|elapsed| elapsed.as_secs())
              .unwrap_or(0);
          let cells = AXUM_DSL_RATE_LIMITED.get_or_init(|| ::std::sync::Mutex::new(::std::collections::HashMap::new()));
          let mut counts = match cells.lock() {
              Ok(guard) => guard,
              Err(poisoned) => poisoned.into_inner(),
          };
          counts.retain(|_, entry| entry.0 > now);
          let entry = counts.entry((name.to_owned(), client)).or_insert((now.saturating_add(within), 0));
          entry.1 = entry.1.saturating_add(1);
          entry.1 > to
      }
    RS

    REQUEST_REFERRER = <<~'RS'
      fn axum_dsl_request_referrer(headers: &::axum::http::HeaderMap) -> String {
          headers
              .get(::axum::http::header::REFERER)
              .and_then(|value| value.to_str().ok())
              .unwrap_or_default()
              .to_string()
      }
    RS

    TURBO_FRAME_REQUEST = <<~'RS'
      fn axum_dsl_turbo_frame_request(headers: &::axum::http::HeaderMap) -> bool {
          headers
              .get("turbo-frame")
              .and_then(|value| value.to_str().ok())
              .map_or(false, |value| !value.trim().is_empty())
      }
    RS

    TURBO_STREAM_REQUEST = <<~'RS'
      fn axum_dsl_turbo_stream_request(headers: &::axum::http::HeaderMap) -> bool {
          headers
              .get_all(::axum::http::header::ACCEPT)
              .iter()
              .filter_map(|value| value.to_str().ok())
              .flat_map(|value| value.split(','))
              .any(|entry| entry.split(';').next().map_or(false, |media| media.trim().eq_ignore_ascii_case("text/vnd.turbo-stream.html")))
      }
    RS

    # respond_to: the index into `offered` (the formats a respond_to names, in order) that answers this request, or
    # None for a 406. The `format=` query (what :format_extension sets from a path extension) wins, as Rails'
    # request.format; else the Accept entries by quality (ties in the order sent, q=0 refused), the first that names an
    # offered format. No Accept, or `*/*`, takes the first branch. A format nothing names is the `any` branch.
    RESPOND_FORMAT = <<~'RS'
      fn axum_dsl_respond_format(headers: &::axum::http::HeaderMap, query: &str, offered: &[&str]) -> Option<usize> {
          let any = offered.iter().position(|name| *name == "any");
          if let Some(named) = query.split('&').find_map(|pair| pair.strip_prefix("format=")) {
              return offered.iter().position(|name| *name == named).or(any);
          }
          let mut entries: Vec<(f32, String)> = Vec::new();
          for value in headers.get_all(::axum::http::header::ACCEPT).iter().filter_map(|value| value.to_str().ok()) {
              for entry in value.split(',') {
                  let mut parts = entry.split(';');
                  let media = parts.next().unwrap_or("").trim().to_ascii_lowercase();
                  let quality = parts.find_map(|part| part.trim().strip_prefix("q=")).and_then(|q| q.trim().parse::<f32>().ok()).unwrap_or(1.0);
                  if !media.is_empty() && quality > 0.0 {
                      entries.push((quality, media));
                  }
              }
          }
          if entries.is_empty() {
              return Some(0);
          }
          entries.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(::std::cmp::Ordering::Equal));
          for (_, media) in &entries {
              let name = match media.as_str() {
                  "*/*" => return Some(0),
                  "text/html" => "html",
                  "application/json" => "json",
                  "text/vnd.turbo-stream.html" => "turbo_stream",
                  _ => continue,
              };
              if let Some(index) = offered.iter().position(|offered_name| *offered_name == name) {
                  return Some(index);
              }
          }
          any
      }
    RS

    # request_base_url: Rails' request.base_url, the scheme and host the client asked for: the Host header and http,
    # or no host at all (an empty string). With `use_layer :trace, forwarded: true` the last X-Forwarded-Host entry
    # comes first and the first X-Forwarded-Proto entry may make the scheme https; `set :trust_forwarded_for` does
    # not widen this trust, which would let a client choose the host.
    REQUEST_BASE_URL_PLAIN = <<~'RS'
      fn axum_dsl_request_base_url(headers: &::axum::http::HeaderMap) -> String {
          match headers.get("host").and_then(|value| value.to_str().ok()).map(|entry| entry.trim()).filter(|entry| !entry.is_empty()) {
              Some(host) => format!("http://{}", host),
              None => String::new(),
          }
      }
    RS

    REQUEST_BASE_URL_FORWARDED = <<~'RS'
      fn axum_dsl_request_base_url(headers: &::axum::http::HeaderMap) -> String {
          let header = |name: &str| headers.get(name).and_then(|value| value.to_str().ok());
          let host = header("x-forwarded-host")
              .and_then(|value| value.split(',').last())
              .map(|entry| entry.trim())
              .filter(|entry| !entry.is_empty())
              .or_else(|| header("host").map(|entry| entry.trim()).filter(|entry| !entry.is_empty()));
          let Some(host) = host else { return String::new() };
          let https = header("x-forwarded-proto")
              .and_then(|value| value.split(',').next())
              .is_some_and(|entry| entry.trim().eq_ignore_ascii_case("https"));
          format!("{}://{}", if https { "https" } else { "http" }, host)
      }
    RS

    # bcrypt is CPU-heavy (cost 12 is Rails' default), so both run on tokio's blocking pool. A digest that does not
    # parse, or a task that failed, verifies as false: Bcrypt.verify never raises.
    BCRYPT_VERIFY = <<~'RS'
      async fn axum_dsl_bcrypt_verify(plain: String, digest: String) -> bool {
          ::tokio::task::spawn_blocking(move || ::bcrypt::verify(plain, &digest).unwrap_or(false))
              .await
              .unwrap_or(false)
      }
    RS

    BCRYPT_HASH = <<~'RS'
      async fn axum_dsl_bcrypt_hash(plain: String) -> Result<String, String> {
          ::tokio::task::spawn_blocking(move || ::bcrypt::hash(plain, 12).map_err(|e| format!("error: Bcrypt.hash failed: {e}")))
              .await
              .map_err(|e| format!("error: Bcrypt.hash failed: {e}"))?
      }
    RS

    # has_secure_password inside a `transaction`: the digest is made on the writer thread, in the closure (a sync twin of axum_dsl_bcrypt_hash;
    # the writer is held for the hash, so a caller with a choice hashes before it opens the transaction). A blank password is Rails'
    # RecordInvalid when the model validates (AppError::from_sqlite reads the message), else it is "" (a digest that never verifies).
    BCRYPT_DIGEST = <<~'RS'
      fn axum_dsl_bcrypt_digest(plain: &str, blank: Option<&str>) -> rusqlite::Result<String> {
          if plain.is_empty() {
              return match blank {
                  Some(message) => Err(rusqlite::Error::InvalidParameterName(message.to_string())),
                  None => Ok(String::new()),
              };
          }
          ::bcrypt::hash(plain, 12).map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))
      }
    RS

    BCRYPT_DIGEST_MYSQL = <<~'RS'
      fn axum_dsl_bcrypt_digest(plain: &str, blank: Option<&str>) -> Result<String, AppError> {
          if plain.is_empty() {
              return match blank {
                  Some(message) => Err(AppError::RecordInvalid(message.to_string())),
                  None => Ok(String::new()),
              };
          }
          ::bcrypt::hash(plain, 12).map_err(|e| AppError::Other(format!("error: Bcrypt.hash failed: {e}")))
      }
    RS

    # use_layer :fetch_metadata: a write (anything but GET, HEAD and OPTIONS) from a browser that says it comes from
    # another site is refused. A request without Sec-Fetch-Site (curl, a server) passes.
    FETCH_METADATA = <<~'RS'
      async fn axum_dsl_fetch_metadata(request: ::axum::extract::Request, next: ::axum::middleware::Next) -> ::axum::response::Response {
          let method = request.method();
          let reads = *method == ::axum::http::Method::GET || *method == ::axum::http::Method::HEAD || *method == ::axum::http::Method::OPTIONS;
          let cross_site = matches!(
              request.headers().get("sec-fetch-site"),
              Some(site) if site.as_bytes() != b"same-origin" && site.as_bytes() != b"none"
          );
          if !reads && cross_site {
              let mut refused = ::axum::response::IntoResponse::into_response("cross-site request refused");
              *refused.status_mut() = ::axum::http::StatusCode::FORBIDDEN;
              return refused;
          }
          next.run(request).await
      }
    RS

    # The safe read a route makes of a `current` that a named `before` filter establishes (`required:`). The
    # filter should have stopped a request whose value is nil, so None here is a broken contract: answered as a
    # 500 through the body's error path, never an `unwrap` that could panic.
    REQUIRED_CURRENT = <<~'RS'
      fn axum_dsl_require_current<T>(value: Option<T>, name: &str) -> Result<T, AppError> {
          value.ok_or_else(|| AppError::Other(format!("error: required current `{name}` is nil; the `before` filter that establishes it did not stop the request")))
      }
    RS

    # A route pattern (`/rooms/{id}`) against the concrete path of a request, for a named filter's `skip:` list:
    # a `{name}` segment matches a non-empty segment, a `{*name}` tail matches the rest, a literal is equal, and a
    # segment with text around its capture (`@{id}`, `{id}.json`) matches a part that has that prefix and suffix
    # and something between them. (Without that, a cached `@{id}` route never found its ticket: a 500.) The
    # compiler refuses a skip that could also match a route which does not skip it (Reader#check_filter_skips).
    SKIP_MATCH = <<~'RS'
      #[inline]
      fn axum_dsl_skip_match(pattern: &str, path: &str) -> bool {
          if !pattern.contains('{') {
              return pattern == path;
          }
          let mut expected = pattern.split('/');
          let mut actual = path.split('/');
          loop {
              match (expected.next(), actual.next()) {
                  (None, None) => return true,
                  (Some(segment), Some(part)) => {
                      if segment.starts_with("{*") {
                          return true;
                      }
                      if let (Some(open), Some(close)) = (segment.find('{'), segment.rfind('}')) {
                          let (prefix, suffix) = (&segment[..open], &segment[close + 1..]);
                          if part.len() <= prefix.len() + suffix.len() || !part.starts_with(prefix) || !part.ends_with(suffix) {
                              return false;
                          }
                      } else if segment != part {
                          return false;
                      }
                  }
                  _ => return false,
              }
          }
      }
    RS

    # The layer that gives each request its own set of `current` cells. It is the outermost of the filters, so a
    # filter and the route that follows it read the same cells.
    CURRENT_SCOPE = <<~'RS'
      async fn axum_dsl_current_scope(mut request: ::axum::extract::Request, next: ::axum::middleware::Next) -> ::axum::response::Response {
          request.extensions_mut().insert(::std::sync::Arc::new(AxumDslCurrents::default()));
          next.run(request).await
      }
    RS

    # The Rust type of a current's value, from the shape the reader resolved.
    SCALAR_RUST = { "i64" => "i64", "string" => "String", "f64" => "f64", "bool" => "bool" }.freeze

    module_function

    def builtin?(ir, name) = ir["builtins"].to_a.include?(name)

    def currents?(ir) = !ir["currents"].to_a.empty?

    def forwarded?(ir) = ir["layers"].to_a.any? { |l| l["name"] == "trace" && l["forwarded"] }

    # request_ip reads X-Forwarded-For under the trace layer's trust or `set :trust_forwarded_for, true`, the service
    # option that trusts the header without turning logging on or trusting X-Forwarded-Host/Proto (which stay the
    # trace layer's alone, as ActionDispatch::RemoteIp only makes request.remote_ip the visitor's address).
    def request_ip_forwarded?(ir) = forwarded?(ir) || ir["trust_forwarded_for"] == true

    # The Cargo.toml dependency lines, each led by a newline: rand for random_token, bcrypt for Bcrypt.
    def deps(ir)
      out = []
      out << "\nrand = \"0.9\"" if builtin?(ir, "random_token")
      out << "\nbcrypt = \"0.17\"" if builtin?(ir, "bcrypt_verify") || builtin?(ir, "bcrypt_hash") || builtin?(ir, "bcrypt_digest")
      out.join
    end

    # The tokio features beyond the crate's own: `sync` for the OnceCell a `current` is held in.
    def tokio_features(ir) = currents?(ir) ? ", \"sync\"" : ""

    def lines(text) = text.lines.map(&:chomp)

    # The runtime functions the file's builtins and layers need, each followed by a blank line.
    def items(ir, include_bcrypt_digest: true)
      out = []
      add = ->(text) { out.concat(lines(text)) << "" }
      add.call(RANDOM_TOKEN) if builtin?(ir, "random_token")
      add.call(request_ip_forwarded?(ir) ? REQUEST_IP_FORWARDED : REQUEST_IP_PEER) if builtin?(ir, "request_ip")
      add.call(forwarded?(ir) ? REQUEST_BASE_URL_FORWARDED : REQUEST_BASE_URL_PLAIN) if builtin?(ir, "request_base_url")
      add.call(USER_AGENT) if builtin?(ir, "user_agent")
      add.call(REQUEST_REFERRER) if builtin?(ir, "request_referrer")
      add.call(RATE_LIMITED) if builtin?(ir, "rate_limited?")
      add.call(TURBO_FRAME_REQUEST) if builtin?(ir, "turbo_frame_request?")
      add.call(TURBO_STREAM_REQUEST) if builtin?(ir, "turbo_stream_request?")
      add.call(RESPOND_FORMAT) if builtin?(ir, "respond_to")
      add.call(BCRYPT_VERIFY) if builtin?(ir, "bcrypt_verify")
      add.call(BCRYPT_HASH) if builtin?(ir, "bcrypt_hash")
      add.call(bcrypt_digest_source(ir)) if include_bcrypt_digest && builtin?(ir, "bcrypt_digest")
      add.call(FETCH_METADATA) if ir["layers"].to_a.any? { |l| l["name"] == "fetch_metadata" }
      add.call(REQUIRED_CURRENT) if ir["required_current"]
      add.call(SKIP_MATCH) if ir["filter_skips"]
      out.empty? ? out : ["// sessions runtime (random_token, request_ip, request_base_url, user_agent, Bcrypt, the current and filter helpers): written by the compiler", *out]
    end

    def bcrypt_digest_source(ir)
      ir.dig("database", "adapter") == "mysql" ? BCRYPT_DIGEST_MYSQL : BCRYPT_DIGEST
    end

    # Sync bcrypt helper (emitted in crates/db in workspace mode so runtime stays DB-free).
    def bcrypt_digest_items(ir)
      builtin?(ir, "bcrypt_digest") ? [*lines(bcrypt_digest_source(ir)), ""] : []
    end

    def current_rust(c)
      case c["shape"]
      when "list" then "Vec<#{c['record']}>"
      when "one" then c["missing"] ? c["record"] : "Option<#{c['record']}>"
      else c["nilable"] ? "Option<#{SCALAR_RUST.fetch(c['type'])}>" : SCALAR_RUST.fetch(c["type"])
      end
    end

    NON_COOKIE_HEADER_FNS = %w[
      axum_dsl_user_agent axum_dsl_request_base_url axum_dsl_request_referrer
      axum_dsl_turbo_frame_request axum_dsl_turbo_stream_request
      axum_dsl_respond_format axum_dsl_request_ip axum_dsl_rate_limited
      axum_dsl_request_upload axum_dsl_active_storage_disk_upload
    ].freeze

    # Which `current`s can be memoized per database generation keyed on the request's Cookie header:
    # only when ResponseCache tracks DB generations, the current reads no non-cookie request part,
    # performs no writes/executes, and depends only on other cacheable currents.
    # Returns { current_name => read_table_bitmask } for each cacheable current (absent if not cacheable).
    def cacheable_currents(ir)
      return {} unless defined?(AxumDsl::ResponseCache) && ResponseCache.used?(ir)

      tidx = Db::Sqlite.table_index(ir)
      queries = ir["queries"].to_a.each_with_object({}) { |q, h| h[q["name"]] = q }
      executes = ir["queries"].to_a.select { |q| q["kind"] == "execute" }.map { |q| "query_#{q['name']}(" }
      out = {}
      ir["currents"].to_a.each do |c|
        body = c["body"]
        req_ok = body["request"].to_a.all? { |r| %w[headers currents].include?(r) }
        text = [*body["locals"].to_a, body["expr"].to_s].join("\n")
        pure_headers = NON_COOKIE_HEADER_FNS.none? { |fn| text.include?(fn) }
        read_only = !body["cookies"] && !text.include?("db_tx(") && executes.none? { |fn| text.include?(fn) }
        deps_ok = body["currents"].to_a.all? { |dep| out.key?(dep) }
        next unless req_ok && pure_headers && read_only && deps_ok

        mask = 0
        body["currents"].to_a.each { |dep| mask |= out[dep] }
        called = text.scan(/\bquery_([a-zA-Z0-9_]+)\(/).flatten.uniq
        called.each do |qname|
          q = queries[qname]
          mask |= q ? Db::Sqlite.read_tables_mask(q["sql"], tidx) : Db::Sqlite::ALL_TABLES_MASK
        end
        out[c["name"]] = mask == 0 ? Db::Sqlite::ALL_TABLES_MASK : mask
      end
      out
    end

    # The per-request cells, one OnceCell per `current`, and the layer that makes a fresh set for each request.
    # A request holds it in its extensions as an Arc, so a `before` filter and the route read the same one.
    def currents_lines(ir)
      cells = ir["currents"].map { |c| "    #{c['name']}: ::tokio::sync::OnceCell<#{current_rust(c)}>," }
      # The cable endpoint reads its `authenticate_with:` current outside these cells, so a current only the cable reads
      # leaves its cell unread.
      unread = Cable.used?(ir) ? ["#[allow(dead_code)]"] : []
      cookie_key =
        if !cacheable_currents(ir).empty?
          ["fn axum_dsl_current_cookie_key(headers: &::axum::http::HeaderMap) -> Option<&str> {",
           "    let mut iter = headers.get_all(::axum::http::header::COOKIE).iter();",
           "    let Some(first) = iter.next() else { return Some(\"\") };",
           "    if iter.next().is_some() {",
           "        return None;",
           "    }",
           "    first.to_str().ok()",
           "}",
           ""]
        else
          []
        end
      ["// the per-request values of `current`: each is computed on its first read and kept for the request: written by the compiler",
       *unread,
       "#[derive(Default)]",
       "struct AxumDslCurrents {",
       *cells,
       "}",
       "",
       *lines(CURRENT_SCOPE),
       "",
       *cookie_key]
    end

    # The last line of a current's function. A `missing:` current holds the row; a body that yields nothing fails the
    # request as `raise "message"` does (`return Err(AppError::Runtime(message.to_string()))`), and the cell stays empty (no failure is cached).
    def current_result(c, body)
      return ["    Ok(#{body['expr']})"] unless c["missing"]

      ["    match #{body['expr']} {", "        Some(__row) => Ok(__row),", "        None => Err(AppError::Runtime(#{AxumDsl.rstr(c['missing'])}.to_string())),", "    }"]
    end

    # One current's function: its block, run by the first read. `?` and `return` leave it with the error the
    # reading body then fails with. When `cacheable:` is true, successful values are memoized per ResponseCache
    # database generation keyed on the Cookie header, bypassing repeated cookie HMAC + DB lookups on the same generation.
    def current_fn(c, cache_mask: nil)
      body = c["body"]
      ret = current_rust(c)
      unless cache_mask
        return ["async fn axum_dsl_current_#{c['name']}(__headers: &::axum::http::HeaderMap, __peer: Option<::std::net::SocketAddr>, __currents: &AxumDslCurrents) -> Result<#{ret}, AppError> {",
                *body["locals"].map { |l| "    #{l}" },
                *current_result(c, body),
                "}"]
      end

      ver_expr = "axum_dsl_tables_version(0x#{cache_mask.to_s(16)}_u64)"
      ["async fn axum_dsl_current_#{c['name']}_uncached(__headers: &::axum::http::HeaderMap, __peer: Option<::std::net::SocketAddr>, __currents: &AxumDslCurrents) -> Result<#{ret}, AppError> {",
       *body["locals"].map { |l| "    #{l}" },
       *current_result(c, body),
       "}",
       "",
       "async fn axum_dsl_current_#{c['name']}(__headers: &::axum::http::HeaderMap, __peer: Option<::std::net::SocketAddr>, __currents: &AxumDslCurrents) -> Result<#{ret}, AppError> {",
       "    static CACHE: ::std::sync::OnceLock<::std::sync::RwLock<(u64, ::std::collections::HashMap<Box<str>, #{ret}>)>> = ::std::sync::OnceLock::new();",
       "    let __cache_key = #{ver_expr}.and_then(|__gen| axum_dsl_current_cookie_key(__headers).map(|__ck| (__gen, __ck)));",
       "    if let Some((__gen, __ck)) = __cache_key {",
       "        let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
       "        let __guard = __cell.read().unwrap_or_else(|p| p.into_inner());",
       "        if __guard.0 == __gen {",
       "            if let Some(__hit) = __guard.1.get(__ck) {",
       "                return Ok(__hit.clone());",
       "            }",
       "        }",
       "    }",
       "    let __val = axum_dsl_current_#{c['name']}_uncached(__headers, __peer, __currents).await?;",
       "    if let Some((__gen, __ck)) = __cache_key {",
       "        if #{ver_expr} == Some(__gen) {",
       "            let __cell = CACHE.get_or_init(|| ::std::sync::RwLock::new((0, ::std::collections::HashMap::new())));",
       "            let mut __guard = __cell.write().unwrap_or_else(|p| p.into_inner());",
       "            if __guard.0 != __gen {",
       "                __guard.0 = __gen;",
       "                __guard.1.clear();",
       "            }",
       "            if __guard.1.len() < 4096 {",
       "                __guard.1.insert(__ck.into(), __val.clone());",
       "            }",
       "        }",
       "    }",
       "    Ok(__val)",
       "}"]
    end
  end
end
