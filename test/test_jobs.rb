# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/axum_dsl/jobs"

class TestJobs < Minitest::Test
  def sample_job(overrides = {})
    {
      "name" => "SendDigest",
      "queue" => "default",
      "retries" => 3,
      "args" => [
        { "name" => "user_id", "type" => "i64" },
        { "name" => "note", "type" => "string" },
        { "name" => "score", "type" => "f64" },
        { "name" => "urgent", "type" => "bool" }
      ],
      "body_rust" => "let _ = (user_id, note, score, urgent); Ok(())"
    }.merge(overrides)
  end

  def test_predicates_and_naming_helpers
    refute AxumDsl::Jobs.used?({})
    refute AxumDsl::Jobs.used?({ "jobs" => [] })
    refute AxumDsl::Jobs.used?(nil)

    ir_mem = { "jobs" => [sample_job] }
    assert AxumDsl::Jobs.used?(ir_mem)
    refute AxumDsl::Jobs.db_backed?(ir_mem)
    assert_nil AxumDsl::Jobs.adapter(ir_mem)
    assert_equal ', "sync", "time"', AxumDsl::Jobs.tokio_features(ir_mem)
    assert_equal "", AxumDsl::Jobs.tokio_features({})

    ir_sq = { "jobs" => [sample_job], "database" => { "adapter" => "sqlite" } }
    assert AxumDsl::Jobs.used?(ir_sq)
    assert AxumDsl::Jobs.db_backed?(ir_sq)
    assert_equal "sqlite", AxumDsl::Jobs.adapter(ir_sq)

    assert_equal "send_digest", AxumDsl::Jobs.underscore("SendDigest")
    assert_equal "html_parser", AxumDsl::Jobs.underscore("HTMLParser")
    assert_equal "ping", AxumDsl::Jobs.underscore("Ping")
    assert_equal "JobArgsSendDigest", AxumDsl::Jobs.struct_name("SendDigest")
    assert_equal "axum_dsl_job_perform_send_digest", AxumDsl::Jobs.perform_fn_name("SendDigest")
    assert_equal "axum_dsl_job_enqueue_send_digest", AxumDsl::Jobs.enqueue_fn_name("SendDigest")

    assert_equal "String", AxumDsl::Jobs.rust_arg_type("string")
    assert_equal "i64", AxumDsl::Jobs.rust_arg_type("i64")
    assert_equal "f64", AxumDsl::Jobs.rust_arg_type("f64")
    assert_equal "bool", AxumDsl::Jobs.rust_arg_type("bool")
    assert_raises(ArgumentError) { AxumDsl::Jobs.rust_arg_type("json") }
  end

  def test_validate_job_spec_accepts_valid
    assert AxumDsl::Jobs.validate_job_spec!(
      name: "SendDigest",
      queue: "mailers_high-1",
      retries: 3,
      args: [{ "name" => "user_id", "type" => "i64" }, { "name" => "note", "type" => "string" }]
    )
    assert AxumDsl::Jobs.validate_job_spec!(
      name: "Ping",
      queue: "default",
      retries: 0,
      args: []
    )
    assert AxumDsl::Jobs.validate_job_spec!(
      name: "HeavySync",
      queue: "batch",
      retries: 50,
      args: [{ "name" => "ratio", "type" => "f64" }, { "name" => "dry_run", "type" => "bool" }]
    )
  end

  def test_validate_job_spec_rejects_invalid_inputs
    # Invalid job names
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "send_digest", queue: "default", retries: 3, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "", queue: "default", retries: 3, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Send Digest", queue: "default", retries: 3, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "1Job", queue: "default", retries: 3, args: []) }

    # Invalid queue names
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "Default", retries: 3, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "", retries: 3, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "a" * 129, retries: 3, args: []) }

    # Invalid retries
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: -1, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: 51, args: []) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: "3", args: []) }

    # Invalid args
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: 3, args: [{ "name" => "x", "type" => "json" }]) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: 3, args: [{ "name" => "BadName", "type" => "string" }]) }
    assert_raises(ArgumentError) { AxumDsl::Jobs.validate_job_spec!(name: "Ping", queue: "default", retries: 3, args: [{ "name" => "type", "type" => "string" }]) }
    assert_raises(ArgumentError) do
      AxumDsl::Jobs.validate_job_spec!(
        name: "Ping", queue: "default", retries: 3,
        args: [{ "name" => "id", "type" => "i64" }, { "name" => "id", "type" => "i64" }]
      )
    end
  end

  def test_ddl_sqlite_and_mysql
    sq = AxumDsl::Jobs.ddl("sqlite")
    assert_includes sq, "CREATE TABLE IF NOT EXISTS rrails_jobs"
    assert_includes sq, "id INTEGER PRIMARY KEY AUTOINCREMENT"
    assert_includes sq, "CREATE INDEX IF NOT EXISTS idx_rrails_jobs_due ON rrails_jobs (status, run_at, id)"

    my = AxumDsl::Jobs.ddl("mysql")
    assert_includes my, "CREATE TABLE IF NOT EXISTS rrails_jobs"
    assert_includes my, "id BIGINT AUTO_INCREMENT PRIMARY KEY"
    assert_includes my, "args_json LONGTEXT NOT NULL"
    assert_includes my, "INDEX idx_rrails_jobs_due (status, run_at, id)"
    refute_includes my, "CREATE INDEX"

    assert_raises(ArgumentError) { AxumDsl::Jobs.ddl("postgres") }
  end

  def test_zero_footprint_when_unused
    assert_equal [], AxumDsl::Jobs.runtime_items({})
    assert_equal [], AxumDsl::Jobs.runtime_items({ "jobs" => [] })
    assert_equal [], AxumDsl::Jobs.items({ "jobs" => nil })
    assert_equal [], AxumDsl::Jobs.db_store_items({})
    assert_equal [], AxumDsl::Jobs.worker_items({})
    assert_equal [], AxumDsl::Jobs.start_lines({})
    assert_nil AxumDsl::Jobs.stop_call({})
  end

  def test_start_lines_and_stop_call_when_used
    ir = { "jobs" => [sample_job], "database" => { "adapter" => "sqlite" } }
    start = AxumDsl::Jobs.start_lines(ir).join("\n")
    assert_includes start, "axum_dsl_jobs_init().await"
    assert_includes start, "std::process::exit(2);"
    assert_includes start, "axum_dsl_jobs_spawn();"
    assert_equal "axum_dsl_jobs_stop()", AxumDsl::Jobs.stop_call(ir)
  end

  def test_runtime_items_sqlite
    ping = { "name" => "Ping", "queue" => "health", "retries" => 0, "args" => [], "body_rust" => "" }
    delay_job = { "name" => "DelayCheck", "queue" => "default", "retries" => 1, "args" => [{ "name" => "delay_secs", "type" => "i64" }], "body_rust" => "let _ = delay_secs;" }
    ir = { "jobs" => [sample_job, ping, delay_job], "database" => { "adapter" => "sqlite" } }
    code = AxumDsl::Jobs.runtime_items(ir).join("\n")

    assert_includes code, "struct JobArgsSendDigest {"
    assert_includes code, "struct JobArgsPing {}"
    assert_includes code, "async fn axum_dsl_job_perform_send_digest(user_id: i64, note: String, score: f64, urgent: bool) -> Result<(), AppError>"
    assert_includes code, "async fn axum_dsl_job_enqueue_send_digest(user_id: i64, note: String, score: f64, urgent: bool, delay_secs: i64) -> Result<i64, AppError>"
    assert_includes code, "async fn axum_dsl_job_enqueue_delay_check(delay_secs: i64, __delay_secs: i64) -> Result<i64, AppError>"
    assert_includes code, "axum_dsl_jobs_enqueue_raw(\"default\", \"SendDigest\", __args_json, delay_secs, 4_i64).await"
    assert_includes code, "axum_dsl_jobs_enqueue_raw(\"health\", \"Ping\", __args_json, delay_secs, 1_i64).await"
    assert_includes code, "let _: JobArgsPing = ::serde_json::from_str(args_json)"
    assert_includes code, "db_write(\"jobs\", \"init\""
    assert_includes code, "db_write(\"jobs\", \"enqueue\""
    assert_includes code, "db_write(\"jobs\", \"claim\""
    assert_includes code, "db_write(\"jobs\", \"complete\""
    assert_includes code, "db_write(\"jobs\", \"fail\""
    assert_includes code, "rusqlite::params!"
    assert_includes code, "JOBS_CONCURRENCY"
    assert_includes code, "JOBS_POLL_MS"
    assert_includes code, "AXUM_DSL_JOBS_STOP"
    assert_includes code, "AXUM_DSL_JOBS_NOTIFY"
    assert_includes code, "axum_dsl_jobs_backoff_secs"
    refute_includes code, "sqlx"
    refute_includes code, "db_pool"
  end

  def test_runtime_items_mysql
    ir = { "jobs" => [sample_job], "database" => { "adapter" => "mysql" } }
    code = AxumDsl::Jobs.runtime_items(ir).join("\n")

    assert_includes code, "::sqlx::Executor::execute(db_pool()"
    assert_includes code, "FOR UPDATE SKIP LOCKED"
    assert_includes code, "res.last_insert_id() as i64"
    assert_includes code, "tx.commit()"
    assert_includes code, "::sqlx::Row::try_get"
    refute_includes code, "rusqlite"
    refute_includes code, "db_write"
  end

  def test_runtime_items_dbless_fallback
    ir = { "jobs" => [sample_job] }
    code = AxumDsl::Jobs.runtime_items(ir).join("\n")

    assert_includes code, "async fn axum_dsl_jobs_init() -> Result<(), String>"
    assert_includes code, "async fn axum_dsl_jobs_enqueue_raw("
    assert_includes code, "::tokio::sync::Semaphore"
    assert_includes code, "axum_dsl_jobs_dispatch(&job_name, &args_json).await"
    assert_includes code, "axum_dsl_jobs_backoff_secs(attempt)"
    refute_includes code, "rusqlite"
    refute_includes code, "sqlx"
    refute_includes code, "db_write"
    refute_includes code, "db_pool"
  end

  def test_workspace_split_db_store_and_worker_items
    ir = { "jobs" => [sample_job], "database" => { "adapter" => "sqlite" } }
    db_code = AxumDsl::Jobs.db_store_items(ir, pub: true).join("\n")
    app_code = AxumDsl::Jobs.worker_items(ir, pub: false).join("\n")

    assert_includes db_code, "pub fn axum_dsl_jobs_notify()"
    assert_includes db_code, "pub async fn axum_dsl_jobs_init()"
    assert_includes db_code, "pub async fn axum_dsl_jobs_enqueue_raw("
    assert_includes db_code, "pub async fn axum_dsl_jobs_claim_next()"
    assert_includes db_code, "pub async fn axum_dsl_jobs_complete("
    assert_includes db_code, "pub async fn axum_dsl_jobs_fail("
    assert_includes db_code, "static AXUM_DSL_JOBS_NOTIFY"

    refute_includes app_code, "static AXUM_DSL_JOBS_NOTIFY"
    refute_includes app_code, "rusqlite"
    refute_includes app_code, "db_write"
    assert_includes app_code, "fn axum_dsl_jobs_spawn()"
    assert_includes app_code, "async fn axum_dsl_jobs_dispatch("
  end
end
