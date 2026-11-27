# frozen_string_literal: true

# `axum_dsl emit-diff`'s verdict: identical, reorder only (the same source-map units in another order), or changed.
# Synthetic before/after crates stand in for the compiled tree.
#
#   ruby -Ilib -Itest test/test_emit_diff_verdict.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "axum_dsl"

class TestEmitDiffVerdict < Minitest::Test
  FN_A = "fn a() {\n    one();\n}\n"
  FN_B = "fn b() {\n    two();\n}\n"
  CHAIN = "let app = Router::new()\n    .route(\"/\", get(a))\n    .layer(first)\n    .layer(second);\n"
  OTHER_CHAIN = "let app = Router::new()\n    .route(\"/\", get(a))\n    .layer(second)\n    .layer(first);\n"

  # A crate whose main.rs is `text`, with a map naming the units `[[what, first line, last line]]`.
  def crate(text, units)
    ranges = units.map { |what, from, to| { "from" => from, "to" => to, "what" => what, "dsl_file" => "x.axum.rb", "dsl_line" => 1 } }
    { "src/main.rs" => text, AxumDsl::CargoBuild::MAP => JSON.generate("ranges" => ranges) }
  end

  # [status, output] of emit-diff run on `after` against the crate `before`.
  def verdict(before, after)
    Dir.mktmpdir do |dir|
      before.each do |name, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, name)))
        File.write(File.join(dir, name), text)
      end
      out = StringIO.new
      real = AxumDsl::EmitDiff.method(:compile)
      AxumDsl::EmitDiff.define_singleton_method(:compile) { |*| after }
      begin
        status = AxumDsl::EmitDiff.run("root.axum.rb", against: dir, overlay: nil, out: out)
      ensure
        AxumDsl::EmitDiff.define_singleton_method(:compile, real)
      end
      [status, out.string]
    end
  end

  def units_ab = [["fn a", 1, 3], ["fn b", 4, 6]]
  def units_ba = [["fn b", 1, 3], ["fn a", 4, 6]]

  def test_identical
    crate = crate(FN_A + FN_B + CHAIN, units_ab)
    assert_equal [0, "emit-diff: the generated crate is identical\n"], verdict(crate, crate)
  end

  def test_two_units_swapped_is_reorder_only
    before = crate(FN_A + FN_B + CHAIN, units_ab)
    after = crate(FN_B + FN_A + CHAIN, units_ba)
    assert_equal [0, "emit-diff: reorder only (2 units moved, 0 changed)\n"], verdict(before, after)
  end

  def test_a_changed_body_is_changed
    before = crate(FN_A + FN_B + CHAIN, units_ab)
    after = crate(FN_A + FN_B.sub("two", "three") + CHAIN, units_ab)
    status, out = verdict(before, after)
    assert_equal 1, status
    assert_match(/^\+    three\(\);/, out)
  end

  def test_a_swap_with_a_changed_body_is_changed
    before = crate(FN_A + FN_B + CHAIN, units_ab)
    after = crate(FN_B.sub("two", "three") + FN_A + CHAIN, units_ba)
    assert_equal 1, verdict(before, after).first
  end

  def test_a_reordered_layer_chain_is_changed
    before = crate(FN_A + FN_B + CHAIN, units_ab)
    after = crate(FN_A + FN_B + OTHER_CHAIN, units_ab)
    status, out = verdict(before, after)
    assert_equal 1, status
    refute_match(/reorder only/, out)
  end

  ROUTE_1 = "fn route_1() {\n    one();\n}\n"
  ROUTE_2 = "fn route_2() {\n    two();\n}\n"

  def routes(first, second) = "let app = Router::new()\n    .route(\"#{first[0]}\", get(#{first[1]}))\n    .route(\"#{second[0]}\", get(#{second[1]}))\n    .layer(one)\n    .layer(two);\n"

  def test_sorted_routes_with_renumbered_handlers_are_reorder_only
    before = crate(ROUTE_1 + ROUTE_2 + routes(["/b", "route_1"], ["/a", "route_2"]), [["route b", 1, 3], ["route a", 4, 6]])
    after = crate(ROUTE_2.sub("route_2", "route_1") + ROUTE_1.sub("route_1", "route_2") +
                  routes(["/a", "route_1"], ["/b", "route_2"]), [["route a", 1, 3], ["route b", 4, 6]])
    assert_equal [0, "emit-diff: reorder only (2 units moved, 0 changed)\n"], verdict(before, after)
  end

  def test_sorted_routes_with_a_reordered_layer_are_changed
    before = crate(ROUTE_1 + ROUTE_2 + routes(["/b", "route_1"], ["/a", "route_2"]), [["route b", 1, 3], ["route a", 4, 6]])
    after = crate(ROUTE_2.sub("route_2", "route_1") + ROUTE_1.sub("route_1", "route_2") +
                  routes(["/a", "route_1"], ["/b", "route_2"]).sub(".layer(one)\n    .layer(two)", ".layer(two)\n    .layer(one)"),
                  [["route a", 1, 3], ["route b", 4, 6]])
    assert_equal 1, verdict(before, after).first
  end

  def test_a_huge_change_is_reported_without_a_diff
    before = crate((1..1500).map { |i| "a#{i}();\n" }.join, [])
    after = crate((1..1500).map { |i| "b#{i}();\n" }.join, [])
    status, out = verdict(before, after)
    assert_equal 1, status
    assert_match(/changed: \d+\+ lines differ in src\/main\.rs \(too large to diff\)/, out)
    assert_operator out.lines.size, :<, 5
  end

  SKIP_A = "*method == ::axum::http::Method::GET && axum_dsl_skip_match(\"/a\", path)"
  SKIP_B = "*method == ::axum::http::Method::GET && axum_dsl_skip_match(\"/b\", path)"

  def skip_fn(first, second) = "fn f_skip() -> bool {\n    #{first}\n        || #{second}\n}\n"

  def test_a_reordered_skip_filter_condition_run_is_reorder_only
    before = crate(skip_fn(SKIP_A, SKIP_B) + FN_A, [["before filter", 1, 4], ["fn a", 5, 7]])
    after = crate(FN_A + skip_fn(SKIP_B, SKIP_A), [["fn a", 1, 3], ["before filter", 4, 7]])
    status, out = verdict(before, after)
    assert_equal 0, status
    assert_match(/reorder only/, out)
  end

  def test_a_changed_skip_condition_is_changed
    before = crate(skip_fn(SKIP_A, SKIP_B) + FN_A, [["before filter", 1, 4], ["fn a", 5, 7]])
    after = crate(skip_fn(SKIP_B, SKIP_B) + FN_A, [["before filter", 1, 4], ["fn a", 5, 7]])
    assert_equal 1, verdict(before, after).first
  end

  def default_fn(name, value) = "\nfn default_#{name}() -> i64 {\n    #{value}\n}\n"

  def test_reordered_serde_default_fns_are_reorder_only
    before = crate(FN_A + FN_B + default_fn("a_x", 1) + default_fn("b_x", 2), units_ab)
    after = crate(FN_B + FN_A + default_fn("b_x", 2) + default_fn("a_x", 1), units_ba)
    assert_equal 0, verdict(before, after).first
  end

  def test_a_changed_serde_default_fn_is_changed
    before = crate(FN_A + FN_B + default_fn("a_x", 1) + default_fn("b_x", 2), units_ab)
    after = crate(FN_B + FN_A + default_fn("b_x", 2) + default_fn("a_x", 3), units_ba)
    assert_equal 1, verdict(before, after).first
  end

  def extras_impl(name) = "impl AxumDslFormExtras for #{name} {\n    fn list_names() {\n    }\n}\n"

  def test_reordered_form_extras_impls_are_reorder_only
    before = crate(FN_A + FN_B + extras_impl("X") + extras_impl("Y"), units_ab)
    after = crate(FN_B + FN_A + extras_impl("Y") + extras_impl("X"), units_ba)
    assert_equal 0, verdict(before, after).first
  end

  def test_a_changed_form_extras_impl_is_changed
    before = crate(FN_A + FN_B + extras_impl("X") + extras_impl("Y"), units_ab)
    after = crate(FN_B + FN_A + extras_impl("Y") + extras_impl("Z"), units_ba)
    assert_equal 1, verdict(before, after).first
  end

  def statements(*names) = "const DB_STATEMENTS: &[X] = &[\n#{names.map { |n| "    (\"#{n}\", \"m.rb:N\", DB_SQL_#{n.upcase}, 1, &[\"id\"]),\n" }.join}];\n"

  def test_reordered_db_statements_are_reorder_only
    before = crate(FN_A + FN_B + statements("a", "b"), units_ab)
    after = crate(FN_B + FN_A + statements("b", "a"), units_ba)
    assert_equal 0, verdict(before, after).first
  end

  def test_a_changed_db_statement_is_changed
    before = crate(FN_A + FN_B + statements("a", "b"), units_ab)
    after = crate(FN_B + FN_A + statements("b", "c"), units_ba)
    assert_equal 1, verdict(before, after).first
  end

  def test_a_too_large_change_says_why_it_is_not_a_reorder
    before = crate((1..1500).map { |i| "a#{i}();\n" }.join, [])
    after = crate((1..1500).map { |i| "b#{i}();\n" }.join, [])
    _, out = verdict(before, after)
    assert_match(/too large to diff\)\n  not reorder only: src\/main\.rs text outside the units differs; first differing line 0: before "a1\(\);" \/ after "b1\(\);"/, out)
  end

  def test_a_unit_only_on_one_side_is_named_as_the_reason
    before = crate(FN_A + FN_B + (1..1500).map { |i| "a#{i}();\n" }.join, units_ab)
    after = crate(FN_A + FN_B.sub("two", "three") + (1..1500).map { |i| "b#{i}();\n" }.join, units_ab)
    _, out = verdict(before, after)
    assert_match(/not reorder only: src\/main\.rs units differ; only before: \["fn b"\]; only after: \["fn b"\]/, out)
  end

  def test_a_reordered_layer_chain_inside_a_swap_is_changed
    before = crate(FN_A + FN_B + CHAIN, units_ab)
    after = crate(FN_B + FN_A + OTHER_CHAIN, units_ba)
    assert_equal 1, verdict(before, after).first
  end
end
