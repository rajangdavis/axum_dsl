# frozen_string_literal: true

# The layout table (r2r-core's R2rCore::Layout) and the axum reader's use of it: a root at config/application.rbst
# names its paths against the app root, a `.rb` file is a fragment, model or controller, and two files that differ
# only by suffix are refused.
#
#   ruby -Ilib test/test_layout.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestLayout < Minitest::Test
  LAYOUT = R2rCore::Layout::AXUM
  FIXTURE = File.join(__dir__, "tree_app")

  def test_app_root_of_a_tree_and_of_a_legacy_root
    assert_equal "/a/b", R2rCore::Layout.app_root(LAYOUT, "/a/b/config/application.rbst")
    assert_equal "/a/b", R2rCore::Layout.app_root(LAYOUT, "/a/b/main.axum.rb")
    assert_equal "app/models", R2rCore::Layout.folder(LAYOUT, "/a/b/config/application.rbst", :models)
    assert_equal "models", R2rCore::Layout.folder(LAYOUT, "/a/b/main.axum.rb", :models)
    assert_equal "views", AxumDsl::Views.default_dir("/a/b/main.axum.rb")
    assert_equal "app/views", AxumDsl::Views.default_dir("/a/b/config/application.rbst")
  end

  def test_suffixes_and_twins
    assert_equal "models/room", R2rCore::Layout.strip_suffix(LAYOUT, "models/room.axum.rb")
    assert_equal "models/room", R2rCore::Layout.strip_suffix(LAYOUT, "models/room.rbst")
    assert_equal ["a/x.rbst"], R2rCore::Layout.twins(LAYOUT, "a/x.axum.rb")
    assert_equal ["a/x.axum.rb"], R2rCore::Layout.twins(LAYOUT, "a/x.rbst")
    assert_equal [], R2rCore::Layout.twins(LAYOUT, "a/x.txt")
  end

  # main.rs of the fixture tree copied to a temp folder, with `extra` (relative path => text) written into it and
  # `root_extra` appended to config/application.rbst.
  def emit(extra = {}, root_extra = "")
    Dir.mktmpdir("layout") do |dir|
      FileUtils.cp_r(File.join(FIXTURE, "."), dir)
      extra.each do |rel, text|
        FileUtils.mkdir_p(File.join(dir, File.dirname(rel)))
        File.write(File.join(dir, rel), text)
      end
      root = File.join(dir, "config", "application.rbst")
      File.write(root, File.read(root) + root_extra)
      AxumDsl::Emit.files(AxumDsl.read(root), root)["src/main.rs"]
    end
  end

  def refused(*args) = assert_raises(AxumDsl::CompileError) { emit(*args) }.message

  def test_a_tree_root_compiles_with_its_views_under_app_views
    main = emit
    assert_includes main, "SELECT 1"
    assert_includes main, "hello from app/views"
  end

  # `application "tree", version: "0.1.0" do ... end`: the root as one block holds what the flat root holds.
  def test_a_root_written_as_one_application_block_compiles
    main = Dir.mktmpdir("layout") do |dir|
      FileUtils.cp_r(File.join(FIXTURE, "."), dir)
      root = File.join(dir, "config", "application.rbst")
      File.write(root, "application \"tree\", version: \"0.1.0\" do\n  database :sqlite, path: \"tree.sqlite3\"\nend\n")
      AxumDsl::Emit.files(AxumDsl.read(root), root)["src/main.rs"]
    end
    assert_includes main, "SELECT 1"
    assert_includes main, "hello from app/views"
    assert_includes refused({}, "application \"x\", version: \"0.1.0\" do\nend\n"), "`application ... do` is the one top-level call"
  end

  def test_a_model_and_a_controller_are_named_after_their_files_under_app
    assert_includes refused({ "lib/x.rbst" => "model \"X\" do\nend\n" }, "use_dsl \"lib/x.rbst\"\n"), "duplicate model \"X\""
    assert_includes refused({ "lib/y.rbst" => "controller \"Y\" do\nend\n" }, "use_dsl \"lib/y.rbst\"\n"), "duplicate controller \"Y\""
    assert_includes refused({ "lib/z.rbst" => "model do\nend\n" }, "use_dsl \"lib/z.rbst\"\n"),
                    "`model do` takes its name from a file under app/models/"
  end

  def test_two_files_that_differ_only_by_suffix_are_refused
    msg = refused({ "app/models/x.axum.rb" => "model do\nend\n" })
    assert_includes msg, "x.rbst is there too" # autoload reads app/models/x.axum.rb first (by path)
    assert_includes msg, "differ only in the suffix"
  end
end
