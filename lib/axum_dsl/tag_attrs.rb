# frozen_string_literal: true

require "erb"
require "json"

module AxumDsl
  # Rails' `tag_options`: the attributes of a tag as Rails 8 writes them, one leading space each. A pure function of
  # an ordered list of [name, value] pairs, shared by the `{{ image_tag }}` marker and the ERB tag helpers.
  #
  # Ported from ActionView::Helpers::TagHelper (`tag_options`, `tag_option`, `prefix_tag_option`,
  # `boolean_tag_option`). The Rails gem source is not in the workspace, so each rule below is (unverified) against
  # actionview 8.2.0.alpha; the BOOLEAN list is cross-checked against once-campfire-rust/crates/views/src/helpers/tag.rs:15.
  module TagAttrs
    # BOOLEAN_ATTRIBUTES (unverified): true writes `name="name"`, false/nil omits it.
    BOOLEAN = %w[allowfullscreen allowpaymentrequest async autofocus autoplay checked compact controls declare default
                 defaultchecked defaultmuted defaultselected defer disabled enabled formnovalidate hidden indeterminate
                 inert ismap itemscope loop multiple muted nohref nomodule noresize noshade novalidate nowrap open
                 pauseonexit playsinline readonly required reversed scoped seamless selected sortable truespeed
                 typemustmatch visible].freeze
    # TAG_PREFIXES (unverified): a Hash under these keys is expanded in place as `data-key="v"`, `aria-key="v"`.
    PREFIXES = %w[data aria].freeze
    # HTML void elements (unverified; the list `tag.*` closes without `</name>`).
    VOID = %w[area base br col embed hr img input keygen link meta source track wbr].freeze

    # `tag_options`: "" for no attributes, else each attribute with a leading space, in the order given.
    def self.write(pairs)
      out = +""
      pairs.each do |key, value|
        key = key.to_s
        if PREFIXES.include?(key) && value.is_a?(Hash)
          value.each do |k, v|
            next if v.nil? # (unverified) a nil data/aria value is omitted
            out << " " << prefixed(key, k, v)
          end
        elsif BOOLEAN.include?(key)
          out << %( #{key}="#{key}") if value
        elsif !value.nil?
          out << " " << option(key, value)
        end
      end
      out
    end

    # `tag("br", ...)` / `tag.br`: `<name attrs />` when `slash`, `<name attrs>` otherwise.
    def self.void_tag(name, pairs, slash: true)
      "<#{name}#{write(pairs)}#{slash ? ' />' : '>'}"
    end

    def self.void?(name) = VOID.include?(name.to_s)

    # `prefix_tag_option`: key dasherized under its prefix; a value that is not a String or Symbol is JSON (`1`,
    # `true`, `["a"]`), as `value.to_json` writes it (unverified).
    def self.prefixed(prefix, key, value)
      value = value.to_json unless value.is_a?(String) || value.is_a?(Symbol)
      option("#{prefix}-#{key.to_s.tr('_', '-')}", value)
    end

    # `tag_option`: an Array is space-joined (a `class:` Array drops nil, false and blank members), anything else
    # is `to_s`; escaped with ERB::Util.html_escape (`& < > " '`), so a quote in a value is `&quot;`.
    def self.option(key, value)
      if value.is_a?(Array)
        value = value.flatten
        value = value.reject { |v| v.nil? || v == false || v.to_s.strip.empty? } if key == "class"
        value = value.map(&:to_s).join(" ")
      end
      %(#{key}="#{ERB::Util.html_escape(value.to_s)}")
    end
  end
end
