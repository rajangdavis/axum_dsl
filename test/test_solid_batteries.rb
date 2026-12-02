# frozen_string_literal: true

# RR5 Solid Batteries: end-to-end DSL wiring for durable DB-backed jobs & declarative mailers.
#
#   ruby -Ilib -Itest test/test_solid_batteries.rb
#   AXUM_CARGO=1 ruby -Ilib -Itest test/test_solid_batteries.rb
require "minitest/autorun"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require "axum_dsl"

class TestSolidBatteries < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  def compile_src(src, migrations: {})
    Dir.mktmpdir("solid_bat") do |dir|
      migrations.each do |rel, sql|
        full = File.join(dir, rel)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, sql)
      end
      app = File.join(dir, "app.rbst")
      File.write(app, src)
      ir = AxumDsl.read(app)
      [ir, AxumDsl::Emit.files(ir, app)]
    end
  end

  def assert_refused(src, pattern)
    Dir.mktmpdir("solid_refuse") do |dir|
      app = File.join(dir, "app.rbst")
      File.write(app, src)
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(app) }
      assert_match pattern, err.message
    end
  end

  def test_zero_footprint_when_jobs_and_mailers_unused
    src = <<~RUBY
      server "zero_fp", version: "0.1.0"
      set :port, 8080
      get "/ping" do
        text("pong")
      end
    RUBY
    ir, files = compile_src(src)
    refute AxumDsl::Jobs.used?(ir)
    refute AxumDsl::Mailers.used?(ir)
    refute_includes files["Cargo.toml"], "reqwest"
    refute_includes files["Cargo.toml"], '"time"'
    refute_includes files["src/main.rs"], "axum_dsl_jobs"
    refute_includes files["src/main.rs"], "axum_dsl_mail"
    refute_includes files["src/main.rs"], "/rails/mails"
    assert_includes files["src/main.rs"], ".with_graceful_shutdown(shutdown_signal())"
  end

  def test_sqlite_job_and_mailer_single_crate_and_workspace_emit
    src = <<~RUBY
      server "solid_app", version: "0.1.0"
      set :port, 8080
      set :dev_mail_inbox, true
      database :sqlite, path: "app.sqlite3"
      execute :log_event, args: { msg: :string }, sql: "INSERT INTO events (msg) VALUES (:msg)"

      job :SendDigest, args: { user_id: :i64, note: :string }, queue: :digest, retries: 5 do |user_id, note|
        log_event(msg: "\#{user_id}:\#{note}")
      end

      mailer :WelcomeMailer, from: "noreply@example.com" do
        email :welcome, args: { to: :string, name: :string } do |to, name|
          mail(to: to, subject: "Hello \#{name}", text: "Hi \#{name} (\#{to})", html: "<p>Hi \#{name}</p>")
        end
      end

      post "/run" do
        id1 = SendDigest.perform_later(user_id: 7, note: "hi")
        id2 = perform_later_in(:SendDigest, 30, user_id: 8, note: "later")
        WelcomeMailer.welcome(to: "a@example.com", name: "Ada").deliver_now
        WelcomeMailer.welcome(to: "b@example.com", name: "Grace").deliver_later
        text("\#{id1},\#{id2}")
      end
    RUBY
    ir, files = compile_src(src)
    assert ir["dev_mail_inbox"]
    assert ir["mailers_use_jobs"]
    assert_equal %w[DeliverWelcomeMailerWelcome SendDigest], ir["jobs"].map { |j| j["name"] }
    cargo = files["Cargo.toml"]
    main_rs = files["src/main.rs"]
    assert_includes cargo, "reqwest = { version = \"0.12\""
    # tokio features must be deduplicated ("sync" appears once, "time" appears once)
    tokio_line = cargo.lines.find { |l| l.start_with?("tokio = ") }
    assert_equal 1, tokio_line.scan('"sync"').size
    assert_equal 1, tokio_line.scan('"time"').size
    assert_includes main_rs, "axum_dsl_jobs_init().await"
    assert_includes main_rs, "axum_dsl_jobs_spawn();"
    assert_includes main_rs, "axum_dsl_jobs_stop();"
    assert_includes main_rs, "axum_dsl_job_enqueue_send_digest(7, \"hi\".to_string(), 0_i64).await?"
    assert_includes main_rs, "axum_dsl_job_enqueue_send_digest(8, \"later\".to_string(), 30).await?"
    assert_includes main_rs, "axum_dsl_mailer_deliver_now_welcome_mailer_welcome("
    assert_includes main_rs, "axum_dsl_mailer_deliver_later_welcome_mailer_welcome("
    assert_includes main_rs, "axum_dsl_job_enqueue_deliver_welcome_mailer_welcome(to, name, 0_i64).await.map(|_| ())"
    assert_includes main_rs, '.route("/rails/mails", axum::routing::get(axum_dsl_rails_mails_index))'

    ws_ir, ws_files = compile_src(src.sub("set :port, 8080", "set :port, 8080\nset :workspace, true"))
    assert ws_ir["workspace"]
    assert_includes ws_files["crates/db/src/lib.rs"], "pub async fn axum_dsl_jobs_init()"
    assert_includes ws_files["crates/db/src/lib.rs"], "pub async fn axum_dsl_jobs_enqueue_raw("
    assert_includes ws_files["crates/app/src/main.rs"], "async fn axum_dsl_jobs_dispatch("
    assert_includes ws_files["crates/app/src/main.rs"], "axum_dsl_rails_mails_index"
    assert_includes ws_files["crates/app/Cargo.toml"], "reqwest = { version = \"0.12\""
    ws_tokio = ws_files["crates/app/Cargo.toml"].lines.find { |l| l.start_with?("tokio = ") }
    assert_equal 1, ws_tokio.scan('"sync"').size
    assert_equal 1, ws_tokio.scan('"time"').size
  end

  def test_mysql_and_dbless_emit
    mysql_src = <<~RUBY
      server "mysql_jobs", version: "0.1.0"
      set :port, 8080
      database :mysql, url: "mysql://root@localhost/test"
      job :PingJob, args: { msg: :string } do |msg|
        msg
      end
      post "/ping" do
        PingJob.perform_later(msg: "ok")
        text("enqueued")
      end
    RUBY
    _ir_m, files_m = compile_src(mysql_src)
    assert_includes files_m["src/main.rs"], "FOR UPDATE SKIP LOCKED"
    assert_includes files_m["src/main.rs"], "BIGINT AUTO_INCREMENT PRIMARY KEY"

    dbless_src = <<~RUBY
      server "dbless_solid", version: "0.1.0"
      set :port, 8080
      job :NoDbJob, args: { count: :i64 } do |count|
        count
      end
      mailer :NoticeMailer, from: "noreply@example.com" do
        email :ping, args: { to: :string } do |to|
          mail(to: to, subject: "Ping", text: "Pong")
        end
      end
      post "/go" do
        perform_later(:NoDbJob, count: 1)
        NoticeMailer.ping(to: "u@example.com").deliver_later
        text("ok")
      end
    RUBY
    ir_d, files_d = compile_src(dbless_src)
    refute ir_d["mailers_use_jobs"]
    assert_includes files_d["src/main.rs"], "AXUM_DSL_JOBS_MEM_SEQ"
    assert_includes files_d["src/main.rs"], "::tokio::spawn(async move {"
  end

  def test_tree_autoloads_app_jobs_and_app_mailers
    Dir.mktmpdir("solid_tree") do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      FileUtils.mkdir_p(File.join(dir, "app/jobs"))
      FileUtils.mkdir_p(File.join(dir, "app/mailers"))
      File.write(File.join(dir, "config/application.rbst"), <<~RUBY)
        application "tree_solid", version: "0.1.0" do
          set :port, 8080
        end
      RUBY
      File.write(File.join(dir, "app/jobs/digest_job.rbst"), <<~RUBY)
        job :DigestJob, args: { topic: :string } do |topic|
          topic
        end
      RUBY
      File.write(File.join(dir, "app/mailers/digest_mailer.rbst"), <<~RUBY)
        mailer :DigestMailer, from: "digest@example.com" do
          email :daily, args: { to: :string } do |to|
            mail(to: to, subject: "Daily", text: "Digest")
          end
        end
      RUBY
      File.write(File.join(dir, "config/routes.rbst"), <<~RUBY)
        fragment do
          post "/trigger" do
            DigestJob.perform_later(topic: "news")
            DigestMailer.daily(to: "a@example.com").deliver_now
            text("ok")
          end
        end
      RUBY
      app = File.join(dir, "config/application.rbst")
      ir = AxumDsl.read(app)
      assert_equal ["DigestJob"], ir["jobs"].map { |j| j["name"] }
      assert_equal ["DigestMailer"], ir["mailers"].map { |m| m["name"] }
    end
  end

  def test_compile_time_refusals
    head = "server \"ref\", version: \"0.1.0\"\nset :port, 8080\n"

    # Unknown job (constant and bare)
    assert_refused(head + "post \"/a\" do\n  MissingJob.perform_later(x: 1)\n  text(\"ok\")\nend\n", /unknown job `MissingJob`/)
    assert_refused(head + "post \"/a\" do\n  perform_later(:MissingJob)\n  text(\"ok\")\nend\n", /unknown job `MissingJob`/)

    # Missing, extra, and wrong-type job args
    job_def = "job :WorkJob, args: { count: :i64, label: :string } do |count, label|\n  \"\#{count}:\#{label}\"\nend\n"
    assert_refused(head + job_def + "post \"/a\" do\n  WorkJob.perform_later(count: 1)\n  text(\"ok\")\nend\n", /missing required argument `label:`/)
    assert_refused(head + job_def + "post \"/a\" do\n  WorkJob.perform_later(count: 1, label: \"a\", extra: 2)\n  text(\"ok\")\nend\n", /has no argument `extra:`/)
    assert_refused(head + job_def + "post \"/a\" do\n  WorkJob.perform_later(count: \"bad\", label: \"a\")\n  text(\"ok\")\nend\n", /argument `count` should be i64/)

    # Unknown mailer, unknown email, bare mailer call without deliver_now/later, bad args
    mailer_def = <<~RUBY
      mailer :UserMailer, from: "hi@example.com" do
        email :hello, args: { to: :string } do |to|
          mail(to: to, subject: "Hi", text: "Hello")
        end
      end
    RUBY
    assert_refused(head + mailer_def + "post \"/a\" do\n  GhostMailer.hello(to: \"a@b.com\").deliver_now\n  text(\"ok\")\nend\n", /unknown mailer `GhostMailer`/)
    assert_refused(head + mailer_def + "post \"/a\" do\n  UserMailer.missing(to: \"a@b.com\").deliver_now\n  text(\"ok\")\nend\n", /has no email `missing`/)
    assert_refused(head + mailer_def + "post \"/a\" do\n  UserMailer.hello(to: \"a@b.com\")\n  text(\"ok\")\nend\n", /must end with `\.deliver_now` or `\.deliver_later`/)
    assert_refused(head + mailer_def + "post \"/a\" do\n  UserMailer.hello(to: 123).deliver_now\n  text(\"ok\")\nend\n", /argument `to` should be string/)
    assert_refused(head + mailer_def + "post \"/a\" do\n  UserMailer.hello.deliver_later\n  text(\"ok\")\nend\n", /missing required argument `to:`/)

    # mail(...) outside email block & missing text/html
    assert_refused(head + "get \"/a\" do\n  mail(to: \"a@b.com\", subject: \"s\", text: \"t\")\n  text(\"ok\")\nend\n", /can only be called inside a `mailer`'s `email` block/)
    assert_refused(head + <<~RUBY, /requires at least one of `text:` or `html:`/)
      mailer :BadMailer, from: "a@example.com" do
        email :empty, args: { to: :string } do |to|
          mail(to: to, subject: "No body")
        end
      end
    RUBY

    # Uncacheable route calling perform_later / deliver_later
    cache_src = <<~RUBY
      server "cache_ref", version: "0.1.0"
      set :port, 8080
      database :sqlite, path: "c.sqlite3"
      job :SideJob do "ok" end
      get "/cached", cache: :private do
        SideJob.perform_later
        text("ok")
      end
    RUBY
    assert_refused(cache_src, /cache: :private.*perform_later/)

    cache_mail_src = <<~RUBY
      server "cache_mail_ref", version: "0.1.0"
      set :port, 8080
      database :sqlite, path: "cm.sqlite3"
      mailer :NoteMailer, from: "a@example.com" do
        email :ping, args: { to: :string } do |to|
          mail(to: to, subject: "Ping", text: "Hi")
        end
      end
      get "/cached_mail", cache: :private do
        NoteMailer.ping(to: "a@example.com").deliver_later
        text("ok")
      end
    RUBY
    assert_refused(cache_mail_src, /cache: :private.*deliver_later/)
  end

  def test_named_before_action_skips_mailer_dev_routes
    src = <<~RUBY
      server "auth_mail", version: "0.1.0"
      set :port, 8080
      set :dev_mail_inbox, true
      before_action :require_auth do
        render plain: "unauthorized", status: :unauthorized
      end
      mailer :AuthMailer, from: "a@example.com" do
        email :hello, args: { to: :string } do |to|
          mail(to: to, subject: "Hi", text: "Hello")
        end
      end
      get "/secret" do
        text("secret")
      end
    RUBY
    ir, files = compile_src(src)
    assert ir["filter_skips"]
    main_rs = files["src/main.rs"]
    assert_includes main_rs, "fn axum_dsl_skip_match("
    assert_includes main_rs, 'axum_dsl_skip_match("/rails/mails", path)'
    assert_includes main_rs, 'axum_dsl_skip_match("/rails/mails/{id}", path)'
    assert_includes main_rs, 'axum_dsl_skip_match("/rails/mailers", path)'
    assert_includes main_rs, 'axum_dsl_skip_match("/rails/mailers/{mailer}/{email}", path)'
  end

  if ENV["AXUM_CARGO"] == "1"
    def free_port
      srv = TCPServer.new("127.0.0.1", 0)
      port = srv.addr[1]
      srv.close
      port
    end

    def wait_for_server(port, timeout: 15)
      deadline = Time.now + timeout
      loop do
        begin
          TCPSocket.new("127.0.0.1", port).close
          return true
        rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH
          raise "server on port #{port} did not start within #{timeout}s" if Time.now > deadline
          sleep 0.05
        end
      end
    end

    def http_req(port, method, path)
      uri = URI("http://127.0.0.1:#{port}#{path}")
      Net::HTTP.start(uri.host, uri.port) do |http|
        req = method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
        http.request(req)
      end
    end

    def poll_until(timeout: 10)
      deadline = Time.now + timeout
      loop do
        res = yield
        return res if res
        raise "condition not met within #{timeout}s" if Time.now > deadline
        sleep 0.05
      end
    end

    def build_binary(dir, src, migrations: {}, workspace: false)
      migrations.each do |rel, sql|
        full = File.join(dir, rel)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, sql)
      end
      app = File.join(dir, "app.rbst")
      File.write(app, src)
      out = File.join(dir, "out")
      cli = ["build", *(workspace ? ["--workspace"] : []), app, "-o", out]
      _o, err, st = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, RbConfig.ruby, EXE, *cli, chdir: ROOT)
      assert st.success?, "build failed:\n#{err}"
      target_dir = ENV["CARGO_TARGET_DIR"] || File.join(out, "target")
      bin_name = src[/server\s+"([^"]+)"/, 1]
      bin = File.join(target_dir, "release", bin_name)
      bin = File.join(target_dir, "debug", bin_name) unless File.executable?(bin)
      assert File.executable?(bin), "expected binary at #{bin}"
      [out, bin]
    end

    def test_cargo_e2e_sqlite_jobs_mailers_and_dev_inbox
      Dir.mktmpdir("solid_e2e_a") do |dir|
        src = <<~RUBY
          server "solid_e2e_a", version: "0.1.0"
          set :port, 8080
          set :dev_mail_inbox, true
          database :sqlite, path: "e2e_a.sqlite3"
          migrations "migrations"

          record :Event do
            field :id, :i64
            field :msg, :string
          end

          execute :insert_event, args: { msg: :string }, sql: "INSERT INTO events (msg) VALUES (:msg)"
          query :all_events, args: {}, returns: list(:Event), sql: "SELECT id, msg FROM events ORDER BY id ASC"

          job :RecordEvent, args: { msg: :string }, queue: :default, retries: 2 do |msg|
            insert_event(msg: msg)
          end

          mailer :WelcomeMailer, from: "noreply@example.com" do
            email :welcome, args: { to: :string, name: :string } do |to, name|
              mail(
                to: to,
                subject: "Welcome <\#{name}>",
                text: "Hello \#{name}",
                html: "<h1>Hello \#{name}</h1>"
              )
            end
          end

          before_action :require_auth do
            render plain: "unauthorized", status: :unauthorized
          end

          get "/secret" do
            text("secret")
          end

          post "/enqueue", skip: [:require_auth] do
            jid = RecordEvent.perform_later(msg: "from_job")
            text("\#{jid}")
          end

          get "/events", skip: [:require_auth] do
            json(all_events)
          end

          post "/welcome_now", skip: [:require_auth] do
            mid = WelcomeMailer.welcome(to: "now@example.com", name: "Ada").deliver_now
            text("\#{mid}")
          end

          post "/welcome_later", skip: [:require_auth] do
            WelcomeMailer.welcome(to: "later@example.com", name: "Grace").deliver_later
            text("queued")
          end
        RUBY
        out, bin = build_binary(dir, src, migrations: {
          "migrations/001_events.sql" => "CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, msg TEXT NOT NULL);"
        })
        port = free_port
        env = { "PORT" => port.to_s, "BIND" => "127.0.0.1", "JOBS_POLL_MS" => "50" }
        pid = Process.spawn(env, bin, chdir: out, out: File::NULL, err: File.join(dir, "srv.err"))
        begin
          wait_for_server(port)

          # 1. Enqueue durable SQLite job and poll until worker inserts the event row
          res_enq = http_req(port, :post, "/enqueue")
          assert_equal "200", res_enq.code
          assert_operator res_enq.body.to_i, :>=, 1

          events = poll_until do
            r = http_req(port, :get, "/events")
            rows = JSON.parse(r.body)
            rows if rows.any? { |row| row["msg"] == "from_job" }
          end
          assert_equal "from_job", events.first["msg"]

          # 2. Deliver now + deliver later (through durable rrails_jobs worker) -> inspect dev inbox
          res_now = http_req(port, :post, "/welcome_now")
          assert_equal "200", res_now.code
          res_later = http_req(port, :post, "/welcome_later")
          assert_equal "200", res_later.code

          mails = poll_until do
            r = http_req(port, :get, "/rails/mails?format=json")
            next nil unless r.code == "200"
            list = JSON.parse(r.body)
            list if list.size >= 2
          end
          recipients = mails.map { |m| m["to"] }.sort
          assert_equal ["later@example.com", "now@example.com"], recipients

          # 3. Detail view HTML escaping + sandboxed iframe
          detail = http_req(port, :get, "/rails/mails/1")
          assert_equal "200", detail.code
          assert_includes detail.body, "&lt;Ada&gt;"
          assert_includes detail.body, '<iframe sandbox=""'

          # 4. Mailer previews index & preview render
          idx = http_req(port, :get, "/rails/mailers")
          assert_equal "200", idx.code
          assert_includes idx.body, "WelcomeMailer"
          assert_includes idx.body, "/rails/mailers/welcome_mailer/welcome"

          prev = http_req(port, :get, "/rails/mailers/welcome_mailer/welcome?to=ada@example.com&name=Ada")
          assert_equal "200", prev.code
          assert_includes prev.body, "ada@example.com"
          assert_includes prev.body, "Welcome &lt;Ada&gt;"

          # 5. Protected app route still enforces before_action :require_auth while /rails/mails* bypassed it
          assert_equal "401", http_req(port, :get, "/secret").code
        ensure
          Process.kill("TERM", pid) rescue nil
          Process.wait(pid) rescue nil
        end
      end
    end

    def test_cargo_e2e_fail_closed_dev_inbox
      Dir.mktmpdir("solid_e2e_b") do |dir|
        src = <<~RUBY
          server "solid_e2e_b", version: "0.1.0"
          set :port, 8080
          mailer :ClosedMailer, from: "noreply@example.com" do
            email :hello, args: { to: :string } do |to|
              mail(to: to, subject: "Closed", text: "Secret")
            end
          end
          get "/health" do
            text("ok")
          end
        RUBY
        out, bin = build_binary(dir, src)
        port = free_port
        env = { "PORT" => port.to_s, "BIND" => "127.0.0.1", "AXUM_ENV" => nil, "RAILS_ENV" => nil }
        pid = Process.spawn(env, bin, chdir: out, out: File::NULL, err: File::NULL)
        begin
          wait_for_server(port)
          assert_equal "200", http_req(port, :get, "/health").code
          assert_equal "404", http_req(port, :get, "/rails/mails").code
          assert_equal "404", http_req(port, :get, "/rails/mailers").code
        ensure
          Process.kill("TERM", pid) rescue nil
          Process.wait(pid) rescue nil
        end
      end
    end

    def test_cargo_workspace_jobs_and_mailers_compile_locked
      Dir.mktmpdir("solid_e2e_ws") do |dir|
        src = <<~RUBY
          server "solid_ws_app", version: "0.1.0"
          set :port, 8080
          set :workspace, true
          set :dev_mail_inbox, true
          database :sqlite, path: "ws.sqlite3"
          execute :bump, args: { label: :string }, sql: "INSERT INTO logs (label) VALUES (:label)"
          job :LogJob, args: { label: :string } do |label|
            bump(label: label)
          end
          mailer :WsMailer, from: "ws@example.com" do
            email :notify, args: { to: :string } do |to|
              mail(to: to, subject: "WS", text: "Workspace")
            end
          end
          post "/go" do
            LogJob.perform_later(label: "ws")
            WsMailer.notify(to: "ws@example.com").deliver_later
            text("ok")
          end
        RUBY
        _out, bin = build_binary(dir, src, workspace: true)
        assert File.executable?(bin)
      end
    end

    def test_cargo_mysql_jobs_and_mailers_check_locked
      [false, true].each do |ws|
        label = ws ? "workspace" : "single"
        Dir.mktmpdir("solid_mysql_#{label}") do |dir|
          src = <<~RUBY
            server "solid_mysql_#{label}", version: "0.1.0"
            set :port, 8080
            #{ws ? "set :workspace, true" : ""}
            database :mysql, url: "mysql://root@127.0.0.1:3306/solid_test"
            job :CleanupJob, args: { batch_id: :i64 }, queue: :default, retries: 2 do |batch_id|
              batch_id
            end
            mailer :AlertMailer, from: "alerts@example.com" do
              email :ping, args: { to: :string } do |to|
                mail(to: to, subject: "Ping", text: "Pong")
              end
            end
            post "/trigger" do
              CleanupJob.perform_later(batch_id: 1)
              AlertMailer.ping(to: "ops@example.com").deliver_later
              text("ok")
            end
          RUBY
          app = File.join(dir, "app.rbst")
          out = File.join(dir, "out")
          File.write(app, src)
          _eo, ee, est = Open3.capture3(RbConfig.ruby, EXE, "build", "--emit-only", *(ws ? ["--workspace"] : []), app, "-o", out, chdir: ROOT)
          assert est.success?, "MySQL #{label} emit failed:\n#{ee}"
          _co, ce, cst = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "check", "--locked", chdir: out)
          assert cst.success?, "MySQL #{label} cargo check --locked (-Dwarnings) failed:\n#{ce}"
        end
      end
    end
  end
end
