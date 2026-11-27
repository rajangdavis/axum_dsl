# frozen_string_literal: true

# The runtime half of a binding file (Opaque, BindingDsl, I32, I64) lives in r2r-core; require this to run a
# binding's Ruby bodies. The compiler itself never needs it.
require_relative "../axum_dsl"
require "r2r_core/binding_dsl"

module AxumDsl
  Opaque = R2rCore::Opaque
  BindingDsl = R2rCore::BindingDsl
end
