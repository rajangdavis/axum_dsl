# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require "axum_dsl"

class TestDbMysql < Minitest::Test
  def read_dsl(src, schema_rb: nil, migrations: nil)
    Dir.mktmpdir("mysql_dsl") do |dir|
      if schema_rb
        FileUtils.mkdir_p(File.join(dir, "db"))
        File.write(File.join(dir, "db", "schema.rb"), schema_rb)
      end
      if migrations
        FileUtils.mkdir_p(File.join(dir, "db", "migrate"))
        migrations.each { |name, sql| File.write(File.join(dir, "db", "migrate", name), sql) }
      end
      path = File.join(dir, "app.rbst")
      File.write(path, src)
      ir = AxumDsl.read(path)
      files = AxumDsl::Emit.files(ir, path)
      [ir, files]
    end
  end

  def test_placeholder_rewriting_including_repeated_and_quoted
    sql = "SELECT id FROM users WHERE name = :q OR bio = :q AND note != ':q' /* :ignored */ AND id > :min -- :comment\n"
    rewritten, order = AxumDsl::Db::Mysql.rewrite_placeholders(sql)
    assert_equal "SELECT id FROM users WHERE name = ? OR bio = ? AND note != ':q' /* :ignored */ AND id > ? -- :comment\n", rewritten
    assert_equal %w[q q min], order
  end

  def test_mysql_database_ir_and_defaults
    src = <<~RUBY
      server "my_app", version: "0.1.0"
      set :port, 8080
      database :mysql, url: "mysql://user:pass@127.0.0.1:3306/app", env: "DATABASE_URL", pool: 20
      query :one, args: {}, returns: :i64, sql: "SELECT 1"
      get "/up" do
        text("\#{one()}")
      end
    RUBY
    ir, files = read_dsl(src)
    assert_equal "mysql", ir["database"]["adapter"]
    assert_equal "mysql://user:pass@127.0.0.1:3306/app", ir["database"]["url"]
    assert_equal "DATABASE_URL", ir["database"]["env"]
    assert_equal 20, ir["database"]["pool"]

    cargo = files["Cargo.toml"]
    assert_includes cargo, 'sqlx = { version = "0.8", default-features = false, features = ["mysql", "runtime-tokio", "tls-rustls-ring-webpki"] }'
    refute_includes cargo, "rusqlite"

    main = files["src/main.rs"]
    assert_includes main, "DB_POOL: std::sync::OnceLock<::sqlx::MySqlPool>"
    assert_includes main, "db_schema_check().await"
    assert_includes main, ".unwrap_or(20u32)"
    assert_includes main, ".test_before_acquire(false)"
  end

  def test_mysql_env_only_default_pool_32
    src = <<~RUBY
      server "env_only", version: "0.1.0"
      set :port, 8080
      database :mysql, env: "DATABASE_URL"
      query :one, args: {}, returns: :i64, sql: "SELECT 1"
      get "/up" do
        text("\#{one()}")
      end
    RUBY
    ir, files = read_dsl(src)
    assert_nil ir["database"]["url"]
    assert_equal "DATABASE_URL", ir["database"]["env"]
    assert_equal 32, ir["database"]["pool"]
    assert_includes files["src/main.rs"], "environment variable {} is not set or empty"
    assert_includes files["src/main.rs"], ".unwrap_or(32u32)"
  end

  def test_mysql_validation_refusals
    bad_cases = {
      bad_url_scheme: 'database :mysql, url: "postgres://localhost/db"',
      zero_pool: 'database :mysql, env: "DATABASE_URL", pool: 0',
      sqlite_pool: 'database :sqlite, path: "a.db", pool: 10',
      sqlite_missing_path: 'database :sqlite, env: "DATABASE_PATH"'
    }
    bad_cases.each do |label, db_line|
      src = <<~RUBY
        server "bad", version: "0.1.0"
        set :port, 8080
        #{db_line}
        query :one, args: {}, returns: :i64, sql: "SELECT 1"
        get "/up" do
          text("\#{one()}")
        end
      RUBY
      assert_raises(AxumDsl::CompileError, "expected CompileError for #{label}") { read_dsl(src) }
    end
  end

  def test_mysql_schema_rb_virtual_table_refused
    schema = <<~RUBY
      ActiveRecord::Schema.define do
        create_table "notes" do |t|
          t.text "body"
        end
        create_virtual_table "notes_fts", "fts5", ["body"]
      end
    RUBY
    src = <<~RUBY
      server "bad_fts", version: "0.1.0"
      set :port, 8080
      database :mysql, env: "DATABASE_URL"
      schema "db/schema.rb"
      query :one, args: {}, returns: :i64, sql: "SELECT 1"
      get "/up" do
        text("\#{one()}")
      end
    RUBY
    err = assert_raises(AxumDsl::CompileError) { read_dsl(src, schema_rb: schema) }
    assert_match(/SQLite-only/i, err.message)
  end

  def test_mysql_end_to_end_emission_single_and_workspace
    schema = sample_schema_rb
    %w[single workspace].each do |mode|
      src = sample_mysql_dsl(workspace: mode == "workspace")
      ir, files = read_dsl(src, schema_rb: schema)
      assert_equal "mysql", ir["database"]["adapter"]

      if mode == "single"
        main = files["src/main.rs"]
        assert_includes main, "CREATE TABLE IF NOT EXISTS `users`"
        assert_includes main, "ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;"
        assert_includes main, "INSERT INTO users (email, password_digest, created_at, updated_at) VALUES (?, ?,"
        assert_includes main, ".last_insert_id() as i64"
        assert_includes main, 'db_tx("transaction", move |__tx: &mut DbTxConn| Box::pin(async move {'
        assert_includes main, "let _ = __tx.rollback().await;"
        assert_includes main, "let mut has_code = false;"
        assert_includes main, "fn axum_dsl_bcrypt_digest(plain: &str, blank: Option<&str>) -> Result<String, AppError>"
      else
        assert files.key?("crates/db/Cargo.toml")
        assert files.key?("crates/db/src/lib.rs")
        assert_includes files["crates/db/Cargo.toml"], 'sqlx = { version = "0.8"'
        assert_includes files["crates/db/src/lib.rs"], "pub type DbTxConn = ::sqlx::MySqlConnection;"
        assert_includes files["crates/db/src/lib.rs"], "pub async fn db_tx"
        assert_includes files["crates/db/src/lib.rs"], "pub fn axum_dsl_bcrypt_digest(plain: &str, blank: Option<&str>) -> Result<String, AppError>"
        assert_includes files["crates/app/src/main.rs"], "db_schema_check().await"
        refute_includes files["crates/app/Cargo.toml"], "sqlx"
      end
    end
  end

  if ENV["AXUM_CARGO"] == "1"
    def test_cargo_check_single_crate_and_workspace_under_deny_warnings
      schema = sample_schema_rb
      [false, true].each do |ws|
        label = ws ? "workspace" : "single"
        Dir.mktmpdir("mysql_cargo_#{label}") do |dir|
          FileUtils.mkdir_p(File.join(dir, "db"))
          File.write(File.join(dir, "db", "schema.rb"), schema)
          app = File.join(dir, "app.rbst")
          out = File.join(dir, "out")
          File.write(app, sample_mysql_dsl(workspace: ws))

          exe = File.expand_path("../exe/axum_dsl", __dir__)
          _eo, ee, est = Open3.capture3(RbConfig.ruby, exe, "build", "--emit-only", app, "-o", out)
          assert est.success?, "MySQL #{label} build --emit-only failed:\n#{ee}"

          _co, ce, cst = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "check", "--locked", chdir: out)
          assert cst.success?, "MySQL #{label} cargo check --locked failed:\n#{ce}"
        end
      end
    end
  end

  private

  def sample_schema_rb
    <<~RUBY
      ActiveRecord::Schema[8.0].define(version: 20260101000000) do
        create_table "users", id: :bigint do |t|
          t.string "email", limit: 191, null: false
          t.string "bio"
          t.string "password_digest", null: false
          t.boolean "active", default: true, null: false
          t.timestamps
          t.index ["email"], name: "idx_users_email", unique: true
        end

        create_table "notes", id: :bigint do |t|
          t.bigint "user_id", null: false
          t.string "title", null: false
          t.timestamps
          t.index ["user_id"], name: "idx_notes_user_id"
        end

        add_foreign_key "notes", "users", on_delete: :cascade
      end
    RUBY
  end

  def sample_mysql_dsl(workspace:)
    <<~RUBY
      server "#{workspace ? 'mysql_ws_app' : 'mysql_single_app'}", version: "0.1.0"
      set :port, 8098
      set :rust, :none
      #{workspace ? 'set :workspace, true' : ''}

      database :mysql, url: "mysql://root@127.0.0.1:3306/demo", env: "DATABASE_URL", pool: 16
      schema "db/schema.rb"

      model :User, table: :users do
        has_secure_password

        record :UserRow do
          field :id, :i64
          field :email, :string
          field :bio, :string, optional: true
          field :active, :bool
          field :created_at, :time
          field :notes, list(:NoteRow), from: :notes_for_user
        end

        query :create_user, args: { email: :string, password: :string }, returns: :i64 do
          insert!(email: arg(:email), password: arg(:password), returning: :id)
        end

        query :find_user, args: { id: :i64 }, returns: :UserRow? do
          where(id: arg(:id)).select(:id, :email, :bio, :active, :created_at)
        end

        query :search_users, args: { q: :string }, returns: list(:UserRow), sql: <<~SQL
          SELECT id, email, bio, active, created_at FROM users WHERE email = :q OR bio = :q ORDER BY id DESC
        SQL

        query :user_exists, args: { email: :string }, returns: :bool do
          where(email: arg(:email)).exists?
        end


        execute :rename_user, args: { id: :i64, bio: :string }, sql: "UPDATE users SET bio = :bio WHERE id = :id"
      end

      model :Note, table: :notes do
        record :NoteRow do
          field :id, :i64
          field :title, :string
        end

        query :notes_for_user, args: { id: :i64 }, returns: list(:NoteRow), sql: <<~SQL
          SELECT id, title FROM notes WHERE user_id = :id ORDER BY id ASC
        SQL

        query :create_note, args: { user_id: :i64, title: :string }, returns: :i64 do
          insert!(user_id: arg(:user_id), title: arg(:title), returning: :id)
        end
      end

      params :UserIdParams do
        field :id, :i64, in: :path
      end

      params :CreateUserParams do
        field :email, :string
        field :password, :string
        field :title, :string
      end

      get "/users/:id", params: :UserIdParams do
        u = find_user(id: params[:id])
        if u.nil?
          render plain: "not found", status: :not_found
        else
          json(u)
        end
      end

      get "/search" do
        json(search_users(q: "alice"))
      end


      get "/exists" do
        ok = user_exists(email: "alice@example.com")
        render plain: ok ? "yes" : "no", status: :ok
      end

      post "/users", params: :CreateUserParams do
        email = params[:email]
        password = params[:password]
        title = params[:title]
        uid = transaction do
          id = create_user(email: email, password: password)
          create_note(user_id: id, title: title)
          rename_user(id: id, bio: "welcome")
          id
        end
        render plain: "\#{uid}", status: :created
      end
    RUBY
  end
end
