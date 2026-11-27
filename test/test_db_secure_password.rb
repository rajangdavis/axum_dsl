# frozen_string_literal: true

# `has_secure_password` (docs/database.md, "Models"): the model's password is hashed (bcrypt) before it is bound, a blank one is
# Rails' RecordInvalid, and the declaration is checked against the table. No cargo and no HTTP.
#
#   ruby -Ilib test/test_db_secure_password.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestDbSecurePassword < Minitest::Test
  HEAD = <<~RB
    server "sp", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :accounts do
      field :id, :i64
      field :name, :string
      field :password_digest, :string
    end
  RB

  # A statement and a route that use the database, so a file with only the model is read as far as its model checks.
  PROBE = %(query :n_accounts, args: {}, returns: :i64 do\n  count\nend\n)
  PROBE_ROUTE = %(get "/n" do\n  n_accounts.to_s\nend\n)

  # The model holds the statements (a relation belongs in its model); `body` is written inside it.
  def model(decl = "has_secure_password", body = PROBE, digest_type: nil)
    src = HEAD
    src = src.sub("field :password_digest, :string", "field :password_digest, :#{digest_type}") if digest_type
    src + "model :Account, table: :accounts do\n  #{decl}\n#{body}end\n"
  end

  def compile(source)
    Dir.mktmpdir("sp") do |dir|
      file = File.join(dir, "sp.axum.rb")
      File.write(file, source)
      ir = AxumDsl.read(file)
      return AxumDsl::Emit.files(ir, file).values.select { |v| v.is_a?(String) }.join("\n")
    end
  end

  def refused(source, text)
    Dir.mktmpdir("sp") do |dir|
      file = File.join(dir, "sp.axum.rb")
      File.write(file, source)
      error = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes error.message, text
    end
  end

  SIGNUP = <<~RB
    execute :signup, args: { name: :string, password: :string } do
      insert!(name: arg(:name), password: arg(:password))
    end
  RB

  def test_a_password_is_hashed_before_it_is_bound_and_a_blank_one_is_record_invalid
    rs = compile(model("has_secure_password", SIGNUP) + %(post "/signup" do\n  signup(name: "a", password: "b")\n  "ok"\nend\n))
    assert_includes rs, "axum_dsl_bcrypt_hash"
    assert_includes rs, "AppError::RecordInvalid"
    assert_includes rs, "Password can't be blank"
    assert_includes rs, "password_digest"
  end

  def test_inside_a_transaction_the_digest_is_made_on_the_writer_thread
    rs = compile(model("has_secure_password", SIGNUP) + %(post "/signup" do\n  transaction do\n    signup(name: "a", password: "b")\n  end\n  "ok"\nend\n))
    assert_includes rs, "axum_dsl_bcrypt_digest"
  end

  def test_validations_false_lets_insert_omit_the_password_and_a_blank_one_through
    rs = compile(model("has_secure_password validations: false",
                       %(execute :bare, args: { name: :string } do\n  insert!(name: arg(:name))\nend\n)) +
                 %(post "/b" do\n  bare(name: "a")\n  "ok"\nend\n))
    refute_includes rs, "Password can't be blank"
  end

  def test_the_digest_column_is_required_and_a_string
    refused((model + PROBE_ROUTE).sub("  field :password_digest, :string\n", ""), "has no column `password_digest`")
    refused(model(digest_type: "i64") + PROBE_ROUTE, "column `password_digest` is :i64; the digest is a :string")
  end

  def test_insert_without_a_password_is_refused_when_the_model_validates
    refused(model("has_secure_password", %(execute :bare, args: { name: :string } do\n  insert!(name: arg(:name))\nend\n)) +
            %(post "/b" do\n  bare(name: "a")\n  "ok"\nend\n),
            "which validates that `password` is present")
  end

  def test_the_password_arg_is_a_string_used_once
    refused(model("has_secure_password", %(execute :n, args: { name: :string, password: :i64 } do\n  insert!(name: arg(:name), password: arg(:password))\nend\n)) +
            %(post "/b" do\n  n(name: "a", password: 1)\n  "ok"\nend\n),
            "the password is a :string")
    refused(model("has_secure_password", %(execute :n, args: { password: :string } do\n  insert!(name: arg(:password), password: arg(:password))\nend\n)) +
            %(post "/b" do\n  n(password: "a")\n  "ok"\nend\n),
            "is hashed into the digest column, so it can not be used anywhere else")
  end

  def test_record_invalid_can_be_rescued
    rs = compile(model("has_secure_password", SIGNUP) + %(post "/signup" do\n  begin\n    signup(name: "a", password: "")\n    "ok"\n  rescue ActiveRecord::RecordInvalid\n    "bad"\n  end\nend\n))
    assert_includes rs, "AppError::RecordInvalid(_)"
  end

  # `lookup:` (the authenticate_<model>_by stopgap): the query finds the row, one bcrypt verify decides.
  LOOKUP_RECORD = %(record :Login do\n  field :id, :i64\n  field :name, :string\n  field :password_digest, :string\nend\n)
  LOOKUP_QUERY = %(query :by_name, args: { name: :string }, returns: :Login? do\n  where(name: arg(:name))\nend\n)

  def lookup(decl: "has_secure_password lookup: :by_name", query: LOOKUP_QUERY, record: LOOKUP_RECORD, route: "  u = authenticate_account_by(name: \"a\", password: \"b\")\n  return render plain: \"no\", status: :unauthorized if u.nil?\n")
    model(decl, query).sub("model :Account", "#{record}model :Account") + %(post "/in" do\n#{route}  "ok"\nend\n)
  end

  def test_authenticate_by_runs_the_lookup_and_one_verify_against_a_dummy_digest_when_no_row
    rs = compile(lookup)
    assert_includes rs, "axum_dsl_bcrypt_verify"
    assert_includes rs, "$2a$12$FiKmSp4UhLvSB4Sd/ZUjQunyKP6.NjDRHdr5LnKUVk.BUn4Mq12WS"
  end

  def test_the_lookup_must_be_a_query_of_the_model_returning_a_record_with_the_digest
    refused(lookup(decl: "has_secure_password lookup: :nope"), "is not a `query` of this model")
    refused(lookup(query: %(query :by_name, args: { name: :string }, returns: :i64 do\n  where(name: arg(:name)).count\nend\n)), "returns")
    refused(lookup(record: %(record :Login do\n  field :id, :i64\n  field :name, :string\nend\n)), "which record `Login` does not have")
  end

  def test_authenticate_by_is_refused_in_a_transaction_and_with_a_wrong_keyword
    refused(lookup(route: %(  transaction do\n    u = authenticate_account_by(name: "a", password: "b")\n    u\n  end\n)), "inside a `transaction` block")
    refused(lookup(route: %(  u = authenticate_account_by(nme: "a", password: "b")\n)), "has no argument `nme:`")
    refused(lookup(route: %(  u = authenticate_account_by(name: "a")\n)), "is missing its argument `password:`")
  end
end

