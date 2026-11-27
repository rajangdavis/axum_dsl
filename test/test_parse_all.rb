# frozen_string_literal: true

# Parse-all corpus: every axum root in the workspace reads cleanly with its own reader (no CompileError) and
# yields a non-empty IR. Roots are found by glob, so a new one is covered without editing this file. No emit.
#
#   ruby -Ilib -Itest test/test_parse_all.rb
require "minitest/autorun"
require "axum_dsl"

class TestParseAll < Minitest::Test
  PROJECT = File.expand_path("..", __dir__)
  WORKSPACE = File.expand_path("..", PROJECT)
  ROOTS = (Dir[File.join(PROJECT, "examples/*/config/application.rbst")] + Dir[File.join(PROJECT, "examples/split/split.axum.rb")] + Dir[File.join(WORKSPACE, "campfire_axum_dsl/campfire.axum.rb")]).sort.freeze

  ROOTS.each do |path|
    define_method("test_parse_#{path.delete_prefix(WORKSPACE + '/').gsub(/\W/, '_')}") do
      ir = AxumDsl.read(path)
      refute_empty ir, "#{path}: empty IR"
    end
  end

  def test_found_roots
    refute_empty ROOTS
    puts "parsed #{ROOTS.size} roots"
  end
end
