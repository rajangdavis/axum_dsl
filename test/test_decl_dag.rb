# frozen_string_literal: true

# The order of declarations does not matter for the five lookups that used to need a name declared above its use: a top-level
# `include`, a controller's `before :def`, a helper calling a helper, a nested params group and a `current` reading a `current`.
# Each case writes the use BEFORE the declaration and expects the emitted crate of the same program written in the old order.
#
#   ruby -Ilib test/test_decl_dag.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestDeclDag < Minitest::Test
  HEAD = <<~RB
    server "dag", version: "0.1.0"
    set :port, 8080
  RB

  COOKIES = <<~RB
    setting :secret_key, env: "SECRET_KEY_BASE"
    cookies secret: :secret_key
  RB

  def emit(src)
    Dir.mktmpdir("dag") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def refused(src) = assert_raises(AxumDsl::CompileError) { emit(src) }.message

  def norm(rust) = rust.gsub(/\S*\.axum\.rb:\d+(:\d+)?/, "FILE:N").gsub(/\bline \d+\b/, "line N")

  def same(below_first, above_first)
    assert_equal norm(emit(above_first)), norm(emit(below_first))
  end

  def test_an_include_may_come_before_its_concern
    concern = "concern :Auth do\n  before_action :guard do\n    \"continue\"\n  end\nend\n"
    route = "get \"/\" do\n  \"x\"\nend\n"
    same(HEAD + "include :Auth\n" + concern + route, HEAD + concern + "include :Auth\n" + route)
  end

  def test_a_before_may_name_a_def_declared_after_its_controller
    params = "params :P do\n  field :id, :i64, min: 1, in: :path\nend\n"
    ctl = "controller \"Things\" do\n  before_action :guard\n  get \"/a/:id\", params: :P, action: :show do\n    \"x\"\n  end\nend\n"
    guard = "def guard\n  \"continue\"\nend\n"
    same(HEAD + params + ctl + guard, HEAD + params + guard + ctl)
  end

  def test_a_helper_may_call_a_helper_declared_below_it
    outer = "helper :outer, args: [:string], returns: :string do |s|\n  inner(s)\nend\n"
    inner = "helper :inner, args: [:string], returns: :string do |s|\n  s.upcase\nend\n"
    route = "get \"/\" do\n  outer(\"x\")\nend\n"
    same(HEAD + outer + inner + route, HEAD + inner + outer + route)
  end

  def test_a_params_group_may_nest_a_group_declared_below_it
    outer = "params :Outer do\n  field :home, :Address\n  field :stops, list(:Address), optional: true\nend\n"
    inner = "params :Address do\n  field :city, :string\nend\n"
    route = "post \"/x\", params: :Outer do\n  text(\"ok\")\nend\n"
    same(HEAD + outer + inner + route, HEAD + inner + outer + route)
  end

  def test_a_current_may_read_a_current_declared_below_it
    second = "current :second, returns: :string? do\n  current(:first)\nend\n"
    first = "current :first, returns: :string? do\n  cookie(:a)\nend\n"
    route = "get \"/x\" do\n  current(:second).to_s\nend\n"
    same(HEAD + COOKIES + second + first + route, HEAD + COOKIES + first + second + route)
  end

  def test_a_cycle_is_refused_with_its_path
    a = "helper :a, args: [:string], returns: :string do |s|\n  b(s)\nend\n"
    b = "helper :b, args: [:string], returns: :string do |s|\n  a(s)\nend\n"
    assert_includes refused(HEAD + a + b), "reaches itself (a -> b -> a)"
  end

  def test_an_unknown_name_is_refused_without_above
    concern = "concern :Auth do\n  before_action :guard do\n    \"continue\"\n  end\nend\n"
    msg = refused(HEAD + "include :Aut\n" + concern + "get \"/\" do\n  \"x\"\nend\n")
    assert_includes msg, "no controller concern of that name is declared (declared: Auth)"
    refute_includes msg, "above"
  end
end
