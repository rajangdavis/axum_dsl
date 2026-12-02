# frozen_string_literal: true

# Wave 6 end-to-end integration test: encrypted cookies, use_layer :force_ssl, send_data,
# fresh_when / stale?, redirect_to(allow_other_host:), and RRecord parity (sum, average,
# minimum, maximum, pluck, ids, none, increment!, decrement!, touch, find_or_create_by,
# includes, dependent: :nullify / :restrict_with_error / :restrict_with_exception, counter_cache:).
# Verifies both single-crate Emit and multi-crate EmitWorkspace, plus AXUM_CARGO=1
# `cargo check --locked` under RUSTFLAGS=-Dwarnings.
#
#   ruby -Ilib -Itest test/test_w6_integration.rb
#   AXUM_CARGO=1 ruby -Ilib -Itest test/test_w6_integration.rb
require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require "axum_dsl"

class TestW6Integration < Minitest::Test
  APP_SRC = <<~'RB'
    server "w6_parity_app", version: "0.1.0"
    set :port, 8080
    setting :app_secret, env: "APP_SECRET"
    cookies secret: :app_secret
    use_layer :force_ssl, hsts_max_age: 31_536_000, subdomains: true, preload: true, except_paths: ["/up"], enabled_env: "APP_FORCE_SSL"
    database :sqlite, path: "w6.sqlite3"

    table :users do
      field :id, :i64
      field :name, :string
      field :articles_count, :i64
    end

    table :articles do
      field :id, :i64
      field :author_id, :i64, optional: true
      field :title, :string
      field :views, :i64
      field :price, :f64
      field :published, :bool
      field :published_at, :time, optional: true
      field :created_at, :time
      field :updated_at, :time
    end

    table :comments do
      field :id, :i64
      field :article_id, :i64
      field :body, :string
    end

    table :audits do
      field :id, :i64
      field :article_id, :i64
      field :note, :string
    end

    model :User, table: :users do
      has_many :articles, model: :Article, foreign_key: :author_id, dependent: :nullify
    end

    model :Article, table: :articles do
      belongs_to :author, model: :User, foreign_key: :author_id, counter_cache: true
      has_many :comments, model: :Comment, foreign_key: :article_id, dependent: :restrict_with_error
      has_many :audits, model: :Audit, foreign_key: :article_id, dependent: :restrict_with_exception
    end

    model :Comment, table: :comments do
      belongs_to :article, model: :Article, foreign_key: :article_id
    end

    model :Audit, table: :audits do
      belongs_to :article, model: :Article, foreign_key: :article_id
    end

    params :SecretBody do
      field :token, :string
    end

    params :RedirectQuery do
      field :next_url, :string, in: :query
    end

    params :ArticleMut do
      field :id, :i64
      field :title, :string
      field :delta, :i64
    end

    params :IdPath do
      field :id, :i64, in: :path
    end

    get "/up" do
      text("ok")
    end

    post "/session", params: :SecretBody do
      set_cookie :vault, params[:token], encrypted: true, http_only: true, same_site: :lax
      set_cookie :vault_alt, params[:token], format: :encrypted
      text("stored")
    end

    get "/session" do
      v = cookie(:vault, encrypted: true) || ""
      a = cookie(:vault_alt, format: :encrypted) || ""
      text("#{v}:#{a}")
    end

    get "/export.csv" do
      csv = "id,title\n1,Hello\n"
      send_data(csv, content_type: "text/csv; charset=utf-8", filename: "articles.csv", disposition: :attachment)
    end

    get "/fresh" do
      fresh_when(etag: "articles-v1", last_modified: 1_700_000_000)
      html("<p>fresh content</p>")
    end

    get "/stale" do
      if stale?(etag: "articles-v2", last_modified: 1_700_000_000)
        text("recomputed")
      else
        head(:not_modified)
      end
    end

    get "/jump", params: :RedirectQuery do
      redirect_to(params[:next_url], allow_other_host: true)
    end

    get "/safe_jump", params: :RedirectQuery do
      redirect_to(params[:next_url], allow_other_host: false)
    end

    get "/stats" do
      tot = Article.where(published: true).sum(:views)
      avg = Article.average(:price) || 0.0
      lo = Article.minimum(:views) || 0
      hi = Article.maximum(:views) || 0
      empty_n = Article.none.count
      titles = Article.where(published: true).order(id: :desc).limit(5).pluck(:title)
      ids = Article.where(published: true).ids
      rows = Article.where(published: true).includes(:comments).all
      text("#{tot}:#{avg}:#{lo}:#{hi}:#{empty_n}:#{titles.length}:#{ids.length}:#{rows.length}")
    end

    post "/mutate", params: :ArticleMut do
      Article.where(id: params[:id]).increment!(:views)
      Article.where(id: params[:id]).increment!(:views, params[:delta])
      Article.where(id: params[:id]).decrement!(:price, 1.5)
      Article.where(id: params[:id]).touch
      Article.where(id: params[:id]).touch(:published_at)
      row = Article.where(published: true).find_or_create_by(title: params[:title], views: 0, price: 1.0, published: true)
      json(row)
    end

    delete "/users/:id", params: :IdPath do
      transaction do
        User.where(id: params[:id]).destroy
      end
      head(:no_content)
    end

    delete "/articles/:id", params: :IdPath do
      transaction do
        Article.where(id: params[:id]).destroy
      end
      head(:no_content)
    end
  RB

  def write_tree(dir, files)
    files.each do |rel, content|
      full = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, content)
    end
  end

  def test_full_w6_app_emits_single_and_workspace_cleanly
    Dir.mktmpdir("w6_int") do |dir|
      app = File.join(dir, "app.rbst")
      File.write(app, APP_SRC)
      ir = AxumDsl.read(app)

      assert_includes ir["cookies"]["read_formats"], "encrypted"
      assert_includes ir["cookies"]["set_formats"], "encrypted"
      assert ir["layers"].any? { |l| l["name"] == "force_ssl" }
      assert_includes ir["builtins"], "send_data"
      assert_includes ir["builtins"], "fresh_when"
      assert_includes ir["builtins"], "stale?"
      assert_includes ir["builtins"], "safe_redirect"
      assert ir["queries"].any? { |q| q["shape"] == "scalar_list" && q["type"] == "string" }
      assert ir["queries"].any? { |q| q["shape"] == "scalar_list" && q["type"] == "i64" }
      assert ir["queries"].any? { |q| q["find_or_create"] }
      assert ir["queries"].any? { |q| q["restrict_checks"]&.size == 2 }
      assert ir["queries"].any? { |q| q["includes"]&.size == 1 }

      single = AxumDsl::Emit.files(ir, app)
      main_rs = single.fetch("src/main.rs")
      cargo_toml = single.fetch("Cargo.toml")
      assert_includes cargo_toml, 'aes-gcm = "0.11"'
      assert_includes main_rs, "fn axum_dsl_cookie_encrypt("
      assert_includes main_rs, "fn axum_dsl_cookie_decrypt("
      assert_includes main_rs, "async fn axum_dsl_force_ssl("
      assert_includes main_rs, "fn axum_dsl_send_data("
      assert_includes main_rs, "fn axum_dsl_fresh_when_method("
      assert_includes main_rs, "fn axum_dsl_stale("
      assert_includes main_rs, "fn axum_dsl_safe_redirect("
      assert_includes main_rs, "INSERT OR IGNORE INTO articles"
      assert_includes main_rs, "UPDATE articles SET author_id = NULL"
      assert_includes main_rs, "DeleteRestrictionError: "

      ws = AxumDsl::EmitWorkspace.files(ir, app)
      rt_rs = ws.fetch("crates/runtime/src/lib.rs")
      rt_toml = ws.fetch("crates/runtime/Cargo.toml")
      db_rs = ws.fetch("crates/db/src/lib.rs")
      app_rs = ws.fetch("crates/app/src/main.rs")
      assert_includes rt_toml, 'aes-gcm = "0.11"'
      assert_includes rt_rs, "pub async fn axum_dsl_force_ssl("
      assert_includes rt_rs, "pub fn axum_dsl_send_data("
      assert_includes rt_rs, "pub fn axum_dsl_fresh_when_method("
      assert_includes rt_rs, "pub fn axum_dsl_safe_redirect("
      assert_includes db_rs, "INSERT OR IGNORE INTO articles"
      assert_includes app_rs, "axum_dsl_force_ssl"
    end
  end

  def test_w6_compile_time_refusals
    Dir.mktmpdir("w6_refuse") do |dir|
      bad_cookie = File.join(dir, "bad_cookie.rbst")
      File.write(bad_cookie, <<~RB)
        server "bad", version: "0.1.0"
        set :port, 8080
        setting :secret, env: "SECRET"
        cookies secret: :secret
        get "/" do
          text(cookie(:tok, encrypted: true, signed: false) || "")
        end
      RB
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(bad_cookie) }
      assert_includes err.message, "encrypted: true` cannot be combined with `signed: false"

      bad_ssl = File.join(dir, "bad_ssl.rbst")
      File.write(bad_ssl, <<~RB)
        server "bad", version: "0.1.0"
        set :port, 8080
        use_layer :force_ssl, hsts_max_age: -5
        get "/" do text("ok") end
      RB
      err2 = assert_raises(AxumDsl::CompileError) { AxumDsl.read(bad_ssl) }
      assert_includes err2.message, "hsts_max_age:"
    end
  end

  def test_w6_single_and_workspace_cargo_check_zero_warnings
    skip "set AXUM_CARGO=1 to run cargo check verification" unless ENV["AXUM_CARGO"] == "1"

    Dir.mktmpdir("w6_cargo") do |dir|
      app = File.join(dir, "app.rbst")
      File.write(app, APP_SRC)
      ir = AxumDsl.read(app)

      single_dir = File.join(dir, "single")
      write_tree(single_dir, AxumDsl::Emit.files(ir, app))
      AxumDsl::Lockfile.pin(single_dir, AxumDsl::Emit::VETTED_LOCK)
      _out, err, status = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "check", "--locked", chdir: single_dir)
      assert status.success?, "single-crate cargo check failed:\n#{err}"

      ws_dir = File.join(dir, "workspace")
      write_tree(ws_dir, AxumDsl::EmitWorkspace.files(ir, app))
      AxumDsl::Lockfile.pin(ws_dir, AxumDsl::Emit::VETTED_LOCK)
      _out2, err2, status2 = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "check", "--locked", chdir: ws_dir)
      assert status2.success?, "workspace cargo check failed:\n#{err2}"
    end
  end
end
