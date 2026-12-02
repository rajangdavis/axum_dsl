# Getting started with Ruby*-on-RRails (`axum_dsl`)

_See also: [Editor support](editor-support.md), [Ruby* language guide](ruby-star.md), [Namespaces](namespaces.md), [The command line](cli.md), [Database](database.md)._

`axum_dsl` (part of the [`r2r`](https://github.com/rajangdavis/r2r-core) Ruby*-to-Rust compiler family) compiles a strict, Rails-shaped Ruby subset (Ruby*, written in `*.rbst` files) whole-program into a standalone Rust/Axum 0.8 HTTP service. Ruby runs only at compile time: the deployed artifact is a single native binary with **zero Ruby runtime in production**.

> **Why Ruby* over Axum?** Projects like [Nails](https://github.com/wesleygrimes/nails) ("Rails conventions, in Rust" — synchronous Rust models and controllers over Axum, Tokio, and MiniJinja) showed how clean Rails ergonomics can feel on top of Axum and inspired the Ruby*-on-RRails direction built on top of `axum_dsl`. `axum_dsl` takes the complementary whole-program compiler path: you author Rails-shaped `.rbst` files and `db/schema.rb`, and the compiler generates the `--locked` Axum/Tokio/SQLx crate for you.

## Requirements

- **Ruby 4.0.7** (pinned in `.tool-versions`) with the `prism` parser gem (`bundle install`).
- **Rust toolchain** (`rustc` and `cargo`) to compile the generated crate.
- **Optional — release & supply-chain auditing:**
  - `cargo-auditable` (`cargo install cargo-auditable --locked`) — required by `--release` builds so the binary embeds its dependency list for `cargo audit bin BINARY`.
  - `cargo-audit` — runs RustSec advisory checks (`make audit`).
  - `cargo-deny` — enforces license, ban, and crates.io-only source policies (`make deny`).
- **Optional — Sorbet (`srb tc`):** static type checking of `# typed: true` DSL files against `rbi/dsl.rbi` and generated helper RBIs (`axum_dsl rbi`).

## Installation

### 1. Build and install the gems in dependency order

`axum_dsl` depends on `r2r-core` and `r2r-laws`. Build and install them in order from the repository root:

```sh
(cd r2r-core && gem build r2r-core.gemspec && gem install --no-document r2r-core-0.1.0.gem)
(cd r2r-laws && gem build r2r-laws.gemspec && gem install --no-document r2r-laws-0.1.0.gem)
(cd axum_dsl && gem build axum_dsl.gemspec && gem install --no-document axum_dsl-0.1.0.gem)

axum_dsl --version
r2r dialects .
```

To test gem packaging without modifying your global Ruby environment, run `make gem-test` inside `axum_dsl/` (installs into a throwaway `GEM_HOME`).

### 2. Multi-dialect `r2r` discovery and installation

The `r2r` CLI discovers which dialects a workspace needs and manages local dialect installs in `R2R_DIALECT_HOME`:

```sh
r2r dialects [DIR]                      # scan *.rbst files in DIR and report loaded/missing dialects
r2r install axum_dsl --path ./axum_dsl  # register a local dialect checkout into R2R_DIALECT_HOME
r2r lsp                                 # unified stdio LSP routing .rbst files to their dialect
axum_dsl build config/application.rbst  # compile a Rails-shaped axum_dsl app to Rust
```

If you work with AI coding agents, `axum_dsl skill` writes a version-matched `axum-dsl/SKILL.md` folder generated directly from the compiler's own tables.

## The vetted `--locked` supply-chain model

Every `axum_dsl` version ships a single audited lockfile at `lib/axum_dsl/vetted/Cargo.lock` covering every crate and feature the emitter can declare (`axum`, `tokio`, `serde_json`, `tower-http`, `rusqlite` / `sqlx`, `tracing`, `ammonia`, `proptest`, and so on).

- `build`, `run`, `dev`, and `test` copy `vetted/Cargo.lock` into the generated crate, prune unused packages with `cargo metadata`, and invoke `cargo --locked`.
- Add `set :rust, :none` to your application file to **forbid all custom Rust escape hatches** (`rust_crate`, `rust_item`, `rust_fn`, `rust_file`, `use_bindings`), guaranteeing the service builds strictly from compiler-owned, pinned dependencies.
- Run `make audit` (RustSec advisories) and `make deny` (permissive licenses + crates.io only, via `deny.toml`) to verify the vetted lockfile.
- Use `--release` to compile via `cargo auditable` so deployed binaries can be audited later with `cargo audit bin BINARY`.

## Quick start: Rails-shaped application tree

For real services, root the app at `config/application.rbst`. The compiler automatically loads `db/schema.rb`, `app/models/**/*.rbst`, `app/controllers/**/*.rbst`, `config/routes.rbst`, and compiles referenced `app/views/**/*.html` templates directly into Rust — no `require` or `use_dsl` lines needed (see [Namespaces](namespaces.md)).

```text
my_notes/
├── config/
│   ├── application.rbst
│   └── routes.rbst
├── db/
│   └── schema.rb
└── app/
    ├── models/
    │   └── note.rbst
    ├── controllers/
    │   └── notes_controller.rbst
    └── views/
        └── notes/
            └── index.html
```

**`config/application.rbst`**

```ruby
application "my_notes", version: "0.1.0" do
  set :port, 8080
  set :workspace, true   # modular Cargo workspace for sub-second incremental rebuilds
  set :rust, :none       # stay 100% inside the vetted --locked crate set

  database :sqlite, path: "notes.sqlite3", env: "DATABASE_PATH"
end
```

**`db/schema.rb`** (standard Rails schema, statically parsed with Prism)

```ruby
ActiveRecord::Schema[8.0].define(version: 2026_01_01_000001) do
  create_table "notes", force: :cascade do |t|
    t.string "body", null: false
  end
end
```

**`app/models/note.rbst`**

```ruby
model table: :notes do
  query :recent_notes do
    order(id: :desc).limit(20)
  end

  execute :create_note, args: { body: :string } do
    insert!(body: :body)
  end
end
```

**`config/routes.rbst`**

```ruby
fragment do
  resources :notes, only: %i[index create]
end
```

**`app/controllers/notes_controller.rbst`**

```ruby
controller do
  def index
    render :"notes/index", locals: { notes: recent_notes }
  end

  def create
    note_params = params.expect(note: [:body])
    body = note_params[:body].to_s.strip
    return head :unprocessable_entity if body.empty?

    create_note(body: body)
    redirect_to(notes_path, status: 303)
  end
end
```

**`app/views/notes/index.html`**

```html
<h1>Notes</h1>
<ul>
{% for note in notes %}
  <li>{{ note.body }}</li>
{% endfor %}
</ul>
```

### Check, build, and iterate with `--workspace`

```sh
axum_dsl check config/application.rbst                   # type-check only (no Rust build)
axum_dsl schema-check config/application.rbst            # verify schema & SQL against in-memory SQLite
axum_dsl build config/application.rbst --workspace       # emit modular Cargo workspace and compile
axum_dsl dev config/application.rbst --workspace         # watch inputs, rebuild incrementally, and restart
```

With `set :workspace, true` (or `--workspace` on the CLI), `axum_dsl` splits generated Rust into an acyclic workspace — `crates/runtime`, `crates/db` (when a database is declared), and `crates/app` — keeping the same `--locked` pinning and binary path (`target/{debug,release}/<name>`). Route and controller edits leave `crates/runtime` and `crates/db` untouched, giving sub-second incremental Cargo rebuilds.

## Quick start: single-file Sinatra-style service

For small tools or APIs, a single `.rbst` file needs no directory tree:

```ruby
# hello.rbst
server "hello", version: "0.1.0"
set :port, 8080

params :GreetParams do
  field :name, :string, in: :query, default: "world"
end

get "/", params: :GreetParams, description: "Say hello" do
  text("Hello, #{params[:name]}!")
end
```

```sh
axum_dsl check hello.rbst
axum_dsl run hello.rbst
```

## Next steps

- **[Editor support](editor-support.md)** — set up `r2r lsp` in Neovim, VS Code, Zed, or `raj_gpui`, plus Sorbet RBIs.
- **[Ruby* language guide](ruby-star.md)** — exact valid declarations, body Ruby, and what the compiler intentionally refuses.
- **[Namespaces](namespaces.md)** — how autoloaded whole-program trees and `namespace`/`scope` routing work together.
- **[The command line](cli.md)** — every `axum_dsl` and `r2r` subcommand (`check`, `graph`, `emit-diff`, `console`, `test`).
- **[Database](database.md)** — SQLite and MySQL 8.4, `db/schema.rb`, relations, models, and migrations.
