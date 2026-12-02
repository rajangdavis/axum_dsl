# Vet-only fixture (bin/vet_lock): never built or run. Exercises the shared vetted `jiff` binding so
# `make vet-lock` resolves `jiff = "0.2"` into lib/axum_dsl/vetted/Cargo.lock.
server "vet_jiff", version: "0.1.0"
set :port, 8080

use_bindings :jiff

get "/now" do
  clk = Jiff.clock_system
  text(Jiff.timestamp_to_string(Jiff.clock_now(clk)))
end
