# frozen_string_literal: true

# Rails finders on a model constant inside a body (docs/database.md, "Finders"): `Room.find(id)`, `Room.find_by(col: v)`
# and `Room.find_by!(col: v)`. Each is a relation statement the reader makes, as if written in the model, before the
# relations are rendered. No cargo and no HTTP.
#
#   ruby -Ilib test/test_finders.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestFinders < Minitest::Test
  HEAD = <<~RB
    server "finders", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"
    table :rooms do
      field :id, :i64
      field :name, :string, optional: true
      field :kind, :string
      field :archived, :bool
    end
    model :Room, table: :rooms do
    end
  RB

  FULL = "SELECT id, name, kind, archived FROM rooms"

  def source(route) = "#{HEAD}get \"/x\" do\n  #{route}\nend\n"

  def read(src)
    Dir.mktmpdir("finders") do |dir|
      file = File.join(dir, "finders.axum.rb")
      File.write(file, src)
      yield AxumDsl.read(file), file
    end
  end

  def refused(src, text)
    Dir.mktmpdir("finders") do |dir|
      file = File.join(dir, "finders.axum.rb")
      File.write(file, src)
      error = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes error.message, text
    end
  end

  def statement(src, name)
    read(src) { |ir, _file| ir["queries"].find { |q| q["name"] == name } }
  end

  def test_find_is_the_first_row_by_id
    q = statement(source("json(Room.find(1))"), "room_find_by_id")
    assert_equal "#{FULL} WHERE id = :id LIMIT 1", q["sql"]
    assert_equal [["id", "i64"]], q["args"]
  end

  def test_find_by_takes_the_column_names_as_its_arguments
    q = statement(source(%(json(Room.find_by(kind: "direct", archived: false)))), "room_find_by_kind_and_archived")
    assert_equal "#{FULL} WHERE kind = :kind AND archived = :archived LIMIT 1", q["sql"]
    assert_equal [["kind", "string"], ["archived", "bool"]], q["args"]
  end

  def test_the_bang_forms_and_find_share_one_statement_and_raise_record_not_found
    src = "#{HEAD}get \"/a\" do\n  json(Room.find(1))\nend\nget \"/b\" do\n  json(Room.find_by!(id: 2))\nend\nget \"/c\" do\n  json(Room.find_by(id: 3))\nend\n"
    read(src) { |ir, _file| assert_equal 1, ir["queries"].count { |q| q["name"] == "room_find_by_id" } }
    read(src) { |ir, file| assert_includes AxumDsl::Emit.files(ir, file)["src/main.rs"], "RecordNotFound" }
  end

  def test_a_finder_nothing_calls_is_not_kept
    read(source("json(Room.find_by(id: 3))")) { |ir, _file| assert_equal ["room_find_by_id"], ir["queries"].map { |q| q["name"] } }
  end

  def test_refusals
    refused(source("json(Room.find)"), "`Room.find` takes one argument, the id")
    refused(source("json(Room.find(id: 1))"), "`Room.find` takes one argument, the id")
    refused(source("json(Room.find_by(1))"), "`Room.find_by` takes keyword arguments, one per column")
    refused(source("json(Room.find_by(nope: 1))"), "`Room.find_by`: table `rooms` has no column `nope`")
    refused(source("a = Room.find(1)\n  json(Room.nope(1))"), "unknown constant")
  end

  def test_a_model_without_a_table_is_refused
    src = source("json(Thing.find(1))").sub("model :Room", "model :Thing do\nend\nmodel :Room")
    refused(src, "model \"Thing\" names no table")
  end
end
