# frozen_string_literal: true

# `set :profile, true` / AXUM_DSL_PROFILE=1 (docs/cli.md, "Profiling"): a span per phase of every request in the emitted
# Rust, and no change at all to the Rust of a file that does not ask for it. Compiles the examples; no cargo, no HTTP.
#
#   ruby -Ilib test/test_profile.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestProfile < Minitest::Test
  EXAMPLES = File.expand_path("../examples", __dir__)

  def main(example, profile: false)
    file = File.join(EXAMPLES, example)
    old = ENV["AXUM_DSL_PROFILE"]
    profile ? ENV["AXUM_DSL_PROFILE"] = "1" : ENV.delete("AXUM_DSL_PROFILE")
    files = AxumDsl::Emit.files(AxumDsl.read(file), file)
    [files["src/main.rs"], files["Cargo.toml"]]
  ensure
    old ? ENV["AXUM_DSL_PROFILE"] = old : ENV.delete("AXUM_DSL_PROFILE")
  end

  def test_a_build_without_the_setting_has_no_span
    main_rs, cargo = main("notes/config/application.rbst")
    refute_includes main_rs, "target: \"profile\""
    refute_includes main_rs, "axum_dsl_profile_request"
    refute_includes cargo, "tracing"
  end

  def test_the_route_the_request_and_the_statements_have_spans
    main_rs, cargo = main("notes/config/application.rbst", profile: true)
    assert_includes main_rs, "axum_dsl_profile_request"
    assert_includes main_rs, "\"route\", route = \"GET /notes\", at = \"application.rbst:"
    assert_includes main_rs, "\"db.query\", stmt = \"delete_note\""
    assert_includes main_rs, "\"sql\", stmt = \"delete_note\""
    assert_includes main_rs, "\"db.wait\""
    assert_includes cargo, "tracing-subscriber"
    assert_includes cargo, "\"json\""
    assert_includes main_rs, "FmtSpan::CLOSE"
    assert_includes main_rs, "EnvFilter::new(\"profile=info\")"
  end

  def test_a_view_and_its_partial_have_spans
    main_rs, = main("views/config/application.rbst", profile: true)
    assert_includes main_rs, "\"view\", template = "
    assert_includes main_rs, "\"view.partial\", template = "
  end

  def test_a_broadcast_has_a_span
    main_rs, = main("cable/config/application.rbst", profile: true)
    assert_includes main_rs, "\"cable.broadcast\", stream = stream"
  end

  def test_the_setting_in_the_file_is_the_same_as_the_variable
    Dir.mktmpdir("profile") do |dir|
      src = File.read(File.join(EXAMPLES, "add/config/application.rbst"))
      file = File.join(dir, "add.axum.rb")
      File.write(file, src.sub(/^set :port.*$/) { |line| "#{line}\nset :profile, true" })
      set = AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
      assert_includes set, "axum_dsl_profile_request"
    end
  end

  def test_profile_summary_handles_ancestors_only_and_inclusive_spans
    script = File.expand_path("../bin/profile_summary.rb", __dir__)
    req1 = { "name" => "request", "req" => 1, "method" => "GET", "path" => "/rooms/1", "status" => 200 }
    route = { "name" => "route", "route" => "GET /rooms/:id" }
    dbq = { "name" => "db.query", "stmt" => "get_room" }
    sql = { "name" => "sql", "stmt" => "get_room" }
    req2 = { "name" => "request", "req" => 2, "method" => "GET", "path" => "/rooms/2", "status" => 200 }
    ev = ->(span, spans, busy, idle = "0ns") do
      JSON.generate(
        "level" => "INFO",
        "fields" => { "message" => "close", "time.busy" => busy, "time.idle" => idle },
        "target" => "profile",
        "span" => span,
        "spans" => spans
      )
    end
    lines = [
      # tracing-subscriber 0.3.23 shape: spans lists ancestors only (no self)
      ev.call(sql, [req1, route, dbq], "200µs"),
      ev.call(dbq, [req1, route], "300µs"),
      ev.call(route, [req1], "800µs"),
      ev.call(req1, [], "1.00ms"),
      # inclusive shape: spans already ends with span
      ev.call(route, [req2, route], "500µs"),
      ev.call(req2, [req2], "700µs"),
      # unrelated span: skipped
      ev.call({ "name" => "startup" }, [], "10µs")
    ]
    Dir.mktmpdir("profile_summary") do |dir|
      log = File.join(dir, "profile.log")
      File.write(log, lines.join("\n") + "\n")
      out = IO.popen([RbConfig.ruby, script, log], err: [:child, :out], &:read)
      assert $?.success?, out
      assert_includes out, "profile: 2 requests, 1 routes (1 spans of no request skipped)"
      assert_includes out, "GET /rooms/:id   2 requests"
      assert_includes out, "route GET /rooms/:id"
      assert_includes out, "db.query get_room"
      assert_includes out, "sql get_room"
    end
  end
end
