# Namespaces in Ruby*-on-RRails

_See also: [Getting started](getting-started.md), [Ruby* language guide](ruby-star.md), [Controllers](controllers.md), [The DSL](dsl.md), [Editor support](editor-support.md)._

Coming from Rails, "namespace" refers to **two distinct ideas** in `axum_dsl`:

1. **The whole-program `.rbst` file & autoload namespace** — how files across a project compose into one closed application with no `class`, `module`, or `require`.
2. **Routing, controller, and model namespaces** — how `namespace`, `scope`, and `::` names organize URLs, path helpers, controllers, and models.

---

## 1. Whole-program `.rbst` file & autoload namespace

Ruby* has no `class`, `module`, or `require` blocks. `axum_dsl` reads the entire project as one closed program so it can type-check every route, query, concern, and view together and emit a single Rust crate or workspace.

### Autoloading in a tree rooted at `config/application.rbst`

When you build `config/application.rbst`, the app root is the directory above `config/` (just like `Rails.root`). After reading `config/application.rbst`'s own declarations, the compiler autoloads in deterministic order:

1. `app/models/**/*.rbst` (including `app/models/concerns/`), sorted by path.
2. `app/controllers/application_controller.rbst` **first**, then `app/controllers/**/*.rbst` (including `app/controllers/concerns/`), sorted by path.
3. `config/routes.rbst` (when present).
4. `db/schema.rb` (standard Rails schema, statically parsed with Prism) **or** `db/schema.rbst` — never both (having both files is a compile error).
5. `app/views/**/*.html` — read on demand whenever a `render :name` references a view.

### Path-to-name inference

Files with unnamed `controller do` or `model do` derive their `::`-qualified name from their relative path:

- **Controllers (`app/controllers/`):** path segments are camelized, joined with `::`, and a trailing `_controller` is stripped:
  - `app/controllers/rooms_controller.rbst` -> `Rooms`
  - `app/controllers/admin/posts_controller.rbst` -> `Admin::Posts`
  - `app/controllers/accounts/bots_controller.rbst` -> `Accounts::Bots`
- **Models (`app/models/`):** path segments are camelized and joined with `::`:
  - `app/models/room.rbst` -> `Room`
  - `app/models/account/bot.rbst` -> `Account::Bot`

Explicit names (`controller "Admin::Posts" do`, `model "Account::Bot", table: :users do`) also work anywhere.

### `use_dsl` vs autoload vs `fragment`

- **In an autoloaded tree (`config/application.rbst`):** writing `use_dsl` for a file already inside an autoloaded folder (`app/models/**`, `app/controllers/**`, `config/routes.rbst`, `db/schema.rbst`) is **refused** (`... is autoloaded in a tree; drop this use_dsl`). You may still use `use_dsl` for extra non-autoloaded files inside the app root.
- **In flat or split apps (not rooted at `config/application.rbst`):** nothing is autoloaded. The root file explicitly includes sub-files with `use_dsl "relative/part.rbst"`. Each included file holds a single top-level call: `fragment do` (or `fragment dsl: :web do` for explicit dialect tagging), `model do`, `controller do`, or `concern :Name do`.

### How `r2r lsp` dispatches files

Every `.rbst` file carries one top-level keyword (`application`, `model`, `controller`, `concern`, `application_controller`, or `fragment dsl: :web`; legacy flat files use `server` and attach directly to `axum_dsl lsp`). `r2r lsp` reads that top-level keyword to forward the buffer to `axum_dsl lsp`, which then locates the app root (`use_dsl` root first, else walking up to `config/application.rbst`) so whole-program diagnostics, hover, go-to-definition, and references work seamlessly across files.

---

## 2. Routing, controller & model namespaces

Inside `config/routes.rbst` (or at the top level), `namespace` and `scope` organize URL paths, path helper names, and controller `::` modules just as in Rails.

### `namespace`

`namespace :admin do ... end` is exact shorthand for:

```ruby
scope path: "admin", as: :admin, module: "admin" do
  ...
end
```

It prefixes all three axes at once:

1. **URL path (`path:`):** `/admin/...`
2. **Path/URL helpers (`as:`):** `admin_posts_path`, `admin_post_path(id)`, `edit_admin_post_path(id)`, and `*_url`
3. **Controller module (`module:`):** `Admin::Posts` (resolved to `app/controllers/admin/posts_controller.rbst`)

### Nested namespaces

Namespaces compose naturally:

```ruby
namespace :admin do
  namespace :billing do
    resources :invoices, only: %i[index show]
  end
end
```

This registers `GET /admin/billing/invoices` and `GET /admin/billing/invoices/:id`, generates `admin_billing_invoices_path` / `admin_billing_invoice_path(id)`, and dispatches to `Admin::Billing::Invoices` (`app/controllers/admin/billing/invoices_controller.rbst`).

### Partial `scope` (`path:`, `as:`, `module:` independently)

When you only want some of the three prefixes, use `scope` directly (`scope` requires at least `path:` or `module:`; `module:` is a lowercase slash-separated path such as `"accounts"` or `"rooms/opens"`):

```ruby
# Prefix URL and helper name, keep top-level controller name (Users)
scope path: "account", as: :account do
  resources :users, only: %i[edit update]
end

# Put controllers under Accounts:: without adding /accounts to the URL
scope module: "accounts" do
  resources :bots, model: :User, only: %i[index create destroy]
end
```

### Explicit `controller:` and `model:` overrides

- **`model:`:** when a resource name differs from its model/table name, pass `model:` so `:id` path parameter types still derive from the right table:
  ```ruby
  namespace :rooms do
    resources :opens, model: :Room, only: %i[show edit update]
  end
  ```
  Here `GET /rooms/opens/:id` dispatches to `Rooms::Opens` while deriving `:id` from `Room`'s table (`rooms.id`).
- **`controller:`:** explicit routes inside a `module:` or `namespace` block have their `controller:` automatically prefixed (`get "/health", controller: "Ops", action: :show` inside `namespace :admin` routes `GET /admin/health` to `Admin::Ops#show`).

---

## Quick reference: tree to route/helper/controller mapping

```text
app/
├── models/
│   ├── post.rbst                              -> model "Post"
│   ├── room.rbst                              -> model "Room"
│   └── account/bot.rbst                       -> model "Account::Bot"
└── controllers/
    ├── application_controller.rbst            -> application_controller (runs first)
    ├── posts_controller.rbst                  -> controller "Posts"
    ├── admin/
    │   ├── posts_controller.rbst              -> controller "Admin::Posts"
    │   └── billing/
    │       └── invoices_controller.rbst       -> controller "Admin::Billing::Invoices"
    └── rooms/
        └── opens_controller.rbst              -> controller "Rooms::Opens"
```

| `config/routes.rbst` declaration | URL path | Path helper | Controller |
|---|---|---|---|
| `resources :posts, only: %i[index show]` | `/posts`, `/posts/:id` | `posts_path`, `post_path(id)` | `Posts` |
| `namespace :admin do resources :posts end` | `/admin/posts`, `/admin/posts/:id` | `admin_posts_path`, `admin_post_path(id)` | `Admin::Posts` |
| `namespace :admin do namespace :billing do resources :invoices end end` | `/admin/billing/invoices/:id` | `admin_billing_invoice_path(id)` | `Admin::Billing::Invoices` |
| `scope path: "account", as: :account do resources :posts end` | `/account/posts/:id` | `account_post_path(id)` | `Posts` |
| `scope module: "admin" do resources :posts end` | `/posts/:id` | `post_path(id)` | `Admin::Posts` |
| `namespace :rooms do resources :opens, model: :Room end` | `/rooms/opens/:id` | `rooms_open_path(id)` | `Rooms::Opens` (`:id` from `Room`) |
