# frozen_string_literal: true

# What a body can raise (docs/body-language.md, "Errors"): the compiler records, per body, the error kinds it can fail
# with and the calls that raise each (the IR's `raises`), shows them on a statement's hover, and says them once per
# route in the quiet notice N-RESCUE. Nothing here changes the Rust that is emitted. No cargo and no HTTP.
#
#   ruby -Ilib test/test_rescue.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestRescue < Minitest::Test
  SCHEMA = <<~SQL
    CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT NOT NULL UNIQUE);
    CREATE TABLE logs (id INTEGER PRIMARY KEY, line TEXT NOT NULL);
    CREATE TABLE tags (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, label TEXT NOT NULL);
    CREATE UNIQUE INDEX index_tags_on_user_id_and_label ON tags (user_id, label);
  SQL

  HEAD = <<~RB
    server "rescue", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"
    migrations "db"
  RB

  STATEMENTS = <<~RB
    execute :add_user, args: { name: :string, email: :string }, sql: "INSERT INTO users (name, email) VALUES (:name, :email)"
    execute :rename, args: { id: :i64, name: :string }, sql: "UPDATE users SET name = :name WHERE id = :id"
    execute :set_email, args: { id: :i64, email: :string }, sql: "UPDATE users SET email = :email WHERE id = :id"
    execute :add_log, args: { line: :string }, sql: "INSERT INTO logs (line) VALUES (:line)"
    execute :add_tag, args: { user_id: :i64, label: :string }, sql: "INSERT INTO tags (user_id, label) VALUES (:user_id, :label)"
    execute :drop_user, args: { id: :i64 }, sql: "DELETE FROM users WHERE id = :id"
    query :user_name, args: { id: :i64 }, returns: :string?, sql: "SELECT name FROM users WHERE id = :id"
    params :Scores do
      field :scores, map(:i64)
    end
    helper :need, args: [:string], returns: :string do |s|
      raise "empty" if s.empty?
      s
    end
    def bump
      rename(id: 1, name: "x")
    end
  RB

  ROUTES = <<~RB
    post "/users" do
      add_user(name: "a", email: "b").to_s
    end
    post "/rename" do
      rename(id: 1, name: "n").to_s
    end
    post "/email" do
      set_email(id: 1, email: "e").to_s
    end
    post "/log" do
      add_log(line: "l").to_s
    end
    post "/tag" do
      add_tag(user_id: 1, label: "l").to_s
    end
    post "/drop" do
      drop_user(id: 1).to_s
    end
    get "/name" do
      user_name(id: 1) || raise("none")
    end
    post "/fetch", params: :Scores do
      params[:scores].fetch("a").to_s
    end
    get "/helper" do
      need("x")
    end
    post "/def" do
      n = bump
      n.to_s
    end
    post "/tx" do
      n = transaction do
        set_email(id: 1, email: "e")
      end
      n.to_s
    end
    post "/later" do
      later do
        set_email(id: 1, email: "e")
      end
      "queued"
    end
    get "/plain" do
      "ok"
    end
  RB

  # Compiles the DSL beside its migrations and yields the IR and the file; the notes stay for the caller.
  def read(src, schema: SCHEMA)
    Dir.mktmpdir("rescue") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "001_schema.sql"), schema)
      file = File.join(dir, "rescue.axum.rb")
      File.write(file, src)
      AxumDsl::Notify.reset!
      yield AxumDsl.read(file), file
    end
  end

  def raises(ir, method, path)
    ir["routes"].find { |r| r["method"] == method && r["path"] == path }.fetch("body")["raises"]
  end

  def app = HEAD + STATEMENTS + ROUTES

  def test_an_insert_into_a_table_with_a_unique_index_can_raise_record_not_unique
    read(app) do |ir, _|
      assert_equal({ "RecordNotUnique" => ["execute `add_user`"], "Other" => ["execute `add_user`"] }, raises(ir, "post", "/users"))
      assert_equal %w[RecordNotUnique Other], raises(ir, "post", "/tag").keys, "a composite unique index counts"
    end
  end

  def test_an_update_of_a_column_outside_every_unique_index_raises_only_other
    read(app) do |ir, _|
      assert_equal({ "Other" => ["execute `rename`"] }, raises(ir, "post", "/rename"))
      assert_equal %w[RecordNotUnique Other], raises(ir, "post", "/email").keys, "the update of the unique column"
    end
  end

  def test_an_insert_into_a_table_with_only_a_rowid_key_and_a_delete_raise_only_other
    read(app) do |ir, _|
      assert_equal({ "Other" => ["execute `add_log`"] }, raises(ir, "post", "/log"))
      assert_equal({ "Other" => ["execute `drop_user`"] }, raises(ir, "post", "/drop"))
    end
  end

  def test_without_migrations_every_insert_and_update_may_raise_record_not_unique
    src = app.sub(%(migrations "db"\n), "")
    read(src) do |ir, _|
      assert_equal %w[RecordNotUnique Other], raises(ir, "post", "/rename").keys
      assert_equal %w[Other], raises(ir, "post", "/drop").keys
    end
  end

  def test_raise_is_runtime_and_a_missing_map_key_is_key_error
    read(app) do |ir, _|
      assert_equal({ "Other" => ["query `user_name`"], "Runtime" => ["raise (line #{line_of(app, 'raise("none")')})"] }, raises(ir, "get", "/name"))
      assert_equal({ "KeyError" => ["fetch (line #{line_of(app, 'fetch("a")')})"] }, raises(ir, "post", "/fetch"))
    end
  end

  def test_the_kinds_travel_through_a_helper_a_def_and_a_transaction
    read(app) do |ir, _|
      assert_equal({ "Runtime" => ["helper `need`"] }, raises(ir, "get", "/helper"))
      assert_equal({ "Runtime" => ["raise (line #{line_of(app, 'raise "empty"')})"] }, helper_raises(ir, "need"), "the helper holds its own raise")
      assert_equal({ "Other" => ["execute `rename`"] }, raises(ir, "post", "/def"), "a def is inlined into the route")
      tx = raises(ir, "post", "/tx")
      assert_equal %w[RecordNotUnique Other], tx.keys
      assert_equal ["execute `set_email`", "transaction (line #{line_of(app, 'transaction do')})"], tx["Other"]
    end
  end

  def test_a_later_block_raises_for_itself_not_for_the_request
    read(app) do |ir, _|
      body = ir["routes"].find { |r| r["path"] == "/later" }["body"]
      assert_empty body["raises"], "the response has gone before the block runs"
      assert_equal %w[RecordNotUnique Other], body["later_raises"].keys
    end
  end

  # A relation `insert` renders INSERT OR IGNORE (Rails' meaning: skip a duplicate), so it cannot raise RecordNotUnique; `insert!` can.
  def test_a_skipping_insert_cannot_raise_record_not_unique
    skipping = { "sql" => "INSERT OR IGNORE INTO users (name, email) VALUES (:name, :email)" }
    raising = { "sql" => "INSERT INTO users (name, email) VALUES (:name, :email)" }
    refute AxumDsl::Db::Unique.risk?(skipping, SCHEMA)
    assert AxumDsl::Db::Unique.risk?(raising, SCHEMA)
  end

  def test_a_body_that_cannot_fail_raises_nothing
    read(app) { |ir, _| assert_empty raises(ir, "get", "/plain") }
  end

  def test_n_rescue_says_the_kinds_the_calls_and_who_answers
    read(app) do |_ir, _|
      note = AxumDsl::Notify.notes.find { |n| n.code == "N-RESCUE" && n.message.start_with?("`POST /users`") }
      assert_equal :notice, note.level
      assert_equal "`POST /users` can raise RecordNotUnique (execute `add_user`); Other (execute `add_user`). " \
                   "The generated 500 answers each.", note.message
      assert_nil AxumDsl::Notify.notes.find { |n| n.message.start_with?("`POST /later`") }, "a `later` block alone raises nothing the request answers"
      assert_nil AxumDsl::Notify.notes.find { |n| n.message.start_with?("`GET /plain`") }
    end
  end

  def test_n_rescue_names_the_error_filter_when_there_is_one
    src = app + "error do\n  render plain: \"boom\", status: :internal_server_error\nend\n"
    read(src) do |_ir, _|
      note = AxumDsl::Notify.notes.find { |n| n.message.start_with?("`POST /rename`") }
      assert_includes note.message, "The `error` filter (line #{line_of(src, 'error do')}) answers each."
    end
  end

  def test_n_rescue_is_quiet_unless_asked_for_by_name
    read(app) do |_ir, _|
      refute_includes AxumDsl::Notify.visible({}).map(&:code), "N-RESCUE"
      refute_includes AxumDsl::Notify.visible("AXUM_DSL_NOTICE" => "N-DESTROY").map(&:code), "N-RESCUE"
      assert_includes AxumDsl::Notify.visible("AXUM_DSL_NOTICE" => "N-RESCUE").map(&:code), "N-RESCUE"
      assert_includes AxumDsl::Notify.visible("AXUM_DSL_NOTICE" => "all").map(&:code), "N-RESCUE"
    end
  end

  def test_the_hover_of_a_call_lists_what_it_raises
    read(app) do |_ir, file|
      analysis = AxumDsl::Lsp::Analysis.new(file, File.read(file))
      assert_includes hover(analysis, "add_user(name", app), "raises: RecordNotUnique, Other (execute `add_user`)"
      assert_includes hover(analysis, "rename(id: 1, name: \"n\")", app), "raises: Other (execute `rename`)"
      assert_includes hover(analysis, "need(\"x\")", app), "raises: Runtime (helper `need`)"
    end
  end

  # Campfire, when it is next to this repo: the notice of three actions that write.
  def test_campfire_sample
    campfire = File.expand_path("../../campfire_axum_dsl/campfire.axum.rb", __dir__)
    skip "no Campfire next to this repo" unless File.file?(campfire)

    AxumDsl::Notify.reset!
    begin
      AxumDsl.read(campfire)
    rescue AxumDsl::CompileError => e
      skip "the Campfire on disk is not saved with the Rails renames yet" if e.message.match?(/is Rails' `find_signed`|as in Rails \(it ends the chain|will take Rails' meaning|already skips duplicates/)
      raise
    end
    notes = AxumDsl::Notify.notes.select { |n| n.code == "N-RESCUE" }
    ["`POST /join/{join_code}`", "`POST /first_run`", "`POST /rooms/{id}/messages`"].each do |route|
      note = notes.find { |n| n.message.start_with?(route) }
      if route.end_with?("messages`")
        assert_includes note.message, "can raise RecordNotUnique (", "#{route} writes rows that carry unique indexes"
        assert_includes note.message, "The generated 500 answers each."
      else
        assert_includes note.message, "A `rescue` answers RecordNotUnique (", "#{route} rescues the unique violation, as Rails does"
        refute_includes note.message, "can raise RecordNotUnique"
      end
    end
  end

  def test_each_kind_has_its_rails_class


    assert_equal "ActiveRecord::RecordNotUnique", AxumDsl::Docs.error_class("RecordNotUnique")
    assert_equal "ActiveRecord::RecordNotFound", AxumDsl::Docs.error_class("RecordNotFound")
    assert_equal "ActiveSupport::MessageVerifier::InvalidSignature", AxumDsl::Docs.error_class("InvalidSignature")
    assert_equal "KeyError", AxumDsl::Docs.error_class("KeyError")
    assert_equal "RuntimeError", AxumDsl::Docs.error_class("Runtime")
    assert_equal "StandardError", AxumDsl::Docs.error_class("Other")
    assert_equal "StandardError", AxumDsl::Docs::ERROR_GROUP
    assert_equal AxumDsl::Docs::ERROR_KINDS.keys.sort, AxumDsl::Body::RAISE_KINDS.values.sort
  end

  # --- rescue (docs/body-language.md, "Errors") -----------------------------------------------------------------

  def emit(src, schema: SCHEMA)
    Dir.mktmpdir("rescue") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "001_schema.sql"), schema)
      file = File.join(dir, "rescue.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def refusal(src)
    AxumDsl::Notify.reset!
    Dir.mktmpdir("rescue") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "001_schema.sql"), SCHEMA)
      file = File.join(dir, "rescue.axum.rb")
      File.write(file, src)
      assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }.message
    end
  end

  # The body as the last route of the app, so every declared statement is still called; canonical_order sorts routes, so find it by `POST /r`.
  def route(body) = app + "post \"/r\" do\n#{body.gsub(/^/, '  ')}\nend\n"

  RESCUE_UNIQUE = <<~RB
    begin
      add_user(name: "a", email: "b").to_s
    rescue ActiveRecord::RecordNotUnique => e
      e.message
    end
  RB

  def test_a_rescue_region_is_a_labelled_block_and_its_clause_takes_the_kind
    main = emit(route(RESCUE_UNIQUE))
    assert_includes main, "let __r = 'rescue1: {"
    assert_includes main, "Ok::<_, AppError>("
    assert_includes main, "break 'rescue1 Err(AppError::from(__x))", "the call's `?` leaves the region, not the body"
    assert_includes main, "Err(__err1 @ AppError::RecordNotUnique(_)) =>"
    assert_includes main, "__err1.to_string()", "e.message"
    assert_includes main, "Err(__err1) => return Err(__err1),", "a kind no clause takes goes on"
    refute_includes main, "class_name", "the Rails class name is written only when a clause reads it"
  end

  def test_the_rescued_kind_leaves_the_raise_set_and_n_rescue_says_so
    read(route(RESCUE_UNIQUE)) do |ir, _|
      body = ir["routes"].find { |r| r["method"] == "post" && r["path"] == "/r" }.fetch("body")
      assert_equal ["Other"], body["raises"].keys, "the unique violation is answered, the rest goes on"
      assert_equal [{ "kind" => "RecordNotUnique", "line" => line_of(route(RESCUE_UNIQUE), "rescue ActiveRecord"), "sources" => ["execute `add_user`"] }], body["rescued"]
      note = AxumDsl::Notify.notes.find { |n| n.message.start_with?("`POST /r`") }
      assert_includes note.message, "can raise Other (execute `add_user`)"
      assert_includes note.message, "A `rescue` answers RecordNotUnique (execute `add_user`) at the `rescue` on line #{line_of(route(RESCUE_UNIQUE), 'rescue ActiveRecord')}."
    end
  end

  def test_a_region_that_raises_only_what_it_rescues_says_that
    src = route("begin\n  need(\"x\")\nrescue RuntimeError\n  \"none\"\nend\n")
    read(src) do |_ir, _|
      note = AxumDsl::Notify.notes.find { |n| n.message.start_with?("`POST /r`") }
      assert_includes note.message, "can raise only what a `rescue` answers: Runtime (helper `need`)"
    end
  end

  def test_standard_error_takes_every_rescuable_kind_but_not_other
    main = emit(route("begin\n  need(\"x\")\nrescue => e\n  e.class.name\nend\n"))
    assert_includes main, "AppError::RecordNotUnique(_) | AppError::RecordNotFound { .. } | AppError::RecordInvalid(_) | AppError::InvalidSignature | AppError::KeyError(_) | AppError::Runtime(_)"
    assert_includes main, "fn class_name(&self) -> &'static str {", "e.class.name writes the Rails class names"
    assert_includes main, "AppError::Runtime(_) => \"RuntimeError\","
    assert_includes refusal(route("begin\n  drop_user(id: 1).to_s\nrescue StandardError\n  \"x\"\nend\n")), "it can raise Other (which no `rescue` takes)"
  end

  def test_clauses_are_matched_in_order_and_each_may_name_several_kinds
    main = emit(route("begin\n  add_user(name: \"a\", email: \"b\").to_s + need(\"x\")\nrescue RuntimeError\n  \"b\"\nrescue ActiveRecord::RecordNotUnique\n  \"a\"\nend\n"))
    first = main.index("Err(__err1 @ AppError::Runtime(_)) =>") or flunk "no clause for RuntimeError"
    second = main.index("Err(__err1 @ AppError::RecordNotUnique(_)) =>") or flunk "no clause for the second"
    assert_operator first, :<, second, "the clauses keep their order"
  end

  def test_a_def_with_a_rescue_is_inlined_and_a_failure_in_a_clause_leaves_the_enclosing_region
    src = app + <<~RB
      def attempt
        add_user(name: "a", email: "b")
      rescue ActiveRecord::RecordNotUnique
        0
      end
      post "/r" do
        begin
          n = attempt
          raise "again" if n == 0
          n.to_s
        rescue RuntimeError => e
          e.message
        end
      end
    RB
    main = emit(src)
    assert_includes main, "'rescue1: {", "the route's region"
    assert_includes main, "'rescue2: {", "and the def's own"
    assert_includes main, "break 'rescue1 Err(AppError::Runtime(\"again\".to_string()))", "a raise in the route's region leaves that region"
  end

  def test_bare_raise_re_raises_and_raise_kind_builds_the_framework_error
    main = emit(route("begin\n  add_user(name: \"a\", email: \"b\").to_s\nrescue ActiveRecord::RecordNotUnique\n  raise\nend\n"))
    assert_includes main, "return Err(__err1)", "a bare raise passes the error on"
    main = emit(route("raise ActiveRecord::RecordNotFound unless need(\"x\").empty?\n\"x\"\n"))
    assert_includes main, "AppError::RecordNotFound { query: \"\" }"
    main = emit(route("raise KeyError, \"gone\" unless need(\"x\").empty?\n\"x\"\n"))
    assert_includes main, "AppError::KeyError(\"gone\".to_string())"
  end

  def test_the_deferred_and_unsafe_spellings_are_refused_with_a_reason
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError\n  \"a\"\nelse\n  \"b\"\nend\n")), "`else` in a `begin ... rescue` is deferred"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError\n  \"a\"\nensure\n  \"b\"\nend\n")), "`ensure` is deferred"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError\n  retry\nend\n")), "`retry` is deferred"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue Exception\n  \"a\"\nend\n")), "panics are not rescued; write `rescue => e`"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue ActiveRecord::RecordNotUniq\n  \"a\"\nend\n")), "ActiveRecord::RecordNotUnique"
    assert_includes refusal(route("raise\n")), "a bare `raise` re-raises the error a `rescue` clause caught"
  end

  def test_a_clause_for_a_kind_nothing_raises_is_refused_and_lists_what_can_be_raised
    message = refusal(route("begin\n  add_user(name: \"a\", email: \"b\").to_s\nrescue KeyError\n  \"a\"\nend\n"))
    assert_includes message, "nothing in this `begin` block can raise KeyError"
    assert_includes message, "it can raise RecordNotUnique through execute `add_user`"
    assert_includes refusal(route("begin\n  \"fine\"\nrescue RuntimeError\n  \"a\"\nend\n")), "it cannot fail"
  end

  def test_a_shadowed_clause_and_clause_values_of_different_types_are_refused
    shadow = refusal(route("begin\n  need(\"x\")\nrescue => e\n  e.message\nrescue RuntimeError\n  \"b\"\nend\n"))
    assert_includes shadow, "this `rescue` is never reached: an earlier clause already takes RuntimeError"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError\n  1\nend\n")), "type mismatch"
  end

  def test_the_rescued_error_has_only_message_and_class_name
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError => e\n  e.backtrace\nend\n")), "has `message` and `class.name`, nothing else"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError => e\n  e\nend\n")), "is the rescued error"
    assert_includes refusal(route("begin\n  need(\"x\")\nrescue RuntimeError => e\n  \"a\"\nend\n")), "`e` is never read"
  end

  def test_a_rescue_inside_a_transaction_or_later_block_is_refused
    inside = route("n = transaction do\n  begin\n    set_email(id: 1, email: \"e\")\n  rescue ActiveRecord::RecordNotUnique\n    0\n  end\nend\nn.to_s\n")
    assert_includes refusal(inside), "only a `query`/`execute` call may run there"
  end

  # --- find_signed!, rescue_from and Rails' default responses --------------------------------------------------------

  SIGNED_HEAD = <<~RB
    server "signed", version: "0.1.0"
    setting :secret_key, env: "SECRET_KEY_BASE", secret: true
    params :TokenPath do
      field :token, :string, in: :path
    end
  RB

  def signed_main(src) = emit_plain(SIGNED_HEAD + src)

  def emit_plain(src)
    Dir.mktmpdir("signed") do |dir|
      file = File.join(dir, "signed.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def signed_refusal(src)
    Dir.mktmpdir("signed") do |dir|
      file = File.join(dir, "signed.axum.rb")
      File.write(file, SIGNED_HEAD + src)
      assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }.message
    end
  end

  TOKENS = <<~RB
    controller "Tokens" do
      rescue_from(ActiveSupport::MessageVerifier::InvalidSignature) { render plain: "", status: :not_found }

      get "/t/:token", params: :TokenPath, action: :show do
        id = find_signed!(params[:token], purpose: "user/avatar", secret: :secret_key)
        id.to_s
      end
    end
  RB

  def test_find_signed_bang_raises_invalid_signature_and_find_signed_answers_nil
    main = signed_main(TOKENS)
    assert_includes main, ".ok_or(AppError::InvalidSignature)?", "find_signed! raises the kind"
    main = signed_main("get \"/t/:token\", params: :TokenPath do\n  id = find_signed(params[:token], purpose: \"user/avatar\", secret: :secret_key)\n  return render plain: \"\", status: :not_found if id.nil?\n  id.to_s\nend\n")
    refute_includes main, "ok_or(AppError::InvalidSignature)"
  end

  # --- a statement's bang call: Rails' find_by! -----------------------------------------------------------------

  BANG_ROUTE = "get \"/b\" do\n  user_name!(id: 1)\nend\n"

  def test_a_statement_bang_call_raises_record_not_found_and_answers_the_row
    read(app + BANG_ROUTE) do |ir, file|
      assert_equal({ "RecordNotFound" => ["user_name! (line #{app.lines.size + 2})"], "Other" => ["query `user_name`"] }, raises(ir, "get", "/b"))
      main = AxumDsl::Emit.files(ir, file).fetch("src/main.rs")
      assert_includes main, ".ok_or(AppError::RecordNotFound { query: \"user_name\" })", "a nil row raises the kind"
    end
  end

  def test_a_rescue_from_record_not_found_answers_a_bang_call
    src = app + "controller \"Bangs\" do\n  rescue_from(ActiveRecord::RecordNotFound) { render plain: \"\", status: :not_found }\n#{BANG_ROUTE}end\n"
    read(src) do |ir, file|
      assert_includes AxumDsl::Emit.files(ir, file).fetch("src/main.rs"), "Err(AppError::RecordNotFound { .. }) => {", "the handler answers the kind"
    end
  end

  def test_a_bang_call_of_a_statement_that_is_never_nil_is_refused
    src = app + "query :user_count, args: {}, returns: :i64, sql: \"SELECT count(*) FROM users\"\nget \"/b\" do\n  user_count!.to_s\nend\n"
    message = assert_raises(AxumDsl::CompileError) { read(src) { |*| nil } }.message
    assert_includes message, "`user_count!` raises RecordNotFound when query `user_count` finds no row"
    assert_includes message, "which is never nil; call `user_count`"
  end

  def test_a_bang_call_inside_a_transaction_is_refused
    src = app + "get \"/b\" do\n  n = transaction do\n    user_name!(id: 1)\n  end\n  n\nend\n"
    message = assert_raises(AxumDsl::CompileError) { read(src) { |*| nil } }.message
    assert_includes message, "`user_name!` cannot run inside a `transaction` or a law"
  end

  def test_the_old_name_is_refused_with_the_new_ones
    message = signed_refusal("get \"/t/:token\", params: :TokenPath do\n  id = rails_signed_id(params[:token], purpose: \"user/avatar\", secret: :secret_key)\n  id.to_s\nend\n")
    assert_includes message, "`rails_signed_id` is Rails' `find_signed`"
    assert_includes message, "`find_signed!`"
  end

  def test_a_rescue_from_answers_its_kind_before_the_generic_error_arm
    main = signed_main(TOKENS)
    arm = main.index("Err(AppError::InvalidSignature) => {") or flunk "no arm for the handler"
    generic = main.index("Err(message) => error_response(&message),", arm) or flunk "no generic arm after it"
    assert_operator arm, :<, generic
    assert_includes main[arm...generic], "StatusCode::NOT_FOUND", "the handler's own response"
  end

  def test_a_rescue_from_may_name_a_def_and_a_concern_gives_every_controller_one
    src = <<~RB
      def gone
        render plain: "", status: :gone
      end
      concern :Signed do
        rescue_from ActiveSupport::MessageVerifier::InvalidSignature, with: :gone
      end
      include :Signed
      get "/t/:token", params: :TokenPath do
        id = find_signed!(params[:token], purpose: "user/avatar", secret: :secret_key)
        id.to_s
      end
    RB
    main = signed_main(src)
    assert_includes main, "Err(AppError::InvalidSignature) => {"
    assert_includes main, "StatusCode::GONE"
  end

  def test_rescue_from_refusals
    handler = "rescue_from(ActiveSupport::MessageVerifier::InvalidSignature) { render plain: \"\", status: :not_found }\n"
    action = "get \"/t/:token\", params: :TokenPath, action: :show do\n  id = find_signed!(params[:token], purpose: \"user/avatar\", secret: :secret_key)\n  id.to_s\nend\n"
    nothing = "get \"/n\", action: :plain do\n  \"ok\"\nend\n"
    assert_includes signed_refusal("controller \"A\" do\n#{handler}#{nothing}end\n"), "no action of A can raise ActiveSupport::MessageVerifier::InvalidSignature"
    assert_includes signed_refusal("controller \"A\" do\n#{handler}#{handler}#{action}end\n"), "two `rescue_from` for InvalidSignature"
    concern = "concern :C do\n#{handler}end\ninclude :C\n"
    assert_includes signed_refusal("#{concern}controller \"A\" do\n#{handler}#{action}end\n"), "a concern's, which every controller has"
    assert_includes signed_refusal("controller \"A\" do\nrescue_from(ActiveSupport::MessageVerifier::InvalidSignature) { \"nope\" }\n#{action}end\n"), "a `rescue_from` handler answers the request"
    assert_includes signed_refusal("controller \"A\" do\nrescue_from ActiveSupport::MessageVerifier::InvalidSignature\n#{action}end\n"), "needs `with: :a_def` or a block"
    assert_includes signed_refusal("controller \"A\" do\nrescue_from(ActiveRecord::RecordNotFoundd) { render plain: \"\", status: :not_found }\n#{action}end\n"), "ActiveRecord::RecordNotFound"
  end

  def test_an_unrescued_record_not_found_gets_the_not_found_body_or_a_404_and_a_record_not_unique_stays_as_it_was
    raiser = "get \"/r\" do\n  raise ActiveRecord::RecordNotFound unless need(\"x\").empty?\n  \"ok\"\nend\n"
    helper = "helper :need, args: [:string], returns: :string do |s|\n  s\nend\n"
    main = emit_plain("server \"plain\", version: \"0.1.0\"\n" + helper + raiser)
    assert_includes main, "Err(AppError::RecordNotFound { .. }) => { let mut response", "no not_found body: a plain 404"
    assert_includes main, "StatusCode::NOT_FOUND"
    main = emit_plain("server \"plain\", version: \"0.1.0\"\n" + helper + "not_found do\n  status 404\n  html(\"gone\")\nend\n" + raiser)
    assert_includes main, "Err(AppError::RecordNotFound { .. }) => not_found().await,"
    unique = "raise ActiveRecord::RecordNotUnique unless need(\"x\").empty?"
    refute_includes emit_plain("server \"plain\", version: \"0.1.0\"\n" + helper + "get \"/u\" do\n  #{unique}\n  \"ok\"\nend\n"), "RecordNotUnique(_)) =>", "Rails has no default response for it: it stays the error filter or a 500"
  end

  def test_n_rescue_names_the_rescue_from_that_answers
    src = app + <<~RB
      setting :secret_key, env: "SECRET_KEY_BASE", secret: true
      params :TokenPath do
        field :token, :string, in: :path
      end
      controller "Tokens" do
        rescue_from(ActiveSupport::MessageVerifier::InvalidSignature) { render plain: "", status: :not_found }
        get "/t/:token", params: :TokenPath, action: :show do
          id = find_signed!(params[:token], purpose: "user/avatar", secret: :secret_key)
          id.to_s
        end
      end
    RB
    read(src) do |_ir, _|
      note = AxumDsl::Notify.notes.find { |n| n.message.start_with?("`GET /t/{token}`") }
      assert_equal "`GET /t/{token}` can raise only what a `rescue_from` answers: InvalidSignature (find_signed! (line #{line_of(src, 'find_signed!')})) " \
                   "by the `rescue_from` on line #{line_of(src, 'rescue_from(')}.", note.message
    end
  end

  def test_n_rescue_text_of_the_routes_without_a_rescue_is_unchanged

    read(app) do |_ir, _|
      note = AxumDsl::Notify.notes.find { |n| n.message.start_with?("`POST /users`") }
      refute_includes note.message, "rescue"
    end
  end


  private

  def line_of(text, needle) = text.lines.index { |l| l.include?(needle) } + 1

  def helper_raises(ir, name) = ir["user_helpers"].find { |h| h["name"] == name }["body"]["raises"]

  def hover(analysis, needle, text)
    lines = text.split("\n", -1)
    line = lines.index { |l| l.include?(needle) }
    AxumDsl::Lsp::Hover.at(analysis, line, lines[line].index(needle)).dig(:contents, :value)
  end
end
