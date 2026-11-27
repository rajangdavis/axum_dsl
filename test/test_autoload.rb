# frozen_string_literal: true

# A tree root (config/application.rbst) loads its own folders: every DSL file under app/models and app/controllers, then
# config/routes.rbst, after the root's own declarations; a use_dsl of such a file is refused, and the filters every request runs
# are written in config/application.rbst or `application_controller do` only. A legacy root autoloads nothing.
#
#   ruby -Ilib test/test_autoload.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestAutoload < Minitest::Test
  HEAD = <<~RB
    server "auto", version: "0.1.0"
  RB

  # A root with a database needs a query some body calls: the model of these tests is called by a route.
  DB = "database :sqlite, path: \"auto.sqlite3\"\n"

  def model(sql) = "model do\n  query :one, args: {}, returns: :i64, sql: \"#{sql}\"\nend\n"

  def controller(path, body = "x") = "controller do\n  get \"#{path}\", action: :index do\n    \"#{body}\"\n  end\nend\n"

  # main.rs of the tree `files` (relative path => text) with `root` as config/application.rbst.
  def emit(files, root = HEAD, ir: false)
    Dir.mktmpdir("autoload") do |dir|
      files.merge("config/application.rbst" => root).each do |rel, text|
        FileUtils.mkdir_p(File.join(dir, File.dirname(rel)))
        File.write(File.join(dir, rel), text)
      end
      file = File.join(dir, "config", "application.rbst")
      srv = AxumDsl.read(file)
      ir ? srv : AxumDsl::Emit.files(srv, file)["src/main.rs"]
    end
  end

  def refused(*args) = assert_raises(AxumDsl::CompileError) { emit(*args) }.message

  def test_models_controllers_and_routes_are_loaded_without_a_use_dsl
    main = emit({ "app/models/thing.rbst" => model("SELECT 4201"),
                  "app/controllers/things.rbst" => controller("/things", "\#{one}"),
                  "config/routes.rbst" => "fragment do\n  get \"/from-routes\" do\n    \"r\"\n  end\nend\n" }, HEAD + DB)
    assert_includes main, "SELECT 4201"
    assert_includes main, "/things"
    assert_includes main, "/from-routes"
  end

  ROOMS = "controller do\n  def index\n    text(\"rooms\")\n  end\nend\n"

  # Rails names the file rooms_controller.rb; `resources :rooms` looks for "Rooms".
  def test_a_controller_file_named_like_rails_is_the_resource_controller
    main = emit({ "app/controllers/rooms_controller.rbst" => ROOMS,
                  "config/routes.rbst" => "fragment do\n  resources :rooms, only: [:index]\nend\n" })
    assert_includes main, "\"/rooms\""
  end

  def test_a_nested_controller_file_drops_the_controller_suffix
    bots = "controller do\n  def index\n    text(\"bots\")\n  end\nend\n"
    ir = emit({ "app/controllers/accounts/bots_controller.rbst" => bots,
               "config/routes.rbst" => "fragment do\n  scope path: \"accounts\", as: :accounts, module: \"accounts\" do\n    resources :bots, only: [:index]\n  end\nend\n" }, ir: true)
    assert_equal ["/accounts/bots"], ir["routes"].map { |r| r["path"] }
  end

  def test_a_use_dsl_of_a_file_the_tree_does_not_autoload_works
    main = emit({ "lib/extra.rbst" => "fragment do\n  get \"/extra\" do\n    \"e\"\n  end\nend\n" }, HEAD + "use_dsl \"lib/extra.rbst\"\n")
    assert_includes main, "/extra"
  end

  def test_a_legacy_root_autoloads_nothing
    Dir.mktmpdir("autoload") do |dir|
      FileUtils.mkdir_p(File.join(dir, "models"))
      File.write(File.join(dir, "models", "thing.axum.rb"), model("SELECT 4202"))
      file = File.join(dir, "app.axum.rb")
      File.write(file, HEAD + "get \"/x\" do\n  \"ok\"\nend\n")
      refute_includes AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"], "SELECT 4202"
      File.write(file, HEAD + DB + "use_dsl \"models/thing.axum.rb\"\nget \"/x\" do\n  \"\#{one}\"\nend\n")
      assert_includes AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"], "SELECT 4202"
    end
  end

  # In a tree the filters every request runs have one home, application_controller do: config/application.rbst holds none
  # (use_layer, Rails' config.middleware, is the exception: config/application.rbst is its home).
  def test_the_root_of_a_tree_holds_no_filters
    { "include :Auth" => "include", "before_action :root_guard do\n  redirect_to(\"/r\")\nend" => "before_action" }.each do |line, name|
      msg = refused({ "app/controllers/things.rbst" => controller("/things") }, HEAD + "#{line}\n")
      assert_includes msg, "`#{name}` is written in `application_controller do` (app/controllers/application_controller.rbst), not in config/application.rbst"
    end
  end


  AUTH = "concern :Auth do\n  before_action :guard do\n    \"continue\"\n  end\nend\n"
  ROUTE = "get \"/things\" do\n  \"x\"\nend\n"
  LAYERS = "use_layer :compression\nuse_layer :trace\n"

  # The root's use_layers come before everything application_controller declares: the legacy root's use_layers above its includes.
  def test_a_tree_root_use_layers_emit_what_a_legacy_root_emits_with_them_above_its_includes
    tree = emit({ "app/controllers/application_controller.rbst" => "application_controller do\n  include :Auth\nend\n",
                  "app/controllers/auth.rbst" => AUTH, "app/controllers/things.rbst" => controller("/things") }, HEAD + LAYERS)
    legacy = Dir.mktmpdir("autoload") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, HEAD + LAYERS + AUTH + "include :Auth\n" + ROUTE)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
    assert_includes tree, "CompressionLayer"
    from = ->(src) { src.sub(/ from \S+\. Do not edit/, "") } # only the header names the root file
    assert_equal untmp(from.(legacy)), untmp(from.(tree))
  end

  def test_use_layer_in_application_controller_still_works
    assert_includes emit({ "app/controllers/application_controller.rbst" => "application_controller do\n  use_layer :compression\nend\n",
                           "app/controllers/things.rbst" => controller("/things") }), "CompressionLayer"
  end

  APP = "application_controller do\n  before_action :app_guard do\n    redirect_to(\"/app-filter\")\n  end\nend\n"

  def skips_of(srv) = srv["routes"].to_h { |r| [r["path"], r["skip"].to_a] }

  def things(skip_line)
    "controller do\n  #{skip_line}\n  get \"/a\", action: :a do\n    \"a\"\n  end\n  get \"/b\", action: :b do\n    \"b\"\n  end\nend\n"
  end

  def skipping(skip_line) = emit({ "app/controllers/application_controller.rbst" => APP, "app/controllers/things.rbst" => things(skip_line) }, ir: true)

  def refused_skipping(skip_line, files = {})
    refused({ "app/controllers/application_controller.rbst" => APP, "app/controllers/things.rbst" => things(skip_line) }.merge(files))
  end

  def test_skip_before_skips_a_base_filter_for_every_route_of_the_controller
    assert_equal({ "/a" => ["app_guard"], "/b" => ["app_guard"] }, skips_of(skipping("skip_before_action :app_guard")))
  end

  def test_skip_before_only_and_except_name_actions
    assert_equal({ "/a" => ["app_guard"], "/b" => [] }, skips_of(skipping("skip_before_action :app_guard, only: [:a]")))
    assert_equal({ "/a" => [], "/b" => ["app_guard"] }, skips_of(skipping("skip_before_action :app_guard, except: [:a]")))
  end

  def test_skip_before_is_the_same_as_a_route_skip
    route = emit({ "app/controllers/application_controller.rbst" => APP,
                   "app/controllers/things.rbst" => "controller do\n  get \"/a\", action: :a, skip: [:app_guard] do\n    \"a\"\n  end\nend\n" }, ir: true)
    assert_equal ["app_guard"], route["routes"][0]["skip"]
    assert_equal route["routes"][0]["skip"], skipping("skip_before_action :app_guard")["routes"][0]["skip"]
  end

  def untmp(ir) = ir.inspect.gsub(%r{/tmp/autoload[^/"]+}, "T")

  def test_a_controller_before_action_names_one_of_its_defs
    own = "controller do\n  def check\n    \"continue\"\n  end\n  before_action :check\n  get \"/a\", action: :a do\n    \"a\"\n  end\nend\n"
    assert_includes emit({ "app/controllers/things.rbst" => own }, ir: true).inspect, "check"
  end

  def test_completions_list_the_rails_names_only

    names = AxumDsl.sig_names(:controller)
    assert_includes names, :before_action
    assert_includes names, :skip_before_action
  end

  def test_the_refusals_use_the_new_spelling
    assert_includes refused_skipping("skip_before_action :nope"), "no `before_action :nope` filter is declared"
  end

  def test_skip_before_refusals
    assert_includes refused_skipping("skip_before_action :nope"), "no `before_action :nope` filter is declared"
    assert_includes refused_skipping("skip_before_action :app_guard, only: [:a], except: [:b]"), "`only:` and `except:` both say which actions; give one"
    assert_includes refused_skipping("skip_before_action :app_guard, only: [:zzz]"), "has no action `zzz`"
    assert_includes refused_skipping("skip_before_action :app_guard, except: [:zzz]"), "has no action `zzz`"
  end

  # A base filter says where it was declared, in the emitted Rust above its layer, and carries it in the IR.
  def test_a_base_filter_is_emitted_with_its_origin_comment
    files = { "app/controllers/application_controller.rbst" => APP, "app/controllers/things.rbst" => controller("/things") }
    assert_equal({ "file" => "app/controllers/application_controller.rbst", "line" => 2, "base" => true }, emit(files, ir: true)["before"][0]["origin"])
    assert_includes emit(files),
                    "// before :app_guard, app/controllers/application_controller.rbst:2 (base)\n        .layer(axum::middleware::from_fn(before_1))"
  end

  def test_a_controller_filter_and_a_legacy_filter_get_no_origin_comment
    own = "controller do\n  def check\n    \"continue\"\n  end\n  before_action :check\n  get \"/a\", action: :a do\n    \"a\"\n  end\nend\n"
    refute_includes emit({ "app/controllers/things.rbst" => own }), "// before"
    Dir.mktmpdir("autoload") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, HEAD + "before_action :g do\n  redirect_to(\"/legacy-filter\")\nend\nget \"/x\" do\n  \"ok\"\nend\n")
      srv = AxumDsl.read(file)
      refute srv["before"][0].key?("origin")
      refute_includes AxumDsl::Emit.files(srv, file)["src/main.rs"], "// before"
    end
  end

  def test_skip_before_works_in_a_legacy_root

    Dir.mktmpdir("autoload") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, HEAD + "before_action :g do\n  redirect_to(\"/legacy-filter\")\nend\n" + things("skip_before_action :g, only: [:a]").sub("controller do", "controller \"Things\" do"))
      assert_equal({ "/a" => ["g"], "/b" => [] }, skips_of(AxumDsl.read(file)))
    end
  end

  def test_a_legacy_root_still_holds_its_filters
    Dir.mktmpdir("autoload") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, HEAD + "before_action :g do\n  redirect_to(\"/legacy-filter\")\nend\nget \"/x\" do\n  \"ok\"\nend\n")
      assert_includes AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"], "/legacy-filter"
    end
  end

  def test_a_use_dsl_of_an_autoloaded_file_is_refused
    assert_includes refused({ "app/models/thing.rbst" => model("SELECT 1") }, HEAD + "use_dsl \"app/models/thing.rbst\"\n"),
                    "app/models/thing.rbst is autoloaded in a tree; drop this use_dsl"
    assert_includes refused({ "app/controllers/things.rbst" => controller("/t") }, HEAD + "use_dsl \"app/controllers/things.rbst\"\n"),
                    "is autoloaded in a tree; drop this use_dsl"
    assert_includes refused({ "config/routes.rbst" => "fragment do\nend\n" }, HEAD + "use_dsl \"config/routes.rbst\"\n"),
                    "is autoloaded in a tree; drop this use_dsl"
  end

  # Autoload loads config/routes.rbst and db/schema.rbst by those plain names only, so their .axum.rb twins are an ordinary use_dsl.
  def test_a_use_dsl_of_the_axum_twin_of_routes_works
    main = emit({ "config/routes.axum.rb" => "fragment do\n  get \"/from-twin\" do\n    \"t\"\n  end\nend\n" }, HEAD + "use_dsl \"config/routes.axum.rb\"\n")
    assert_includes main, "/from-twin"
  end

  def test_application_controller_is_written_only_in_its_file
    one = "is the one top-level call of app/controllers/application_controller.rbst"
    assert_includes refused({ "app/controllers/other.rbst" => "application_controller do\nend\n" }), one
    assert_includes refused({}, HEAD + "application_controller do\nend\n"), one
  end

  def test_application_controller_holds_only_its_calls
    file = "app/controllers/application_controller.rbst"
    msg = refused({ file => "application_controller do\n  get \"/x\" do\n    \"x\"\n  end\nend\n" })
    assert_includes msg, "`get` is not written in `application_controller do`"
    assert_includes refused({ file => "application_controller do\n  def f\n    1\n  end\nend\n" }), "is not written in `application_controller do`"
  end

  def test_top_level_filters_are_refused_outside_the_root_and_application_controller
    { "include :Auth" => "include", "before_action :g do\n    \"continue\"\n  end" => "before_action", "use_layer :csrf" => "use_layer" }.each do |line, name|
      msg = refused({ "lib/frag.rbst" => "fragment do\n  #{line}\nend\n" }, HEAD + "use_dsl \"lib/frag.rbst\"\n")
      assert_includes msg, "a top-level `#{name}` is written in `application_controller do` (app/controllers/application_controller.rbst), not in"
    end
  end
end
