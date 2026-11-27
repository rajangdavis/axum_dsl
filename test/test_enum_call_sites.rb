# frozen_string_literal: true

# Enum symbols at a call site (docs/database.md, "Enums"): a statement argument the relation compares with, or writes
# into, an enum column takes the column's symbols (`by_role(role: :bot)`), and a record field read from an enum column
# answers `row.bot?` and compares with symbols (`row.role == :bot`). No cargo and no HTTP.
#
#   ruby -Ilib test/test_enum_call_sites.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestEnumCallSites < Minitest::Test
  HEAD = <<~RB
    server "models", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :accounts do
      field :id, :i64
      field :name, :string
      field :role, :i64
      field :status, :i64
      field :involvement, :string
    end

    model :Account, table: :accounts do
      enum :role, %i[member administrator bot]
      enum :status, { active: 0, deactivated: 1 }
      enum :involvement, %w[invisible mentions everything].index_by(&:itself), prefix: :involved_in
      query :by_involvement, args: { involvement: :string }, returns: :i64 do where(involvement: arg(:involvement)).count end
      execute :set_status, args: { status: :i64 } do where(id: 1).update(status: arg(:status)) end
      def deactivate
        transaction do
          set_status(status: :deactivated)
        end
      end
      query :by_role, args: { role: :i64 }, returns: :i64 do where(role: arg(:role)).count end
      query :account_row, args: { id: :i64 }, returns: :AccountRow? do where(id: arg(:id)).select(:id, :role, :status, :involvement) end
      execute :set_role, args: { role: :i64 } do where(id: 1).update(role: arg(:role)) end
    end
  RB

  # Every declared statement must be called, so the ones a case does not use are called by a padding route.
  PADS = {
    "by_role" => %(get "/pad_by_role" do\n  by_role(role: 0).to_s\nend\n),
    "account_row" => %(get "/pad_account_row" do\n  account_row!(id: 1).id.to_s\nend\n),
    "set_role" => %(get "/pad_set_role" do\n  set_role(role: 0)\n  text("ok")\nend\n),
    "by_involvement" => %(get "/pad_by_involvement" do\n  by_involvement(involvement: "x").to_s\nend\n),
    "deactivate" => %(get "/pad_deactivate" do\n  deactivate()\n  text("ok")\nend\n)
  }.freeze

  def padded(routes) = routes + PADS.reject { |name, _| routes.include?("#{name}(") || routes.include?("#{name}!(") }.values.join

  ROLE_IN = %(params :RoleIn do\n  field :role, :string, in: :form\nend\n)

  def rust(routes)
    Dir.mktmpdir("enum_sites") do |dir|
      file = File.join(dir, "models.axum.rb")
      File.write(file, HEAD + padded(routes))
      return AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"].gsub(%r{/[^"\s]*/models\.axum\.rb}, "models.axum.rb")
    end
  end

  def refused(routes, text)
    Dir.mktmpdir("enum_sites") do |dir|
      file = File.join(dir, "models.axum.rb")
      File.write(file, HEAD + padded(routes))
      error = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes error.message, text
    end
  end

  def test_a_symbol_argument_lowers_to_its_integer
    sym = rust(%(get "/a" do\n  by_role(role: :bot).to_s\nend\n))
    int = rust(%(get "/a" do\n  by_role(role: 2).to_s\nend\n))
    assert_equal int, sym
    sym = rust(%(get "/a" do\n  set_role(role: :administrator)\n  text("ok")\nend\n))
    int = rust(%(get "/a" do\n  set_role(role: 1)\n  text("ok")\nend\n))
    assert_equal int, sym
  end

  def test_a_ternary_of_symbols_lowers_to_both_integers
    sym = rust(ROLE_IN + %(post "/a", params: :RoleIn do\n  by_role(role: params[:role] == "x" ? :bot : :member).to_s\nend\n))
    int = rust(ROLE_IN + %(post "/a", params: :RoleIn do\n  by_role(role: params[:role] == "x" ? 2 : 0).to_s\nend\n))
    assert_equal int, sym
    assert_includes sym, "2"
  end

  def test_an_unknown_symbol_is_refused_naming_the_values
    refused(%(get "/a" do\n  by_role(role: :robot).to_s\nend\n), "values: member, administrator, bot")
  end

  def test_a_record_field_from_an_enum_column_answers_the_value_and_compares_with_symbols
    main = rust(<<~RB)
      get "/a" do
        page = account_row!(id: 1)
        text(page.bot?.to_s)
      end
      get "/d" do
        page = account_row!(id: 1)
        text(page.role == :bot ? "y" : "n")
      end
      get "/b" do
        page = account_row!(id: 1)
        text(page.active?.to_s)
      end
      get "/c" do
        page = account_row!(id: 1)
        text(page.status != :deactivated ? "y" : "n")
      end
    RB
    assert_includes main, ".role == 2"
    assert_includes main, ".status == 0"
    assert_includes main, ".status != 1"
  end

  def test_string_enum_symbols_lower_to_their_strings_at_every_site
    sym = rust(%(get "/a" do\n  by_involvement(involvement: :everything).to_s\nend\n))
    str = rust(%(get "/a" do\n  by_involvement(involvement: "everything").to_s\nend\n))
    assert_equal str, sym
    main = rust(<<~RB)
      get "/a" do
        page = account_row!(id: 1)
        text(page.involved_in_mentions?.to_s)
      end
      get "/b" do
        page = account_row!(id: 1)
        text(page.involvement == :mentions ? "y" : "n")
      end
      get "/c" do
        page = account_row!(id: 1)
        text(page.involvement != :invisible ? "y" : "n")
      end
    RB
    assert_includes main, %(.involvement == "mentions")
    assert_includes main, %(.involvement.clone() == "mentions")
    assert_includes main, %(.involvement.clone() != "invisible")
    refute_includes main, ".involvement == mentions"
  end

  def test_a_prefixed_enum_answers_only_the_prefixed_predicate
    refused(%(get "/a" do\n  page = account_row!(id: 1)\n  text(page.mentions?.to_s)\nend\n), "has no field `mentions?`")
  end

  def test_an_unknown_string_symbol_is_refused_naming_the_values
    refused(%(get "/a" do\n  by_involvement(involvement: :robot).to_s\nend\n), "values: invisible, mentions, everything")
    refused(%(get "/a" do\n  page = account_row!(id: 1)\n  text(page.involvement == :robot ? "y" : "n")\nend\n), "is not a value of enum")
  end

  def test_symbols_inside_a_model_transaction_lower_to_their_integers
    main = rust("")
    assert_includes main, "query_set_status_on(__tx, 1)"
  end
end
