# frozen_string_literal: true

# Single table inheritance (docs/database.md, "Models"): `model :"Rooms::Open", inherits_from: :Room do ... end` is a declaration the
# compiler expands onto the parent's table, with the parent's `type` column holding the child's full name.
#
#   ruby -Ilib test/test_db_sti.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestDbSti < Minitest::Test
  HEAD = <<~RB
    server "sti", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :rooms do
      field :id, :i64
      field :name, :string
      field :type, :string
    end

    table :notes do
      field :id, :i64
      field :name, :string
    end

    model :Room, table: :rooms do
    end

    model :Note, table: :notes do
      query :probe, args: {}, returns: :i64 do where(id: 1).count end
    end

    get "/probe" do
      probe.to_s
    end
    model :"Rooms::Closed", inherits_from: :Room do
    end

  RB

  # The statements of the declaration `child` (a `model ... do` source) answered as { statement name => sql }.
  def sql_of(child, statements = "")
    calls = statements.scan(/(?:query|execute) :(\w+)/).flatten
    src = HEAD + child.sub(/ do\n/, " do\n#{statements}") + calls.map { |n| %(get "/#{n}" do\n  #{n}.to_s\nend\n) }.join
    compile(src) { |ir| ir["queries"].to_h { |q| [q["name"], q["sql"]] } }
  end

  def compile(src)
    Dir.mktmpdir("sti") do |dir|
      file = File.join(dir, "sti.axum.rb")
      File.write(file, src)
      yield AxumDsl.read(file)
    end
  end

  def refused(src, text)
    Dir.mktmpdir("sti") do |dir|
      file = File.join(dir, "sti.axum.rb")
      File.write(file, src)
      error = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes error.message, text
      error
    end
  end

  OPEN = %(model :"Rooms::Open", inherits_from: :Room do\nend\n)

  def test_a_child_shares_the_parents_table_and_reads_only_its_own_type
    sql = sql_of(OPEN, <<~RB)
      query :n, args: {}, returns: :i64 do where(name: "a").count end
      query :ids, args: {}, returns: :i64 do where(id: 1).count end
    RB
    assert_includes sql["n"], "FROM rooms"
    assert_includes sql["n"], "type = 'Rooms::Open'"
    assert_includes sql["n"], "name = 'a'"
  end

  def test_the_parent_reads_every_type
    compile(HEAD.sub("model :Room, table: :rooms do\nend", "model :Room, table: :rooms do\n  query :n, args: {}, returns: :i64 do where(id: 1).count end\nend") + OPEN + %(get "/n" do\n  n.to_s\nend\n)) do |ir|
      refute_includes ir["queries"].first["sql"], "type"
    end
  end

  def test_a_child_answers_its_parents_scopes
    src = HEAD.sub("model :Room, table: :rooms do\nend", "model :Room, table: :rooms do\n  scope :named, -> { where(name: \"a\") }\nend") + OPEN.sub("do\n", "do\n  query :n, args: {}, returns: :i64 do named.count end\n") + %(get "/n" do\n  n.to_s\nend\n)
    compile(src) do |ir|
      sql = ir["queries"].first["sql"]
      assert_includes sql, "name = 'a'"
      assert_includes sql, "type = 'Rooms::Open'"
    end
  end

  def test_update_and_delete_of_a_child_are_limited_to_its_type
    sql = sql_of(OPEN, <<~RB)
      execute :rename, args: {} do where(id: 1).update(name: "b") end
      execute :drop, args: {} do where(id: 1).delete_all end
    RB
    assert_includes sql["rename"], "type = 'Rooms::Open'"
    assert_includes sql["drop"], "type = 'Rooms::Open'"
  end

  def test_insert_of_a_child_sets_its_type
    sql = sql_of(OPEN, %(  execute :add, args: {} do insert!(name: "a") end\n))
    assert_includes sql["add"], "type"
    assert_includes sql["add"], "'Rooms::Open'"
  end

  def test_an_explicit_type_in_a_child_insert_is_refused
    refused(HEAD + %(model :"Rooms::Open", inherits_from: :Room do\n  execute :add, args: {} do insert!(name: "a", type: "Rooms::Open") end\nend\nget "/a" do\n  add.to_s\nend\n),
            "`type` is set by the model itself")
  end

  def test_becomes_writes_the_other_types_name
    src = HEAD.sub("model :Room, table: :rooms do\nend", "model :Room, table: :rooms do\n  execute :close, args: {} do where(id: 1).becomes!(Rooms::Closed) end\nend") + OPEN + %(get "/c" do\n  close.to_s\nend\n)
    compile(src) do |ir|
      sql = ir["queries"].first["sql"]
      assert_includes sql, "UPDATE rooms SET type = 'Rooms::Closed'"
      assert_includes sql, "id = 1"
    end
  end

  def test_becomes_names_a_model_of_the_same_family
    src = HEAD.sub("model :Room, table: :rooms do\nend", "model :Room, table: :rooms do\n  execute :close, args: {} do where(id: 1).becomes!(Note) end\nend") + OPEN + %(get "/c" do\n  close.to_s\nend\n)
    refused(src, "`becomes!` takes a model of the same table")
  end

  def test_an_unknown_parent_is_refused
    refused(HEAD + %(model :"Rooms::Open", inherits_from: :Nope do\nend\n) + %(get "/" do\n  text("x")\nend\n), "inherits_from: :Nope")
  end

  def test_a_parent_without_a_type_column_is_refused
    refused(HEAD + %(model :"Notes::Pinned", inherits_from: :Note do\nend\n) + %(get "/" do\n  text("x")\nend\n), "has no `type` column")
  end

  def test_a_child_of_a_child_is_refused
    refused(HEAD + %(model :"Rooms::Locked", inherits_from: :"Rooms::Closed" do\nend\n) + %(get "/" do\n  text("x")\nend\n), "one level")
  end

  def test_a_child_names_no_table
    refused(HEAD + %(model :"Rooms::Open", inherits_from: :Room, table: :rooms do\nend\n) + %(get "/" do\n  text("x")\nend\n), "takes the table of its parent")
  end

  def test_a_child_name_clash_is_refused
    refused(HEAD + %(model :"Rooms::Closed", inherits_from: :Room do\nend\n) + %(get "/" do\n  text("x")\nend\n), "duplicate model")
  end

  # `row.is_a?(Rooms::Open)` (Rails): a record field read from the family's `type` column compared with the model's full name.
  ROW = %(  query :room_row, args: { id: :i64 }, returns: :RoomRow? do where(id: arg(:id)).select(:id, :type) end\n)
  PLAIN_ROW = %(  query :plain_row, args: { id: :i64 }, returns: :PlainRow? do where(id: arg(:id)).select(:id, :name) end\n)

  def is_a_src(route)
    HEAD.sub("model :Room, table: :rooms do\nend", "model :Room, table: :rooms do\n#{ROW}#{PLAIN_ROW}end") + OPEN +
      %(get "/pad" do\n  plain_row!(id: 1).id.to_s\nend\n) + route
  end

  def rust(route)
    Dir.mktmpdir("sti") do |dir|
      file = File.join(dir, "sti.axum.rb")
      File.write(file, is_a_src(route))
      return AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def test_is_a_compares_the_type_field_with_the_childs_name
    main = rust(%(get "/a" do\n  row = room_row!(id: 1)\n  row.is_a?(Rooms::Open).to_s\nend\n))
    assert_includes main, %(== "Rooms::Open")
  end

  def test_is_a_the_parent_is_true_for_every_row
    main = rust(%(get "/a" do\n  row = room_row!(id: 1)\n  row.is_a?(Room).to_s\nend\n))
    refute_includes main, %(== "Room")
  end

  def test_is_a_names_a_model_of_the_family
    refused(is_a_src(%(get "/a" do\n  row = room_row!(id: 1)\n  row.is_a?(Note).to_s\nend\n)), "`is_a?` takes Room or one of its `inherits_from: :Room` models")
  end

  def test_is_a_needs_the_type_field
    refused(is_a_src(%(get "/a" do\n  row = plain_row!(id: 1)\n  row.is_a?(Rooms::Open).to_s\nend\n)), "select :type to ask is_a?")
  end

  def test_is_a_takes_one_model
    refused(is_a_src(%(get "/a" do\n  row = room_row!(id: 1)\n  row.is_a?("Rooms::Open").to_s\nend\n)), "`is_a?` takes one model")
  end
end
