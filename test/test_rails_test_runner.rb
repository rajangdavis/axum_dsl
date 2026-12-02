# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "axum_dsl/test_runner"

class TestRailsTestRunner < Minitest::Test
  include AxumDsl::TestRunner::IntegrationTest

  # --- Deterministic Fixture IDs & YAML Fixtures ---

  def test_identify_is_deterministic_positive_i64
    id1 = AxumDsl::TestRunner::Fixtures.identify(:one)
    id2 = AxumDsl::TestRunner::Fixtures.identify("one")
    id3 = AxumDsl::TestRunner::Fixtures.identify(:two)

    assert_kind_of Integer, id1
    assert_operator id1, :>, 0
    assert_operator id1, :<, (1 << 30)
    assert_equal id1, id2
    refute_equal id1, id3
  end

  def test_yaml_fixtures_cross_table_associations_and_explicit_ids
    Dir.mktmpdir("fixtures_") do |dir|
      File.write(File.join(dir, "users.yml"), <<~YAML)
        alice:
          name: Alice O'Brien
          role: admin
        bob:
          id: 42
          name: Bob
          role: member
      YAML

      File.write(File.join(dir, "posts.yml"), <<~YAML)
        welcome:
          title: Welcome Post
          user: alice
          status: published
        second:
          title: Second Post
          user: bob
          status: draft
      YAML

      File.write(File.join(dir, "comments.yml"), <<~YAML)
        first_comment:
          body: Great post!
          post: welcome
          author: bob
      YAML

      set = AxumDsl::TestRunner::Fixtures.load_dir(
        dir,
        associations: { "comments" => { author: :users } }
      )

      alice_id = AxumDsl::TestRunner::Fixtures.identify(:alice)
      welcome_id = AxumDsl::TestRunner::Fixtures.identify(:welcome)

      assert_equal alice_id, set.fixture(:users, :alice)["id"]
      assert_equal 42, set.fixture(:users, :bob)["id"]

      # Auto-detected cross-table FK: post: welcome -> post_id, user: alice -> user_id
      welcome = set.fixture(:posts, :welcome)
      assert_equal alice_id, welcome["user_id"]
      refute welcome.key?("user")
      # Normal string columns are untouched
      assert_equal "Welcome Post", welcome["title"]
      assert_equal "published", welcome["status"]

      # Explicit ID on target table is respected for FK
      second = set.fixture(:posts, :second)
      assert_equal 42, second["user_id"]

      # Explicit associations mapping (author -> users) + auto-detected (post -> posts)
      comment = set.fixture(:comments, :first_comment)
      assert_equal welcome_id, comment["post_id"]
      assert_equal 42, comment["author_id"]
      refute comment.key?("post")
      refute comment.key?("author")
    end
  end

  def test_schema_columns_drive_single_file_fk_resolution
    yaml = <<~YAML
      c1:
        body: Hello
        post: one
    YAML
    rows = AxumDsl::TestRunner::Fixtures.parse(
      "comments",
      yaml,
      columns: %w[id body post_id]
    )
    assert_equal AxumDsl::TestRunner::Fixtures.identify(:one), rows["c1"]["post_id"]
    refute rows["c1"].key?("post")
    assert_equal "Hello", rows["c1"]["body"]
  end

  # --- Template Expressions & Time Travel ---

  def test_fixture_templates_respect_freeze_time_and_travel_to
    anchor = Time.utc(2026, 6, 15, 12, 30, 0)

    travel_to(anchor) do
      yaml = <<~YAML
        item:
          created_at: "{{ now }}"
          on_date: "{{ today }}"
          past_days: "{{ 2.days.ago }}"
          future_hours: "{{ 3.hours.from_now }}"
          past_mins: "{{ 10.minutes.ago }}"
          past_week: "{{ 1.week.ago }}"
          note: "Stamped at {{ now }} on {{ today }}"
          ref_id: "{{ identify(alice) }}"
      YAML

      rows = AxumDsl::TestRunner::Fixtures.parse("events", yaml)
      item = rows["item"]

      assert_equal "2026-06-15T12:30:00Z", item["created_at"]
      assert_equal "2026-06-15", item["on_date"]
      assert_equal "2026-06-13T12:30:00Z", item["past_days"]
      assert_equal "2026-06-15T15:30:00Z", item["future_hours"]
      assert_equal "2026-06-15T12:20:00Z", item["past_mins"]
      assert_equal "2026-06-08T12:30:00Z", item["past_week"]
      assert_equal "Stamped at 2026-06-15T12:30:00Z on 2026-06-15", item["note"]
      assert_equal AxumDsl::TestRunner::Fixtures.identify(:alice), item["ref_id"]
    end
  end

  def test_unknown_fixture_template_raises_clear_error
    err = assert_raises(AxumDsl::TestRunner::Fixtures::TemplateError) do
      AxumDsl::TestRunner::Fixtures.eval_template("{{ 2.fortnights.ago }}")
    end
    assert_includes err.message, "fortnights"
  end

  def test_time_helpers_nested_and_exception_safe
    t0 = Time.utc(2026, 1, 1, 0, 0, 0)
    real_before = current_time
    assert_operator (real_before - Time.now.utc).abs, :<, 5

    freeze_time(t0) do
      assert_equal t0, current_time
      travel(3_600) do
        assert_equal Time.utc(2026, 1, 1, 1, 0, 0), current_time
        travel_to("2027-03-04T05:06:07Z") do
          assert_equal Time.utc(2027, 3, 4, 5, 6, 7), current_time
        end
        assert_equal Time.utc(2026, 1, 1, 1, 0, 0), current_time
      end
      assert_equal t0, current_time
    end

    assert_raises(RuntimeError) do
      travel_to(t0) { raise "boom" }
    end
    assert_operator (current_time - Time.now.utc).abs, :<, 5
  end

  # --- SQL Generation & SQLite Loading ---

  def test_sql_generation_quoting_and_idempotency
    set = AxumDsl::TestRunner::Fixtures::FixtureSet.new(
      "users" => {
        "alice" => {
          "id" => 101,
          "name" => "Alice O'Brien",
          "admin" => true,
          "banned" => false,
          "bio" => nil,
          "meta" => { "tier" => "pro" }
        }
      }
    )

    sql = set.to_sql
    assert_includes sql, 'DELETE FROM "users";'
    expected_insert = 'INSERT INTO "users" ("id", "name", "admin", "banned", "bio", "meta") ' \
                      'VALUES (101, \'Alice O\'\'Brien\', 1, 0, NULL, \'{"tier":"pro"}\');'
    assert_includes sql, expected_insert

    # If sqlite3 CLI is present, verify real DB creation + idempotent double load
    if AxumDsl::TestRunner::Fixtures.sqlite3_available?
      schema = <<~SQL
        CREATE TABLE IF NOT EXISTS users (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          admin INTEGER NOT NULL,
          banned INTEGER NOT NULL,
          bio TEXT,
          meta TEXT
        );
      SQL

      AxumDsl::TestRunner::Fixtures.with_test_db(schema_sql: schema, fixtures: set) do |db_path, loaded|
        # Second load must be completely idempotent (no duplicate or PK errors)
        loaded.load_sqlite!(db_path)
        if AxumDsl::TestRunner::Fixtures.sqlite3_cli
          out = AxumDsl::TestRunner::Fixtures.exec_sqlite!(db_path, "SELECT id, name, admin, bio IS NULL FROM users;")
          assert_equal "101|Alice O'Brien|1|1", out.strip
        end
      end
    end
  end

  # --- HTTP Integration Test Client (Cookie Jar & Transport) ---

  def test_http_client_requests_params_json_headers_and_cookie_jar
    captured = []
    self.base_url = "http://example.test:4000"
    self.transport = lambda do |req|
      captured << req
      case [req.method, req.path]
      when ["POST", "/session"]
        {
          status: 302,
          headers: {
            "Location" => "http://example.test:4000/dashboard",
            "Set-Cookie" => [
              "sid=abc123; Path=/; HttpOnly",
              "theme=dark; Path=/dashboard"
            ]
          },
          body: ""
        }
      when ["GET", "/dashboard"]
        {
          status: 200,
          headers: { "Content-Type" => "text/html" },
          body: "<h1>Welcome #{req.cookies['sid']}</h1>"
        }
      when ["GET", "/search?q=rails&tag=web"]
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: JSON.generate({ ok: true, cookie: req.headers["Cookie"] })
        }
      when ["PATCH", "/profile"]
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: req.body
        }
      when ["DELETE", "/session"]
        {
          status: 204,
          headers: { "Set-Cookie" => "sid=deleted; Path=/; Max-Age=0" },
          body: ""
        }
      when ["HEAD", "/health"]
        { status: 200, headers: { "X-Up" => "1" }, body: "" }
      else
        { status: 404, headers: {}, body: "Not Found" }
      end
    end

    # POST form params + sets cookies
    post "/session", params: { user: { email: "a@b.com" }, roles: %w[admin dev] }
    assert_response :redirect
    assert_redirected_to "/dashboard"
    assert_redirected_to %r{/dash}
    assert_equal "application/x-www-form-urlencoded", captured.last.headers["Content-Type"]
    assert_includes captured.last.body, "user%5Bemail%5D=a%40b.com"
    assert_includes captured.last.body, "roles%5B%5D=admin"
    assert_equal "abc123", cookies["sid"]
    assert_equal "dark", cookies["theme"]

    # follow_redirect! carries cookies matching /dashboard
    follow_redirect!
    assert_response :success
    assert_equal "<h1>Welcome abc123</h1>", response.body
    assert_includes captured.last.headers["Cookie"], "sid=abc123"
    assert_includes captured.last.headers["Cookie"], "theme=dark"

    # Path-scoped cookie theme (/dashboard) is NOT sent to /search; sid (/) IS sent
    get "/search?q=rails", params: { tag: "web" }, headers: { "X-Trace" => "t1" }
    assert_response 200
    assert_equal "t1", captured.last.headers["X-Trace"]
    assert_equal "sid=abc123", captured.last.headers["Cookie"]
    assert_equal true, response.json["ok"]

    # PATCH JSON body sets Content-Type: application/json
    patch "/profile", json: { name: "Grace" }
    assert_response :ok
    assert_equal "application/json", captured.last.headers["Content-Type"]
    assert_equal({ "name" => "Grace" }, response.json)

    # HEAD
    head "/health"
    assert_response :success
    assert_equal "1", response["X-Up"]

    # DELETE with Max-Age=0 deletes cookie from jar
    delete "/session"
    assert_response :no_content
    assert_nil cookies["sid"]

    # 404
    get "/nope"
    assert_response :missing

    # reset_session! clears jar and response
    reset_session!
    assert_empty cookies
    assert_nil response
  end

  # --- Assertions (Pass + Failure Messages) ---

  def test_assert_response_variants_and_failure_message
    self.transport = ->(_req) { { status: 422, headers: {}, body: "Email is invalid" } }
    post "/users"
    assert_response :unprocessable_entity
    assert_response 422
    assert_response 400..499

    err = assert_raises(Minitest::Assertion) { assert_response :success }
    assert_includes err.message, ":success"
    assert_includes err.message, "422"
    assert_includes err.message, "Email is invalid"
  end

  def test_assert_redirected_to_failure_messages
    self.transport = ->(_req) { { status: 200, headers: {}, body: "ok" } }
    get "/home"
    err = assert_raises(Minitest::Assertion) { assert_redirected_to "/login" }
    assert_includes err.message, "redirect"
    assert_includes err.message, "200"

    self.transport = ->(_req) { { status: 302, headers: { "Location" => "/other" }, body: "" } }
    get "/home"
    err2 = assert_raises(Minitest::Assertion) { assert_redirected_to "/login" }
    assert_includes err2.message, '"/login"'
    assert_includes err2.message, '"/other"'
  end

  def test_assert_select_comprehensive_selectors_and_failures
    html = <<~HTML
      <!DOCTYPE html>
      <html>
        <head>
          <meta charset="utf-8">
          <title>Campfire &amp; Friends</title>
        </head>
        <body>
          <header id="top" class="bar sticky">
            <h1>Hello &amp; Welcome</h1>
          </header>
          <form action="/messages" method="post">
            <input type="text" name="body" id="msg-input" class="field primary" required>
            <button type="submit">Send</button>
          </form>
          <ul class="messages">
            <li class="msg unread" data-role="notice"><span class="who">Alice</span> Hi</li>
            <li class="msg" data-role="chat"><span class="who">Bob</span> Hey</li>
            <li class="msg" data-role="chat"><span class="who">Cara</span> Yo</li>
          </ul>
        </body>
      </html>
    HTML

    self.transport = ->(_req) { { status: 200, headers: { "Content-Type" => "text/html" }, body: html } }
    get "/rooms/1"

    assert_select "h1", "Hello & Welcome"
    assert_select "h1", /Welcome/
    assert_select "#top"
    assert_select "header#top.bar.sticky"
    assert_select ".messages li", count: 3
    assert_select "ul.messages > li.msg", 3
    assert_select "ul.messages li.unread .who", "Alice"
    assert_select "form[action='/messages'] input[name=body]#msg-input.field[required]"
    assert_select "li[data-role=chat]", count: 2
    assert_select "li[data-role*=not]", count: 1
    assert_select ".missing-banner", count: 0
    assert_select ".missing-banner", false

    # Scoped nested assert_select block
    assert_select "ul.messages" do
      assert_select "span.who", count: 3
      assert_select "span.who", "Bob", count: 1
    end

    # Failure message checks
    err_count = assert_raises(Minitest::Assertion) { assert_select "li.msg", count: 5 }
    assert_includes err_count.message, "5"
    assert_includes err_count.message, "3"

    err_text = assert_raises(Minitest::Assertion) { assert_select "h1", "Goodbye" }
    assert_includes err_text.message, '"h1"'
    assert_includes err_text.message, '"Goodbye"'
  end

  def test_assert_difference_and_assert_no_difference
    counter = 10
    ret = assert_difference(-> { counter }) do
      counter += 1
      :done
    end
    assert_equal :done, ret

    assert_difference(-> { counter }, 3) { counter += 3 }
    assert_difference(-> { counter }, -2) { counter -= 2 }
    assert_no_difference(-> { counter }) { counter = counter }

    err = assert_raises(Minitest::Assertion) do
      assert_difference(-> { counter }, 2) { counter += 1 }
    end
    assert_includes err.message, "change by 2"

    err2 = assert_raises(Minitest::Assertion) do
      assert_no_difference(-> { counter }) { counter += 1 }
    end
    assert_includes err2.message, "not to change"
  end

  def test_assert_changes_and_assert_no_changes
    state = nil
    ret = assert_changes(-> { state }, from: nil, to: "active") do
      state = "active"
      :ok
    end
    assert_equal :ok, ret

    assert_changes(-> { state }, from: "active", to: /arch/) { state = "archived" }
    assert_no_changes(-> { state }, from: "archived") { state = "archived" }

    err_no_change = assert_raises(Minitest::Assertion) do
      assert_changes(-> { state }) { state = "archived" }
    end
    assert_includes err_no_change.message, "did not change"

    err_from = assert_raises(Minitest::Assertion) do
      assert_changes(-> { state }, from: "draft", to: "live") { state = "live" }
    end
    assert_includes err_from.message, '"draft"'
    assert_includes err_from.message, '"archived"'

    err_to = assert_raises(Minitest::Assertion) do
      assert_changes(-> { state }, to: "deleted") { state = "live" }
    end
    assert_includes err_to.message, '"deleted"'
    assert_includes err_to.message, '"live"'

    err_unexpected = assert_raises(Minitest::Assertion) do
      assert_no_changes(-> { state }) { state = "changed" }
    end
    assert_includes err_unexpected.message, "not to change"
  end
end
