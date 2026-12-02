# frozen_string_literal: true

# Unit tests for `axum_dsl init` (.rbst scaffold, --no-bindings, --force, and compile/emit).
#
#   ruby -Ilib test/test_init.rb
require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "axum_dsl"

class TestInit < Minitest::Test
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  def test_init_scaffolds_rbst_and_bindings_and_compiles
    Dir.mktmpdir("axum_init") do |dir|
      out, err, st = Open3.capture3(RbConfig.ruby, EXE, "init", "demo", "-o", dir)
      assert st.success?, err

      rbst = File.join(dir, "demo.rbst")
      legacy = File.join(dir, "demo.axum.rb")
      gitkeep = File.join(dir, "bindings", ".gitkeep")

      assert File.file?(rbst), "expected demo.rbst to be created"
      refute File.exist?(legacy), "did not expect legacy demo.axum.rb"
      assert File.file?(gitkeep), "expected bindings/.gitkeep to be created"
      assert_includes out, rbst

      src = File.read(rbst)
      assert_includes src, 'application "demo"'
      assert_includes src, '"/echo"'

      ir = AxumDsl.read(rbst)
      files = AxumDsl::Emit.files(ir, rbst)
      assert files["Cargo.toml"], "expected emitted Cargo.toml"
      assert files["src/main.rs"], "expected emitted src/main.rs"
    end
  end

  def test_init_no_bindings_skips_bindings_dir
    Dir.mktmpdir("axum_init_nb") do |dir|
      _out, err, st = Open3.capture3(RbConfig.ruby, EXE, "init", "demo", "-o", dir, "--no-bindings")
      assert st.success?, err

      assert File.file?(File.join(dir, "demo.rbst"))
      refute File.exist?(File.join(dir, "bindings")), "expected --no-bindings to skip bindings/"
    end
  end

  def test_init_refuses_overwrite_without_force_and_succeeds_with_force
    Dir.mktmpdir("axum_init_force") do |dir|
      rbst = File.join(dir, "demo.rbst")
      File.write(rbst, "# existing\n")

      _out, err, st = Open3.capture3(RbConfig.ruby, EXE, "init", "demo", "-o", dir)
      refute st.success?, "expected init to refuse overwriting existing demo.rbst without --force"
      assert_includes err, "--force"
      assert_equal "# existing\n", File.read(rbst)

      _out2, err2, st2 = Open3.capture3(RbConfig.ruby, EXE, "init", "demo", "-o", dir, "--force")
      assert st2.success?, err2
      assert_includes File.read(rbst), 'application "demo"'
    end
  end
end
