# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "axum_dsl"
require "axum_dsl/routes_report"
require "axum_dsl/generators"

class TestRoutesReport < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.expand_path("../exe/axum_dsl", __dir__)
  NOTES = File.join(ROOT, "examples/notes/config/application.rbst")
  LOGIN = File.join(ROOT, "examples/login/config/application.rbst")

  def test_notes_text_and_json
    text = AxumDsl::RoutesReport.report(NOTES)
    assert_includes text, "Prefix"
    assert_includes text, "Verb"
    assert_includes text, "URI Pattern"
    assert_includes text, "Controller#Action"
    assert_includes text, "Params"
    assert_includes text, "Skips"
    assert_includes text, "/notes"
    assert_includes text, "/notes/:id"
    assert_includes text, "NewNote"
    assert_includes text, "NoteId"

    raw = AxumDsl::RoutesReport.report(NOTES, format: "json")
    doc = JSON.parse(raw)
    assert_equal NOTES, doc["file"]
    uris = doc["routes"].map { |r| [r["verb"], r["uri"]] }
    assert_includes uris, ["POST", "/notes"]
    assert_includes uris, ["GET", "/notes"]
    assert_includes uris, ["GET", "/notes/:id"]
    assert_includes uris, ["DELETE", "/notes/:id"]
  end

  def test_login_cli_text_and_json
    out, err, st = Open3.capture3(RbConfig.ruby, EXE, "routes", LOGIN)
    assert st.success?, err
    assert_includes out, "/session/new"
    assert_includes out, "/signup"
    assert_includes out, "/session"
    assert_includes out, "Signup"
    assert_includes out, "Login"

    jout, jerr, jst = Open3.capture3(RbConfig.ruby, EXE, "routes", LOGIN, "--format", "json")
    assert jst.success?, jerr
    doc = JSON.parse(jout)
    assert_equal 5, doc["routes"].length
  end

  def test_resources_prefixes_controller_actions_and_skips
    Dir.mktmpdir("routes_tree") do |dir|
      AxumDsl::Generators.new_app("demo", out: dir)
      AxumDsl::Generators.generate("scaffold", "Post", ["title:string", "body:text"], dir: dir)
      AxumDsl::Generators.generate("authentication", nil, [], dir: dir)

      out, err, st = Open3.capture3(RbConfig.ruby, EXE, "routes", "--format", "json", chdir: dir)
      assert st.success?, err
      doc = JSON.parse(out)
      by_uri = doc["routes"].each_with_object({}) { |r, h| h["#{r['verb']} #{r['uri']}"] = r }

      assert_equal "posts", by_uri["GET /posts"]["prefix"]
      assert_equal "posts#index", by_uri["GET /posts"]["controller_action"]
      assert_equal "new_post", by_uri["GET /posts/new"]["prefix"]
      assert_equal "post", by_uri["GET /posts/:id"]["prefix"]
      assert_equal "edit_post", by_uri["GET /posts/:id/edit"]["prefix"]
      assert_equal "posts#update", by_uri["PATCH|PUT /posts/:id"]["controller_action"]
      assert_equal ["authenticate"], by_uri["GET /session/new"]["skips"]
      assert_equal "sessions#create", by_uri["POST /session"]["controller_action"]
    end
  end
end
