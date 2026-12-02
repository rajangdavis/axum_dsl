# Ruby* (`.rbst`) language guide

_See also: [Getting started](getting-started.md), [The DSL](dsl.md), [The body language](body-language.md), [Namespaces](namespaces.md), [Controllers](controllers.md), [Database](database.md), [Coverage](coverage.md)._

Ruby* (files named `*.rbst`; legacy `*.axum.rb` is still accepted) is a strict, statically typed subset of standard Ruby syntax compiled to native Rust.

## Core contract

- **Standard Ruby syntax, Prism-parsed:** every `.rbst` file is valid Ruby syntax parsed by Ruby 4.0's Prism parser (so Ruby highlighters and Sorbet read it directly).
- **Whole-program compilation, zero Ruby runtime in production:** `axum_dsl` resolves the entire app (routes, models, controllers, concerns, views, schema) at compile time and emits a `--locked` Rust/Axum 0.8 binary.
- **Strict deny-by-default compiler:** every top-level declaration must match the closed signature table (`SIG`), and every method call inside a body must be in the compiler's allowlist (`BASE_METHODS` + web surface). Unknown calls fail at compile time with "did you mean" suggestions.
- **Zero dead code:** unused locals, unused `helper`s, unused `params` groups, unused `query`/`execute`/`record` declarations, and unreachable `rescue`/`rescue_from` handlers are compile errors so generated Rust builds cleanly under `-D warnings`.
- **Overflow-checked integer arithmetic:** `+`, `-`, `*`, `/`, and `%` on `:i32`/`:i64` check overflow and follow Ruby's floor division and divisor-sign modulo semantics (opt into Rust's truncating arithmetic explicitly with `Rust::Int32(a) / b`).

## Valid declarations

| Declaration | Scope | Purpose |
|---|---|---|
| `application "name", version: "..." do ... end` / `server "name", version: "..."` | Root file | Names the emitted crate (`application` wraps a tree root; `server` is the flat-file header). |
| `set :key, value` | Top level | Service settings: `:port`, `:bind`, `:views`, `:layout`, `:workspace`, `:rust` (`:none`), `:log`, `:profile`, `:trust_forwarded_for`, `:listener`, etc. |
| `database :sqlite, ...` / `database :mysql, ...` | Top level | Configures SQLite (`path:`, `env:`) or MySQL 8.4 (`url:`, `env:`, `pool:`). |
| `schema "db/schema.rb"` / `migrations "db/migrate"` | Top level | Statically parses a Rails `db/schema.rb` (autoloaded in trees) and/or applies ordered `*.sql` migrations at startup. |
| `model ["Name"], table: :t do ... end` | Top level / file | Declares associations (`has_many`, `has_one`, `belongs_to`), `scope`, `enum`, `has_secure_password`, `has_one_attached`, `expr`, callbacks, `query`/`execute`, and shared `def`s. |
| `controller ["Name"] do ... end` | Top level / file | Groups routes, `before_action`, `skip_before_action`, `rescue_from`, `params`, `view_local`/`page_locals`/`layout_locals`, and controller-scoped `def`s. |
| `application_controller do ... end` | `app/controllers/application_controller.rbst` | App-wide controller defaults (`include`, `before_action`, `use_layer`, `not_found`, `error`) loaded before all other controllers. |
| `concern :Name do ... end` / `include :Name` | Top level / `model` | Reusable model concern (`expr`s) or app-wide controller concern (`before_action`, `def`, `rescue_from`, view locals). |
| `params :Name do field ... end` | Top level / `controller` | Typed allowlist of path, query, JSON body, or form fields (with validation constraints). |
| `record :Name do field ... end` | Top level / `model` | Typed row struct returned by `query`, with optional record `def` methods. |
| `query` / `execute` | Top level / `model` | Typed SQL statements (raw SQL with `:name` placeholders or relation blocks) checked against the schema. |
| `helper :name, args: [...], returns: ... do ... end` | Top level / `controller` / `model` | Standalone typed function compiled to Rust (supports `kw:` keyword parameters; recursion refused). |
| `resources` / `resource` / `namespace` / `scope` / `get`..`head` | Top level / `controller` / `config/routes.rbst` | Declarative Rails-style routing and path helpers (see [Namespaces](namespaces.md)). |
| `before_action` / `rescue_from` | Top level / `controller` / `concern` | Request guards, filter-provided locals (`provides:`), and typed error-to-response handlers. |
| `use_layer :name, ...` | Top level / `application_controller` | Built-in middleware: `:compression`, `:cors`, `:timeout`, `:trace`, `:rate_limit`, `:fetch_metadata`, `:csrf`, `:method_override`, `:private_cache`, `:format_extension`, `:front`. |
| `cable "/cable", ... do channel ... end` | Top level | Action Cable WebSocket endpoint, channels, subscriptions, and broadcasts ([Cable](cable.md)). |
| `law "name", over: :Params do ... end` | Top level / `controller` / `model` | Property-based test compiled to `proptest` and run by `axum_dsl test` ([Laws](laws.md)). |
| `use_bindings :name` / `rust_*` / `cmd_fn` / `script_fn` | Top level | Typed Rust escape hatches and subprocess bindings (forbidden when `set :rust, :none` is set; [Bindings](bindings.md)). |

## Valid body Ruby

### Types

- **Scalars:** `:string`, `:i32`, `:i64`, `:f64`, `:bool` (plus `:time` on record fields and `:upload` on form/multipart params).
- **Collections:** `list(:string)`, `list(:i64)`, `list(:f64)`, `list(:Record)` (in helpers: `:string_list`, `:i64_list`, `:f64_list`), and read-only typed `map(:string)` / `map(:i64)` / etc.
- **Nil-ables (`?`):** `:string?`, `:i64?`, `:Note?`, etc. Consumed safely via `|| default`, `|| raise("msg")`, safe navigation `&.`, `.to_s`, or `.nil?` flow narrowing (`if x.nil? ... else ... end`, `return head :not_found if x.nil?`, and `if x.nil? || cond`).

### Control flow, locals, and blocks

- **Locals:** single-assignment `name = expr` (snake_case, non-Rust keyword; no reassignment).
- **Branching:** `if`/`elsif`/`else`, `unless`, ternary `cond ? a : b`, `case`/`when` (string, integer, and regex literal arms), and guard clauses (`return ... if cond`, `raise ... unless cond`).
- **List & range iteration:** `.map`, `.select`, `.reject`, `.each`, `.any?`, `.all?`, `.find`, `.count`, `.partition`, `.sort`, `.uniq`, `.reverse`, `.first`, `.last`, `.join`, `.tally`, `.sum`/`.min`/`.max` (numeric lists), `n.times`, `a.upto(b)`/`a.downto(b)`, and ranges `(a..b)`.
- **String & numeric shims:** Ruby-accurate `upcase`, `downcase`, `strip` (Ruby whitespace + NUL; opt into Rust `str` semantics with `Rust::Str(s)`), `capitalize`, `split`, `partition`, `chars`, `lines`, `tr`, `delete`, `squeeze`, `index`, `start_with?`, `end_with?`, `include?`, `match?`, `=~`, `gsub`, `sub`, `to_i`, `Integer(s, 10)`, and slicing `s[start, len]`.
- **Typed `rescue`:** `begin ... rescue Kind[, Kind] [=> e] ... end` catches the Rails framework error kinds that the block can actually raise:
  - `ActiveRecord::RecordNotFound`
  - `ActiveRecord::RecordNotUnique`
  - `ActiveSupport::MessageVerifier::InvalidSignature`
  - `KeyError`
  - `RuntimeError`
  - `StandardError` (or bare `rescue`, matching the framework kinds above — never swallowing internal database or arithmetic errors, which stay 500s).

### `def` vs `helper` vs `expr`

| Construct | Where declared | How it compiles & what it can see |
|---|---|---|
| `def name(...)` in `controller` | Inside a `controller` | Inlined at each call site inside that controller; can read `params`, `current`, queries, settings, and prior `provides:` filter locals; `return` halts the request. |
| `def name(...)` in `model` / `concern` | Inside a `model` or `concern` | Shared across routes (inlined at call sites); cannot access controller-private defs. |
| `helper :name, args: [...], returns: ...` | Top level, `controller`, or `model` | Standalone typed Rust function (`fn` or `Result`-returning `fn`); takes explicit typed args/keywords; cannot read `setting(:x)` or recurse. |
| `expr :name, ...` | Inside a `model` or model `concern` | Reusable typed SQL expression fragment lowered into `query` relations (see [Database](database.md)). |

## What is intentionally refused, and why

| Refused Ruby | Why it is refused | Use instead |
|---|---|---|
| `class`, `module`, class inheritance | Whole-program closed DSL with no Ruby object model at runtime. | `model`, `controller`, `concern` + `include`, and `inherits_from:` for STI. |
| `require`, `require_relative` | No runtime Ruby loader; files are resolved statically at compile time. | Autoloaded `config/application.rbst` tree, `use_dsl`, or `use_bindings`. |
| `eval`, `send`, `method_missing`, metaprogramming | Every call must resolve to a statically typed Rust expression. | Explicit declarations, `helper`, `def`, or `concern`. |
| `while`, `for` loops | Unstructured loops are omitted to keep bodies concise and predictable. | `.each`, `.map`, `.select`, `n.times`, `a.upto(b)`, ranges. |
| `def` inside route/filter/helper bodies; Sinatra `helpers do ... end` | A route body compiles to a single Rust handler function. | Controller `def` or top-level typed `helper`. |
| Arbitrary open hashes, dynamic objects, local reassignment | Every value has a static Rust type (`struct`, scalar, `Vec`, `HashMap<String, V>`). | `params`, `record`, typed `map(...)`, `json_object(...)`, or fresh `name = ...` locals. |
| Regex lookaround, backreferences, `\h`, `\Z`, possessive quantifiers | Compiled to Rust's linear-time `regex` crate (no backtracking ReDoS or engine mismatch). | Linear-time regex patterns compatible with Rust `regex`. |
| Regex literals outside `gsub`, `sub`, `match?`, `=~`, `when` | Regexes are compiled into static `LazyLock<Regex>` sites, not runtime values. | Pass regex literals directly to those five forms. |
| `after` filters | Axum has no post-handler response filter hook matching Sinatra's `after`. | `before_action` or `use_layer`. |
| `erb`, `haml` | Views are compiled into Rust buffers at build time with fixed HTML escaping. | Static `.html` views rendered with `render :name, locals: {...}` ([Views](views.md)). |
| `rescue Exception`, `else`/`ensure`/`retry`, unreachable `rescue` | Prevents swallowing panics/system errors and guarantees every rescue arm is live. | `rescue` / `rescue_from` with the framework error kinds the region can raise. |
| `configure do ... end`, `development?`, `production?` | One compiled binary runs across environments without conditional compilation. | `setting :name, env: "..."`, `PORT`, `BIND`, `RUST_LOG`. |

## Inspecting what compiles

The compiler itself is the authority on every rule above:

```sh
# Print structured errors (with "did you mean" suggestions) and inferred Sorbet-style types
axum_dsl check config/application.rbst --format json --types

# Trace where any derived type comes from, or what a column change impacts
axum_dsl graph config/application.rbst --why field:RoomFlag.flag
axum_dsl graph config/application.rbst --impact column:rooms.id

# Run ~50 one-line body probes through the compiler to see the live accepted surface
make probe
```
