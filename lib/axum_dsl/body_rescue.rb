# frozen_string_literal: true

module AxumDsl
  class WebBody
    # `rescue` in a body (docs/body-language.md, "Errors"): the machinery (the labelled region, try_op, the clauses,
    # re-raise, `raise Kind`) is R2rCore::Body::Rescue; what is axum's is here: the error type, the classes a clause
    # may name, the pattern each kind matches, the error each `raise Kind` builds, `e.class.name`, and the places
    # `rescue` is refused (a `transaction` block and a `later` block are Rust closures of their own).
    module Rescue
      ERROR_TYPE = "AppError"
      # The class a clause names => the kind. StandardError is the group of every kind a body can rescue; `Other`
      # (a database failure, an overflow, a `to_json`) is a compiler-level failure and is not in it, so it stays a 500.
      CLASSES = {
        "ActiveRecord::RecordNotUnique" => :record_not_unique,
        "ActiveRecord::RecordNotFound" => :record_not_found,
        "ActiveRecord::RecordInvalid" => :record_invalid,
        "ActiveSupport::MessageVerifier::InvalidSignature" => :invalid_signature,
        "KeyError" => :key_error,
        "RuntimeError" => :runtime,
        "StandardError" => :standard_error
      }.freeze
      GROUP = %i[record_not_unique record_not_found record_invalid invalid_signature key_error runtime].freeze
      PATTERNS = {
        record_not_unique: "AppError::RecordNotUnique(_)", record_not_found: "AppError::RecordNotFound { .. }",
        invalid_signature: "AppError::InvalidSignature", record_invalid: "AppError::RecordInvalid(_)", key_error: "AppError::KeyError(_)", runtime: "AppError::Runtime(_)"
      }.freeze

      private

      def rstr(str) = AxumDsl.rstr(str)

      def rescue_closure_message
        if @in_transaction
          "`begin ... rescue` is not supported inside a `transaction` block: a failure there rolls the transaction back, so rescue it around the `transaction`"
        elsif @in_later
          "`begin ... rescue` is not supported inside a `later` block yet: its failures are logged"
        end
      end

      def class_example(use) = use == :raise ? "ActiveRecord::RecordNotFound" : "ActiveRecord::RecordNotUnique"

      def kind_takes_no_message?(kind) = %i[record_not_found invalid_signature].include?(kind)

      # `e.class.name`: written only for a crate whose clause reads it (Emit's app_error_class_name).
      def rescued_class_name_code(var)
        @flags["app_error_class_name"] = true
        "#{var}.class_name().to_string()"
      end

      def kind_error(kind, msg)
        case kind
        when :record_not_found then "AppError::RecordNotFound { query: \"\" }"
        when :invalid_signature then "AppError::InvalidSignature"
        when :record_not_unique then "AppError::RecordNotUnique(#{msg})"
        when :record_invalid then "AppError::RecordInvalid(#{msg})"
        when :key_error then "AppError::KeyError(#{msg})"
        else "AppError::Runtime(#{msg})"
        end
      end
    end

    include R2rCore::Body::Rescue
    include Rescue
  end
end
