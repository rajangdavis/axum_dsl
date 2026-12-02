# frozen_string_literal: true

# Guards Docs tooltip conciseness, stale `.axum.rb` references, and Skill generation.
#
#   ruby -Ilib test/test_docs.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestDocs < Minitest::Test
  MAX_TOOLTIP_CHARS = 260

  def test_tooltips_are_concise
    {
      "Docs::CALLS" => AxumDsl::Docs::CALLS,
      "Docs::KEYWORDS" => AxumDsl::Docs::KEYWORDS,
      "Docs::BODY_HELPERS" => AxumDsl::Docs::BODY_HELPERS
    }.each do |table, entries|
      entries.each do |name, text|
        refute_empty text.strip, "#{table}[#{name.inspect}] must not be blank"
        assert_operator text.length, :<=, MAX_TOOLTIP_CHARS,
                        "#{table}[#{name.inspect}] is #{text.length} chars (max #{MAX_TOOLTIP_CHARS})"
      end
    end
  end

  def test_no_stale_axum_rb_references_in_docs_or_skill
    [AxumDsl::Docs::CALLS, AxumDsl::Docs::KEYWORDS, AxumDsl::Docs::BODY_HELPERS].each do |table|
      table.each do |name, text|
        refute_includes text, ".axum.rb", "stale .axum.rb reference in Docs entry #{name.inspect}"
      end
    end
    refute_includes AxumDsl::Docs::RELATION_BLOCK, ".axum.rb"

    AxumDsl::Skill.files.each do |rel, text|
      refute_includes text, ".axum.rb", "stale .axum.rb reference in generated skill file #{rel}"
    end
  end

  def test_skill_examples_compile_and_files_generate
    files = AxumDsl::Skill.files
    assert_equal %w[
      axum-dsl/SKILL.md
      axum-dsl/references/bindings.md
      axum-dsl/references/body-language.md
      axum-dsl/references/cli.md
      axum-dsl/references/dsl.md
    ], files.keys.sort

    Dir.mktmpdir("skill_examples") do |dir|
      AxumDsl::Skill::EXAMPLES.each do |name, src|
        path = File.join(dir, "#{name}.rbst")
        File.write(path, src)
        emitted = AxumDsl::Emit.files(AxumDsl.read(path), path)
        assert emitted["src/main.rs"], "Skill example #{name} did not emit src/main.rs"
      end
    end
  end
end
