# frozen_string_literal: true

module AxumDsl
  # Durable DB-backed background jobs (RR5 Solid Batteries: SQLite + MySQL + DB-less fallback).
  # Zero extra crates: pure std + tokio + serde + serde_json + existing rusqlite/sqlx.
  module Jobs
    ALLOWED_TYPES = %w[string i64 f64 bool].freeze
    DEFAULT_QUEUE = "default"
    DEFAULT_RETRIES = 3
    MAX_RETRIES = 50
    RUST_KEYWORDS = %w[
      as async await break const continue crate dyn else enum extern false fn for if impl in
      let loop match mod move mut pub ref return self Self static struct super trait true
      type unsafe use where while abstract become box do final macro override priv try typeof
      unsized virtual yield
    ].freeze

    RUST_ARG_TYPES = {
      "string" => "String",
      "i64" => "i64",
      "f64" => "f64",
      "bool" => "bool"
    }.freeze

    module_function

    def used?(ir)
      return false unless ir.is_a?(Hash)

      !ir["jobs"].to_a.empty?
    end

    def db_backed?(ir)
      used?(ir) && !ir["database"].nil?
    end

    def adapter(ir)
      return nil unless ir.is_a?(Hash)

      ir.dig("database", "adapter")
    end

    def tokio_features(ir)
      used?(ir) ? ', "sync", "time"' : ""
    end

    def underscore(name)
      name.to_s
          .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
          .gsub(/([a-z\d])([A-Z])/, '\1_\2')
          .tr("-", "_")
          .downcase
    end

    def struct_name(job_name)
      "JobArgs#{job_name}"
    end

    def perform_fn_name(job_name)
      "axum_dsl_job_perform_#{underscore(job_name)}"
    end

    def enqueue_fn_name(job_name)
      "axum_dsl_job_enqueue_#{underscore(job_name)}"
    end

    def rust_arg_type(type_name)
      key = type_name.to_s
      RUST_ARG_TYPES.fetch(key) { raise ArgumentError, "unsupported job arg type: #{type_name.inspect} (allowed: #{ALLOWED_TYPES.join(', ')})" }
    end

    def validate_job_spec!(name:, queue:, retries:, args:)
      name_s = name.to_s
      unless name_s.match?(/\A[A-Z][A-Za-z0-9]*\z/)
        raise ArgumentError, "invalid job name #{name.inspect}: expected CamelCase identifier (e.g. SendDigest)"
      end

      queue_s = queue.to_s
      unless queue_s.match?(/\A[a-z][a-z0-9_-]*\z/) && queue_s.length <= 128
        raise ArgumentError, "invalid job queue #{queue.inspect}: expected snake_case identifier (max 128 chars)"
      end

      unless retries.is_a?(Integer) && retries >= 0 && retries <= MAX_RETRIES
        raise ArgumentError, "invalid job retries #{retries.inspect}: expected Integer in 0..#{MAX_RETRIES}"
      end

      unless args.is_a?(Array)
        raise ArgumentError, "invalid job args #{args.inspect}: expected Array"
      end

      seen = {}
      args.each do |arg|
        unless arg.is_a?(Hash)
          raise ArgumentError, "invalid job arg #{arg.inspect}: expected Hash with name and type"
        end

        arg_name = (arg["name"] || arg[:name]).to_s
        arg_type = (arg["type"] || arg[:type]).to_s
        unless arg_name.match?(/\A[a-z][a-z0-9_]*\z/) && !RUST_KEYWORDS.include?(arg_name)
          raise ArgumentError, "invalid job arg name #{arg_name.inspect}: expected snake_case non-keyword identifier"
        end
        if seen.key?(arg_name)
          raise ArgumentError, "duplicate job arg name #{arg_name.inspect} in job #{name_s}"
        end
        seen[arg_name] = true
        unless ALLOWED_TYPES.include?(arg_type)
          raise ArgumentError, "unsupported job arg type #{arg_type.inspect} for #{arg_name} (allowed: #{ALLOWED_TYPES.join(', ')})"
        end
      end
      true
    end

    def ddl(db_adapter)
      case db_adapter.to_s
      when "sqlite"
        <<~SQL.strip
          CREATE TABLE IF NOT EXISTS rrails_jobs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            queue TEXT NOT NULL DEFAULT 'default',
            job_name TEXT NOT NULL,
            args_json TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            run_at INTEGER NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            max_attempts INTEGER NOT NULL DEFAULT 3,
            last_error TEXT,
            locked_at INTEGER,
            finished_at INTEGER,
            created_at INTEGER NOT NULL
          );
          CREATE INDEX IF NOT EXISTS idx_rrails_jobs_due ON rrails_jobs (status, run_at, id);
        SQL
      when "mysql"
        <<~SQL.strip
          CREATE TABLE IF NOT EXISTS rrails_jobs (
            id BIGINT AUTO_INCREMENT PRIMARY KEY,
            queue VARCHAR(128) NOT NULL DEFAULT 'default',
            job_name VARCHAR(128) NOT NULL,
            args_json LONGTEXT NOT NULL,
            status VARCHAR(32) NOT NULL DEFAULT 'pending',
            run_at BIGINT NOT NULL,
            attempts BIGINT NOT NULL DEFAULT 0,
            max_attempts BIGINT NOT NULL DEFAULT 3,
            last_error TEXT,
            locked_at BIGINT,
            finished_at BIGINT,
            created_at BIGINT NOT NULL,
            INDEX idx_rrails_jobs_due (status, run_at, id)
          ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        SQL
      else
        raise ArgumentError, "unsupported jobs adapter: #{db_adapter.inspect}"
      end
    end

    def start_lines(ir)
      return [] unless used?(ir)

      [
        "    if let Err(message) = axum_dsl_jobs_init().await {",
        '        eprintln!("{message}");',
        "        std::process::exit(2);",
        "    }",
        "    axum_dsl_jobs_spawn();"
      ]
    end

    def stop_call(ir)
      used?(ir) ? "axum_dsl_jobs_stop()" : nil
    end

    # Full runtime for single-crate emission (combines DB store + worker/dispatcher/per-job fns).
    def runtime_items(ir, pub: false)
      return [] unless used?(ir)

      [*db_store_items(ir, pub: pub), *worker_items(ir, pub: pub)]
    end

    def items(ir, pub: false)
      runtime_items(ir, pub: pub)
    end

    # DB-coupled job store items (may be emitted into crates/db in workspace mode with pub: true).
    def db_store_items(ir, pub: false)
      return [] unless db_backed?(ir)

      vis = pub ? "pub " : ""
      case adapter(ir)
      when "sqlite"
        [*shared_notify_clock_items(vis), *sqlite_store_items(vis)]
      when "mysql"
        [*shared_notify_clock_items(vis), *mysql_store_items(vis)]
      else
        raise ArgumentError, "unsupported jobs adapter: #{adapter(ir).inspect}"
      end
    end

    # Worker coordinator, dispatcher, arg structs, perform/enqueue wrappers (and DB-less store when adapter is nil).
    def worker_items(ir, pub: false)
      return [] unless used?(ir)

      vis = pub ? "pub " : ""
      jobs = ir["jobs"].to_a
      jobs.each do |job|
        validate_job_spec!(
          name: job["name"],
          queue: job["queue"] || DEFAULT_QUEUE,
          retries: job.key?("retries") ? job["retries"] : DEFAULT_RETRIES,
          args: job["args"].to_a
        )
      end

      out = []
      out.concat(shared_notify_clock_items(vis)) unless db_backed?(ir)
      out.concat(stop_and_config_items(vis))
      out.concat(memory_store_items(vis)) unless db_backed?(ir)
      out.concat(outcome_trait_items)
      jobs.each do |job|
        out.concat(job_struct_items(job, vis))
        out.concat(job_perform_items(job, vis))
        out.concat(job_enqueue_items(job, vis))
      end
      out.concat(dispatch_items(jobs, vis))
      out.concat(db_backed?(ir) ? db_worker_spawn_items(vis) : memory_worker_spawn_items(vis))
      out
    end

    def rstr(str)
      out = +'"'
      str.to_s.each_char do |ch|
        case ch
        when "\\" then out << "\\\\"
        when '"' then out << '\\"'
        when "\n" then out << "\\n"
        when "\r" then out << "\\r"
        when "\t" then out << "\\t"
        else out << ch
        end
      end
      out << '"'
    end
    private_class_method :rstr

    def shared_notify_clock_items(vis)
      [
        "// background jobs runtime (rrails_jobs): written by the compiler",
        "static AXUM_DSL_JOBS_NOTIFY: ::std::sync::OnceLock<::std::sync::Arc<::tokio::sync::Notify>> = ::std::sync::OnceLock::new();",
        "",
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_notify() -> &'static ::std::sync::Arc<::tokio::sync::Notify> {",
        "    AXUM_DSL_JOBS_NOTIFY.get_or_init(|| ::std::sync::Arc::new(::tokio::sync::Notify::new()))",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_now_secs() -> i64 {",
        "    ::std::time::SystemTime::now()",
        "        .duration_since(::std::time::UNIX_EPOCH)",
        "        .map(|d| d.as_secs() as i64)",
        "        .unwrap_or(0)",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_backoff_secs(attempts: i64) -> i64 {",
        "    (1_i64 << attempts.clamp(0, 12)).min(3600)",
        "}",
        ""
      ]
    end
    private_class_method :shared_notify_clock_items

    def stop_and_config_items(vis)
      [
        "static AXUM_DSL_JOBS_STOP: ::std::sync::atomic::AtomicBool = ::std::sync::atomic::AtomicBool::new(false);",
        "",
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_stop() {",
        "    AXUM_DSL_JOBS_STOP.store(true, ::std::sync::atomic::Ordering::SeqCst);",
        "    let notify = axum_dsl_jobs_notify();",
        "    notify.notify_one();",
        "    notify.notify_waiters();",
        "}",
        "",
        "#[allow(dead_code)]",
        "fn axum_dsl_jobs_concurrency() -> usize {",
        '    ::std::env::var("JOBS_CONCURRENCY")',
        "        .ok()",
        "        .and_then(|v| v.trim().parse::<usize>().ok())",
        "        .unwrap_or(4)",
        "        .clamp(1, 64)",
        "}",
        "",
        "#[allow(dead_code)]",
        "fn axum_dsl_jobs_poll_ms() -> u64 {",
        '    ::std::env::var("JOBS_POLL_MS")',
        "        .ok()",
        "        .and_then(|v| v.trim().parse::<u64>().ok())",
        "        .unwrap_or(250)",
        "        .clamp(50, 60_000)",
        "}",
        ""
      ]
    end
    private_class_method :stop_and_config_items

    def outcome_trait_items
      [
        "#[allow(dead_code)]",
        "trait AxumDslJobOutcome {",
        "    fn into_job_result(self) -> Result<(), AppError>;",
        "}",
        "",
        "impl AxumDslJobOutcome for () {",
        "    fn into_job_result(self) -> Result<(), AppError> {",
        "        Ok(())",
        "    }",
        "}",
        "",
        "impl AxumDslJobOutcome for Result<(), AppError> {",
        "    fn into_job_result(self) -> Result<(), AppError> {",
        "        self",
        "    }",
        "}",
        ""
      ]
    end
    private_class_method :outcome_trait_items

    def sqlite_store_items(vis)
      [
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_init() -> Result<(), String> {",
        '    db_write("jobs", "init", |c| {',
        "        c.execute_batch(#{rstr(ddl('sqlite'))})?;",
        "        Ok(())",
        "    })",
        "    .await",
        "    .map_err(|e| e.to_string())",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_enqueue_raw(",
        "    queue: &str,",
        "    job_name: &str,",
        "    args_json: String,",
        "    delay_secs: i64,",
        "    max_attempts: i64,",
        ") -> Result<i64, AppError> {",
        "    let queue = queue.to_string();",
        "    let job_name = job_name.to_string();",
        "    let now = axum_dsl_jobs_now_secs();",
        "    let run_at = now.saturating_add(delay_secs.max(0));",
        "    let max_attempts = max_attempts.max(1);",
        '    let id = db_write("jobs", "enqueue", move |c| {',
        "        c.execute(",
        '            "INSERT INTO rrails_jobs (queue, job_name, args_json, status, run_at, attempts, max_attempts, created_at) VALUES (?1, ?2, ?3, \'pending\', ?4, 0, ?5, ?6)",',
        "            rusqlite::params![queue, job_name, args_json, run_at, max_attempts, now],",
        "        )?;",
        "        Ok(c.last_insert_rowid())",
        "    })",
        "    .await?;",
        "    axum_dsl_jobs_notify().notify_one();",
        "    Ok(id)",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_claim_next() -> Result<Option<(i64, String, String, i64, i64)>, AppError> {",
        "    let now = axum_dsl_jobs_now_secs();",
        '    db_write("jobs", "claim", move |c| {',
        "        let found = match c.query_row(",
        '            "SELECT id, job_name, args_json, attempts, max_attempts FROM rrails_jobs WHERE status = \'pending\' AND run_at <= ?1 ORDER BY run_at ASC, id ASC LIMIT 1",',
        "            rusqlite::params![now],",
        "            |row| {",
        "                Ok((",
        "                    row.get::<_, i64>(0)?,",
        "                    row.get::<_, String>(1)?,",
        "                    row.get::<_, String>(2)?,",
        "                    row.get::<_, i64>(3)?,",
        "                    row.get::<_, i64>(4)?,",
        "                ))",
        "            },",
        "        ) {",
        "            Ok(row) => Some(row),",
        "            Err(rusqlite::Error::QueryReturnedNoRows) => None,",
        "            Err(e) => return Err(e),",
        "        };",
        "        if let Some((id, job_name, args_json, attempts, max_attempts)) = found {",
        "            let next_attempts = attempts + 1;",
        "            c.execute(",
        '                "UPDATE rrails_jobs SET status = \'running\', attempts = ?1, locked_at = ?2 WHERE id = ?3",',
        "                rusqlite::params![next_attempts, now, id],",
        "            )?;",
        "            Ok(Some((id, job_name, args_json, next_attempts, max_attempts)))",
        "        } else {",
        "            Ok(None)",
        "        }",
        "    })",
        "    .await",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_complete(id: i64) {",
        "    let now = axum_dsl_jobs_now_secs();",
        '    let _ = db_write("jobs", "complete", move |c| {',
        "        c.execute(",
        '            "UPDATE rrails_jobs SET status = \'completed\', finished_at = ?1, last_error = NULL WHERE id = ?2",',
        "            rusqlite::params![now, id],",
        "        )?;",
        "        Ok(())",
        "    })",
        "    .await;",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_fail(id: i64, attempts: i64, max_attempts: i64, err: String) {",
        "    let now = axum_dsl_jobs_now_secs();",
        "    let retry = attempts < max_attempts;",
        "    let next_run_at = now.saturating_add(axum_dsl_jobs_backoff_secs(attempts));",
        '    let _ = db_write("jobs", "fail", move |c| {',
        "        if retry {",
        "            c.execute(",
        '                "UPDATE rrails_jobs SET status = \'pending\', run_at = ?1, last_error = ?2, locked_at = NULL WHERE id = ?3",',
        "                rusqlite::params![next_run_at, err, id],",
        "            )?;",
        "        } else {",
        "            c.execute(",
        '                "UPDATE rrails_jobs SET status = \'failed\', finished_at = ?1, last_error = ?2 WHERE id = ?3",',
        "                rusqlite::params![now, err, id],",
        "            )?;",
        "        }",
        "        Ok(())",
        "    })",
        "    .await;",
        "}",
        ""
      ]
    end
    private_class_method :sqlite_store_items

    def mysql_store_items(vis)
      [
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_init() -> Result<(), String> {",
        "    ::sqlx::Executor::execute(db_pool(), #{rstr(ddl('mysql'))})",
        "        .await",
        "        .map(|_| ())",
        '        .map_err(|e| format!("jobs `init`: {e}"))',
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_enqueue_raw(",
        "    queue: &str,",
        "    job_name: &str,",
        "    args_json: String,",
        "    delay_secs: i64,",
        "    max_attempts: i64,",
        ") -> Result<i64, AppError> {",
        "    let now = axum_dsl_jobs_now_secs();",
        "    let run_at = now.saturating_add(delay_secs.max(0));",
        "    let max_attempts = max_attempts.max(1);",
        "    let res = ::sqlx::query(",
        '        "INSERT INTO rrails_jobs (queue, job_name, args_json, status, run_at, attempts, max_attempts, created_at) VALUES (?, ?, ?, \'pending\', ?, 0, ?, ?)",',
        "    )",
        "    .bind(queue)",
        "    .bind(job_name)",
        "    .bind(&args_json)",
        "    .bind(run_at)",
        "    .bind(max_attempts)",
        "    .bind(now)",
        "    .execute(db_pool())",
        "    .await",
        '    .map_err(|e| db_error_from_mysql("jobs", "enqueue", e))?;',
        "    axum_dsl_jobs_notify().notify_one();",
        "    Ok(res.last_insert_id() as i64)",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_claim_next() -> Result<Option<(i64, String, String, i64, i64)>, AppError> {",
        "    let now = axum_dsl_jobs_now_secs();",
        "    let mut tx = db_pool()",
        "        .begin()",
        "        .await",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let row_opt = ::sqlx::query(",
        '        "SELECT id, job_name, args_json, attempts, max_attempts FROM rrails_jobs WHERE status = \'pending\' AND run_at <= ? ORDER BY run_at ASC, id ASC LIMIT 1 FOR UPDATE SKIP LOCKED",',
        "    )",
        "    .bind(now)",
        "    .fetch_optional(&mut *tx)",
        "    .await",
        '    .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let Some(row) = row_opt else {",
        "        let _ = tx.rollback().await;",
        "        return Ok(None);",
        "    };",
        "    let id: i64 = ::sqlx::Row::try_get(&row, 0usize)",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let job_name: String = ::sqlx::Row::try_get(&row, 1usize)",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let args_json: String = ::sqlx::Row::try_get(&row, 2usize)",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let attempts: i64 = ::sqlx::Row::try_get(&row, 3usize)",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let max_attempts: i64 = ::sqlx::Row::try_get(&row, 4usize)",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    let next_attempts = attempts + 1;",
        "    ::sqlx::query(",
        '        "UPDATE rrails_jobs SET status = \'running\', attempts = ?, locked_at = ? WHERE id = ?",',
        "    )",
        "    .bind(next_attempts)",
        "    .bind(now)",
        "    .bind(id)",
        "    .execute(&mut *tx)",
        "    .await",
        '    .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    tx.commit()",
        "        .await",
        '        .map_err(|e| db_error_from_mysql("jobs", "claim", e))?;',
        "    Ok(Some((id, job_name, args_json, next_attempts, max_attempts)))",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_complete(id: i64) {",
        "    let now = axum_dsl_jobs_now_secs();",
        "    let _ = ::sqlx::query(",
        '        "UPDATE rrails_jobs SET status = \'completed\', finished_at = ?, last_error = NULL WHERE id = ?",',
        "    )",
        "    .bind(now)",
        "    .bind(id)",
        "    .execute(db_pool())",
        "    .await;",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_fail(id: i64, attempts: i64, max_attempts: i64, err: String) {",
        "    let now = axum_dsl_jobs_now_secs();",
        "    if attempts < max_attempts {",
        "        let next_run_at = now.saturating_add(axum_dsl_jobs_backoff_secs(attempts));",
        "        let _ = ::sqlx::query(",
        '            "UPDATE rrails_jobs SET status = \'pending\', run_at = ?, last_error = ?, locked_at = NULL WHERE id = ?",',
        "        )",
        "        .bind(next_run_at)",
        "        .bind(&err)",
        "        .bind(id)",
        "        .execute(db_pool())",
        "        .await;",
        "    } else {",
        "        let _ = ::sqlx::query(",
        '            "UPDATE rrails_jobs SET status = \'failed\', finished_at = ?, last_error = ? WHERE id = ?",',
        "        )",
        "        .bind(now)",
        "        .bind(&err)",
        "        .bind(id)",
        "        .execute(db_pool())",
        "        .await;",
        "    }",
        "}",
        ""
      ]
    end
    private_class_method :mysql_store_items

    def memory_store_items(vis)
      [
        "static AXUM_DSL_JOBS_MEM_SEQ: ::std::sync::atomic::AtomicI64 = ::std::sync::atomic::AtomicI64::new(1);",
        "static AXUM_DSL_JOBS_MEM_SEM: ::std::sync::OnceLock<::std::sync::Arc<::tokio::sync::Semaphore>> = ::std::sync::OnceLock::new();",
        "",
        "#[allow(dead_code)]",
        "fn axum_dsl_jobs_mem_sem() -> &'static ::std::sync::Arc<::tokio::sync::Semaphore> {",
        "    AXUM_DSL_JOBS_MEM_SEM.get_or_init(|| ::std::sync::Arc::new(::tokio::sync::Semaphore::new(axum_dsl_jobs_concurrency())))",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_init() -> Result<(), String> {",
        "    Ok(())",
        "}",
        "",
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_enqueue_raw(",
        "    _queue: &str,",
        "    job_name: &str,",
        "    args_json: String,",
        "    delay_secs: i64,",
        "    max_attempts: i64,",
        ") -> Result<i64, AppError> {",
        "    let id = AXUM_DSL_JOBS_MEM_SEQ.fetch_add(1, ::std::sync::atomic::Ordering::Relaxed);",
        "    let job_name = job_name.to_string();",
        "    let sem = ::std::sync::Arc::clone(axum_dsl_jobs_mem_sem());",
        "    let notify = ::std::sync::Arc::clone(axum_dsl_jobs_notify());",
        "    let max_attempts = max_attempts.max(1);",
        "    let _ = ::tokio::spawn(async move {",
        "        if delay_secs > 0 {",
        "            let _ = ::tokio::time::timeout(",
        "                ::std::time::Duration::from_secs(delay_secs as u64),",
        "                notify.notified(),",
        "            )",
        "            .await;",
        "        }",
        "        for attempt in 1..=max_attempts {",
        "            if AXUM_DSL_JOBS_STOP.load(::std::sync::atomic::Ordering::SeqCst) {",
        "                break;",
        "            }",
        "            let permit = match ::std::sync::Arc::clone(&sem).acquire_owned().await {",
        "                Ok(p) => p,",
        "                Err(_) => break,",
        "            };",
        "            let res = axum_dsl_jobs_dispatch(&job_name, &args_json).await;",
        "            drop(permit);",
        "            match res {",
        "                Ok(()) => break,",
        "                Err(err) => {",
        "                    if attempt < max_attempts {",
        "                        let backoff = axum_dsl_jobs_backoff_secs(attempt).max(0) as u64;",
        "                        let _ = ::tokio::time::timeout(",
        "                            ::std::time::Duration::from_secs(backoff),",
        "                            notify.notified(),",
        "                        )",
        "                        .await;",
        "                    } else {",
        '                        eprintln!("jobs: `{job_name}` (id={id}) failed after {attempt} attempt(s): {err}");',
        "                    }",
        "                }",
        "            }",
        "        }",
        "    });",
        "    Ok(id)",
        "}",
        ""
      ]
    end
    private_class_method :memory_store_items

    def job_struct_items(job, vis)
      sname = struct_name(job["name"])
      args = job["args"].to_a
      lines = ['#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]']
      if args.empty?
        lines << "#{vis}struct #{sname} {}"
      else
        lines << "#{vis}struct #{sname} {"
        args.each do |arg|
          lines << "    #{vis}#{arg['name']}: #{rust_arg_type(arg['type'])},"
        end
        lines << "}"
      end
      lines << ""
      lines
    end
    private_class_method :job_struct_items

    def job_perform_items(job, vis)
      fn = perform_fn_name(job["name"])
      params = job["args"].to_a.map { |a| "#{a['name']}: #{rust_arg_type(a['type'])}" }.join(", ")
      body = job["body_rust"].to_s
      lines = [
        "#[allow(dead_code, unused_variables, unreachable_code)]",
        "#{vis}async fn #{fn}(#{params}) -> Result<(), AppError> {"
      ]
      if body.strip.empty?
        lines << "    Ok(())"
      else
        lines << "    let __job_out = {"
        body.lines.each do |l|
          lines << "        #{l.chomp}"
        end
        lines << "    };"
        lines << "    AxumDslJobOutcome::into_job_result(__job_out)"
      end
      lines << "}"
      lines << ""
      lines
    end
    private_class_method :job_perform_items

    def job_enqueue_items(job, vis)
      name = job["name"]
      queue = job["queue"] || DEFAULT_QUEUE
      retries = job.key?("retries") ? job["retries"] : DEFAULT_RETRIES
      max_attempts = retries + 1
      args = job["args"].to_a
      sname = struct_name(name)
      fn = enqueue_fn_name(name)
      delay_param = args.any? { |a| a["name"] == "delay_secs" } ? "__delay_secs" : "delay_secs"
      param_parts = args.map { |a| "#{a['name']}: #{rust_arg_type(a['type'])}" }
      param_parts << "#{delay_param}: i64"
      field_list = args.map { |a| a["name"] }.join(", ")
      struct_init = args.empty? ? "#{sname} {}" : "#{sname} { #{field_list} }"
      [
        "#[allow(dead_code)]",
        "#{vis}async fn #{fn}(#{param_parts.join(', ')}) -> Result<i64, AppError> {",
        "    let __payload = #{struct_init};",
        "    let __args_json = ::serde_json::to_string(&__payload)",
        "        .map_err(|e| AppError::Other(format!(\"job `#{name}`: serialize args: {e}\")))?;",
        "    axum_dsl_jobs_enqueue_raw(#{rstr(queue)}, #{rstr(name)}, __args_json, #{delay_param}, #{max_attempts}_i64).await",
        "}",
        ""
      ]
    end
    private_class_method :job_enqueue_items

    def dispatch_items(jobs, vis)
      lines = [
        "#[allow(dead_code)]",
        "#{vis}async fn axum_dsl_jobs_dispatch(job_name: &str, args_json: &str) -> Result<(), AppError> {",
        "    match job_name {"
      ]
      jobs.each do |job|
        name = job["name"]
        args = job["args"].to_a
        sname = struct_name(name)
        pfn = perform_fn_name(name)
        lines << "        #{rstr(name)} => {"
        if args.empty?
          lines << "            let _: #{sname} = ::serde_json::from_str(args_json)"
          lines << "                .map_err(|e| AppError::Other(format!(\"job `#{name}`: invalid args JSON: {e}\")))?;"
          lines << "            #{pfn}().await"
        else
          lines << "            let __args: #{sname} = ::serde_json::from_str(args_json)"
          lines << "                .map_err(|e| AppError::Other(format!(\"job `#{name}`: invalid args JSON: {e}\")))?;"
          call_args = args.map { |a| "__args.#{a['name']}" }.join(", ")
          lines << "            #{pfn}(#{call_args}).await"
        end
        lines << "        }"
      end
      lines << '        _ => Err(AppError::Other(format!("unknown job `{job_name}`"))),'
      lines << "    }"
      lines << "}"
      lines << ""
      lines
    end
    private_class_method :dispatch_items

    def db_worker_spawn_items(vis)
      [
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_spawn() {",
        "    let concurrency = axum_dsl_jobs_concurrency();",
        "    let poll_ms = axum_dsl_jobs_poll_ms();",
        "    let sem = ::std::sync::Arc::new(::tokio::sync::Semaphore::new(concurrency));",
        "    let notify = ::std::sync::Arc::clone(axum_dsl_jobs_notify());",
        "    let _ = ::tokio::spawn(async move {",
        "        while !AXUM_DSL_JOBS_STOP.load(::std::sync::atomic::Ordering::SeqCst) {",
        "            let permit = match ::std::sync::Arc::clone(&sem).acquire_owned().await {",
        "                Ok(p) => p,",
        "                Err(_) => break,",
        "            };",
        "            if AXUM_DSL_JOBS_STOP.load(::std::sync::atomic::Ordering::SeqCst) {",
        "                drop(permit);",
        "                break;",
        "            }",
        "            match axum_dsl_jobs_claim_next().await {",
        "                Ok(Some((id, job_name, args_json, attempts, max_attempts))) => {",
        "                    let _ = ::tokio::spawn(async move {",
        "                        let _permit = permit;",
        "                        match axum_dsl_jobs_dispatch(&job_name, &args_json).await {",
        "                            Ok(()) => axum_dsl_jobs_complete(id).await,",
        "                            Err(err) => {",
        "                                axum_dsl_jobs_fail(id, attempts, max_attempts, err.to_string()).await;",
        "                            }",
        "                        }",
        "                    });",
        "                }",
        "                Ok(None) => {",
        "                    drop(permit);",
        "                    if AXUM_DSL_JOBS_STOP.load(::std::sync::atomic::Ordering::SeqCst) {",
        "                        break;",
        "                    }",
        "                    let _ = ::tokio::time::timeout(",
        "                        ::std::time::Duration::from_millis(poll_ms),",
        "                        notify.notified(),",
        "                    )",
        "                    .await;",
        "                }",
        "                Err(err) => {",
        "                    drop(permit);",
        '                    eprintln!("jobs: claim error: {err}");',
        "                    let _ = ::tokio::time::timeout(",
        "                        ::std::time::Duration::from_millis(poll_ms),",
        "                        notify.notified(),",
        "                    )",
        "                    .await;",
        "                }",
        "            }",
        "        }",
        "    });",
        "}",
        ""
      ]
    end
    private_class_method :db_worker_spawn_items

    def memory_worker_spawn_items(vis)
      [
        "#[allow(dead_code)]",
        "#{vis}fn axum_dsl_jobs_spawn() {",
        "    let _ = axum_dsl_jobs_mem_sem();",
        "}",
        ""
      ]
    end
    private_class_method :memory_worker_spawn_items
  end
end
