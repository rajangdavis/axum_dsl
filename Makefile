# axum_dsl: a Ruby(ish) DSL that compiles to an axum service in Rust.
#
# Slices, so a gate fits inside one hook timeout:
#   check-fast   Ruby and Sorbet, no Rust
#   check-build  the generated-Rust suites
#   check-e2e    the example services over HTTP
#   check        build, then spec, then audit, for the host
#   build        compile everything the specs run against: the generated crates (build-e2e-X) and the Rust suites
#   spec         run the specs against what build made, rebuilding nothing (spec-e2e-X)
#   e2e-X        build-e2e-X, then spec-e2e-X

.PHONY: schema-check e2e-schema-check probe test-ruby test-ruby-rust t-form-helpers t-generators t-routes-report t-credentials t-rrecord-parity t-encrypted-cookies t-http-parity t-rails-test-runner t-solid-batteries-cargo test-laws-cargo test-jiff-cargo test-workspace-cargo test-schema-rb-cargo test-db-mysql-cargo gen-diff test-diff dsl-check rbi rbi-check rbi-helpers rbi-helpers-check typecheck check-fast check-build check-e2e check e2e e2e-add e2e-validate e2e-assets e2e-csrf e2e-method-override e2e-upload e2e-login e2e-login-rails e2e-views e2e-locales e2e-proxy e2e-case e2e-split e2e-hatches e2e-notes e2e-cable e2e-tls e2e-dev golden golden-update gem-test vet-lock audit deny build spec build-e2e spec-e2e build-e2e-schema-check build-e2e-add build-e2e-validate build-e2e-assets build-e2e-csrf build-e2e-method-override build-e2e-upload build-e2e-views build-e2e-locales build-e2e-proxy build-e2e-case build-e2e-split build-e2e-hatches build-e2e-notes build-e2e-cable build-e2e-login build-e2e-login-rails build-e2e-tls build-e2e-dev spec-e2e-schema-check spec-e2e-add spec-e2e-validate spec-e2e-assets spec-e2e-csrf spec-e2e-method-override spec-e2e-upload spec-e2e-views spec-e2e-locales spec-e2e-proxy spec-e2e-case spec-e2e-split spec-e2e-hatches spec-e2e-notes spec-e2e-cable spec-e2e-login spec-e2e-login-rails spec-e2e-tls spec-e2e-dev

# Every cargo invocation shares one target dir, so axum and its dependencies compile once
# for the whole suite instead of once per generated crate.
# A projected hook tree is a fresh scratch directory on every run, so a target dir
# under $(CURDIR) would compile axum and tokio from scratch each time. Keep it
# outside the tree, where it survives from one run to the next.
export CARGO_TARGET_DIR := $(if $(AXUM_TARGET_DIR),$(AXUM_TARGET_DIR),/tmp/axum_dsl_target)

# Generated crates are meant to be warning-free; deny rustc warnings in every cargo build
# this Makefile runs. Cargo caps lints for dependencies, so only the generated crate and its
# injected modules are affected.
RUSTFLAGS ?= -Dwarnings
export RUSTFLAGS

# The gems this project's checks need (Sorbet, for `typecheck`), installed into the
# container's own gem home. One-time per container image: the raj-dev-gem volume
# persists, so a rebuilt container does not need it again.
deps:
	bundle install

# L1: Ruby shim tests against the catalog.
test-ruby:
	ruby -Ilib -Itest -e 'Dir.glob("test/test_*.rb").sort.each { |f| require "./#{f}" }'

# One test file: `make t-db-rel` runs test/test_db_rel.rb (a hook's target= takes lowercase letters, digits and dashes).
t-%:
	ruby -Ilib -Itest test/test_$(subst -,_,$*).rb

t-form-helpers:
	ruby -Ilib -Itest test/test_form_helpers.rb

t-generators:
	ruby -Ilib -Itest test/test_generators.rb

t-routes-report:
	ruby -Ilib -Itest test/test_routes_report.rb

t-credentials:
	ruby -Ilib -Itest test/test_credentials.rb

t-rrecord-parity:
	ruby -Ilib -Itest test/test_rrecord_parity.rb

t-encrypted-cookies:
	ruby -Ilib -Itest test/test_encrypted_cookies.rb

t-http-parity:
	ruby -Ilib -Itest test/test_http_parity.rb

t-rails-test-runner:
	ruby -Ilib -Itest test/test_rails_test_runner.rb

t-solid-batteries-cargo:
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_solid_batteries.rb

# L5 in Ruby: build a generated crate and drive it over HTTP.
test-ruby-rust:
	AXUM_CARGO=1 ruby -Ilib test/test_routes.rb
	AXUM_CARGO=1 ruby -Ilib test/test_e2e_pin.rb
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_workspace.rb
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_db_schema_rb_integration.rb
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_inline_relations.rb
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_json_object.rb
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_solid_batteries.rb

# The examples' laws under cargo: they hold, and planted bugs are caught. Not part of `check` (two crates, minutes).
test-laws-cargo:
	AXUM_CARGO=1 ruby -Ilib test/test_laws.rb

# Compiles and runs the shared jiff binding laws under -Dwarnings.
test-jiff-cargo:
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_jiff_binding.rb

# Cargo workspace builds (gated out of test-ruby / check-fast).
test-workspace-cargo:
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_workspace.rb

# Cargo integration tests for db/schema.rb single schema source of truth.
test-schema-rb-cargo:
	AXUM_CARGO=1 ruby -Ilib -Itest test/test_db_schema_rb_integration.rb

# Vet sqlx MySQL lockfile (cargo deny) and cargo check single-crate + workspace MySQL apps under -Dwarnings.
test-db-mysql-cargo:
	ruby bin/vet_lock && ruby bin/vet_lock --deny && AXUM_CARGO=1 ruby -Ilib -Itest test/test_db_mysql.rb

# L3: generate Rust tests from the same catalog, then run them.
gen-diff:
	ruby bin/gen_shim_tests

test-diff: gen-diff
	cd shimcheck && cargo test

# Ordered most-informative-first: dsl-check compiles every example, so a crash in the compiler must
# surface before anything that can mask it — a stale `rbi/dsl.rbi` stops rbi-check, and test-ruby
# re-checks that same rbi, so either one ahead of dsl-check would report the rbi and hide the crash.
# typecheck goes last because it needs Sorbet, which a bare container may not have, so a missing
# `srb` cannot hide the Ruby suites or the example checks.
check-fast: dsl-check rbi-check test-ruby typecheck

check-build: test-ruby-rust test-diff

# Each e2e target has its own port (the example's `set :port`) and its own out dir, so `make -j check-e2e`
# runs them concurrently.
check-e2e: e2e-schema-check e2e-add e2e-validate e2e-assets e2e-csrf e2e-method-override e2e-upload e2e-views e2e-locales e2e-proxy e2e-case e2e-split e2e-hatches e2e-notes e2e-cable e2e-login e2e-login-rails e2e-tls e2e-dev

# build compiles; spec runs. spec-e2e-X depends on nothing, so it runs against what build-e2e-X left in /tmp (the
# out dirs are fixed per example). Not split: test-ruby-rust, test-diff (check-build) build and test in one script.
build-e2e: build-e2e-schema-check build-e2e-add build-e2e-validate build-e2e-assets build-e2e-csrf build-e2e-method-override build-e2e-upload build-e2e-views build-e2e-locales build-e2e-proxy build-e2e-case build-e2e-split build-e2e-hatches build-e2e-notes build-e2e-cable build-e2e-login build-e2e-login-rails build-e2e-tls build-e2e-dev

spec-e2e: spec-e2e-schema-check spec-e2e-add spec-e2e-validate spec-e2e-assets spec-e2e-csrf spec-e2e-method-override spec-e2e-upload spec-e2e-views spec-e2e-locales spec-e2e-proxy spec-e2e-case spec-e2e-split spec-e2e-hatches spec-e2e-notes spec-e2e-cable spec-e2e-login spec-e2e-login-rails spec-e2e-tls spec-e2e-dev

build: build-e2e

spec: check-fast check-build spec-e2e

# -k: a failing step does not hide the rest; each failed one prints its own "*** [Makefile:N: step] Error" line.
check:
	@$(MAKE) --no-print-directory -k build && $(MAKE) --no-print-directory -k spec audit

# Re-resolve the dependency set generated crates are pinned to (lib/axum_dsl/vetted/Cargo.lock, from the examples),
# then audit it. Run `make check` before committing the new lock.
vet-lock:
	ruby bin/vet_lock
	$(MAKE) audit

# RustSec advisories against the vetted set: every generated crate's lock is a part of it. Needs cargo-audit.
audit:
	cargo audit --file lib/axum_dsl/vetted/Cargo.lock

# Licenses, bans and sources (deny.toml) against the vetted set. cargo-deny needs a manifest, not a bare lockfile, so
# bin/vet_lock --deny emits the examples into its temporary workspace, copies the vetted lock in and runs cargo deny there.
# Fails with a stale-lock hint if the lock no longer covers the examples (make vet-lock). Needs cargo-deny.
deny:
	ruby bin/vet_lock --deny

# Sorbet: regenerate the DSL description from the compiler's SIG table, verify it is current,
# and typecheck the example services against it (structure only).
rbi:
	ruby bin/gen_rbi

rbi-check:
	ruby bin/gen_rbi --check

HELPER_RBI_DIR = sorbet/rbi/axum_dsl

# The helper RBI is derived from the examples, so with none there is nothing to write or check.
# The guard retires with the first example: from then on both targets are strict.
EXAMPLES = $(wildcard examples/*/config/application.rbst examples/split/split.axum.rb)

# One recipe line each: make runs every line in its own shell, so a guard on a line of
# its own stops nothing and the command below it still runs.
rbi-helpers:
	@if [ -z "$(EXAMPLES)" ]; then echo "rbi-helpers: no examples yet, nothing to write"; else ruby exe/axum_dsl rbi $(EXAMPLES) -o $(HELPER_RBI_DIR); fi

# Fails if the checked-in helper RBI differs from what the examples produce now.
rbi-helpers-check:
	@if [ -z "$(EXAMPLES)" ]; then echo "rbi-helpers-check: no examples yet, nothing to check"; else rm -rf /tmp/axum_dsl_rbi_check && ruby exe/axum_dsl rbi $(EXAMPLES) -o /tmp/axum_dsl_rbi_check && diff -u $(HELPER_RBI_DIR)/dsl_helpers.rbi /tmp/axum_dsl_rbi_check/dsl_helpers.rbi || { echo "$(HELPER_RBI_DIR)/dsl_helpers.rbi is stale: run make rbi-helpers"; exit 1; }; fi

# `bundle exec` because in CI, and for anyone without a global Sorbet, srb is only in
# the bundle. Override SORBET to run the check another way, or `SORBET=true` to skip it
# where srb is not installed at all.
SORBET ?= bundle exec srb tc

typecheck: rbi-check rbi-helpers-check
	$(SORBET)

# Fast gate: parse, type-check and report notifications for every example, no output files.
dsl-check:
	@test -n "$(EXAMPLES)" || { echo "dsl-check: no examples yet, nothing to check"; exit 0; }
	@for f in $(EXAMPLES); do echo "== $$f"; ruby exe/axum_dsl $$f --check || exit 1; done

# Which Ruby the body language compiles today, one construct at a time (no cargo needed).
probe:
	ruby bin/probe

# L2 golden and the L6 consistency test already run inside test-ruby (the test/test_*.rb glob),
# so this pair only re-pins the expected Rust after an intended emitter change. golden-update
# writes; an agent may run it and show the golden diff in its report.
# Do not add `golden` to check-fast: test-ruby would run it twice.
golden:
	ruby -Ilib test/test_golden.rb

golden-update:
	GOLDEN_UPDATE=1 ruby -Ilib test/test_golden.rb

# L5: build the example service and talk HTTP to it.
e2e: e2e-add

# A per-project out dir: rmcp_dsl's e2e_add.sh builds to /tmp/add-out as well, so two
# projects running at once would clobber each other's crate.
build-e2e-add:
	ruby exe/axum_dsl build examples/add/config/application.rbst -o /tmp/axum_dsl_add-out

spec-e2e-add:
	sh test/e2e_add.sh /tmp/axum_dsl_add-out

e2e-add: build-e2e-add
	@$(MAKE) --no-print-directory spec-e2e-add

# The constrained example: its 400s come from the emitted check(), not from axum's extractor,
# which is the only way that generated validation is ever exercised.
build-e2e-validate:
	ruby exe/axum_dsl build examples/validate/config/application.rbst -o /tmp/axum_dsl_validate-out

spec-e2e-validate:
	sh test/e2e_validate.sh /tmp/axum_dsl_validate-out

e2e-validate: build-e2e-validate
	@$(MAKE) --no-print-directory spec-e2e-validate

# The view example: its own out dir, and the one crate that carries no copied file at all. Its pages are
# compiled into the binary, so test/e2e_views.sh starts it from anywhere and checks that no views/
# directory reached the crate.
build-e2e-views:
	ruby exe/axum_dsl build examples/views/config/application.rbst -o /tmp/axum_dsl_views-out

spec-e2e-views:
	sh test/e2e_views.sh /tmp/axum_dsl_views-out

e2e-views: build-e2e-views
	@$(MAKE) --no-print-directory spec-e2e-views

# The locales example: Rails-style i18n (config/locales/*.yml read at compile time, `t` in a view and a route, ?locale=es,
# the English fallback). Port 8088 and its own out dir.
build-e2e-locales:
	ruby exe/axum_dsl build examples/locales/config/application.rbst -o /tmp/axum_dsl_locales-out

spec-e2e-locales:
	sh test/e2e_locales.sh /tmp/axum_dsl_locales-out

e2e-locales: build-e2e-locales
	@$(MAKE) --no-print-directory spec-e2e-locales

# The file-serving example: its own out dir, because a third crate must not clobber the other two, and
# the script starts the binary with this directory as its working directory — which is what the copied
# assets and the emitted ServeDir::new("public") are resolved against.
build-e2e-assets:
	ruby exe/axum_dsl build examples/assets/config/application.rbst -o /tmp/axum_dsl_assets-out

spec-e2e-assets:
	sh test/e2e_assets.sh /tmp/axum_dsl_assets-out

e2e-assets: build-e2e-assets
	@$(MAKE) --no-print-directory spec-e2e-assets

# The CSRF example: `use_layer :csrf` puts a token in a signed cookie and in a form's `authenticity_token`,
# and a write without a matching one is a 403 behind `use_layer :fetch_metadata`. Port 8087 and its own out dir.
build-e2e-csrf:
	ruby exe/axum_dsl build examples/csrf/config/application.rbst -o /tmp/axum_dsl_csrf-out

spec-e2e-csrf:
	sh test/e2e_csrf.sh /tmp/axum_dsl_csrf-out

e2e-csrf: build-e2e-csrf
	@$(MAKE) --no-print-directory spec-e2e-csrf

# The method override example: `use_layer :method_override` routes a POST with `_method=delete|patch` (or an
# X-HTTP-Method-Override header) as that method. Port 8101 and its own out dir.
build-e2e-method-override:
	ruby exe/axum_dsl build examples/method_override/config/application.rbst -o /tmp/axum_dsl_method_override-out

spec-e2e-method-override:
	sh test/e2e_method_override.sh /tmp/axum_dsl_method_override-out

e2e-method-override: build-e2e-method-override
	@$(MAKE) --no-print-directory spec-e2e-method-override

# The upload example: a multipart form (curl -F) with a file, `_method` in a multipart body, `store` writing the Disk
# service's path, blob and attachment rows, and repeated `user_ids[]` keys read as a list. Port 8111 and its own out dir.
build-e2e-upload:
	ruby exe/axum_dsl build examples/upload/config/application.rbst -o /tmp/axum_dsl_upload-out

spec-e2e-upload:
	sh test/e2e_upload.sh /tmp/axum_dsl_upload-out

e2e-upload: build-e2e-upload
	@$(MAKE) --no-print-directory spec-e2e-upload

# The proxy example: `use_layer :trace, forwarded: true`, whose log line names the X-Forwarded-For address.
# Its own port (8095) and out dir, like the others.
build-e2e-proxy:
	ruby exe/axum_dsl build examples/proxy/config/application.rbst -o /tmp/axum_dsl_proxy-out

spec-e2e-proxy:
	sh test/e2e_proxy.sh /tmp/axum_dsl_proxy-out

e2e-proxy: build-e2e-proxy
	@$(MAKE) --no-print-directory spec-e2e-proxy

# The binding example: `use_bindings :heck`, whose `crate` line must reach the emitted Cargo.toml (the script
# checks it before any HTTP). Port 8081 and its own out dir.
build-e2e-case:
	ruby exe/axum_dsl build examples/case/config/application.rbst -o /tmp/axum_dsl_case-out

spec-e2e-case:
	sh test/e2e_case.sh /tmp/axum_dsl_case-out

e2e-case: build-e2e-case
	@$(MAKE) --no-print-directory spec-e2e-case

# The use_dsl example: a root file, two fragments and a fragment of a fragment. Port 8082.
build-e2e-split:
	ruby exe/axum_dsl build examples/split/split.axum.rb -o /tmp/axum_dsl_split-out

spec-e2e-split:
	sh test/e2e_split.sh /tmp/axum_dsl_split-out

e2e-split: build-e2e-split
	@$(MAKE) --no-print-directory spec-e2e-split

# Every escape hatch (rust_crate/item/fn/file, cmd_fn, script_fn, file). Port 8083. The service starts
# subprocesses (printf, tr, sh, ruby), so the host needs them on PATH.
build-e2e-hatches:
	ruby exe/axum_dsl build examples/hatches/config/application.rbst -o /tmp/axum_dsl_hatches-out

spec-e2e-hatches:
	sh test/e2e_hatches.sh /tmp/axum_dsl_hatches-out

e2e-hatches: build-e2e-hatches
	@$(MAKE) --no-print-directory spec-e2e-hatches

# The SQLite example: `database`, `record`, `query`/`execute` and a migrations folder. Port 8084 and its own out
# dir; the script runs the service on a fresh database file, restarts it on the same file, then builds a
# second tiny service to check that a query that misses a record field stops the server at startup.
build-e2e-notes:
	ruby exe/axum_dsl build examples/notes/config/application.rbst -o /tmp/axum_dsl_notes-out

spec-e2e-notes:
	sh test/e2e_notes.sh /tmp/axum_dsl_notes-out

e2e-notes: build-e2e-notes
	@$(MAKE) --no-print-directory spec-e2e-notes

# The build-time query check: the binary's --schema-check on a fresh in-memory database, so a wrong column is found with no
# server and no database file. `make schema-check` runs it over the examples that declare a database; e2e-schema-check also
# builds apps that must fail and asserts the messages. It needs cargo, so it is not in check-fast.
schema-check:
	ruby exe/axum_dsl schema-check examples/notes/config/application.rbst -o /tmp/axum_dsl_schema_check-notes
	ruby exe/axum_dsl schema-check examples/login/config/application.rbst -o /tmp/axum_dsl_schema_check-login
	ruby exe/axum_dsl schema-check examples/upload/config/application.rbst -o /tmp/axum_dsl_schema_check-upload

# Nothing to split: the script builds its own crates, so it is all spec (build-e2e-schema-check only keeps the pair complete).
build-e2e-schema-check:
	@:

spec-e2e-schema-check:
	sh test/e2e_schema_check.sh

e2e-schema-check: build-e2e-schema-check
	@$(MAKE) --no-print-directory spec-e2e-schema-check

# The Action Cable example: channels that stream, `perform` and broadcast, and routes that broadcast (`broadcast`,
# `broadcast_turbo`). Port 8105 and its own out dir; test/e2e_cable.sh starts the service and test/cable_broadcast_check.mjs
# opens two WebSocket clients and checks the exact frames. It needs node and skips without it.
build-e2e-cable:
	ruby exe/axum_dsl build examples/cable/config/application.rbst -o /tmp/axum_dsl_cable-out

spec-e2e-cable:
	sh test/e2e_cable.sh /tmp/axum_dsl_cable-out

e2e-cable: build-e2e-cable
	@$(MAKE) --no-print-directory spec-e2e-cable

# The sessions example: signed cookies, `current`, Bcrypt, `use_layer :fetch_metadata` and `set :rust, :none`. Port 8086
# and its own out dir; the script signs up, logs in and out, and checks the cookie, the guard and a short key.
build-e2e-login:
	ruby exe/axum_dsl build examples/login/config/application.rbst -o /tmp/axum_dsl_login-out

spec-e2e-login:
	sh test/e2e_login.sh /tmp/axum_dsl_login-out

e2e-login: build-e2e-login
	@$(MAKE) --no-print-directory spec-e2e-login

# The Rails cookie example: `cookies ... format: :rails`, Rails' MessageVerifier value with a Marshal payload,
# strict Base64 and HMAC-SHA1. Port 8096 and its own out dir; test/e2e_login_rails.sh computes a cookie in Ruby
# and checks both directions (the service accepts Rails' value, Ruby verifies the service's).
build-e2e-login-rails:
	ruby exe/axum_dsl build examples/login_rails/config/application.rbst -o /tmp/axum_dsl_login_rails-out

spec-e2e-login-rails:
	sh test/e2e_login_rails.sh /tmp/axum_dsl_login_rails-out

e2e-login-rails: build-e2e-login-rails
	@$(MAKE) --no-print-directory spec-e2e-login-rails

# The TLS example: `set :listener` names a Rust TLS listener (rust_file, tokio-rustls). Port 8098 and its
# own out dir; the script skips when openssl is absent.
build-e2e-tls:
	ruby exe/axum_dsl build examples/tls/config/application.rbst -o /tmp/axum_dsl_tls-out

spec-e2e-tls:
	sh test/e2e_tls.sh /tmp/axum_dsl_tls-out

e2e-tls: build-e2e-tls
	@$(MAKE) --no-print-directory spec-e2e-tls

# `axum_dsl dev`: edit a small service while it runs and check that it follows. Picks a free port itself.
# Nothing to split: the script builds its own service, so it is all spec.
build-e2e-dev:
	@:

spec-e2e-dev:
	sh test/e2e_dev.sh

e2e-dev: build-e2e-dev
	@$(MAKE) --no-print-directory spec-e2e-dev

# Build the gem, install it into a throwaway GEM_HOME and use it from outside the repository, as raj's
# `lsp` file runs it (`axum env AXUM_DSL_LSP_LOG=... axum_dsl lsp`): the version, a check, the skill (which
# needs spec/shims/ to have shipped), and a language server that answers initialize and exits on shutdown/exit.
GEM_TMP = /tmp/axum_dsl_gem
LSP_FRAMES = 'Content-Length: 58\r\n\r\n{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}Content-Length: 44\r\n\r\n{"jsonrpc":"2.0","id":2,"method":"shutdown"}Content-Length: 33\r\n\r\n{"jsonrpc":"2.0","method":"exit"}'
gem-test:
	rm -rf $(GEM_TMP) && mkdir -p $(GEM_TMP)
	cd ../r2r-core && gem build r2r-core.gemspec --output $(GEM_TMP)/r2r-core.gem
	GEM_HOME=$(GEM_TMP)/home gem install --no-document $(GEM_TMP)/r2r-core.gem
	cd ../r2r-laws && gem build r2r-laws.gemspec --output $(GEM_TMP)/r2r-laws.gem
	GEM_HOME=$(GEM_TMP)/home gem install --no-document $(GEM_TMP)/r2r-laws.gem
	gem build axum_dsl.gemspec --output $(GEM_TMP)/axum_dsl.gem
	GEM_HOME=$(GEM_TMP)/home gem install --no-document $(GEM_TMP)/axum_dsl.gem
	cd $(GEM_TMP) && GEM_HOME=$(GEM_TMP)/home $(GEM_TMP)/home/bin/axum_dsl --version
	cd $(GEM_TMP) && GEM_HOME=$(GEM_TMP)/home $(GEM_TMP)/home/bin/axum_dsl check $(CURDIR)/examples/add/config/application.rbst
	cd $(GEM_TMP) && GEM_HOME=$(GEM_TMP)/home $(GEM_TMP)/home/bin/axum_dsl skill -o $(GEM_TMP)/skill
	cd $(GEM_TMP) && printf $(LSP_FRAMES) | GEM_HOME=$(GEM_TMP)/home timeout 30 $(GEM_TMP)/home/bin/axum_dsl lsp > $(GEM_TMP)/lsp.out
	grep -q '"capabilities"' $(GEM_TMP)/lsp.out || { echo "gem-test: axum_dsl lsp did not answer initialize:"; cat $(GEM_TMP)/lsp.out; exit 1; }

