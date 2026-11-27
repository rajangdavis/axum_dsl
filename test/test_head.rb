# frozen_string_literal: true

# `head(status)`, Rails' `head :forbidden` from an action, `turbo_stream_request?`, Rails' `request.format.turbo_stream?`,
# and an empty `etag("")`, Rails' `stale?(etag: nil)`, which writes no ETag.
#
#   ruby -Ilib test/test_head.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestHead < Minitest::Test
  def main(src)
    Dir.mktmpdir("head") do |dir|
      file = File.join(dir, "head.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def app(body)
    <<~RB
      server "head", version: "0.1.0"
      use_layer :rack_defaults, refresh_cookies: ["session_token"], session_cookie: "_app_session"

      get "/" do
        #{body}
      end
    RB
  end

  def test_head_is_an_empty_html_response_marked_for_the_cookie_refresh
    out = main(app("head(403)"))
    assert_includes out, '(::axum::http::header::CONTENT_TYPE, "text/html")'
    assert_includes out, '(::axum::http::HeaderName::from_static("x-rack-defaults"), "head")'
    assert_includes out, "status == StatusCode::UNAUTHORIZED || from_action)"
  end

  def test_head_no_content_has_no_content_type
    out = main(app("head(204)"))
    refute_includes out, '(::axum::http::header::CONTENT_TYPE, "text/html")'
  end

  def test_head_takes_one_status
    err = assert_raises(AxumDsl::CompileError) { main(app('head(403, "no")')) }
    assert_match(/head takes one status/, err.message)
  end

  def deprecations(body)
    AxumDsl::Notify.reset!
    main(app(body))
    AxumDsl::Notify.notes.select { |n| n.code == "N-DEPRECATED-FEATURE" }.map(&:message)
  end

  def test_head_symbols_answer_bare_like_the_integers
    %w[no_content reset_content not_modified].each do |sym|
      refute_includes main(app("head :#{sym}")), %q[(::axum::http::header::CONTENT_TYPE, "text/html")], sym
    end
    assert_includes main(app("head :forbidden")), "text/html"
  end

  def test_status_symbols_on_the_helpers
    assert_includes main(app("text(\"x\", status: :created)")), "StatusCode::CREATED"
    assert_includes main(app("json({ \"a\" => 1 }, status: :accepted)")), "StatusCode::ACCEPTED"
    assert_includes main(app("redirect_to \"/x\", status: :see_other")), "StatusCode::SEE_OTHER"
    assert_includes main(app("redirect_to \"/x\", status: :permanent_redirect")), "StatusCode::PERMANENT_REDIRECT"
    err = assert_raises(AxumDsl::CompileError) { main(app("redirect_to \"/x\", status: :ok")) }
    assert_match(/redirect status symbol must be one of/, err.message)
  end

  def test_render_plain_is_text_with_a_status
    assert_equal main(app("text(\"hi\", status: :created)")), main(app("render plain: \"hi\", status: :created"))
    assert_equal main(app("text(\"hi\")")), main(app("render plain: \"hi\""))
    [["render :x, plain: \"hi\"", /takes no view name/], ["render plain: \"hi\", layout: false", /takes only/],
     ["render plain: \"hi\", locals: { a: 1 }", /takes only/]].each do |src, re|
      err = assert_raises(AxumDsl::CompileError) { main(app(src)) }
      assert_match re, err.message
    end
  end

  def test_halt_is_refused_with_the_rails_spelling
    assert_empty deprecations("head :not_found")
    assert_empty deprecations("render plain: \"no\", status: :not_found")
    refusal = ->(src) { assert_raises(AxumDsl::CompileError) { main(app(src)) }.message }
    assert_match(/`halt` is now `head :not_found`.*text\/html where halt answered text\/plain/, refusal.("halt(404)"))
    assert_match(/is now `head :no_content`/, refusal.("halt(204, \"\")"))
    assert_match(/is now `render plain: \"bad\", status: :unprocessable_entity`/, refusal.("halt(422, \"bad\")"))
    assert_match(/is now `head 299`/, refusal.("halt(299)"))
  end

  def test_turbo_stream_request_reads_the_accept_header
    out = main(app('turbo_stream_request? ? text("stream") : text("page")'))
    assert_includes out, "fn axum_dsl_turbo_stream_request(headers: &::axum::http::HeaderMap) -> bool {"
    assert_includes out, "axum_dsl_turbo_stream_request(&__headers)"
  end

  def test_an_empty_etag_writes_none
    out = main(app('etag(request_ip.empty? ? "" : "W/\\"v1\\"")' + "\n  text(\"ok\")"))
    assert_includes out, "if let (false, Ok(__etag_value)) = (__etag.is_empty(), ::axum::http::HeaderValue::from_str(&__etag)) {"
  end
end
