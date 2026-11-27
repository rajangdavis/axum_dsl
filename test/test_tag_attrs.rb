# frozen_string_literal: true

# TagAttrs.write: Rails' `tag_options` bytes, one table row per rule. The image_tag marker's bytes are pinned by
# test_assets.rb.
#
#   ruby -Ilib test/test_tag_attrs.rb
require "minitest/autorun"
require "axum_dsl"

class TestTagAttrs < Minitest::Test
  def test_table
    {
      "none" => [[], ""],
      "order as given, leading space each" => [[["id", "a"], ["class", "b"]], ' id="a" class="b"'],
      "symbol keys" => [[[:id, "a"]], ' id="a"'],
      "nil omitted" => [[["id", nil], ["alt", "x"]], ' alt="x"'],
      "false on a plain attribute is written" => [[["value", false]], ' value="false"'],
      "integer" => [[["width", 20]], ' width="20"'],
      "boolean true" => [[["hidden", true]], ' hidden="hidden"'],
      "boolean false omitted" => [[["required", false]], ""],
      "boolean nil omitted" => [[["disabled", nil]], ""],
      "boolean in place" => [[["id", "a"], ["checked", true], ["alt", "b"]], ' id="a" checked="checked" alt="b"'],
      "class array joined" => [[["class", %w[a b]]], ' class="a b"'],
      "class array drops nil, false, blank" => [[["class", ["a", nil, false, "", "b"]]], ' class="a b"'],
      "escapes & < > \" '" => [[["title", %(a&b<c>"d'e)]], ' title="a&amp;b&lt;c&gt;&quot;d&#39;e"'],
      "data hash in place" => [[["id", "a"], ["data", { upload_preview_target: "image" }], ["alt", "b"]],
                               ' id="a" data-upload-preview-target="image" alt="b"'],
      "data integer is JSON" => [[["data", { count: 1 }]], ' data-count="1"'],
      "data true is JSON" => [[["data", { open: true }]], ' data-open="true"'],
      "data array is JSON, escaped" => [[["data", { list: %w[a b] }]], ' data-list="[&quot;a&quot;,&quot;b&quot;]"'],
      "data nil omitted" => [[["data", { a: nil, b: "x" }]], ' data-b="x"'],
      "data symbol value" => [[["data", { a: :x }]], ' data-a="x"'],
      "aria hash" => [[["aria", { hidden: "true", label_text: "x" }]], ' aria-hidden="true" aria-label-text="x"'],
      "aria true is JSON" => [[["aria", { hidden: true }]], ' aria-hidden="true"'],
      "aria non-hash is a plain value" => [[["aria", "x"]], ' aria="x"'],
    }.each do |name, (pairs, want)|
      assert_equal want, AxumDsl::TagAttrs.write(pairs), name
    end
  end

  def test_void_tag
    assert_equal "<br />", AxumDsl::TagAttrs.void_tag("br", [])
    assert_equal '<img alt="x">', AxumDsl::TagAttrs.void_tag("img", [["alt", "x"]], slash: false)
    assert AxumDsl::TagAttrs.void?("img")
    assert AxumDsl::TagAttrs.void?(:br)
    refute AxumDsl::TagAttrs.void?("div")
  end
end
