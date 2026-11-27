# frozen_string_literal: true

# `params.expect(user: [...])` (docs/controllers.md, "Strong params"): the keys become nil-able form fields of the route's
# params, typed from the model's table; a missing envelope answers 400; the refusals.
#
#   ruby -Ilib test/test_params_expect.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestParamsExpect < Minitest::Test
  def read_ir(src, graph: nil)
    Dir.mktmpdir("expect") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, src)
      graph ? AxumDsl.read(file, graph: graph) : AxumDsl.read(file)
    end
  end

  def emit(src)
    Dir.mktmpdir("expect") do |dir|
      file = File.join(dir, "app.axum.rb")
      File.write(file, src)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def refused(src) = assert_raises(AxumDsl::CompileError) { read_ir(src) }.message

  def app(expect_call: "params.expect(user: [:name, :email_address, :password, { avatar: :upload }])", body: nil, group: "")
    body ||= "user_params[:name].to_s"
    <<~RB
      server "ctl", version: "0.1.0"
      table :users do
        field :id, :i64
        field :name, :string
        field :email_address, :string, optional: true
        field :password_digest, :string, optional: true
        field :created_at, :time, optional: true
      end
      model :User, table: :users do
      end
      #{group}controller "Users" do
        def create
          user_params = #{expect_call}
          #{body}
        end
      end
      post "/users", controller: "Users", action: :create#{group.empty? ? "" : ", params: :Join"}
    RB
  end

  def test_the_synthetic_400_guard_gives_no_halt_notice
    AxumDsl::Notify.reset!
    emit(app)
    assert_empty AxumDsl::Notify.notes.select { |n| n.code == "N-DEPRECATED-FEATURE" }
  end

  def fields(ir, name) = ir["params"].find { |p| p["name"] == name }["fields"]

  def test_keys_become_nilable_form_fields_typed_from_the_table
    ir = read_ir(app)
    assert_equal "UsersCreateParams", ir["routes"].last["params"]
    got = fields(ir, "UsersCreateParams").map { |f| [f["name"], f["type"], f["in"], f["wire_name"], f["optional"]] }
    assert_equal [["name", "string", "form", "user[name]", true], ["email_address", "string", "form", "user[email_address]", true],
                  ["password", "string", "form", "user[password]", true], ["avatar", "upload", "form", "user[avatar]", true]], got
  end

  def test_require_permit_is_the_same_envelope
    call = "params.require(:user).permit(:name, :email_address, :password, { avatar: :upload })"
    plain = ->(src) { fields(read_ir(src), "UsersCreateParams").map { |f| f.except("expected") } }
    assert_equal plain.call(app), plain.call(app(expect_call: call))
    assert_includes emit(app(expect_call: call)), "400"
  end

  def test_require_permit_refuses_an_unknown_key_and_an_empty_list
    assert_includes refused(app(expect_call: "params.require(:user).permit(:nme)")), "not a column"
    assert_includes refused(app(expect_call: "params.require(:user).permit")), "lists no key"
  end

  def test_a_declared_group_keeps_its_path_fields_and_gains_the_keys
    group = "params :Join do\n  field :code, :string, in: :path\nend\n"
    src = app(group: group).sub('post "/users"', 'post "/users/:code"')
    ir = read_ir(src)
    assert_equal %w[code name email_address password avatar], fields(ir, "Join").map { |f| f["name"] }
  end

  def test_the_extractor_renames_the_keys_and_a_missing_envelope_is_a_400
    main = emit(app)
    assert_includes main, 'rename = "user[name]"'
    assert_includes main, "400"
  end

  def test_the_graph_derives_each_param_from_its_column
    graph = AxumDsl::TypeGraph.new
    read_ir(app, graph: graph)
    node = graph.nodes["param:POST /users.name"]
    assert node, "expected a param: node for the name key"
    edge = graph.edges.find { |e| e.to == "param:POST /users.name" }
    assert_equal "column:users.name", edge.from
    assert_equal "expect user", edge.rule
    digest = graph.edges.find { |e| e.to == "param:POST /users.password" }
    assert_equal "column:users.password_digest", digest.from
  end

  def test_a_key_can_be_read_twice_without_moving_it
    main = emit(app(body: "x = user_params[:email_address].to_s\n    \"\#{x} \#{user_params[:email_address].to_s}\""))
    assert_includes main, "email_address.clone().unwrap_or_default()"
    refute_match(/[^.]\bemail_address\.unwrap_or_default\(\)/, main)
  end

  def test_an_unknown_key_is_refused_with_a_suggestion
    msg = refused(app(expect_call: "params.expect(user: [:nme])"))
    assert_includes msg, "`nme` is not a column"
    assert_includes msg, "name"
  end

  def test_a_second_nesting_level_is_refused
    assert_includes refused(app(expect_call: "params.expect(user: [{ settings: [:a] }])")), "second nesting level"
    assert_includes refused(app(expect_call: "params.expect(user: { name: [:a] })")), "array of symbols"
  end

  def test_a_non_scalar_column_must_be_typed
    assert_includes refused(app(expect_call: "params.expect(user: [:created_at])")), "write it as `{ created_at: :string }`"
  end

  def test_an_envelope_without_a_model_needs_typed_keys
    assert_includes refused(app(expect_call: "params.expect(person: [:name])")), "names no model"
    ir = read_ir(app(expect_call: "params.expect(person: [{ name: :string }])", body: 'user_params[:name].to_s'))
    assert_equal "person[name]", fields(ir, "UsersCreateParams").first["wire_name"]
  end

  def test_a_key_the_call_did_not_list_is_refused
    assert_includes refused(app(body: "user_params[:bio].to_s")), "not a key of `params.expect(...)`"
  end

  def test_expect_must_be_assigned
    assert_includes refused(app(expect_call: "1", body: "params.expect(user: [:name])\n    \"x\"")), "statement that names its result"
  end

  # `private` then `def user_params` (zero arguments, one `params.expect`/`require.permit`): Rails' own shape. A call in an
  # action body is the expect local, read as `user_params[:key]`; one def serves every action.
  def def_app(call: "params.expect(user: [:name, :email_address, :password, { avatar: :upload }])", endless: false, body: "user_params[:name].to_s", update: "user_params[:email_address].to_s")
    pdef = endless ? "def user_params = #{call}" : "def user_params\n    #{call}\n  end"
    <<~RB
      server "ctl", version: "0.1.0"
      table :users do
        field :id, :i64
        field :name, :string
        field :email_address, :string, optional: true
        field :password_digest, :string, optional: true
      end
      model :User, table: :users do
      end
      controller "Users" do
        def create
          #{body}
        end
        def update
          #{update}
        end
        private
        #{pdef}
      end
      post "/users", controller: "Users", action: :create
      post "/users/:id", controller: "Users", action: :update, params: :Edit
    RB
  end

  def edit_group = "params :Edit do\n  field :id, :i64, in: :path\nend\n"

  def def_src(**kw) = def_app(**kw).sub("controller \"Users\"", "#{edit_group}controller \"Users\"")

  def test_a_private_def_user_params_serves_create_and_update
    ir = read_ir(def_src)
    got = fields(ir, "UsersCreateParams").map { |f| [f["name"], f["type"], f["wire_name"]] }
    assert_equal [["name", "string", "user[name]"], ["email_address", "string", "user[email_address]"],
                  ["password", "string", "user[password]"], ["avatar", "upload", "user[avatar]"]], got
    assert_equal %w[id name email_address password avatar], fields(ir, "Edit").map { |f| f["name"] }
    assert_includes emit(def_src), "400"
  end

  def test_the_def_spelling_matches_the_local_spelling
    plain = ->(src, name) { fields(read_ir(src), name).map { |f| f.except("expected") } }
    assert_equal plain.call(app, "UsersCreateParams"), plain.call(def_src, "UsersCreateParams")
  end

  def test_an_endless_def_and_require_permit_work
    assert_equal %w[name email_address], fields(read_ir(def_src(endless: true, call: "params.expect(user: [:name, :email_address])")), "UsersCreateParams").map { |f| f["name"] }
    call = "params.require(:user).permit(:name, :email_address)"
    assert_equal %w[name email_address], fields(read_ir(def_src(call: call)), "UsersCreateParams").map { |f| f["name"] }
  end

  def test_the_def_refuses_like_the_local_spelling
    assert_includes refused(def_src(call: "params.expect(user: [:nme])")), "not a column"
  end

  def test_a_def_key_the_call_did_not_list_is_refused
    assert_includes refused(def_src(body: "user_params[:bio].to_s")), "not a key of `params.expect(...)`"
  end

  def test_the_whole_def_value_is_not_readable
    assert_includes refused(def_src(body: "x = user_params\n    \"a\"")), "read a key with `user_params[:key]`"
  end
end
