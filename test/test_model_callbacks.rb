# frozen_string_literal: true

# `after_create` / `after_create_commit` in a model (docs/database.md, "Callbacks"): where the callbacks run (the end of the `transaction`
# that calls the insert, before its final expression), how their arguments are bound, the notice and the refusals. No cargo and no HTTP.
#
#   ruby -Ilib test/test_model_callbacks.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestModelCallbacks < Minitest::Test
  HEAD = <<~RB
    server "callbacks", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :users do
      field :id, :i64
      field :seen, :i64
    end

    table :notes do
      field :id, :i64
      field :user_id, :i64
      field :body, :string
    end
  RB

  INDEX = 'execute :index_note, args: { note_id: :i64, body: :string }, sql: "UPDATE notes SET body = :body WHERE id = :note_id"'
  BUMP = 'execute :bump_user, args: { user_id: :i64 }, sql: "UPDATE users SET seen = seen + 1 WHERE id = :user_id"'
  CREATE = "query :create_note, args: { user_id: :i64 }, returns: :i64 do\n    insert!(user_id: arg(:user_id), returning: :id)\n  end"
  CALLBACKS = "after_create :index_note\n  after_create :bump_user"

  CALL = 'id = create_note(user_id: 1, body: "indexed")'
  TX = "post \"/notes\" do\n  text(transaction do\n    #{CALL}\n    id\n  end.to_s)\nend\n".freeze

  # The audit tests bring their own statements (an unused statement is refused), so index_note and bump_user are left out.
  def model(callbacks: CALLBACKS, create: CREATE, extra: "")
    base = extra.include?("audit_note") ? "" : "#{INDEX}\n  #{BUMP}"
    "model :Note, table: :notes do\n  #{callbacks}\n  #{create}\n  #{base}\n  #{extra}\nend\n"
  end

  def source(model: model(), route: TX) = "#{HEAD}#{model}#{route}"

  def tx_route(stmts) = "post \"/notes\" do\n  text(transaction do\n    #{stmts}\n  end.to_s)\nend\n"

  def read(src)
    Dir.mktmpdir("callbacks") do |dir|
      file = File.join(dir, "callbacks.axum.rb")
      File.write(file, src)
      yield AxumDsl.read(file), file
    end
  end

  def rust(src) = read(src) { |ir, file| AxumDsl::Emit.files(ir, file)["src/main.rs"] }

  def refused(src, text)
    Dir.mktmpdir("callbacks") do |dir|
      file = File.join(dir, "callbacks.axum.rb")
      File.write(file, src)
      error = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes error.message, text
      error
    end
  end

  def test_callbacks_run_after_the_create_in_declaration_order_before_the_final_expression
    code = rust(source)
    tx = code[code.index("db_tx(")..]
    positions = %w[create_note index_note bump_user Ok(].map { |name| tx.index(name) }
    refute_includes positions, nil
    assert_equal positions.sort, positions, "create, index, bump, then the final Ok"
  end

  def test_after_create_commit_expands_like_after_create
    commit = model(callbacks: "after_create_commit :index_note\n  after_create_commit :bump_user")
    plain = ->(src) { rust(src).gsub(%r{/tmp/[^"\\]*callbacks\.axum\.rb}, "FILE") }
    assert_equal plain.(source), plain.(source(model: commit))
  end

  def test_the_notice_lists_the_callbacks_and_where_each_argument_comes_from
    AxumDsl::Notify.reset!
    read(source) { |_ir, _file| }
    notes = AxumDsl::Notify.notes.select { |n| n.code == "N-CALLBACKS" }
    assert_equal 1, notes.size
    assert_equal :notice, notes.first.level
    message = notes.first.message
    assert_includes message, "1. after_create index_note(note_id from the new row's id, body from the keyword `body:` on the call): UPDATE notes"
    assert_includes message, "2. after_create bump_user(user_id from the argument `user_id`): UPDATE users"
  end

  def test_a_create_as_the_final_expression_is_refused
    refused(source(route: tx_route('create_note(user_id: 1, body: "x")')), "not its final expression")
  end

  def test_a_create_outside_a_transaction_is_refused
    refused(source(route: "post \"/notes\" do\n  text(#{CALL.sub('id = ', '')}.to_s)\nend\n"), "top-level statement of a `transaction` block")
  end

  def test_a_create_in_a_conditional_is_refused
    refused(source(route: tx_route("if true\n      #{CALL}\n    end\n    1")), "not in a conditional")
  end

  def test_a_missing_extra_keyword_is_refused
    refused(source(route: tx_route("id = create_note(user_id: 1)\n    id")), "takes `body:`")
  end

  def test_an_argument_that_is_both_a_create_argument_and_the_id_is_refused
    create = "query :create_note, args: { id: :i64, user_id: :i64, body: :string }, returns: :i64 do\n    insert!(id: arg(:id), user_id: arg(:user_id), body: arg(:body), returning: :id)\n  end"
    tag = 'execute :tag_note, args: { id: :i64 }, sql: "UPDATE notes SET body = body WHERE id = :id"'
    refused(source(model: model(create: create, callbacks: "after_create :tag_note", extra: tag), route: tx_route("create_note(id: 1, user_id: 1, body: \"x\")\n    1")),
            "is both an argument of `create_note` and the new row's id")
  end

  def test_an_unknown_callback_suggests_the_nearest_statement
    error = refused(source(model: model(callbacks: "after_create :index_notes")), "no statement `index_notes`")
    assert_includes error.message, "index_note"
  end

  def test_a_duplicate_callback_is_refused
    refused(source(model: model(callbacks: "after_create :index_note\n  after_create_commit :index_note")), "declares `after_create_commit :index_note` twice")
  end

  RENAME = "execute :rename_note, args: { id: :i64, body: :string } do\n    where(id: arg(:id)).update(body: arg(:body))\n  end"
  DROP = "execute :drop_note, args: { id: :i64 } do\n    where(id: arg(:id)).destroy\n  end"
  AUDIT = "execute :audit_note, args: { id: :i64 }, sql: \"UPDATE notes SET body = body WHERE id = :id\""
  RENAME_CALL = "rename_note(id: 1, body: \"x\")"
  # The create without an extra keyword, then the statement under test, then the final expression.
  def after_create_and(stmt) = tx_route("id = create_note(user_id: 1)\n    #{stmt}\n    id")

  def positions(code, *names)
    tx = code[code.index("db_tx(")..]
    names.map { |name| tx.index(name) }.tap { |p| refute_includes p, nil, "#{names} in the transaction" }
  end

  def test_after_update_commit_runs_after_the_update_with_the_statements_own_id
    src = source(model: model(callbacks: "after_update_commit :audit_note", extra: "#{RENAME}\n  #{AUDIT}"), route: after_create_and(RENAME_CALL))
    p = positions(rust(src), "rename_note", "audit_note", "Ok(")
    assert_equal p.sort, p, "update, audit, then the final Ok"
  end

  def test_after_update_commit_does_not_follow_the_create
    src = source(model: model(callbacks: "after_update_commit :audit_note", extra: "#{RENAME}\n  #{AUDIT}"), route: after_create_and(RENAME_CALL))
    assert_equal 1, rust(src).scan("audit_note_on(__tx").size, "after the update only, not after the create"
  end

  def test_after_destroy_commit_runs_after_the_destroy
    src = source(model: model(callbacks: "after_destroy_commit :audit_note", extra: "#{DROP}\n  #{AUDIT}"), route: after_create_and("drop_note(id: 1)"))
    p = positions(rust(src), "drop_note", "audit_note", "Ok(")
    assert_equal p.sort, p
  end

  def test_after_save_commit_follows_the_create_and_the_update
    model = model(callbacks: "after_save_commit :audit_note", extra: "#{RENAME}\n  #{AUDIT}")
    code = rust(source(model: model, route: after_create_and(RENAME_CALL)))
    assert_equal 2, code.scan("audit_note_on(__tx").size, "once after the create, once after the update"
  end

  def test_update_all_and_delete_all_have_no_callbacks
    all = "execute :rename_all, args: { id: :i64, body: :string } do\n    where(id: arg(:id)).update_all(body: arg(:body))\n  end\n  " \
          "execute :drop_all, args: { id: :i64 } do\n    where(id: arg(:id)).delete_all\n  end"
    refused(source(model: model(callbacks: "after_update_commit :audit_note", extra: "#{AUDIT}\n  #{all}")), "has no `update` relation for it to follow")
    refused(source(model: model(callbacks: "after_destroy_commit :audit_note", extra: "#{AUDIT}\n  #{all}")), "has no `destroy` relation for it to follow")
  end

  def test_the_notice_names_the_update_it_follows
    AxumDsl::Notify.reset!
    read(source(model: model(callbacks: "after_update_commit :audit_note", extra: "#{RENAME}\n  #{AUDIT}"), route: after_create_and(RENAME_CALL))) { |_ir, _file| }
    message = AxumDsl::Notify.notes.find { |n| n.code == "N-CALLBACKS" }.message
    assert_includes message, "`rename_note` of model \"Note\" runs its callbacks"
    assert_includes message, "1. after_update_commit audit_note(id from the argument `id`)"
  end

  def test_an_update_without_the_id_argument_the_callback_takes_is_refused
    refused(source(model: model(callbacks: "after_update_commit :index_note", extra: RENAME)), "must take it as an argument named `note_id`")
  end

  def test_an_update_site_is_refused_outside_a_transaction
    src = source(model: model(callbacks: "after_update_commit :audit_note", extra: "#{RENAME}\n  #{AUDIT}"),
                 route: "post \"/notes\" do\n  #{RENAME_CALL}\n  text(\"x\")\nend\n")
    refused(src, "top-level statement of a `transaction` block")
  end

  def test_other_callbacks_are_not_supported_yet
    %w[before_save after_update].each do |kind|
      refused(source(model: model(callbacks: "#{kind} :index_note")), "`#{kind}` is not supported yet")
    end
  end

  def test_a_model_without_an_insert_is_refused
    find = "query :find_note, args: { id: :i64 }, returns: :i64 do\n    where(id: arg(:id)).count\n  end"
    refused(source(model: model(create: find), route: ""), "has no `insert!` relation for it to follow")
  end

  # --- before_create (docs/database.md, "Callbacks"): the insert's VALUES, at compile time ---------------------------------------------

  BC_HEAD = <<~RB
    server "bc", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :msgs do
      field :id, :i64
      field :room, :i64
      field :token, :string
      field :seen_at, :string
      field :n, :i64
    end
  RB
  BC_ROUTE = "post \"/m\" do\n  text(create_msg(room: 1).to_s)\nend\n"

  def bc(callback, insert: "insert!(room: arg(:room), returning: :id)", extra: "")
    "#{BC_HEAD}model :Msg, table: :msgs do\n  #{callback}\n  #{extra}\n  query :create_msg, args: { room: :i64 }, returns: :i64 do\n    #{insert}\n  end\nend\n#{BC_ROUTE}"
  end

  def bc_sql(src) = rust(src)[/INSERT[^\n]*/]

  UUID = "lower(hex(randomblob(4)))"
  NOW_SQL = "strftime('%Y-%m-%d %H:%M:%f', 'now')"

  def test_before_create_or_assign_fills_a_column_the_insert_does_not_list_with_random_uuid
    sql = bc_sql(bc("before_create { self.token ||= Random.uuid }"))
    assert_includes sql, "INSERT INTO msgs (room, token) VALUES (:room, #{UUID}"
  end

  def test_before_create_or_assign_is_skipped_when_the_insert_lists_the_column
    sql = bc_sql(bc("before_create { self.token ||= Random.uuid }", insert: "insert!(room: arg(:room), token: \"mine\", returning: :id)"))
    assert_includes sql, "(room, token) VALUES (:room, 'mine')"
    refute_includes sql, "randomblob"
  end

  def test_before_create_assign_always_wins
    sql = bc_sql(bc("before_create { self.n = 7 }", insert: "insert!(room: arg(:room), n: 1, returning: :id)"))
    assert_includes sql, "(room, n) VALUES (:room, 7)"
  end

  def test_before_create_time_now_is_the_stamp_sql
    sql = bc_sql(bc("before_create { self.seen_at ||= Time.now }"))
    assert_includes sql, "(room, seen_at) VALUES (:room, #{NOW_SQL})"
  end

  def test_before_create_lambda_with_a_string_literal
    sql = bc_sql(bc("before_create -> { self.token = \"x\" }"))
    assert_includes sql, "(room, token) VALUES (:room, 'x')"
  end

  def test_before_create_several_assignments_in_one_block
    sql = bc_sql(bc("before_create do\n    self.token ||= Random.uuid\n    self.n = 3\n  end"))
    assert_includes sql, "(room, token, n) VALUES (:room, #{UUID}"
    assert_includes sql, ", 3)"
  end

  def test_before_create_expr_of_the_model
    sql = bc_sql(bc("before_create { self.token ||= expr(:zero) }", extra: "expr :zero, type: :string, sql: \"'zero'\""))
    assert_includes sql, "(room, token) VALUES (:room, 'zero')"
  end

  def test_before_create_also_fills_a_plain_insert
    sql = bc_sql(bc("before_create { self.n ||= 5 }", insert: "insert(room: arg(:room), returning: :id)"))
    assert_includes sql, "(room, n) VALUES (:room, 5)"
  end

  def test_before_create_unknown_column_is_refused
    refused(bc("before_create { self.nope ||= 1 }"), "table `msgs` has no column `nope`")
  end

  def test_before_create_type_mismatch_is_refused
    refused(bc("before_create { self.n ||= Random.uuid }"), "`n` is :i64, but `Random.uuid` is a :string")
  end

  def test_before_create_unsupported_value_is_refused
    refused(bc("before_create { self.token = generate_join_code }"), "`before_create` sets a column to a literal, `Time.now`, `Random.uuid` or `expr(:name)`")
  end

  def test_before_create_with_a_symbol_is_refused
    refused(bc("before_create :set_token"), "write the block")
  end

  def test_before_create_other_statements_are_refused
    refused(bc("before_create { self.n += 1 }"), "`self.column ||= value` or `self.column = value`")
  end

  def test_before_create_column_given_twice_is_refused
    refused(bc("before_create do\n    self.n = 1\n    self.n = 2\n  end"), "assigns `n` twice")
  end
  # `belongs_to :creator, model: :User, default: -> { current(:user) }` (docs/database.md, "Callbacks"): a call of the insert that leaves
  # `creator_id:` out takes it from `current(:user).id` at the call site.
  DEFAULT_HEAD = <<~RB
    server "bt", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"
    table :users do
      field :id, :i64
    end
    table :notes do
      field :id, :i64
      field :creator_id, :i64
      field :body, :string
    end
    record :Me do
      field :id, :i64
    end
    query :me_by_id, args: { id: :i64 }, returns: :Me?, sql: "SELECT id FROM users WHERE id = :id"
    model :User, table: :users do
    end
  RB
  CURRENT = "current :user, returns: :Me?, required: :authenticate do\n  me_by_id(id: 1)\nend\n" \
            "before_action :authenticate do\n  return redirect_to(\"/login\") if current(:user).nil?\n  \"continue\"\nend\n"
  DEFAULT_ROUTE = "post \"/notes\" do\n  text(make_note(body: \"hi\").to_s)\nend\n"

  def dflt(default: "default: -> { current(:user) }", current: CURRENT, route: DEFAULT_ROUTE, assoc: "belongs_to :creator, model: :User, #{default}")
    "#{DEFAULT_HEAD}#{current}model :Note, table: :notes do\n  #{assoc}\n  " \
      "query :make_note, args: { creator_id: :i64, body: :string }, returns: :i64 do\n    insert!(creator_id: arg(:creator_id), body: arg(:body), returning: :id)\n  end\nend\n#{route}"
  end

  def test_belongs_to_default_fills_the_foreign_key_from_the_current_at_the_call
    code = rust(dflt)
    call = code.scan(/make_note\([^\n]*/).last # the first is the fn definition
    assert_includes call, ".id", "creator_id is the current's id"
    assert_includes code, "__currents.user"
  end

  def test_belongs_to_default_accepts_the_id_spelling
    assert_includes rust(dflt(default: "default: -> { current(:user).id }")), "__currents.user"
  end

  def test_an_explicit_foreign_key_wins_over_the_default
    code = rust(dflt(route: "post \"/notes\" do\n  text(make_note(creator_id: 7, body: \"hi\").to_s)\nend\n"))
    assert_includes code, "make_note("
    refute_match(/make_note\([^\n]*__currents/, code)
  end

  def test_a_missing_foreign_key_without_a_default_is_still_refused
    refused(dflt(assoc: "belongs_to :creator, model: :User"), "is missing its argument `creator_id:`")
  end

  def test_a_default_on_a_nilable_current_that_is_not_required_is_refused
    refused(dflt(current: CURRENT.sub(", required: :authenticate", "")), "`current(:user)` can be nil here: declare it `required: :<filter>`")
  end

  def test_a_default_other_than_the_current_is_refused
    refused(dflt(default: "default: -> { 1 }"), "`default:` is `-> { current(:name) }`")
  end

  def test_a_default_on_a_has_many_is_refused
    refused(dflt(assoc: "has_many :things, table: :notes, default: -> { current(:user) }"), "`default:` applies to belongs_to")
  end

  def test_a_default_in_a_transaction_is_refused
    route = "post \"/notes\" do\n  text(transaction do\n    make_note(body: \"hi\")\n  end.to_s)\nend\n"
    refused(dflt(route: route), "compute it before the `transaction` block")
  end
end
