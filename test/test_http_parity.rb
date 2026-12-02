# frozen_string_literal: true

# Tests ForceSsl (use_layer :force_ssl), SendFile (send_data), and HttpParity (fresh_when / stale?
# and safe_redirect open-redirect guard). Includes Ruby-side emission/option/edge-case tests and
# an AXUM_CARGO=1 gated Rust test executing all emitted helpers under RUSTFLAGS=-Dwarnings.
#
#   ruby -Ilib test/test_http_parity.rb
#   AXUM_CARGO=1 ruby -Ilib test/test_http_parity.rb
require "minitest/autorun"
require "tmpdir"
require "open3"
require "axum_dsl"
require "axum_dsl/force_ssl"
require "axum_dsl/http_parity"

class TestHttpParity < Minitest::Test
  # --- ForceSsl -----------------------------------------------------------------------------------------

  def test_force_ssl_absent_emits_nothing
    ir = { "layers" => [] }
    refute AxumDsl::ForceSsl.used?(ir)
    assert_nil AxumDsl::ForceSsl.layer_line(ir)
    assert_empty AxumDsl::ForceSsl.runtime_lines(ir)
  end

  def test_force_ssl_defaults_match_rails_and_nails
    ir = { "layers" => [{ "name" => "force_ssl" }] }
    assert AxumDsl::ForceSsl.used?(ir)
    assert_equal ".layer(::axum::middleware::from_fn(axum_dsl_force_ssl))", AxumDsl::ForceSsl.layer_line(ir)

    rust = AxumDsl::ForceSsl.runtime_lines(ir).join("\n")
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_ENV: &str = "FORCE_SSL";'
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_EXCEPT: &[&str] = &["/up"];'
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_HSTS: &str = "max-age=63072000; includeSubDomains";'
    assert_includes rust, "x-forwarded-proto"
    assert_includes rust, "x-forwarded-ssl"
    assert_includes rust, "scheme_str()"
    assert_includes rust, "::axum::http::StatusCode::MOVED_PERMANENTLY"
    assert_includes rust, "::axum::http::StatusCode::PERMANENT_REDIRECT"
    assert_includes rust, "::axum::http::header::STRICT_TRANSPORT_SECURITY"
    assert_includes rust, "axum_dsl_force_ssl_valid_host"
  end

  def test_force_ssl_custom_options_and_disabled_hsts
    ir = {
      "layers" => [{
        "name" => "force_ssl",
        "hsts_max_age" => 31_536_000,
        "subdomains" => false,
        "preload" => true,
        "except_paths" => ["/up", "/healthz"],
        "enabled_env" => "APP_FORCE_SSL"
      }]
    }
    rust = AxumDsl::ForceSsl.runtime_lines(ir).join("\n")
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_ENV: &str = "APP_FORCE_SSL";'
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_EXCEPT: &[&str] = &["/up", "/healthz"];'
    assert_includes rust, 'const AXUM_DSL_FORCE_SSL_HSTS: &str = "max-age=31536000; preload";'

    no_hsts = { "layers" => [{ "name" => "force_ssl", "hsts_max_age" => false }] }
    no_hsts_rust = AxumDsl::ForceSsl.runtime_lines(no_hsts).join("\n")
    refute_includes no_hsts_rust, "AXUM_DSL_FORCE_SSL_HSTS"
    refute_includes no_hsts_rust, "STRICT_TRANSPORT_SECURITY"
  end

  # --- SendFile#send_data -------------------------------------------------------------------------------

  def test_send_data_predicate_items_and_zero_extra_tokio_features
    unused_ir = { "builtins" => [] }
    refute AxumDsl::SendFile.send_data_used?(unused_ir)
    assert_empty AxumDsl::SendFile.send_data_items(unused_ir)

    used_ir = { "builtins" => ["send_data"] }
    assert AxumDsl::SendFile.send_data_used?(used_ir)
    assert_equal "", AxumDsl::SendFile.tokio_features(used_ir), "send_data must not require tokio fs feature"

    rust = AxumDsl::SendFile.send_data_items(used_ir).join("\n")
    assert_equal rust, AxumDsl::SendFile.send_data_items.join("\n")
    assert_includes rust, "fn axum_dsl_sanitize_filename(filename: &str) -> String"
    assert_includes rust, "fn axum_dsl_content_disposition(disposition: &str, filename: Option<&str>) -> String"
    assert_includes rust, "fn axum_dsl_send_data("
    assert_includes rust, "::axum::http::header::CONTENT_TYPE"
    assert_includes rust, "::axum::http::header::CONTENT_DISPOSITION"

    call = AxumDsl::SendFile.send_data_call(
      data_expr: "csv",
      content_type_expr: '"text/csv; charset=utf-8"',
      disposition: :attachment,
      filename_expr: '"report.csv"'
    )
    assert_equal 'axum_dsl_send_data(csv, "text/csv; charset=utf-8", Some("attachment"), Some("report.csv"), ::axum::http::StatusCode::OK)', call
  end

  # --- HttpParity: fresh_when / stale? & safe_redirect --------------------------------------------------

  def test_fresh_when_and_safe_redirect_predicates_and_emitted_rust
    empty_ir = { "builtins" => [] }
    refute AxumDsl::HttpParity.fresh_when_used?(empty_ir)
    refute AxumDsl::HttpParity.safe_redirect_used?(empty_ir)
    refute AxumDsl::HttpParity.used?(empty_ir)
    assert_empty AxumDsl::HttpParity.runtime_lines(empty_ir)

    assert AxumDsl::HttpParity.fresh_when_used?({ "builtins" => ["fresh_when"] })
    assert AxumDsl::HttpParity.fresh_when_used?({ "builtins" => ["stale?"] })
    assert AxumDsl::HttpParity.safe_redirect_used?({ "builtins" => ["safe_redirect"] })
    assert AxumDsl::HttpParity.safe_redirect_used?({ "safe_redirect" => true })

    fresh_rust = AxumDsl::HttpParity.fresh_when_items.join("\n")
    assert_includes fresh_rust, "fn axum_dsl_weak_etag(raw: &str) -> String"
    assert_includes fresh_rust, "fn axum_dsl_http_date(unix_secs: i64) -> String"
    assert_includes fresh_rust, "fn axum_dsl_parse_http_date(text: &str) -> Option<i64>"
    assert_includes fresh_rust, "fn axum_dsl_apply_freshness_headers("
    assert_includes fresh_rust, "fn axum_dsl_fresh_when("
    assert_includes fresh_rust, "fn axum_dsl_fresh_when_method("
    assert_includes fresh_rust, "fn axum_dsl_stale("
    assert_includes fresh_rust, "::axum::http::StatusCode::NOT_MODIFIED"
    assert_includes fresh_rust, "::axum::http::header::IF_NONE_MATCH"
    assert_includes fresh_rust, "::axum::http::header::IF_MODIFIED_SINCE"

    redirect_rust = AxumDsl::HttpParity.safe_redirect_items.join("\n")
    assert_includes redirect_rust, "fn axum_dsl_safe_redirect(target: &str, allow_other_host: bool) -> Result<&str, AppError>"
    assert_includes redirect_rust, "UnsafeRedirectError"
    assert_includes redirect_rust, '!target.starts_with("//")'
    assert_includes redirect_rust, '!target.starts_with("/\\\\")'
    assert_includes redirect_rust, "javascript:"

    both = AxumDsl::HttpParity.runtime_lines({ "builtins" => %w[fresh_when safe_redirect] }).join("\n")
    assert_includes both, "fn axum_dsl_fresh_when("
    assert_includes both, "fn axum_dsl_safe_redirect("
  end

  def test_rust_http_parity_helpers_compile_and_pass_under_deny_warnings
    skip "set AXUM_CARGO=1 to compile and run HTTP parity Rust tests" unless ENV["AXUM_CARGO"] == "1"
    skip "no cargo" unless system("cargo --version", out: File::NULL, err: File::NULL)

    force_ssl_ir = { "layers" => [{ "name" => "force_ssl" }] }
    force_ssl_rs = AxumDsl::ForceSsl.runtime_lines(force_ssl_ir).join("\n")
    send_data_rs = AxumDsl::SendFile.send_data_items.join("\n")
    fresh_rs = AxumDsl::HttpParity.fresh_when_items.join("\n")
    redirect_rs = AxumDsl::HttpParity.safe_redirect_items.join("\n")

    Dir.mktmpdir("http_parity_rt") do |dir|
      Dir.mkdir(File.join(dir, "src"))
      File.write(File.join(dir, "Cargo.toml"), <<~TOML)
        [package]
        name = "http_parity_rt"
        version = "0.1.0"
        edition = "2021"

        [dependencies]
        axum = "0.8"
        tokio = { version = "1", features = ["rt-multi-thread", "macros"] }
      TOML

      combined = [force_ssl_rs, send_data_rs, fresh_rs, redirect_rs].join("\n")
      main_rs = <<~'RS'.sub("%COMBINED%", combined)
        #[derive(Debug)]
        #[allow(dead_code)]
        enum AppError {
            Runtime(String),
        }

        %COMBINED%

        #[tokio::main]
        async fn main() {
            use ::axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};

            // Keep axum_dsl_force_ssl referenced so -Dwarnings verifies the middleware compiles cleanly.
            let _router: ::axum::Router = ::axum::Router::new()
                .route("/ok", ::axum::routing::get(|| async { "ok" }))
                .layer(::axum::middleware::from_fn(axum_dsl_force_ssl));

            // 1. ForceSsl helper checks
            assert!(axum_dsl_force_ssl_env_enabled(None));
            assert!(axum_dsl_force_ssl_env_enabled(Some("1")));
            assert!(axum_dsl_force_ssl_env_enabled(Some("true")));
            assert!(!axum_dsl_force_ssl_env_enabled(Some("0")));
            assert!(!axum_dsl_force_ssl_env_enabled(Some("false")));
            assert!(!axum_dsl_force_ssl_env_enabled(Some("FALSE")));
            assert!(axum_dsl_force_ssl_exempt("/up"));
            assert!(axum_dsl_force_ssl_exempt("/up/health"));
            assert!(!axum_dsl_force_ssl_exempt("/update"));
            assert_eq!(axum_dsl_force_ssl_redirect_status(&Method::GET), StatusCode::MOVED_PERMANENTLY);
            assert_eq!(axum_dsl_force_ssl_redirect_status(&Method::HEAD), StatusCode::MOVED_PERMANENTLY);
            assert_eq!(axum_dsl_force_ssl_redirect_status(&Method::POST), StatusCode::PERMANENT_REDIRECT);
            assert_eq!(axum_dsl_force_ssl_redirect_url("example.com", "/posts?a=1"), "https://example.com/posts?a=1");
            assert!(axum_dsl_force_ssl_valid_host("example.com:8443"));
            assert!(!axum_dsl_force_ssl_valid_host("evil.com/x"));
            assert!(!axum_dsl_force_ssl_valid_host("evil.com?"));
            assert!(!axum_dsl_force_ssl_valid_host("evil.com#frag"));
            assert!(!axum_dsl_force_ssl_valid_host("ex\u{00e4}mple.com"));
            assert!(!axum_dsl_force_ssl_valid_host("evil.com\r\nX-Bad: 1"));

            // 2. send_data + filename sanitization
            assert_eq!(axum_dsl_sanitize_filename("report 2026.csv"), "report 2026.csv");
            assert_eq!(axum_dsl_sanitize_filename("evil\"\r\nX-Bad: 1/../../a.txt"), "evilX-Bad: 1....a.txt");
            let resp = axum_dsl_send_data("a,b\n1,2\n", "text/csv", Some("attachment"), Some("q1\"\n.csv"), StatusCode::CREATED);
            assert_eq!(resp.status(), StatusCode::CREATED);
            assert_eq!(resp.headers().get(header::CONTENT_TYPE).unwrap(), "text/csv");
            assert_eq!(resp.headers().get(header::CONTENT_DISPOSITION).unwrap(), "attachment; filename=\"q1.csv\"");

            // 3. fresh_when / stale? + RFC 7231 HTTP-date
            assert_eq!(axum_dsl_weak_etag("v1"), "W/\"v1\"");
            assert_eq!(axum_dsl_weak_etag("W/\"v1\""), "W/\"v1\"");
            assert_eq!(axum_dsl_http_date(0), "Thu, 01 Jan 1970 00:00:00 GMT");
            assert_eq!(axum_dsl_http_date(1_445_412_480), "Wed, 21 Oct 2015 07:28:00 GMT");
            assert_eq!(axum_dsl_parse_http_date("Wed, 21 Oct 2015 07:28:00 GMT"), Some(1_445_412_480));
            assert_eq!(axum_dsl_parse_http_date("not a date"), None);
            assert_eq!(axum_dsl_parse_http_date("Wed, 21 Oct 999999999999999999 07:28:00 GMT"), None);

            let mut h_etag = HeaderMap::new();
            h_etag.insert(header::IF_NONE_MATCH, HeaderValue::from_static("W/\"post-42\""));
            let r304 = axum_dsl_fresh_when(&h_etag, Some("post-42"), Some(1_445_412_480)).expect("expected 304");
            assert_eq!(r304.status(), StatusCode::NOT_MODIFIED);
            assert_eq!(r304.headers().get(header::ETAG).unwrap(), "W/\"post-42\"");
            assert_eq!(r304.headers().get(header::LAST_MODIFIED).unwrap(), "Wed, 21 Oct 2015 07:28:00 GMT");
            assert!(axum_dsl_fresh_when(&h_etag, Some("post-99"), None).is_none());
            assert!(axum_dsl_fresh_when_method(&Method::POST, &h_etag, Some("post-42"), None).is_none());
            assert!(!axum_dsl_stale(&Method::GET, &h_etag, Some("post-42"), None));
            assert!(axum_dsl_stale(&Method::GET, &HeaderMap::new(), Some("post-42"), None));

            let mut h_ims = HeaderMap::new();
            h_ims.insert(header::IF_MODIFIED_SINCE, HeaderValue::from_static("Wed, 21 Oct 2015 07:28:00 GMT"));
            assert!(axum_dsl_fresh_when(&h_ims, None, Some(1_445_412_480)).is_some());
            assert!(axum_dsl_fresh_when(&h_ims, None, Some(1_445_412_481)).is_none());

            // 4. safe_redirect open-redirect guard
            assert_eq!(axum_dsl_safe_redirect("/posts/42?tab=comments", false).unwrap(), "/posts/42?tab=comments");
            assert_eq!(axum_dsl_safe_redirect("/", false).unwrap(), "/");
            assert!(axum_dsl_safe_redirect("//evil.com/phish", false).is_err());
            assert!(axum_dsl_safe_redirect("/\\evil.com", false).is_err());
            assert!(axum_dsl_safe_redirect("https://evil.com", false).is_err());
            assert!(axum_dsl_safe_redirect("http://evil.com", false).is_err());
            assert!(axum_dsl_safe_redirect("javascript:alert(1)", false).is_err());
            assert!(axum_dsl_safe_redirect("/ok\r\nX-Inject: 1", false).is_err());
            assert!(axum_dsl_safe_redirect("", false).is_err());
            assert_eq!(axum_dsl_safe_redirect("https://partner.example/cb", true).unwrap(), "https://partner.example/cb");
            assert!(axum_dsl_safe_redirect("javascript:alert(1)", true).is_err());
            assert!(axum_dsl_safe_redirect("https://ex\u{00e4}mple.com", true).is_err());
            assert!(axum_dsl_safe_redirect("\u{00e9}\u{00e9}\u{00e9}\u{00e9}\u{00e9}\u{00e9}", true).is_err());

            println!("ALL_OK");
        }
      RS
      File.write(File.join(dir, "src/main.rs"), main_rs)
      AxumDsl::Lockfile.pin(dir, AxumDsl::Emit::VETTED_LOCK)
      out, err, status = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "run", "--quiet", "--locked", chdir: dir)
      assert status.success?, "cargo run failed:\n#{err}"
      assert_equal "ALL_OK", out.strip
    end
  end
end
