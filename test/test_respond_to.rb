# frozen_string_literal: true

# `respond_to do |format| format.html { ... } ... end`, Rails' respond_to: one answer per request format.
#
#   ruby -Ilib test/test_respond_to.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestRespondTo < Minitest::Test
  def main(src)
    Dir.mktmpdir("respond_to") do |dir|
      file = File.join(dir, "respond_to.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def app(body)
    <<~RB
      server "respond_to", version: "0.1.0"

      get "/" do
        #{body}
      end
    RB
  end

  def refusal(body, pattern)
    err = assert_raises(AxumDsl::CompileError) { main(app(body)) }
    assert_match(pattern, err.message)
  end

  def test_branches_become_one_match_on_the_request_format
    out = main(app(<<~RB.chomp))
      respond_to do |format|
        format.html { html "page" }
        format.json { json({ "ok" => true }) }
        format.turbo_stream { text "stream" }
      end
    RB
    assert_includes out, 'axum_dsl_respond_format(&__headers, __raw_query.as_deref().unwrap_or(""), &["html", "json", "turbo_stream"])'
    assert_includes out, "::axum::extract::RawQuery(__raw_query): ::axum::extract::RawQuery"
    assert_includes out, "if __format == Some(0)"
    assert_includes out, "else if __format == Some(1)"
    assert_includes out, "else if __format == Some(2)"
    assert_includes out, "::axum::http::StatusCode::NOT_ACCEPTABLE"
    assert_includes out, "fn axum_dsl_respond_format("
  end

  def test_any_answers_what_no_other_branch_names
    out = main(app(<<~RB.chomp))
      respond_to do |format|
        format.json { json({ "ok" => true }) }
        format.any { text "fallback" }
      end
    RB
    assert_includes out, '&["json", "any"]'
    refute_includes out, "NOT_ACCEPTABLE"
  end

  def test_only_any_is_just_that_block
    out = main(app("respond_to do |format|\n format.any { text \"x\" }\n end"))
    refute_includes out, "axum_dsl_respond_format("
  end

  def test_a_route_without_respond_to_has_no_helper
    refute_includes main(app('text "x"')), "axum_dsl_respond_format"
  end

  def test_takes_no_arguments
    refusal("respond_to(1) do |format|\n format.html { html \"x\" }\n end", /`respond_to` takes no arguments/)
  end

  def test_takes_exactly_one_block_parameter
    refusal("respond_to do\n html \"x\"\n end", /one block parameter/)
    refusal("respond_to do |a, b|\n a.html { html \"x\" }\n end", /one block parameter/)
  end

  def test_each_statement_is_a_format_call_on_the_parameter
    refusal("respond_to do |format|\n html \"x\"\n end", /format\.html \{ \.\.\. \}/)
  end

  def test_unknown_format_names_the_known_ones
    refusal("respond_to do |format|\n format.pdf { html \"x\" }\n end", /html, json, turbo_stream, any/)
  end

  def test_bare_format_html_is_refused_with_the_block_form
    refusal("respond_to do |format|\n format.html\n end", /format\.html \{ render :name \}/)
  end

  def test_duplicate_format_is_refused
    refusal("respond_to do |format|\n format.html { html \"a\" }\n format.html { html \"b\" }\n end", /twice|duplicate/)
  end

  def test_nested_respond_to_is_refused
    refusal("respond_to do |format|\n format.html {\n respond_to do |f|\n f.any { text \"x\" }\n end\n }\n end", /nest/)
  end

  def test_empty_block_is_refused
    refusal("respond_to do |format|\n end", /empty/)
  end

  def test_branches_must_answer_a_response
    refusal("respond_to do |format|\n format.html { 1 }\n end", /response/)
  end

  def test_only_a_route_may_respond_to
    err = assert_raises(AxumDsl::CompileError) do
      main(<<~RB)
        server "respond_to", version: "0.1.0"

        helpers do
          def pick
            respond_to do |format|
              format.any { text "x" }
            end
          end
        end

        get "/" do
          text "x"
        end
      RB
    end
    assert_match(/respond_to/, err.message)
  end
end
