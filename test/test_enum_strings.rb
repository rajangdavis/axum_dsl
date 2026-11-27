# frozen_string_literal: true

# String-valued enums and `prefix:` (docs/database.md, "Enums"): `%w[a b].index_by(&:itself)` and `{ a: "a" }` on a :string column derive
# prefixed scopes and predicate exprs with quoted SQL, and the symbols lower to SQL strings. No cargo and no HTTP.
#
#   ruby -Ilib test/test_enum_strings.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestEnumStrings < Minitest::Test
  HEAD = <<~RB
    server "enums", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"

    table :memberships do
      field :id, :i64
      field :involvement, :string, optional: true
      field :level, :i64
    end
  RB

  ROUTE = %(get "/probe" do\n  probe.to_s\nend\n)
  PROBE = "  query :probe, args: {}, returns: :i64 do where(id: 1).count end\n"

  def routes(extra) = extra.scan(/query :(\w+)/).flatten.map { |n| %(get "/#{n}" do\n  #{n}.to_s\nend\n) }.join

  def compile(enums, extra: "")
    Dir.mktmpdir("enums") do |dir|
      file = File.join(dir, "enums.axum.rb")
      File.write(file, HEAD + "model :Membership, table: :memberships do\n  #{enums}\n#{extra}#{PROBE}end\n#{ROUTE}#{routes(extra)}")
      yield AxumDsl.read(file)
    end
  end

  def refused(enums, text)
    compile(enums) { flunk "compiled" }
  rescue AxumDsl::CompileError => e
    assert_includes e.message, text
  end

  ARRAY = "enum :involvement, %w[invisible nothing mentions everything].index_by(&:itself), prefix: :involved_in"
  HASH = %(enum :involvement, { invisible: "invisible", nothing: "nothing", mentions: "mentions", everything: "everything" }, prefix: :involved_in)

  def test_both_forms_derive_prefixed_scopes_and_predicates_with_quoted_sql
    [ARRAY, HASH].each do |form|
      compile(form) do |ir|
        model = ir["models"].find { |m| m["name"] == "Membership" }
        assert_equal %w[involved_in_invisible not_involved_in_invisible involved_in_nothing not_involved_in_nothing involved_in_mentions
                        not_involved_in_mentions involved_in_everything not_involved_in_everything], model["scopes"].map { |s| s["name"] }
        assert_equal "invisible", model["enums"][0]["values"]["invisible"]
        exprs = ir["exprs"].to_h { |e| [e["name"].to_s, e["sql"]] }
        assert_equal "CASE WHEN {t}.involvement = 'mentions' THEN 1 ELSE 0 END", exprs["involved_in_mentions?"]
        refute exprs.key?("involvement_name"), "a string enum derives no <column>_name"
      end
    end
  end

  def test_prefix_true_is_the_column_name
    compile(ARRAY.sub("prefix: :involved_in", "prefix: true")) do |ir|
      assert_includes ir["models"][0]["scopes"].map { |s| s["name"] }, "not_involvement_mentions"
      assert(ir["exprs"].any? { |e| e["name"].to_s == "involvement_mentions?" })
    end
  end

  def test_the_symbols_lower_to_sql_strings_unprefixed_and_the_scopes_filter_by_them
    extra = <<~RB
      query :sym, args: {}, returns: :i64 do where(involvement: :mentions).count end
      query :lit, args: {}, returns: :i64 do where(involvement: "mentions").count end
      query :scope, args: {}, returns: :i64 do involved_in_mentions.count end
      query :neg, args: {}, returns: :i64 do not_involved_in_mentions.count end
      query :neg2, args: {}, returns: :i64 do where.not(involvement: "mentions").count end
    RB
    compile(ARRAY, extra: extra) do |ir|
      sql = ir["queries"].to_h { |q| [q["name"], q["sql"]] }
      assert_includes sql["sym"], "involvement = 'mentions'"
      assert_equal sql["lit"], sql["sym"]
      assert_equal sql["lit"], sql["scope"]
      assert_equal sql["neg2"], sql["neg"]
    end
  end

  def test_a_string_enum_needs_a_string_column_and_an_integer_one_an_integer_column
    refused(%(enum :level, %w[a b].index_by(&:itself)), "an enum of string values is a :string column")
    refused(%(enum :involvement, %i[a b]), "an enum column is :i64")
  end

  def test_refusals
    refused(%(enum :involvement, { a: 0, b: "b" }), "all integers or all strings")
    refused(%(enum :involvement, %w[a b].index_by(&:itself), prefix: 3), "`prefix:`")
    refused(%(enum :involvement, %w[a b].index_by(&:to_s)), "index_by")
    refused(%(enum :involvement, %w[a b].index_by { |x| x }), "index_by")
    refused(%(enum :involvement, %w[a b].index_with(&:itself)), "expected an array of symbols")
    refused(%(enum :involvement, %i[a b].index_by(&:itself)), "takes a list of strings")
  end
end
