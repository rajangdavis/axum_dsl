# frozen_string_literal: true

# Modular multi-crate Cargo workspace codegen (`set :workspace, true` / `--workspace`).
#
#   ruby -Ilib -Itest test/test_workspace.rb
require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require "axum_dsl"

class TestWorkspace < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.expand_path("../exe/axum_dsl", __dir__)
  NOTES = File.expand_path("../examples/notes/config/application.rbst", __dir__)
  LOGIN = File.expand_path("../examples/login/config/application.rbst", __dir__)

  def cargo_available?
    @cargo_available = system("cargo", "--version", out: File::NULL, err: File::NULL) if @cargo_available.nil?
    @cargo_available
  end

  def run_cli(*args, chdir: ROOT)
    Open3.capture3(RbConfig.ruby, EXE, *args, chdir: chdir)
  end

  def test_single_crate_mode_is_unchanged
    Dir.mktmpdir("ws_single") do |dir|
      app = File.join(dir, "app.rbst")
      File.write(app, <<~RUBY)
        server "plain", version: "0.1.0"
        set :port, 8080
        get "/ping" do
          text("pong")
        end
      RUBY
      ir = AxumDsl.read(app)
      refute ir["workspace"]
      files = AxumDsl::Emit.files(ir, app)
      assert files.key?("Cargo.toml")
      assert files.key?("src/main.rs")
      refute files.keys.any? { |k| k.start_with?("crates/") }

      # Explicit `set :workspace, false` matches omitted workspace byte-for-byte.
      app_false = File.join(dir, "app_false.rbst")
      File.write(app_false, <<~RUBY)
        server "plain", version: "0.1.0"
        set :port, 8080
        set :workspace, false
        get "/ping" do
          text("pong")
        end
      RUBY
      ir_false = AxumDsl.read(app_false)
      refute ir_false["workspace"]
      files_false = AxumDsl::Emit.files(ir_false, app_false)
      assert_equal files["Cargo.toml"], files_false["Cargo.toml"]
    end
  end

  def test_set_workspace_validation
    Dir.mktmpdir("ws_val") do |dir|
      bad = File.join(dir, "bad.rbst")
      File.write(bad, <<~RUBY)
        server "bad", version: "0.1.0"
        set :workspace, :yes
        get "/" do text("ok") end
      RUBY
      assert_raises(AxumDsl::CompileError) { AxumDsl.read(bad) }

      dup = File.join(dir, "dup.rbst")
      File.write(dup, <<~RUBY)
        server "dup", version: "0.1.0"
        set :workspace, true
        set :workspace, false
        get "/" do text("ok") end
      RUBY
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(dup) }
      assert_includes err.message, "duplicate `set :workspace`"
    end
  end

  def test_workspace_layout_without_and_with_database
    Dir.mktmpdir("ws_layout") do |dir|
      # Without DB: only crates/runtime and crates/app
      no_db = File.join(dir, "nodb.rbst")
      File.write(no_db, <<~RUBY)
        server "nodb", version: "0.1.0"
        set :port, 8080
        set :workspace, true
        get "/hi" do
          text("hello")
        end
      RUBY
      files = AxumDsl::Emit.files(AxumDsl.read(no_db), no_db)
      assert_includes files["Cargo.toml"], 'members = ["crates/runtime", "crates/app"]'
      assert_includes files["Cargo.toml"], 'default-members = ["crates/app"]'
      assert_includes files["Cargo.toml"], "[profile.release]"
      assert files.key?("crates/runtime/Cargo.toml")
      assert files.key?("crates/runtime/src/lib.rs")
      assert files.key?("crates/app/Cargo.toml")
      assert files.key?("crates/app/src/main.rs")
      refute files.key?("crates/db/Cargo.toml")
      refute_includes files["crates/runtime/Cargo.toml"], "rusqlite"
      refute_match(/^axum\s*=/, files["crates/runtime/Cargo.toml"])

      # With DB via CLI --workspace: includes crates/db and no duplicate [workspace]
      out = File.join(dir, "notes_out")
      _stdout, stderr, st = run_cli("build", "--workspace", "--emit-only", NOTES, "-o", out)
      assert st.success?, stderr
      root_toml = File.read(File.join(out, "Cargo.toml"))
      assert_equal 1, root_toml.scan(/^\[workspace\]\s*$/).size, "must not duplicate [workspace]:\n#{root_toml}"
      assert_includes root_toml, 'members = ["crates/runtime", "crates/db", "crates/app"]'
      assert File.file?(File.join(out, "crates/runtime/Cargo.toml"))
      assert File.file?(File.join(out, "crates/db/Cargo.toml"))
      assert File.file?(File.join(out, "crates/app/Cargo.toml"))
      refute_includes File.read(File.join(out, "crates/runtime/Cargo.toml")), "rusqlite"
      assert_includes File.read(File.join(out, "crates/db/Cargo.toml")), "rusqlite"
    end
  end

  def test_source_map_reports_both_app_and_db_diagnostics
    ir = AxumDsl.read(NOTES)
    ir["workspace"] = true
    files = AxumDsl::Emit.files(ir, NOTES)
    map = JSON.parse(files[AxumDsl::CargoBuild::MAP])

    app_range = map["ranges"].find { |r| r["file"] == "crates/app/src/main.rs" && r["what"].start_with?("route ") }
    db_range = map["ranges"].find { |r| r["file"] == "crates/db/src/lib.rs" && r["what"].start_with?("query ") }
    assert app_range, "expected mapped route range in crates/app/src/main.rs"
    assert db_range, "expected mapped query range in crates/db/src/lib.rs"

    io = StringIO.new
    app_msg = JSON.generate(
      reason: "compiler-message",
      message: {
        level: "error",
        message: "mismatched types",
        spans: [{ file_name: "crates/app/src/main.rs", line_start: app_range["from"], is_primary: true }],
        rendered: ""
      }
    )
    AxumDsl::CargoBuild.report(app_msg, map, io)
    assert_includes io.string, ":#{app_range['dsl_line']}: error: mismatched types (in #{app_range['what']}; generated crates/app/src/main.rs:#{app_range['from']})"

    io2 = StringIO.new
    db_msg = JSON.generate(
      reason: "compiler-message",
      message: {
        level: "error",
        message: "cannot find value",
        spans: [{ file_name: "crates/db/src/lib.rs", line_start: db_range["from"], is_primary: true }],
        rendered: ""
      }
    )
    AxumDsl::CargoBuild.report(db_msg, map, io2)
    assert_includes io2.string, ":#{db_range['dsl_line']}: error: cannot find value (in #{db_range['what']}; generated crates/db/src/lib.rs:#{db_range['from']})"
  end

  def test_dev_session_binary_resolves_workspace_app_manifest
    Dir.mktmpdir("ws_dev") do |dir|
      FileUtils.mkdir_p(File.join(dir, "crates", "app"))
      FileUtils.mkdir_p(File.join(dir, "target", "debug"))
      File.write(File.join(dir, "Cargo.toml"), "[workspace]\nmembers = [\"crates/runtime\", \"crates/app\"]\n")
      File.write(File.join(dir, "crates", "app", "Cargo.toml"), "[package]\nname = \"mywsapp\"\nversion = \"0.1.0\"\n")
      bin = File.join(dir, "target", "debug", "mywsapp")
      File.write(bin, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, bin)

      old_target = ENV["CARGO_TARGET_DIR"]
      ENV.delete("CARGO_TARGET_DIR")
      session = AxumDsl::Dev::Session.new("app.rbst", dir, false, ->(_) { true }, StringIO.new)
      assert_equal File.expand_path(bin), session.send(:binary)
    ensure
      ENV["CARGO_TARGET_DIR"] = old_target if old_target
    end
  end

  def test_console_fresh_tracks_workspace_crates_files
    Dir.mktmpdir("ws_console") do |dir|
      FileUtils.mkdir_p(File.join(dir, "crates", "app", "src"))
      bin = File.join(dir, "mybin")
      File.write(File.join(dir, "Cargo.toml"), "[workspace]\n")
      File.write(File.join(dir, "Cargo.lock"), "")
      main_rs = File.join(dir, "crates", "app", "src", "main.rs")
      File.write(main_rs, "fn main() {}")
      File.write(bin, "bin")

      old = Time.now - 20
      File.utime(old, old, File.join(dir, "Cargo.toml"), File.join(dir, "Cargo.lock"), main_rs)
      assert AxumDsl::Console.fresh?(bin, dir)

      newer = Time.now + 10
      File.utime(newer, newer, main_rs)
      refute AxumDsl::Console.fresh?(bin, dir)
    end
  end

  def test_emit_diff_summarizes_workspace_route_change
    Dir.mktmpdir("ws_diff") do |dir|
      app = File.join(dir, "app.rbst")
      src1 = <<~RUBY
        server "diffws", version: "0.1.0"
        set :port, 8080
        set :workspace, true
        get "/hello" do
          text("hello")
        end
      RUBY
      File.write(app, src1)
      before = AxumDsl::Emit.files(AxumDsl.read(app), app)
      after = AxumDsl::EmitDiff.compile(app, "app.rbst" => src1.sub('"hello"', '"hello world"'))
      res = AxumDsl::EmitDiff.compare(before, after)
      assert_equal 1, res[:summary].size, res[:summary].inspect
      assert_match(/\Achanged: route `get \/hello`/, res[:summary].first)
    end
  end


  def test_publish_rust_preserves_strings_comments_trait_impls_nested_fns_and_generic_tuples
    src = <<~'RS'.lines.map(&:chomp)
      struct Settings {
          port: u16,
          r#type: String,
      }
      struct Pair(std::collections::HashMap<String, i64>, Option<u64>);
      const RAW: &str = r#"
      fn not_a_fn() {}
      struct NotAStruct {
      }
      "#;
      /*
      fn commented_out() {}
      */
      impl std::fmt::Display for Pair {
          fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
              fn inner_helper() {}
              write!(f, "{:?}", self.1)
          }
      }
      impl Pair {
          fn count(&self) -> usize {
              fn nested() -> usize { 1 }
              self.0.len() + nested()
          }
      }
      fn outer() -> &'static str {
          let s = "
      const NOT_A_CONST: i32 = 1;
      ";
          fn nested_in_fn() {}
          s
      }
    RS
    out = AxumDsl::EmitWorkspace.publish_rust(src).join("\n")
    assert_includes out, "pub struct Settings {"
    assert_includes out, "    pub port: u16,"
    assert_includes out, "    pub r#type: String,"
    assert_includes out, "pub struct Pair(pub std::collections::HashMap<String, i64>, pub Option<u64>);"
    assert_includes out, "pub const RAW: &str = r#\""
    assert_includes out, "\nfn not_a_fn() {}"
    assert_includes out, "\nstruct NotAStruct {"
    assert_includes out, "\nfn commented_out() {}"
    assert_includes out, "impl std::fmt::Display for Pair {\n    fn fmt("
    refute_includes out, "pub fn fmt("
    assert_includes out, "impl Pair {\n    pub fn count("
    assert_includes out, "        fn nested() -> usize { 1 }"
    refute_includes out, "pub fn nested("
    assert_includes out, "pub fn outer() -> &'static str {"
    assert_includes out, "\nconst NOT_A_CONST: i32 = 1;"
    assert_includes out, "    fn nested_in_fn() {}"
    refute_includes out, "pub fn nested_in_fn("
  end

  def test_source_map_line_numbers_stay_exact_across_multiline_response_exprs
    Dir.mktmpdir("ws_map_nl") do |dir|
      app = File.join(dir, "app.rbst")
      File.write(app, <<~RUBY)
        server "mapnl", version: "0.1.0"
        set :port, 8080
        set :workspace, true

        get "/first" do
          status(201)
          headers("X-Demo" => "1")
          text("created")
        end

        get "/second" do
          text("second")
        end
      RUBY
      files = AxumDsl::Emit.files(AxumDsl.read(app), app)
      map = JSON.parse(files[AxumDsl::CargoBuild::MAP])
      app_lines = files["crates/app/src/main.rs"].lines
      second = map["ranges"].find { |r| r["what"] == "route `get /second`" }
      assert second, "expected route `get /second` range"
      assert_equal "crates/app/src/main.rs", second["file"]
      assert_match(/async fn route_2\(/, app_lines[second["from"] - 1],
                   "expected line #{second['from']} to start route_2; got: #{app_lines[second['from'] - 1].inspect}")
    end
  end

  def test_runtime_tokio_features_are_self_contained
    base = { "builtins" => [] }
    assert_equal %w[macros signal], AxumDsl::EmitWorkspace.runtime_tokio_features(base)

    og = { "builtins" => ["opengraph_unfurl"] }
    feats_og = AxumDsl::EmitWorkspace.runtime_tokio_features(og)
    assert_includes feats_og, "net"
    assert_includes feats_og, "time"

    disk = { "builtins" => ["active_storage_disk_upload"] }
    assert_includes AxumDsl::EmitWorkspace.runtime_tokio_features(disk), "fs"
  end

  def test_cli_emit_diff_supports_workspace_and_check_refuses_workspace
    Dir.mktmpdir("ws_cli") do |dir|
      app = File.join(dir, "app.rbst")
      src = <<~RUBY
        server "cliws", version: "0.1.0"
        set :port, 8080
        get "/ping" do
          text("pong")
        end
      RUBY
      File.write(app, src)
      out = File.join(dir, "emitted")
      _o, e, st = run_cli(app, "-o", out, "--workspace")
      assert st.success?, e

      diff_out, diff_err, diff_st = run_cli("emit-diff", "--workspace", app, "--against", out)
      assert diff_st.success?, "expected identical workspace emit-diff:\n#{diff_out}\n#{diff_err}"

      _co, _ce, cst = run_cli("check", "--workspace", app)
      refute cst.success?, "expected check --workspace to be refused"
    end
  end

  def test_db_front_app_compiles_locked_passes_schema_check_and_rebuilds_incrementally
    skip "set AXUM_CARGO=1 to run Cargo workspace tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    Dir.mktmpdir("ws_inc") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db", "migrate"))
      File.write(File.join(dir, "db", "migrate", "001_init.sql"), <<~SQL)
        CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL);
      SQL
      app = File.join(dir, "application.rbst")
      out = File.join(dir, "out")
      make_dsl = lambda do |greeting|
        <<~RUBY
          server "ws_inc_app", version: "0.1.0"
          set :port, 8097
          set :rust, :none
          set :workspace, true
          use_layer :front, cache_mb: 0

          database :sqlite, path: "items.sqlite3", env: "DATABASE_PATH"
          migrations "db/migrate"

          record :Item do
            field :id, :i64
            field :title, :string
            def shout = title.upcase
          end

          query :list_items, args: {}, returns: list(:Item), sql: "SELECT id, title FROM items ORDER BY id DESC"
          execute :add_item, args: { title: :string }, sql: "INSERT INTO items (title) VALUES (:title)"

          get "/up" do
            render plain: #{greeting.inspect}, status: :ok
          end

          get "/items" do
            rows = list_items
            json(rows.map { |r| json_object("id" => r.id, "shout" => r.shout) })
          end

          post "/items" do
            add_item(title: "demo")
            render plain: "created", status: :created
          end
        RUBY
      end

      File.write(app, make_dsl.call("ok"))
      _o, e, st = run_cli("schema-check", app, "-o", out)
      assert st.success?, "initial build + schema-check failed:\n#{e}"

      # Backdate all emitted crate files so mtime comparison is deterministic even on coarse filesystems.
      past = Time.now - 60
      stable_paths = [
        File.join(out, "Cargo.toml"),
        File.join(out, "crates/runtime/Cargo.toml"),
        File.join(out, "crates/runtime/src/lib.rs"),
        File.join(out, "crates/db/Cargo.toml"),
        File.join(out, "crates/db/src/lib.rs")
      ]
      app_main = File.join(out, "crates/app/src/main.rs")
      File.utime(past, past, *stable_paths, app_main)
      before_mtimes = stable_paths.to_h { |p| [p, File.mtime(p)] }
      app_mtime_before = File.mtime(app_main)

      # Edit ONLY the route response string and re-emit into the same out dir.
      File.write(app, make_dsl.call("ok-v2"))
      _o2, e2, st2 = run_cli("build", "--emit-only", app, "-o", out)
      assert st2.success?, "re-emit failed:\n#{e2}"

      stable_paths.each do |p|
        assert_equal before_mtimes[p], File.mtime(p), "expected unchanged mtime for #{p}"
      end
      refute_equal app_mtime_before, File.mtime(app_main), "expected crates/app/src/main.rs to update"

      # Incremental cargo build --locked under -Dwarnings: must NOT recompile axum_dsl_runtime or axum_dsl_db.
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      _co, ce, cst = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "build", "--locked", chdir: out)
      elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
      assert cst.success?, "incremental cargo build failed:\n#{ce}"
      compiled = ce.lines.grep(/^\s*Compiling\s+/)
      assert compiled.any? { |l| l.include?("ws_inc_app") }, "expected ws_inc_app to compile; got:\n#{ce}"
      refute compiled.any? { |l| l.include?("axum_dsl_runtime") }, "must NOT recompile axum_dsl_runtime:\n#{ce}"
      refute compiled.any? { |l| l.include?("axum_dsl_db") }, "must NOT recompile axum_dsl_db:\n#{ce}"
      $stderr.puts "workspace incremental rebuild (ws_inc_app): #{elapsed_ms} ms (#{compiled.map(&:strip).join(', ')})"
    end
  end

  def test_full_feature_login_and_response_cache_workspace_compile_locked
    skip "set AXUM_CARGO=1 to run Cargo workspace tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    Dir.mktmpdir("ws_login") do |dir|
      out = File.join(dir, "login_out")
      _o, e, st = run_cli("build", "--workspace", LOGIN, "-o", out)
      assert st.success?, "login --workspace build failed:\n#{e}"
    end
  end

  def test_sibling_chirps_and_campfire_compile_in_workspace_mode
    skip "set AXUM_CARGO=1 to run Cargo workspace tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    chirps = File.expand_path("../../chirps_axum_dsl/config/application.rbst", __dir__)
    if File.file?(chirps)
      Dir.mktmpdir("ws_chirps") do |dir|
        _o, e, st = run_cli("schema-check", "--workspace", chirps, "-o", dir)
        assert st.success?, "chirps_axum_dsl --workspace schema-check failed:\n#{e}"
      end
    end

    campfire = File.expand_path("../../campfire_axum_dsl/config/application.rbst", __dir__)
    if File.file?(campfire)
      Dir.mktmpdir("ws_campfire") do |dir|
        _o, e, st = run_cli("schema-check", "--workspace", campfire, "-o", dir)
        assert st.success?, "campfire_axum_dsl --workspace schema-check failed:\n#{e}"
      end
    end
  end
end
