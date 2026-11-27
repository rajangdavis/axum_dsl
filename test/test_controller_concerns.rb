# frozen_string_literal: true

# Controller concerns: `concern :Name do before ...; def ...; end` and `include :Name` at the top level (docs/controllers.md,
# "Concerns"), and the editor's hint for a notice (docs/notifications.md).
#
#   ruby -Ilib test/test_controller_concerns.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestControllerConcerns < Minitest::Test
  HEAD = <<~RB
    server "cc", version: "0.1.0"
    set :port, 8080
  RB

  BODY = <<~RB
    before_action :guard do
      "continue"
    end

    def greeting
      "hi"
    end

    helper :shout, args: [:string], returns: :string do |s|
      s.upcase
    end
  RB

  ROUTE = <<~RB
    get "/" do
      text(shout(greeting))
    end
  RB

  # Writes `files` (relative name => text) under a temp dir and yields the path of app.axum.rb.
  def build(files)
    Dir.mktmpdir("cc") do |dir|
      files.each do |name, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, name)))
        File.write(File.join(dir, name), text)
      end
      yield File.join(dir, "app.axum.rb")
    end
  end

  def emit(files) = build(files) { |file| AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"] }

  def refused(files) = assert_raises(AxumDsl::CompileError) { emit(files) }.message

  def norm(rust) = rust.gsub(/\S*\.axum\.rb:\d+(:\d+)?/, "FILE:N").gsub(/\bline \d+\b/, "line N")

  def test_an_included_concern_emits_what_the_same_lines_at_the_top_level_emit
    inline = emit("app.axum.rb" => HEAD + BODY + ROUTE)
    via = emit("app.axum.rb" => HEAD + "use_dsl \"concerns/auth.axum.rb\"\ninclude :Auth\n" + ROUTE,
               "concerns/auth.axum.rb" => "concern :Auth do\n#{BODY.gsub(/^/, '  ')}end\n")
    assert_equal norm(inline), norm(via)
  end

  def test_declaring_a_concern_declares_nothing_until_it_is_included
    msg = refused("app.axum.rb" => HEAD + "concern :Auth do\n#{BODY.gsub(/^/, '  ')}end\n" + ROUTE.sub("shout(greeting)", '"x"'))
    assert_includes msg, 'controller concern "Auth" is never included'
  end

  def test_includes_run_in_the_order_written
    two = lambda do |first, second|
      src = "concern :One do\n  before_action :one do\n    \"continue\"\n  end\nend\nconcern :Two do\n  before_action :two do\n    redirect_to(\"/two\")\n  end\nend\n"
      emit("app.axum.rb" => HEAD + src + "include :#{first}\ninclude :#{second}\n" + ROUTE.sub("shout(greeting)", '"x"'))
    end
    refute_equal norm(two.call("One", "Two")), norm(two.call("Two", "One"))
  end

  def test_refusals
    c = "concern :Auth do\n#{BODY.gsub(/^/, '  ')}end\n"
    route = ROUTE
    assert_includes refused("app.axum.rb" => HEAD + c + "include :Auth\ninclude :Auth\n" + route), 'concern "Auth" is included twice'
    msg = refused("app.axum.rb" => HEAD + c + "include :Aut\n" + route)
    assert_includes msg, "no controller concern of that name is declared (declared: Auth)"
    stamps = "concern :Stamps do\n  expr :now, type: :string, sql: \"datetime('now')\"\nend\n"
    assert_includes refused("app.axum.rb" => HEAD + stamps + "include :Stamps\n" + route.sub("shout(greeting)", '"x"')),
                    'concern "Stamps" holds exprs, which a model includes'
    mixed = "concern :Mixed do\n  expr :now, type: :string, sql: \"datetime('now')\"\n  def x\n    \"x\"\n  end\nend\n"
    assert_includes refused("app.axum.rb" => HEAD + mixed + route), "holds `expr`s (a model's concern) and controller declarations"
    assert_includes refused("app.axum.rb" => HEAD + "controller \"Things\" do\n  include :Auth\nend\n" + c + route),
                    "`include` is not allowed in `controller`"
  end

  def test_a_notice_is_a_hint_in_the_editor
    src = HEAD + "params :P do\n  field :s, :string, in: :query\nend\nget \"/\", params: :P do\n  text(params[:s].strip)\nend\n"
    Dir.mktmpdir("cc") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, src)
      diags = AxumDsl::Lsp::Analysis.new(file, src).diagnostics
      strip = diags.find { |d| d.code == "N-STR-STRIP-RUBY" }
      assert strip, "the strip notice is still published"
      assert_equal 4, strip.severity, "a notice is an LSP hint (hover only)"
    end
  end
end
