# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/axum_dsl/mailers"

class TestMailers < Minitest::Test
  def sample_ir(dev_mail_inbox: false, database: nil, jobs: nil, mailers_use_jobs: nil)
    ir = {
      "dev_mail_inbox" => dev_mail_inbox,
      "mailers" => [
        {
          "name" => "WelcomeMailer",
          "from" => "noreply@example.com",
          "emails" => [
            {
              "name" => "welcome",
              "args" => [
                { "name" => "to", "type" => "string" },
                { "name" => "name", "type" => "string" },
                { "name" => "user_id", "type" => "i64" },
                { "name" => "score", "type" => "f64" },
                { "name" => "vip", "type" => "bool" }
              ],
              "from_expr" => nil,
              "to_expr" => "to.clone()",
              "subject_expr" => 'format!("Welcome, {}", name)',
              "text_expr" => 'format!("Hi {}!", name)',
              "html_expr" => 'Some(format!("<h1>Hi {}!</h1>", name))'
            },
            {
              "name" => "reset_password",
              "args" => [{ "name" => "to", "type" => "string" }],
              "from_expr" => '"security@example.com"',
              "to_expr" => "to.clone()",
              "subject_expr" => '"Reset your password"',
              "text_expr" => '"Click the link to reset."',
              "html_expr" => nil
            }
          ]
        }
      ]
    }
    ir["database"] = database unless database.nil?
    ir["jobs"] = jobs unless jobs.nil?
    ir["mailers_use_jobs"] = mailers_use_jobs unless mailers_use_jobs.nil?
    ir
  end

  def test_zero_footprint_when_absent_or_empty
    [{}, { "mailers" => nil }, { "mailers" => [] }].each do |ir|
      refute AxumDsl::Mailers.used?(ir)
      refute AxumDsl::Mailers.dev_routes_enabled?(ir)
      assert_equal "", AxumDsl::Mailers.deps(ir)
      assert_equal [], AxumDsl::Mailers.router_lines(ir)
      assert_equal [], AxumDsl::Mailers.skip_entries(ir)
      assert_equal [], AxumDsl::Mailers.runtime_items(ir)
    end
  end

  def test_deps_matches_vetted_reqwest_line
    ir = sample_ir
    assert AxumDsl::Mailers.used?(ir)
    assert AxumDsl::Mailers.dev_routes_enabled?(ir)
    assert_equal(
      "\nreqwest = { version = \"0.12\", default-features = false, features = [\"rustls-tls-native-roots\"] }",
      AxumDsl::Mailers.deps(ir)
    )
  end

  def test_naming_helpers
    assert_equal "welcome_mailer", AxumDsl::Mailers.underscore("WelcomeMailer")
    assert_equal "ResetPassword", AxumDsl::Mailers.camelize("reset_password")
    assert_equal "axum_dsl_mailer_welcome_mailer_welcome",
                 AxumDsl::Mailers.build_fn_name("WelcomeMailer", "welcome")
    assert_equal "axum_dsl_mailer_deliver_now_welcome_mailer_welcome",
                 AxumDsl::Mailers.deliver_now_fn_name("WelcomeMailer", "welcome")
    assert_equal "axum_dsl_mailer_deliver_later_welcome_mailer_welcome",
                 AxumDsl::Mailers.deliver_later_fn_name("WelcomeMailer", "welcome")
    assert_equal "DeliverWelcomeMailerResetPassword",
                 AxumDsl::Mailers.synthetic_job_name("WelcomeMailer", "reset_password")
    assert_equal "axum_dsl_job_enqueue_deliver_welcome_mailer_reset_password",
                 AxumDsl::Mailers.synthetic_job_enqueue_fn_name("WelcomeMailer", "reset_password")
  end

  def test_router_lines_use_axum_08_brace_params
    lines = AxumDsl::Mailers.router_lines(sample_ir)
    assert_equal [
      '.route("/rails/mails", axum::routing::get(axum_dsl_rails_mails_index))',
      '.route("/rails/mails/{id}", axum::routing::get(axum_dsl_rails_mails_show))',
      '.route("/rails/mailers", axum::routing::get(axum_dsl_rails_mailers_index))',
      '.route("/rails/mailers/{mailer}/{email}", axum::routing::get(axum_dsl_rails_mailers_preview))'
    ], lines
    lines.each { |line| refute_match(%r{/:[a-z]}, line) }
    assert_equal [
      ["get", "/rails/mails"],
      ["get", "/rails/mails/{id}"],
      ["get", "/rails/mailers"],
      ["get", "/rails/mailers/{mailer}/{email}"]
    ], AxumDsl::Mailers.skip_entries(sample_ir)
  end

  def test_validate_mailer_spec_accepts_valid_spec
    assert AxumDsl::Mailers.validate_mailer_spec!(
      name: "WelcomeMailer",
      from: "noreply@example.com",
      emails: [
        {
          "name" => "welcome",
          "args" => [
            { "name" => "to", "type" => "string" },
            { "name" => "count", "type" => "i64" },
            { "name" => "ratio", "type" => "f64" },
            { "name" => "active", "type" => "bool" }
          ]
        }
      ]
    )
  end

  def test_validate_mailer_spec_refuses_bad_mailer_name
    ["welcome_mailer", "", "123Mailer", "Welcome-Mailer", nil].each do |bad|
      assert_raises(ArgumentError) do
        AxumDsl::Mailers.validate_mailer_spec!(name: bad, from: "a@b.com", emails: [])
      end
    end
  end

  def test_validate_mailer_spec_refuses_empty_or_crlf_from
    ["", "   ", "noreply@example.com\r\nBcc: evil@example.com", "a@b.com\nX: 1", "a@b.com\0"].each do |bad|
      assert_raises(ArgumentError) do
        AxumDsl::Mailers.validate_mailer_spec!(name: "WelcomeMailer", from: bad, emails: [])
      end
    end
  end

  def test_validate_mailer_spec_refuses_duplicate_or_bad_email_names
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{ "name" => "welcome" }, { "name" => "welcome" }]
      )
    end
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{ "name" => "WelcomeEmail" }]
      )
    end
  end

  def test_validate_mailer_spec_refuses_unsupported_arg_types_and_duplicate_args
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{ "name" => "welcome", "args" => [{ "name" => "blob", "type" => "bytes" }] }]
      )
    end
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{
          "name" => "welcome",
          "args" => [
            { "name" => "to", "type" => "string" },
            { "name" => "to", "type" => "string" }
          ]
        }]
      )
    end
    # Rust keyword arg names and per-email from header injection are refused
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{ "name" => "welcome", "args" => [{ "name" => "type", "type" => "string" }] }]
      )
    end
    assert_raises(ArgumentError) do
      AxumDsl::Mailers.validate_mailer_spec!(
        name: "WelcomeMailer",
        from: "a@b.com",
        emails: [{ "name" => "welcome", "from" => "bad@b.com\r\nBcc: x@y.com" }]
      )
    end
  end

  def test_runtime_items_default_tokio_spawn_and_security_guards
    rust = AxumDsl::Mailers.runtime_items(sample_ir).join("\n")

    # Struct, bounded ring buffer, and fail-closed dev flag
    assert_includes rust, "struct AxumDslMailMessage"
    assert_includes rust, "const AXUM_DSL_MAIL_INBOX_LIMIT: usize = 200;"
    assert_includes rust, "const AXUM_DSL_DEV_MAIL_INBOX: bool = false;"
    assert_includes rust, "static AXUM_DSL_MAIL_INBOX: ::std::sync::OnceLock<::std::sync::RwLock<::std::collections::VecDeque<AxumDslMailMessage>>>"
    assert_includes rust, "fn axum_dsl_mail_dev_enabled() -> bool"
    assert_includes rust, "AXUM_ENV"
    assert_includes rust, "RAILS_ENV"
    assert_includes rust, "StatusCode::NOT_FOUND"

    # XSS-safe iframe sandbox + HTML escaping + CR/LF header injection stripping
    assert_includes rust, "fn axum_dsl_mail_html_escape(s: &str) -> String"
    assert_includes rust, "fn axum_dsl_mail_strip_crlf(s: &str) -> String"
    assert_includes rust, 'sandbox=\"\"'
    assert_includes rust, "srcdoc="

    # Transports: webhook, file, memory (no reqwest .json feature required)
    assert_includes rust, "MAIL_WEBHOOK_URL"
    assert_includes rust, "MAIL_API_KEY"
    assert_includes rust, "MAIL_LOG_DIR"
    assert_includes rust, "AppError::Runtime"
    refute_includes rust, ".json(&msg)"

    # Per-mailer builder, deliver_now, and tokio::spawn deliver_later
    assert_includes rust, "fn axum_dsl_mailer_welcome_mailer_welcome("
    assert_includes rust, "async fn axum_dsl_mailer_deliver_now_welcome_mailer_welcome("
    assert_includes rust, "async fn axum_dsl_mailer_deliver_later_welcome_mailer_welcome("
    assert_includes rust, "::tokio::spawn(async move {"
    assert_includes rust, "fn axum_dsl_mailer_welcome_mailer_reset_password("
    assert_includes rust, "preview@example.com"
    assert_includes rust, '("welcome_mailer", "welcome")'
  end

  def test_runtime_items_dev_mail_inbox_true_flag
    rust = AxumDsl::Mailers.runtime_items(sample_ir(dev_mail_inbox: true)).join("\n")
    assert_includes rust, "const AXUM_DSL_DEV_MAIL_INBOX: bool = true;"
  end

  def test_runtime_items_use_jobs_queue_flag_and_ir_flag
    rust_kw = AxumDsl::Mailers.runtime_items(sample_ir, use_jobs_queue: true).join("\n")
    assert_includes rust_kw, "axum_dsl_job_enqueue_deliver_welcome_mailer_welcome(to, name, user_id, score, vip, 0_i64).await.map(|_| ())"
    assert_includes rust_kw, "axum_dsl_job_enqueue_deliver_welcome_mailer_reset_password(to, 0_i64).await.map(|_| ())"

    zero_arg_ir = {
      "mailers" => [{
        "name" => "DigestMailer",
        "from" => "noreply@example.com",
        "emails" => [{ "name" => "ping", "args" => [], "to_expr" => '"ops@example.com"', "subject_expr" => '"Ping"', "text_expr" => '"ok"' }]
      }]
    }
    rust_zero = AxumDsl::Mailers.runtime_items(zero_arg_ir, use_jobs_queue: true).join("\n")
    assert_includes rust_zero, "axum_dsl_job_enqueue_deliver_digest_mailer_ping(0_i64).await.map(|_| ())"
    refute_includes rust_kw, "::tokio::spawn"

    rust_ir = AxumDsl::Mailers.runtime_items(sample_ir(mailers_use_jobs: true)).join("\n")
    assert_includes rust_ir, "axum_dsl_job_enqueue_deliver_welcome_mailer_welcome("
    refute_includes rust_ir, "::tokio::spawn"

    # DB + synthetic jobs auto-detection
    ir_auto = sample_ir(
      database: { "adapter" => "sqlite" },
      jobs: [
        { "name" => "DeliverWelcomeMailerWelcome" },
        { "name" => "DeliverWelcomeMailerResetPassword" }
      ]
    )
    rust_auto = AxumDsl::Mailers.runtime_items(ir_auto).join("\n")
    assert_includes rust_auto, "axum_dsl_job_enqueue_deliver_welcome_mailer_welcome("
    refute_includes rust_auto, "::tokio::spawn"
  end

  def test_rust_string_escaping
    assert_equal '"a\\\\b\\"c\\nd"', AxumDsl::Mailers.rust_string("a\\b\"c\nd")
  end

  def test_todo_rr5_smtp_comment_present
    source = File.read(File.expand_path("../lib/axum_dsl/mailers.rb", __dir__))
    assert_includes source, "TODO(RR5-SMTP): add optional raw SMTP transport (e.g. lettre) once vetted into lib/axum_dsl/vetted/Cargo.lock."
  end
end
