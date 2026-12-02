# frozen_string_literal: true

module AxumDsl
  module Lsp
    # Renders DSL hover and completion text directly from SIG and the schema constants
    # so editor documentation stays in sync with the compiler.
    module SigDoc
      # Human-readable descriptions for each SIG argument kind.
      KIND_DOC = {
        lit: "a string, number, or boolean literal",
        default: "a literal or flat array of literals",
        bool: "true or false",
        num: "an integer or float literal",
        uint: "a non-negative integer",
        str: "a string literal",
        snake: "a snake_case symbol",
        camel: "a CamelCase symbol (a declared type or group name)",
        model_name: "a model name (symbol like :Room or string like \"Account::Bot\")",
        callback_body: "a block or lambda assigning columns (e.g. `{ self.token ||= Random.uuid }`)",
        lambda: "a lambda (e.g. `-> { where(...) }` or `->(arg) { where(...) }`)",
        column: "a snake_case table column symbol (Rust keywords allowed)",
        errclass: "a Rails error class (e.g. ActiveRecord::RecordNotFound, ActiveRecord::RecordNotUnique, ActiveSupport::MessageVerifier::InvalidSignature, KeyError, RuntimeError, StandardError)",
        fieldtype: "a field type",
        htypes: "a list of helper argument types",
        helper_kw: "a keyword parameter map (e.g. `{ limit: [:i32, false] }`)",
        types: "a list of Rust argument types",
        strs: "a list of string literals",
        snakes: "a list of snake_case symbols",
        file_checks: "a list of file checks",
        sqlargs: "a hash of query argument types (e.g. `{ limit: :i64 }`; scalar types :string, :i64, :f64, :bool)",
        qreturns: "query return type: `list(:Record)`, `:Record?` (first row or nil), or a scalar type (`?` for nil-able)",
        creturns: "current return type: same as a query, or `:Record` with `missing:` (non-nil record)"
      }.freeze

      # Scalar, list, and upload field types (a field may also name a CamelCase params group).
      FIELD_TYPE_NAMES = (TYPES.keys + FIELD_LISTS + FIELD_UPLOADS).freeze

      EXTRA = { fieldtype: ", or a declared CamelCase `params` group" }.freeze

      module_function

      # Returns the allowed symbol names for a fixed-list kind, or nil if open.
      def value_names(kind)
        case kind
        when :fieldtype then FIELD_TYPE_NAMES.map { |k| ":#{k}" }
        when :htypes, :types then HELPER_TYPES.keys.map { |k| ":#{k}" }
        when :file_checks then FILE_CHECKS.map { |k| ":#{k}" }
        when Array then kind.map { |k| ":#{k}" }
        end
      end

      # Describes a SIG kind, appending allowed symbols when the set is fixed.
      def kind_doc(kind)
        names = value_names(kind)
        base = KIND_DOC[kind]
        return names ? "one of #{names.join(', ')}" : kind.inspect if base.nil?

        text = "#{base}#{EXTRA[kind]}"
        names ? "#{text}: #{names.join(', ')}" : text
      end

      # Formats a declaration call signature (matching reader.rb#shape), bracketing optional args.
      def shape(name, sig)
        optional = sig[:optional_pos] || 0
        pos = sig[:names].each_with_index.map { |arg, i| i >= sig[:names].size - optional ? "[#{arg}]" : arg.to_s }
        kws = sig[:kw].map { |k, (_, req)| req ? "#{k}:" : "[#{k}:]" }
        "#{name}(#{(pos + kws).join(', ')})"
      end

      # Returns declaration names allowed directly inside `ctx`.
      def declarations_for(ctx)
        AxumDsl.sig_names(ctx).map(&:to_s)
      end

      # Returns declaration names allowed inside the block of `name`.
      def block_calls(name) = declarations_for(%i[params record table model resources collection member].include?(name) ? name : :top)

      def context_doc(where)
        Array(where).map { |c| c == :top ? "the top level" : "`#{c}`" }.join(" or ")
      end

      def block_doc(name, block)
        case block
        when :body then AxumDsl::Docs.block(name) ? "#{AxumDsl::Docs.block(name)}, `do ... end`" : "body code (restricted Ruby), `do ... end`"
        when :decls then "declarations only (#{block_calls(name).join(', ')}), `do ... end`"
        else "none"
        end
      end

      # Returns hover markdown for a declaration (one section per context variant), or nil.
      def hover(name)
        key = name.to_sym # completion labels arrive as strings
        variants = AxumDsl.sig_variants(key)
        return nil if variants.empty?

        variants.map { |sig| hover_one(key, sig) }.join("\n\n")
      end

      def hover_one(key, sig)
        lines = ["**`#{key}`** - axum_dsl declaration: `#{shape(key, sig)}`", ""]
        sig[:pos].each_with_index do |kind, i|
          lines << "- `#{sig[:names][i]}` - #{kind_doc(kind)}"
        end
        sig[:kw].each do |kw, (kind, required)|
          lines << "- `#{kw}:` - #{kind_doc(kind)}#{required ? ' (required)' : ' (optional)'}"
        end
        lines << "- block: #{block_doc(key, sig[:block])}" unless sig[:block].nil?
        lines << "- allowed in: #{context_doc(sig[:in])}"
        lines.join("\n")
      end

      # Single-line completion detail for a declaration.
      def detail(name)
        key = name.to_sym
        variants = AxumDsl.sig_variants(key)
        variants.empty? ? name.to_s : "#{key} - allowed in #{variants.map { |sig| context_doc(sig[:in]) }.join("; ")}"
      end

      # Returns keyword names accepted by a declaration, for completion.
      def keywords(name) = AxumDsl.sig_variants(name).flat_map { |sig| sig[:kw].keys }.uniq

      def keyword_detail(name, key)
        kind, required = AxumDsl.sig_variants(name).filter_map { |sig| sig[:kw][key] }.first
        "#{key}: - #{kind_doc(kind)}#{required ? ' (required)' : ' (optional)'}"
      end
    end
  end
end
