# frozen_string_literal: true

# The language server keeps each file's parse between compiles (Lsp::Memo over R2rCore::Incr). The diagnostics and
# hovers it gives must equal the ones from a compile with no memo at all, over a scripted edit sequence on Campfire,
# and the numbers for a cold compile and a one-line edit are reported.
require "minitest/autorun"
require "axum_dsl"

class TestLspIncremental < Minitest::Test
  CAMPFIRE = File.expand_path("../../campfire_axum_dsl", __dir__)
  FRAGMENT = File.join(CAMPFIRE, "app/controllers/rooms_controller.rbst")

  def setup
    skip "no Campfire next to this repo" unless File.file?(FRAGMENT)
    @original = File.read(FRAGMENT, encoding: "UTF-8")
    @roots = AxumDsl::Lsp::Root.new(glob: AxumDsl::Lsp::AxumSource::GLOB, includes: AxumDsl::Lsp::AxumSource.method(:includes),
                                    root: AxumDsl::Lsp::AxumSource.method(:root?))
    @root = AxumDsl::Lsp::AxumSource.root_for(@roots, FRAGMENT, @original)
    AxumDsl::Lsp::Memo.disable
  end

  def teardown = AxumDsl::Lsp::Memo.disable

  # Edit 1 adds a comment line inside an action; edit 2 misspells a declared name there; edit 3 puts the file back.
  def edits
    inside = @original.sub(/^(  def set_room\n)/) { "#{Regexp.last_match(1)}    # edited inside the action\n" }
    broken = inside.sub("room_for_user!(", "room_for_usr!(")
    [inside, broken, @original]
  end

  def analyse(text) = AxumDsl::Lsp::Analysis.new(FRAGMENT, text, root: @root)

  # What the editor shows for a text: every diagnostic, and the hover on a few declarations.
  def shown(analysis)
    hovers = analysis.lines.each_index.select { |i| analysis.lines[i].match?(/^\s*(before|def|layout_locals)\b/) }.first(6).map do |i|
      AxumDsl::Lsp::Hover.at(analysis, i, analysis.lines[i].index(/\S/) + 1)
    end
    [analysis.ok?, analysis.diagnostics.map(&:to_a), hovers]
  end

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
  end

  def test_incremental_output_equals_the_whole_program_compile_over_an_edit_sequence
    plain = ([@original] + edits).map { |text| shown(analyse(text)) }
    AxumDsl::Lsp::Memo.enable
    incremental = ([@original] + edits).map { |text| shown(analyse(text)) }
    plain.each_with_index { |expected, i| assert_equal expected, incremental[i], "step #{i} differs from the non-incremental compile" }
    refute plain[2][0], "the misspelled helper must be a compile error, or the sequence proves nothing"
    stats = AxumDsl::Lsp::Memo.db.stats[:parse]
    assert_operator stats[:reused], :>, 0, "unchanged files were re-parsed: #{stats}"
  end

  def test_cold_and_one_line_edit_timings_are_reported
    edited = edits.first
    analyse(@original) # warm Ruby itself (autoloads, method caches) so neither side pays for it
    cold_plain = timed { analyse(@original) }.last
    edit_plain = timed { analyse(edited) }.last
    AxumDsl::Lsp::Memo.enable
    cold_memo = timed { analyse(@original) }.last
    edit_memo, edit_memo_s = timed { analyse(edited) }
    back_s = timed { analyse(@original) }.last
    puts format("\nLSP campfire incremental: cold compile %.3f s (no memo %.3f s); one-line edit %.3f s (no memo %.3f s); edit back %.3f s",
                cold_memo, cold_plain, edit_memo_s, edit_plain, back_s)
    puts "  parse queries: #{AxumDsl::Lsp::Memo.db.stats[:parse]}"
    assert edit_memo.ok?, edit_memo.diagnostics.map(&:message).inspect
  end
end
