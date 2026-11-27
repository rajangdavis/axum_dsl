# frozen_string_literal: true

# axum_dsl's only entry in the kernel's table, for now: the editor server `r2r lsp` forwards its files to. It requires
# r2r_core and nothing else, so `r2r lsp` does not load the whole dialect (the server runs in its own process). The
# sibling r2r-core checkout wins over an installed gem, as in axum_dsl.rb.
unless defined?(R2rCore)
  r2r_core_sibling = File.expand_path("../../../r2r-core/lib", __dir__)
  $LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling)
end
require "r2r_core"

# `application` is the file that is built (config/application.rbst), one block. `server` and `fragment` are not here:
# rmcp_dsl's files start with them too, and a root has one server.
R2rCore::Dialects.register_lsp(roots: %i[application model concern controller application_controller],
                               domain: :web,
                               command: [RbConfig.ruby, File.expand_path("../../exe/axum_dsl", __dir__), "lsp"])
