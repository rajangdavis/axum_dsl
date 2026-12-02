# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "axum_dsl"
require "axum_dsl/generators"

class TestGenerators < Minitest::Test
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  def assert_compiles(dir)
    app = File.join(dir, "config/application.rbst")
    ir = AxumDsl.read(app)
    files = AxumDsl::Emit.files(ir, app)
    assert files["src/main.rs"], "expected emitted src/main.rs"
    ir
  end

  def test_new_default_app_compiles_cleanly
    Dir.mktmpdir("gen_new") do |dir|
      out, err, st = Open3.capture3(RbConfig.ruby, EXE, "new", "blog", "-o", dir)
      assert st.success?, err
      assert_includes out, "config/application.rbst"
      assert File.file?(File.join(dir, "app/views/layouts/application.html"))
      assert File.file?(File.join(dir, "db/schema.rb"))
      assert File.file?(File.join(dir, "README.md"))
      assert File.file?(File.join(dir, ".gitignore"))
      assert File.directory?(File.join(dir, "test/fixtures"))

      ir = assert_compiles(dir)
      assert_equal "sqlite", ir["database"]["adapter"]
      assert_equal "layouts/application", ir["layout"]
    end
  end

  def test_new_api_and_mysql_compile_cleanly
    Dir.mktmpdir("gen_api") do |dir|
      _o, err, st = Open3.capture3(RbConfig.ruby, EXE, "new", "api_svc", "-o", dir, "--api", "-d", "mysql")
      assert st.success?, err
      refute File.directory?(File.join(dir, "app/views"))
      assert File.file?(File.join(dir, "db/schema.rb"))

      ir = assert_compiles(dir)
      assert_equal "mysql", ir["database"]["adapter"]
      assert_nil ir["layout"]
      assert_nil ir["cookies"]
    end
  end

  def test_generate_model_migration_controller_job_and_mailer
    Dir.mktmpdir("gen_parts") do |dir|
      AxumDsl::Generators.new_app("parts", out: dir)

      _o, err, st = Open3.capture3(
        RbConfig.ruby, EXE, "g", "model", "Article",
        "title:string", "body:text", "views:integer", "score:float",
        "published:boolean", "published_at:datetime", "due:date", "author:references",
        "-o", dir
      )
      assert st.success?, err
      assert File.file?(File.join(dir, "app/models/article.rbst"))
      assert File.file?(File.join(dir, "test/fixtures/articles.yml"))
      assert_equal 1, Dir.glob(File.join(dir, "db/migrate/*_create_articles.sql")).size
      schema = File.read(File.join(dir, "db/schema.rb"))
      assert_includes schema, 'create_table "articles"'
      assert_includes schema, 't.bigint "author_id"'

      _o2, err2, st2 = Open3.capture3(RbConfig.ruby, EXE, "g", "migration", "add_slug_to_articles", "slug:string", "-o", dir)
      assert st2.success?, err2
      migs = Dir.glob(File.join(dir, "db/migrate/*_add_slug_to_articles.sql"))
      assert_equal 1, migs.size
      assert_includes File.read(migs.first), "ALTER TABLE articles ADD COLUMN slug TEXT NOT NULL;"

      _o3, err3, st3 = Open3.capture3(RbConfig.ruby, EXE, "g", "controller", "Pages", "about", "contact", "-o", dir)
      assert st3.success?, err3
      assert File.file?(File.join(dir, "app/controllers/pages_controller.rbst"))
      assert File.file?(File.join(dir, "app/views/pages/about.html"))
      assert File.file?(File.join(dir, "app/views/pages/contact.html"))

      _o4, err4, st4 = Open3.capture3(RbConfig.ruby, EXE, "g", "job", "Cleanup", "-o", dir)
      assert st4.success?, err4
      job_path = File.join(dir, "app/jobs/cleanup_job.rbst")
      assert File.file?(job_path)
      assert_includes File.read(job_path), "job :CleanupJob, queue: :default, retries: 3 do"

      _o5, err5, st5 = Open3.capture3(RbConfig.ruby, EXE, "g", "mailer", "Welcome", "-o", dir)
      assert st5.success?, err5
      mailer_path = File.join(dir, "app/mailers/welcome_mailer.rbst")
      assert File.file?(mailer_path)
      mailer_src = File.read(mailer_path)
      assert_includes mailer_src, 'mailer :WelcomeMailer, from: "noreply@example.com" do'
      assert_includes mailer_src, "email :welcome, args: { to: :string } do |to|"
      assert_includes mailer_src, "mail(to: to,"

      assert_compiles(dir)
    end
  end

  def test_generate_scaffold_fullstack_and_api_compile_cleanly
    Dir.mktmpdir("gen_scaffold_html") do |dir|
      AxumDsl::Generators.new_app("shop", out: dir)
      _o, err, st = Open3.capture3(RbConfig.ruby, EXE, "g", "scaffold", "Product", "name:string", "price:integer", "notes:text", "-o", dir)
      assert st.success?, err
      %w[index show new edit].each do |v|
        assert File.file?(File.join(dir, "app/views/products/#{v}.html")), "missing view #{v}"
      end
      assert_includes File.read(File.join(dir, "config/routes.rbst")), "resources :products"
      ir = assert_compiles(dir)
      assert_operator ir["routes"].length, :>=, 9
    end

    Dir.mktmpdir("gen_scaffold_api") do |dir|
      AxumDsl::Generators.new_app("shop_api", out: dir, api: true)
      AxumDsl::Generators.generate("scaffold", "Item", ["title:string", "count:bigint"], dir: dir)
      ir = assert_compiles(dir)
      paths = ir["routes"].map { |r| [r["method"], r["path"]] }
      assert_includes paths, ["get", "/items"]
      assert_includes paths, ["post", "/items"]
      assert_includes paths, ["get", "/items/{id}"]
      assert_includes paths, ["patch", "/items/{id}"]
      assert_includes paths, ["delete", "/items/{id}"]
    end
  end

  def test_generate_authentication_compiles_cleanly
    Dir.mktmpdir("gen_auth") do |dir|
      AxumDsl::Generators.new_app("secure_app", out: dir)
      _o, err, st = Open3.capture3(RbConfig.ruby, EXE, "g", "authentication", "-o", dir)
      assert st.success?, err
      assert File.file?(File.join(dir, "app/models/user.rbst"))
      assert File.file?(File.join(dir, "app/models/session.rbst"))
      assert File.file?(File.join(dir, "app/controllers/sessions_controller.rbst"))
      assert File.file?(File.join(dir, "app/views/sessions/new.html"))

      ir = assert_compiles(dir)
      assert_includes ir["currents"].map { |c| c["name"] }, "user"
      assert_includes ir["before"].map { |b| b["name"] }, "authenticate"
    end
  end
end
