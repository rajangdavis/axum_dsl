# frozen_string_literal: true

module AxumDsl
  # Short documentation for every DSL call, keyword, body helper, and error kind.
  # Shared by the generated skill and the LSP server's hover and completion items.
  module Docs
    # Route verbs share keyword docs under `:route`; each still has its own CALLS entry.
    ROUTE_VERBS = %i[get post put patch delete options head].freeze

    # call name => short description
    CALLS = {
      server: "Names the generated crate and pins its version at the top level (no block).",
      set: "Configures app settings (`:port`, `:bind`, `:listener`, `:log`, `:trust_forwarded_for`, `:name`, `:version`, `:public_folder`, `:views`, `:layout`, `:rust`, `:dev_mail_inbox`).",
      static: "Mounts a static directory at a path prefix using tower-http ServeDir and copies it into the crate. With `digest: true`, fingerprints filenames (Propshaft SHA-1) and rewrites CSS `url(...)`.",
      serve_file: "Serves one static file at a single route; copies the file into the generated crate.",
      cable: "Declares an Action Cable WebSocket endpoint (`actioncable-v1-json`) authenticated by `authenticate_with:`. Supports `broadcast`, `broadcast_to`, and `broadcast_turbo` (see docs/cable.md).",
      channel: "Declares an Action Cable channel (`channel \"HeartbeatChannel\"`). Configure `signed_stream:`, `room_param:`, or `member_of:`, and callbacks (`stream_from`, `stream_for`, `after_subscribe`, `on_unsubscribe`, `perform`).",
      stream_from: "Inside `channel`: returns the broadcast stream name to subscribe to (block args: user, `room_id`, `room`). Example: `stream_from { |user| \"user_\#{user.id}_reads\" }`.",
      stream_for: "Inside `channel`: subscribes to `<underscored_channel>:<gid_param>` returned by the block. Use `broadcast_to` in channel callbacks to publish to it.",
      after_subscribe: "Inside `channel`: runs once after a subscription is confirmed and joined. Takes the same block params as `stream_from`; may run queries and broadcasts (errors ignored).",
      on_unsubscribe: "Inside `channel`: runs on unsubscribe and when the socket closes for each active subscription. Block may take user and `room_id`, and call queries or broadcasts.",
      perform: "Inside `channel`: handles a client `message` command matching `{\"action\":\"<name>\"}` (e.g. `perform :start do |user| ... end`). Undeclared actions are dropped.",

      openapi: "Serves a compile-time OpenAPI 3.1 document at this GET path, generated from routes, params, descriptions, and constraints (see docs/openapi.md).",
      params: "Declares a typed struct of request `field`s. Attach it to a route with `params:` and read values via `params[:field]`.",
      field: "Declares a typed field (`:string`, `:i32`, `list(...)`, `map(...)`, etc.). Form fields accept `name:` for Rails wire keys; record lists accept `from: :query` for per-row sub-queries.",
      use_layer: "Wraps the router in middleware: tower-http (`:compression`, `:cors`, `:timeout`, `:trace`) or built-in (`:fetch_metadata`, `:csrf`, `:rate_limit`, `:private_cache`, `:rack_defaults`, `:front`, `:method_override`, `:format_extension`).",
      resources: "Declares RESTful routes at `/<name>` (`only:`, `except:`, `controller:`, `model:`, `params:`, `cache:`, `skip:`, `actions:`) plus path/URL helpers. Block accepts `collection`, `member`, and nested `resources`.",
      namespace: "Shorthand for `scope path: \"<name>\", as: :<name>, module: \"<name>\"`: prefixes route paths, helper names, and controller modules. Nestable.",
      scope: "Prefixes route paths (`path:`), helper names (`as:`), and controller modules (`module:`) in its block. Inside `model`, declares a named relation scope lambda saved for queries.",
      resource: "Declares a singular RESTful resource at `/<name>` (no index or `:id`; `update` handles PATCH and PUT). Supports `only:`, `except:`, `controller:`, `params:`, `description:`, `cache:`, `skip:`.",
      collection: "Inside `resources`: adds extra routes on the collection (e.g. `collection do delete :clear end` -> `DELETE /searches/clear`), with `params:`, `description:`, `skip:`, `cache:`, `action:`.",
      member: "Inside `resources`: adds extra routes on a single record (e.g. `member do get :preview end` -> `GET /rooms/:id/preview`), deriving `:id` and path helpers automatically.",
      get: "Handles GET requests; the block's last expression is the response (plain text unless a response helper is used).",
      post: "Handles POST requests; reads JSON body, form, query string, or path parameters via `params:`.",
      put: "Handles PUT requests; reads JSON body, form, query string, or path parameters via `params:`.",
      patch: "Handles PATCH requests; reads JSON body, form, query string, or path parameters via `params:`.",
      delete: "Handles DELETE requests.",
      options: "Handles OPTIONS requests.",
      head: "Handles HEAD requests.",
      before_action: "Declares a filter run before routes. Name it so routes can skip it via `skip:`. In a controller, supports `only:`, `except:`, `provides:` (exposes return value as a local), and `if:`/`unless:`.",
      not_found: "Defines the response returned when no route matches the request.",
      error: "Defines the response returned when a route body raises an error; the raised string is passed as the message.",
      helper: "Declares a typed reusable function callable from route bodies and other helpers. Requires explicit `args:` and `returns:` types.",
      controller: "Groups routes, `before` filters, and inlined `def` methods (`return` responds immediately). Under `controllers/`, the name defaults to the file path. No SQL allowed; put queries in `model`.",
      concern: "Shares reusable `expr` definitions across models (via `include`), or shared controller declarations (`before`, `def`, `helper`, `layout_locals`, `not_found`) included at top level.",
      include: "Inside `model`: imports a model concern's `expr`s (validating referenced columns exist on the table). At top level: includes a controller concern's filters, defs, and helpers in order.",
      application: "Top-level root block in `config/application.rbst` (`application \"myapp\", version: \"0.1.0\" do ... end`). Names the crate and encloses app declarations.",
      application_controller: "Top-level block in `app/controllers/application_controller.rbst` for shared `include`, `before_action`, `use_layer`, `not_found`, and `error`. Loaded before all controllers; skip filters with `skip_before_action`.",
      skip_before_action: "Inside `controller`: skips a named base `before_action` for all actions, or those matching `only:` or `except:` (not both). Refuses unknown filter or action names.",
      model: "Declares a model's records, queries, associations, scopes, callbacks, and STI (`inherits_from:`). Set `table:` for associations/scopes; provides `Model.find`, `find_by`, and `find_by!`.",
      flash: "Declares cookie-backed flash messages (`flash cookie: \"_app_session\", notice: {...}, alert: {...}`). Set via `redirect_to(path, notice: :key)` and consume once with `take_flash`.",
      default_locale: "Sets the fallback locale (e.g. `default_locale :en`) when the `locale` query parameter is absent or unknown. Locales load from `config/locales/*.yml` when `t` is used.",
      private: "Readability marker inside a `controller`, matching Rails style (all controller `def`s are already private).",
      law: "Declares a property test run by `axum_dsl test` via seeded proptest. Generates inputs for `forall:` within field constraints, or runs once without `forall:`.",
      setting: "Declares a configuration value loaded from an environment variable at startup; read in bodies with `setting(:name)`.",
      cookies: "Configures signed cookies using a secret `setting` (`cookies secret: :secret_key`) and wire format (`:hmac`, `:rails`, or `:rails7`). Read with `cookie(:name)`; write with `set_cookie`/`delete_cookie`.",
      sanitizer: "Declares a named HTML allowlist (`tags:`, `attributes:`, `link_rel:`, `autolink_target:`, `attachments:`, `sounds:`) used by `{{ body|sanitize :name }}`. Refuses script-capable tags and attributes.",
      view_local: "Declares a lazy named value readable in views without passing `locals:`. Evaluated once per render only if referenced; lookup order is `locals:`, route local, then `view_local`.",
      page_locals: "Block of lazy `name = expr` bindings readable by page views (`page_locals do title = \"MyApp\" end`). Controller blocks override top-level ones; layout values belong in `layout_locals`.",
      layout_locals: "Block of lazy `name = expr` bindings readable by layouts (and pages). Controller blocks override top-level ones; only referenced entries are computed.",
      current: "Declares a memoized per-request value (`current :user, returns: :User? do ... end`), read via `current(:user)`. Use `required: :filter` to guarantee non-nil in routes that run that filter.",
      database: "Declares the app's database (`:sqlite` with `path:`/`env:`, or `:mysql` with `url:`/`env:`/`pool:`). Opened at startup with schema, migrations, and query verification.",
      migrations: "Specifies a folder of numbered `*.sql` migration files (relative to the DSL file) embedded into the binary and applied in filename order at startup.",
      schema: "Loads a Rails `db/schema.rb` file (relative to the app/DSL folder) via static Prism AST parsing to populate the table schema registry and generate idempotent startup DDL.",
      record: "Declares a typed query result row (`field` columns, `list(:Other), from: :query` sub-queries, and pure zero-arg `def` row methods). Readable like params and serializable via `json(...)`.",
      table: "Declares a database table schema (`field` columns with scalar or `:time` types; `id` is primary key and non-null) used by the model layer. Emits no Rust directly.",
      has_many: "Inside `model`: declares a one-to-many association (`table:`, `model:`, `foreign_key:`, `as:`, `through:`, `dependent:`). Validated at compile time (see docs/database.md).",
      has_one: "Inside `model`: declares a one-to-one association requiring `model:` or `table:`. Accepts an optional scope lambda `-> { where(col: val) }` for joins and `where_exists`.",
      belongs_to: "Inside `model`: declares a foreign-key association on this model's table (`model:` or `table:`, `foreign_key:`, optional `default:`). Disallows `dependent:`, `through:`, and `as:`.",
      before_create: "Inside `model`: sets default column values on `insert!`/`insert` via block or lambda (`{ self.token ||= Random.uuid }`). Supports literals, `Time.now`, `Random.uuid`, and `expr(:name)`.",
      after_create: "Inside `model`: runs a statement at the end of the `transaction` containing `insert!`. Binds args from the insert, `id`/`<model>_id`, or call keywords. Listed by notice N-CALLBACKS.",
      after_create_commit: "Inside `model`: alias of `after_create`; runs at the end of the single SQLite transaction containing `insert!`.",
      after_update_commit: "Inside `model`: runs a statement at the end of a `transaction` calling an `update` relation (not `update_all`/`touch_all`), binding args by name from the update.",
      after_destroy_commit: "Inside `model`: runs a statement at the end of a `transaction` calling a `destroy` relation (not `delete_all`), binding args by name from the destroy.",
      after_save_commit: "Inside `model`: combines `after_create_commit` and `after_update_commit`, running after every `insert!` and `update` on the model.",
      enum: "Inside `model`: maps symbol values to integer or string column values (`enum :role, %i[member admin]`). Generates scopes, predicates (`row.admin?`), `<col>_name` expr, and call-site symbol checks.",
      has_secure_password: "Inside `model`: enables bcrypt password hashing on `<attr>_digest` (cost 12, validates non-blank unless `validations: false`). With `lookup:`, generates `authenticate_<model>_by`.",
      has_one_attached: "Inside `model`: declares a single Active Storage attachment (e.g. `has_one_attached :avatar`). Derives `<name>_attachment`/`<name>_blob`, `attached(:name)`, and `attach`/`purge`.",
      expr: "Declares a named SQL expression (`type:`, `sql:`, optional `of:` table placeholder `{t}`, and `args:`) for use in relations via `expr(:name)`. Scoped to model, concern, or top level.",
      query: "Declares a read-only SQL query (`args:`, `returns:`, and `sql:` with `:name` binds, or a relation-chain block inside a `model` with `table:`). Returns `list(:Record)`, `:Record?`, or a scalar.",
      execute: "Declares a mutating SQL statement (`args:`, and `sql:` or a relation-chain block inside a `model`). Returns affected row count; `destroy` chains cascade `dependent:` inside a `transaction`.",
      use_bindings: "Loads `bindings/<name>.rb` next to the DSL file so bodies can call its typed functions as `Module.method`.",
      use_dsl: "Splices declarations from a relative fragment file (`.rbst`) into the current file.",
      fragment: "Top-level wrapper for files included via `use_dsl`, holding shared declarations (filters, helpers, defs, settings).",
      rust_crate: "Adds a Cargo dependency (`name`, `version`, optional `features:`, `default_features:`) to the generated crate for injected Rust.",
      rust_item: "Injects unchecked Rust source text into the generated crate and emits a compiler notice.",
      rust_fn: "Declares the signature of a Rust function from a `rust_file` (`from:`) or `rust_item`, callable in bodies via `rust(:name, ...)`.",
      rust_file: "Copies a local `.rs` file into the generated crate as a module (named by `as:`) for `rust_fn` calls.",
      file: "Declares a local file loaded on demand in bodies via `file_text(:name)` or `file_path(:name)`, with optional entry checks.",
      job: "Declares a background job (`job :SendDigest, args: { user_id: :i64 }, queue: :default, retries: 3 do |user_id| ... end`). Backed by `rrails_jobs` when `database` is declared, else in-memory.",
      mailer: "Declares a mailer (`mailer :WelcomeMailer, from: \"noreply@example.com\" do ... end`) containing `email` templates. Mounts fail-closed dev inbox `/rails/mails` and `/rails/mailers`.",
      email: "Inside `mailer`: declares one email template (`email :welcome, args: { to: :string } do |to| mail(to: to, subject: ..., text: ...) end`).",
      cmd_fn: "Declares a typed function that executes a subprocess directly (no shell) with fixed `argv:` and returns stdout as `:string`.",
      script_fn: "Declares a typed function that runs inline code via an interpreter (e.g. `ruby`, `python3`) and returns stdout as `:string`."
    }.freeze

    # [call name, keyword name] => short description. Route verbs share `:route` entries.
    KEYWORDS = {
      %i[server version] => "Crate semver version (e.g. `\"0.1.0\"`) written into the generated Cargo.toml.",

      %i[route params] => "Name of a declared `params` group providing the route's typed inputs; omitted if the route takes no params.",

      %i[static dir] => "Directory to serve, relative to the DSL file; copied into the generated crate.",
      %i[static digest] => "When true, serves files under Propshaft SHA-1 fingerprinted names (`app-<8 hex>.css`), rewrites CSS `url(...)`, and enables `{{ asset_path }}`.",
      %i[static version] => "Assets version string hashed into `digest: true` filenames (Rails `config.assets.version`); defaults to `\"1.0\"`.",
      %i[static max_age] => "Seconds for `Cache-Control: max-age=N, public` on successful responses lacking a `Cache-Control` header.",
      %i[use_layer enabled] => "On `:rate_limit` or `:front`: integer setting checked per request; `0` bypasses the layer.",
      %i[use_layer cache_mb] => "In-memory response cache size in MB for `:front` (default 64; `0` disables caching).",
      %i[serve_file skip] => "Named `before` filters skipped for this file's GET/HEAD routes (e.g. `[:authenticate]`). Refuses unknown filter names.",
      %i[serve_file max_age] => "Seconds for `Cache-Control: max-age=N, public` on successful responses lacking a `Cache-Control` header.",
      %i[serve_file from] => "File path to serve, relative to the DSL file; copied into the generated crate.",
      %i[cable authenticate_with] => "Nil-able `current` (e.g. `:user`) read during WebSocket upgrade; nil disconnects with `unauthorized`. Named `before` filters do not run.",
      %i[channel signed_stream] => "Required string setting holding `SECRET_KEY_BASE` used to verify Turbo `signed_stream_name` on subscribe; invalid tokens are rejected.",
      %i[channel room_param] => "Subscription identifier key holding a numeric room ID (e.g. `:room_id`); missing or invalid values are rejected.",
      %i[channel member_of] => "Query taking `id:` and `user_id:` (`:i64`) and returning `:Record?`; rejects subscription if no matching row is found.",
      %i[channel on_subscribe] => "Execute statement taking `room_id:` and `user_id:` (`:i64`), run once per confirmed subscription (requires `member_of:`). Result ignored.",
      %i[rust_crate features] => "Non-empty list of Cargo feature names to enable (e.g. `[\"ring\"]`).",
      %i[rust_crate default_features] => "When false, sets `default-features = false` in Cargo.toml; defaults to true.",
      %i[openapi title] => "OpenAPI document title; defaults to the server name.",
      %i[openapi version] => "OpenAPI API version string; defaults to the server version.",
      %i[use_layer origins] => "Allowed CORS origins (e.g. `[\"https://example.com\"]`); omitted makes CORS permissive.",
      %i[use_layer secs] => "Request timeout duration for `:timeout`, as a positive integer in seconds.",
      %i[use_layer forwarded] => "When true, `:trace` logs the first `X-Forwarded-For` IP (falling back to peer IP). Enable only behind a trusted proxy.",
      %i[use_layer security_headers] => "When true, `:rack_defaults` sets Rails 8 default security headers unless already present or marked `X-Rack-Defaults: live`.",
      %i[use_layer version] => "Setting name written as the `X-Version` response header by `:rack_defaults`.",
      %i[use_layer revision] => "Setting name written as the `X-Rev` response header by `:rack_defaults` (omitted when empty).",
      %i[use_layer etag] => "When true, `:rack_defaults` adds weak ETags to 200 HTML GET responses, returns 304 on `If-None-Match`, and sets default `Cache-Control`.",
      %i[use_layer vary_accept] => "When true, `:rack_defaults` adds `Vary: Accept` when format was negotiated from `Accept` (non-browser or XHR without `format` param/extension).",
      %i[use_layer preload] => "Asset paths from the `digest: true` mount (e.g. `[\"app.css\"]`) added as `Link: <url>; rel=preload; as=style; nopush` on full HTML pages.",
      %i[use_layer refresh_cookies] => "Cookie names `:rack_defaults` re-emits (20-year, HttpOnly, SameSite=Lax) when present on the request and not set by the response.",
      %i[use_layer session_cookie] => "Name of the plain HttpOnly SameSite=Lax session cookie `:rack_defaults` ensures on responses (reusing request token or generating one).",
      %i[use_layer except] => "Public `static` mount path prefixes exempt from `:private_cache` or `:rack_defaults`. Only static paths are allowed.",
      %i[route description] => "Route summary/description exported into OpenAPI 3.1 when `openapi` is declared.",
      %i[route skip] => "Named `before` filters bypassed by this route (e.g. `[:authenticate]`). Refuses unknown filter names.",
      %i[set turbo_frame_layout] => "Layout name used for requests carrying a `Turbo-Frame` header (e.g. `set :turbo_frame_layout, :frame`).",
      %i[set merge_query_params] => "When true, fills missing `in: :form` fields from query string parameters (form body takes precedence).",
      %i[set profile] => "When true, logs per-phase JSON timing spans (request, route, db, view, cable) to stdout on completion (see docs/cli.md).",
      %i[set workspace] => "When true, emits a multi-crate Cargo workspace (crates/runtime, crates/db, crates/app) for faster incremental rebuilds.",
      %i[route also] => "On `patch`/`put`: additional HTTP update verb handled by the same route body (e.g. `also: [:put]`).",
      %i[route cache] => "On `get`: `cache: :private` caches 200 responses (<= 1 MiB, per request headers) in memory until next DB commit or 15s. Requires SQLite; not `use_layer :private_cache`.",

      %i[field in] => "Request source for the field: `:path`, `:query`, `:body`, or `:form` (multipart when group has `:upload`). Defaults to `:body` for POST/PUT/PATCH, `:query` otherwise.",
      %i[field description] => "Field description exported to OpenAPI schemas when `openapi` is declared.",
      %i[field optional] => "When true, the field may be omitted and is nil-able in route bodies; cannot be combined with `default:`.",
      %i[field default] => "Fallback literal value when the caller omits the field (e.g. `[]` or `[\"a\"]` for lists).",
      %i[field min] => "Inclusive lower bound for `:i32`, `:i64`, or `:f64` fields.",
      %i[field max] => "Inclusive upper bound for `:i32`, `:i64`, or `:f64` fields (must be >= `min:`).",
      %i[field exclusive_min] => "Strict lower bound (value must be > limit) for `:i32`, `:i64`, or `:f64` fields.",
      %i[field exclusive_max] => "Strict upper bound (value must be < limit) for `:i32`, `:i64`, or `:f64` fields.",
      %i[field multiple_of] => "Positive divisor that `:i32` or `:i64` values must be a multiple of.",
      %i[field min_length] => "Minimum character length enforced on `:string` fields.",
      %i[field max_length] => "Maximum character length enforced on `:string` fields (must be >= `min_length:`).",
      %i[field pattern] => "Ruby regex enforced on `:string` fields (translated to the Rust `regex` crate).",
      %i[field enum] => "Non-empty list of distinct string literals accepted by a `:string` field.",
      %i[field format] => "OpenAPI JSON Schema format hint for `:string` (e.g. `:email`, `:uri`); advisory only, not enforced.",
      %i[field min_items] => "Minimum element count enforced on list fields.",
      %i[field from] => "On a `record` list field: query returning `list(:Other)`, executed per row with matching row columns as arguments.",
      %i[field only_if] => "On a `record` list field: non-optional `:bool` column on the same record; runs `from:` only when true (else empty list).",
      %i[field max_items] => "Maximum element count enforced on list fields (must be >= `min_items:`).",

      %i[helper args] => "Positional argument types in order (e.g. `[:string, :i64?]`); trailing `?` marks nil-able.",
      %i[helper kw] => "Keyword parameters as `{ name: [type, required] }`, passed by name after positional args.",
      %i[helper returns] => "Return type symbol; trailing `?` (e.g. `:string?`) marks a nil-able return value.",
      %i[helper async] => "Unsupported: async is inferred from the body, so `async: true` is refused.",

      %i[setting env] => "Environment variable name read at startup; missing or empty required settings abort startup.",
      %i[setting description] => "Help text shown in startup errors when the required setting is missing.",
      %i[setting default] => "Fallback literal used when the environment variable is unset (makes the setting optional).",
      %i[setting optional] => "When true, allows the environment variable to be unset; `setting(:name)` becomes nil-able.",
      %i[setting secret] => "When true, restricts the value to bindings and `rust_fn` calls (cannot be logged or returned).",
      %i[setting type] => "Parsed startup type (`:i64`, `:f64`, or `:bool`; defaults to string). Invalid values abort startup.",

      %i[sanitizer tags] => "Allowed HTML tag names (e.g. `%w[p a strong]`); unlisted tags are unwrapped. Script/embed tags are refused.",
      %i[sanitizer attributes] => "Allowed HTML attribute names across all permitted tags (e.g. `%w[href src class]`). Event handlers, `style`, `srcdoc`, and `formaction` are refused.",
      %i[sanitizer link_rel] => "When false, disables adding `rel=\"noopener noreferrer\"` to links (defaults to true).",
      %i[sanitizer autolink_target] => "Auto-links bare URLs and emails after sanitizing with this `target` attribute (e.g. `\"_blank\"`).",
      %i[sanitizer attachments] => "Maps `<action-text-attachment>` content types (`application/vnd.actiontext.opengraph-embed`, `application/vnd.campfire.mention`) to view partials for `|sanitize` and `|editable`.",
      %i[sanitizer sounds] => "Maps `/play NAME` tokens to text (`\"bell\" => \"🔔\"`) or `[path, width, height]` image specs under the digest mount, with `NAME.mp3` audio.",
      %i[sanitizer sound_partials] => "View partials rendering `sounds:` (`{ text: :sound_with_text, image: :sound_with_image }`).",
      %i[cookies secret] => "Required string `setting` used to sign cookies (must be >= 32 bytes at startup or server exits with status 2).",
      %i[cookies format] => "Default signed-cookie wire format: `:hmac` (HMAC-SHA256), `:rails` (Marshal MessageVerifier), or `:rails7` (JSON). Overridable per call.",
      %i[current returns] => "Return type: `:Record?`, `:Record` (with `missing:`), `list(:Record)`, or a scalar type (`?` for nil-able).",
      %i[current required] => "Named `before` filter that guarantees this nil-able `current` is non-nil; routes skipping the filter cannot read it.",
      %i[current missing] => "Error message raised when a non-nil `returns: :Record` current yields nothing (incompatible with `required:`).",
      %i[current reader] => "Bare helper alias for this current (e.g. `reader: :current_user`), following the same `required:` rules. Must be unique.",
      %i[flash cookie] => "Plain session cookie carrying flash keys as a `.<key>` suffix (e.g. `\"_app_session\"`).",
      %i[flash notice] => "Map of notice keys to display text (e.g. `{ notice_saved: \"✓\" }`), triggered via `redirect_to(path, notice: :key)`.",
      %i[flash alert] => "Map of alert keys to display text (e.g. `{ not_found: \"Not found\" }`), setting `take_flash.alert = true`.",

      %i[database path] => "SQLite file path relative to the server working directory (used as fallback when `env:` is unset).",
      %i[database env] => "Environment variable overriding `path:` when set and non-empty.",
      %i[query args] => "Query parameter types (`{ limit: :i64 }`); must match every `:name` placeholder in the SQL.",
      %i[query returns] => "Return shape: `list(:Record)`, `:Record?`, or a scalar (`?` for nil-able). Relation blocks auto-derive undeclared record types from selected columns.",
      %i[query sql] => "Raw SQL text using `:name` placeholders (not `?`, `$name`, or `@name`). Omit to write a relation-chain block inside a `model`.",
      %i[execute args] => "Statement parameter types (`{ id: :i64 }`); must match every `:name` placeholder in the SQL.",
      %i[execute sql] => "Raw SQL text using `:name` placeholders. Omit to write a relation-chain block inside a `model`.",
      %i[model table] => "Declared `table` owned by the model (snake_case symbol); required when declaring associations or scopes.",
      %i[has_many through] => "Intermediate association name (e.g. `has_many :users, through: :memberships`). Disallows `table:`, `model:`, `foreign_key:`, and `dependent:`.",
      %i[has_many dependent] => "Cascade action when destroying the parent: `:destroy` (cascades child dependents) or `:delete_all` (single DELETE).",
      %i[has_many table] => "Target table name when it differs from the association name and `model:` is omitted.",
      %i[has_many model] => "Target model (`:User` or `\"Ns::Model\"`); supplies the target table unless `table:` is set.",
      %i[has_many foreign_key] => "Foreign-key column on the target table; defaults to `<model>_id`.",
      %i[has_many as] => "Polymorphic interface name; targets `<as>_type` and `<as>_id` columns on the target table.",
      %i[has_one through] => "Intermediate association name, as in `has_many through:`.",
      %i[has_one dependent] => "Cascade action on destroy (`:destroy` or `:delete_all`), as in `has_many dependent:`.",
      %i[has_one table] => "Target table name; required unless `model:` is given.",
      %i[has_one model] => "Target model; supplies the target table unless `table:` is set.",
      %i[has_one foreign_key] => "Foreign-key column on the target table; defaults to `<model>_id`.",
      %i[has_one as] => "Polymorphic interface name, as in `has_many as:`.",
      %i[belongs_to through] => "Not allowed on `belongs_to` (shared association signature).",
      %i[belongs_to dependent] => "Not allowed on `belongs_to` (shared association signature).",
      %i[belongs_to table] => "Target table name; required unless `model:` is given.",
      %i[belongs_to model] => "Target model; supplies the target table unless `table:` is set.",
      %i[belongs_to foreign_key] => "Foreign-key column on this model's table; defaults to `<name>_id`.",
      %i[belongs_to as] => "Not allowed on `belongs_to` (shared association signature).",
      %i[belongs_to default] => "Default FK lambda `-> { current(:name) }` (or `.id`) used on inserts when omitted. Requires a non-nil current; explicit values win.",
      %i[has_many default] => "Not allowed on `has_many` (shared association signature).",
      %i[has_one default] => "Not allowed on `has_one` (shared association signature).",
      %i[expr type] => "Scalar return type of the SQL expression: `:string`, `:i64`, `:f64`, or `:bool`.",
      %i[expr sql] => "SQL expression text. With `of:`, reference the table as `{<of>}`; use `:name` only for declared `args:`.",
      %i[expr of] => "Table alias placeholder name used inside `sql:` (e.g. `of: :t` -> `{t}`).",
      %i[expr args] => "Scalar bind types for `:name` placeholders in `sql:` (e.g. `{ user_id: :i64 }`), passed at `expr(:name, ...)` call sites.",

      %i[rust_fn args] => "Positional argument types in order (e.g. `[:string, :i32]`).",
      %i[rust_fn returns] => "Return type of the Rust function (`:string?` maps to `Option<String>`).",
      %i[rust_fn from] => "Module name (`as:`) of the `rust_file` defining this function; omit for `rust_item` functions.",
      %i[rust_fn async] => "When true, awaits the async Rust function at call sites.",

      %i[rust_file as] => "Rust module name in the generated crate (referenced by `rust_fn from:`); cannot be `main` or `tests`.",
      %i[rust_file uses] => "Set to `:subprocess` if the module spawns subprocesses, including the crate's subprocess helper.",

      %i[file as] => "Handle name used by `file_text(:name)`, `file_path(:name)`, `entry(:name, :fn)`, and `entry_args`.",
      %i[file env] => "Environment variable overriding the file path at runtime when set.",
      %i[file entries] => "Annotated top-level entry names verified in the file for `entry(...)` calls.",
      %i[file binary] => "When true, treats the file as binary (accessible via `file_path(:name)`, not `file_text`).",
      %i[file unchecked] => "Disables specific file checks: `:each_read` (runtime re-verification) or `:args` (`entry_args` validation).",

      %i[cmd_fn program] => "Executable name or path (letters, digits, and `. _ + - /` only); runs directly without a shell.",
      %i[cmd_fn argv] => "Fixed CLI arguments prepended before runtime call arguments.",
      %i[cmd_fn args] => "Types of runtime arguments passed to the program via argv or stdin.",
      %i[cmd_fn returns] => "Return type; always `:string` (captured stdout).",
      %i[cmd_fn pass] => "How call arguments are passed: `:argv` (default, appended to CLI args) or `:stdin` (single string to stdin).",
      %i[cmd_fn async] => "Unsupported: subprocess calls are blocking, so `async: true` is refused.",

      %i[script_fn interpreter] => "Interpreter executable (e.g. `python3`, `ruby`, `node`, `sh`, `bash`).",
      %i[script_fn code] => "Inline script source passed to the interpreter; call arguments arrive as CLI args.",
      %i[script_fn args] => "Types of runtime arguments passed to the script.",
      %i[script_fn returns] => "Return type; always `:string` (captured stdout).",
      %i[script_fn flag] => "Interpreter flag that accepts inline code (e.g. `-c`); required only for unrecognized interpreters.",
      %i[script_fn async] => "Unsupported: subprocess calls are blocking, so `async: true` is refused.",

      %i[job args] => "Typed scalar arguments (`:string`, `:i64`, `:f64`, `:bool`) passed to `perform_later` and serialized as JSON.",
      %i[job queue] => "Queue name (default `:default`); stored in `rrails_jobs.queue`.",
      %i[job retries] => "Maximum retry count after an error (0..50, default 3) with exponential backoff.",
      %i[mailer from] => "Default From address for every `email` in this mailer (overridable per email).",
      %i[email args] => "Typed scalar arguments (`:string`, `:i64`, `:f64`, `:bool`) passed to `MailerName.email(...)`.",
      %i[email from] => "Per-email From address overriding the mailer default."
    }.freeze

    # [call name, keyword name] => accepted values when SIG does not list them
    CHOICES = {}.freeze

    # Value helpers available inside route/filter/channel bodies (consumed by skill.rb).
    BODY_HELPERS = {
      h: "`h(value)` HTML-escapes `&`, `<`, `>`, `\"`, and `'` into a string. Not URL-context-aware (does not strip `javascript:`).",
      raw: "`raw(value)` returns a string without HTML escaping. Intentionally named for easy XSS audits.",
      render: "`render(name, locals: {...}, layout: :app)` renders a compiled `.html` view (supports `from:`, `layout: false`, `frame_layout: false`, partials, `content_for`). `render plain: s, status:` returns plain text. See [views](views.md).",
      cookie: "`cookie(:name)` reads a signed cookie (nil if missing/invalid; `signed: false` for plain, `format:` overrides). Routes write cookies via `set_cookie` (supports `permanent:`, `max_age:`) and `delete_cookie`.",
      random_token: "Request helpers: `random_token` (24 base58 chars), `request_ip`, `request_base_url`, `user_agent`, `request_referrer`, and `turbo_frame_request?`. Respects forwarded headers when configured.",
      urlsafe_decode64: "`urlsafe_decode64(text)` decodes URL-safe Base64 into UTF-8 text (matching Ruby `Base64.urlsafe_decode64`), returning nil on invalid Base64 or non-UTF-8 bytes.",
      url_encode: "`url_encode(text)` form-encodes a query component matching `URI.encode_www_form_component` (spaces as `+`, `~` as `%7E`), e.g. `/session/new?email_address=\#{url_encode(email)}`.",
      qr_code_svg: "`qr_code_svg(text)` generates an SVG QR code matching `RQRCode::QRCode#as_svg(viewbox: true, fill: :white, color: :black)` (level H), or nil if too large for version 40.",
      image_variant: "`image_variant(path, filename, width, height)` resizes an image via libvips (`resize_to_limit`, autorot, sharpen) and returns an upload object, or nil if unreadable/libvips missing. Routes only.",
      attach: "`attach(:avatar, owner_id, stored)` writes blob/attachment rows and touches the owner inside a `transaction` (`stored` from `upload&.store_file`). Supports `fresh: true` and `replace: :purge`.",
      purge: "`purge(:avatar, owner_id)` removes a `has_one_attached` record, its variants, and blob rows inside a `transaction` (touches owner; files stay on disk). Guard with `attached(:avatar)`.",
      opengraph_unfurl: "`opengraph_unfurl(url)` fetches a public HTTP(S) page (<= 10 redirects, <= 5 MB HTML, pinned IP, HEAD-checks image) and returns OpenGraph metadata JSON or nil. Routes only.",
      web_push: "`web_push(endpoint, p256dh, auth, payload, vapid_pub, vapid_priv, subject)` sends an RFC 8291 `aes128gcm` Web Push with VAPID ES256. Returns `1` to invalidate (404/410/bad key), else `0`. Routes only.",
      webhook_post: "`webhook_post(url, payload)` POSTs JSON with a 7s timeout and returns a 200 HTML/plain reply body (or timeout message), else nil. Routes only (typically inside `later`).",
      respond_to: "`respond_to do |format| format.html { ... }; format.json { ... }; format.any { ... } end` dispatches by `format=` query or `Accept` header quality; returns 406 if unmatched.",
      later: "`later do ... end` spawns a background task after the response is sent (queries, transactions, broadcasts, loops; no response). Clones captured locals and logs failures.",
      active_storage_disk_path: "`active_storage_disk_path(key, filename, content_type, secret: :secret_key)` returns a signed 5-minute `/rails/active_storage/disk/<token>/<filename>` path (prefix `request_base_url` for absolute URL).",
      active_storage_verified_id: "`active_storage_verified_id(token, secret: :secret_key)` verifies an Active Storage `blob_id` signed token and returns the integer ID, or nil if invalid.",
      active_storage_verified_key: "`active_storage_verified_key(token, secret: :secret_key)` verifies a disk URL `blob_key` token and returns the blob key, or nil if invalid or expired.",
      active_storage_direct_upload_url: "`active_storage_direct_upload_url(key, content_type, byte_size, checksum, secret: :secret_key)` returns a signed 5-minute `/rails/active_storage/disk/<token>` direct-upload path.",
      active_storage_disk_upload: "`active_storage_disk_upload(token, root, secret: :secret_key)` verifies the token, writes the request body under `root`, and returns status 204, 404 (invalid/expired), or 422 (header/MD5 mismatch). Routes only.",
      active_storage_blob_id: "`active_storage_blob_id(id, secret: :secret_key)` returns an Active Storage `blob.signed_id` token (purpose `blob_id`).",
      cookie_header: "`cookie_header(:name, value)` (laws only) formats a signed `name=value` `Cookie` header matching `set_cookie` options for `respond(..., headers:)`.",
      respond: "`respond(:get, \"/path\", body:, headers:)` (laws only) dispatches an in-process HTTP request and returns `Law::Response` (`status`, `body`, `location`, `content_type`, `headers`).",
      rate_limited?: "`rate_limited?(\"name\", to: 10, within: 180)` returns true when requests from `request_ip` exceed `to` within `within` seconds. Runs inside filters/routes after earlier guards.",
      active_storage_key: "`active_storage_key` generates a 28-character lowercase base36 blob key using a cryptographically secure RNG.",
      inline_disposition: "`inline_disposition(filename)` formats an Active Storage `Content-Disposition: inline; filename=...; filename*=UTF-8''...` header value.",
      plain_text: "`plain_text(html)` converts stored Action Text HTML to plain text (paragraphs separated by blank lines, `div`/`br` to newlines). Links `scraper` only when called.",
      request_body: "`request_body` reads the full request body as UTF-8 text (invalid bytes become U+FFFD). Incompatible with `in: :body` or `in: :form` params on the same route.",
      action_text_html: "`action_text_html(html)` strips, parses as an HTML5 fragment via `scraper`, and re-serializes HTML matching `ActionText::Content.new`.",
      request_upload: "`request_upload(:attachment)` extracts a named file part from a multipart request (same interface as `:upload`), or nil if absent/non-multipart. Usable alongside `request_body`.",
      request_path: "`request_path` returns the request URI path without query string (available in `before` filters).",
      request_query: "`request_query` returns the raw query string (`\"\"` if empty; available in `before` filters).",
      request_method: "`request_method` returns the uppercase HTTP method (`\"GET\"`, `\"POST\"`, ...) in routes and `before` filters, after `:method_override`.",
      request: "Rails-style request helpers in routes and `before` filters: `request.get?`, `request.head?`, and `request.remote_ip`.",
      current: "`current(:user)` reads a memoized `current` declaration in routes, `before` filters, and other currents. Non-nil when backed by `required:`; aliasable via `reader:`.",
      take_flash: "`take_flash` consumes a waiting flash suffix from the flash cookie, restores the bare cookie token, and returns `Flash::Message` (`on`, `alert`, `key`, `text`).",
      no_flash: "`no_flash` returns an empty `Flash::Message` (`on: false`) without reading or modifying the flash cookie.",
      flash_now: "`flash_now(alert: \"...\")` (or `notice:`) builds a single-render `Flash::Message` without touching the flash cookie.",
      t: "`t(\"key\", name: val)` looks up translations from `config/locales/*.yml` using `?locale=` or `default_locale` (views support lazy `{{ t \".key\" }}` and auto-escape). Missing default keys fail at compile time.",
      "find_signed!": "`find_signed!(token, purpose:, secret:, check_expiry: false)` verifies a Rails `signed_id` token and returns the non-nil integer ID, raising `InvalidSignature` on failure.",
      find_signed: "`find_signed(token, purpose:, secret:, check_expiry: false)` verifies a Rails 8 `signed_id` token and returns the integer ID or nil. Pair with `rails_signed_id_for` or view signing markers.",
      broadcast: "`broadcast \"stream\", \"key\" => val` sends a JSON object to all Action Cable subscribers on that stream (supports `json_object(...)`). Non-blocking; requires `cable`.",
      broadcast_to: "`broadcast_to \"action\" => \"start\"` publishes a JSON object to the current channel's `stream_for` stream. Requires `stream_for` in the same channel.",
      broadcast_turbo: "`broadcast_turbo(stream_parts..., action: :append, target: \"id\", html:, maintain_scroll: true)` broadcasts a `<turbo-stream>` tag. Actions: `:append`, `:prepend`, `:replace`, `:update`, `:before`, `:after`, `:remove`.",
      broadcast_append_to: "`broadcast_append_to(record, :stream, target:, html:, app: \"myapp\")` shorthand for `broadcast_turbo(..., action: :append)`. Builds a Global ID stream part when passed a record with `class_name` and `id`.",
      broadcast_prepend_to: "`broadcast_prepend_to(record, :stream, target:, html:, app: \"myapp\")` shorthand for `broadcast_turbo(..., action: :prepend)`; see `broadcast_append_to`.",
      broadcast_replace_to: "`broadcast_replace_to(record, :stream, target:, html:, app: \"myapp\")` shorthand for `broadcast_turbo(..., action: :replace)`; see `broadcast_append_to`.",
      broadcast_update_to: "`broadcast_update_to(record, :stream, target:, html:, app: \"myapp\")` shorthand for `broadcast_turbo(..., action: :update)`; see `broadcast_append_to`.",
      broadcast_remove_to: "`broadcast_remove_to(record, :stream, target:, app: \"myapp\")` shorthand for `broadcast_turbo(..., action: :remove)` (takes no `html:`); see `broadcast_append_to`.",
      "cable_subscribers?": "`cable_subscribers?` returns true when at least one Action Cable client is subscribed (or `AXUM_DSL_CABLE_LOG` is set), letting callers skip fan-out work. Requires `cable`.",
      close_remote_connections: "`close_remote_connections(user_id, reconnect: true)` disconnects all open Action Cable sockets for that user (triggering `on_unsubscribe`). Non-blocking; requires `cable`.",
      halt: "Removed legacy spelling of `head :status` and `render plain: body, status:`; refused by the compiler.",
      render_string: "Removed legacy spelling of `render_to_string`; refused by the compiler.",
      render_to_string: "`render_to_string(:name, locals: {...})` renders a compiled view to a string without a layout (supports `from:`). Allowed in routes, filters, and channel callbacks.",
      Bcrypt: "`Bcrypt.verify(plain, digest)` returns a boolean (false on malformed digest) and `Bcrypt.hash(plain)` hashes at cost 12; both run on blocking threads.",
      mail: "Inside `mailer` `email`: builds an email with `mail(to:, subject:, text: ..., html: ..., from: ...)`. Requires `to:`, `subject:`, and `text:` or `html:`.",
      perform_later: "`JobName.perform_later(arg: val)` or `perform_later(:JobName, arg: val)` enqueues a background job immediately and returns its i64 job ID.",
      perform_later_in: "`JobName.perform_later_in(delay_secs, arg: val)` or `perform_later_in(:JobName, delay_secs, arg: val)` schedules a job after `delay_secs` seconds.",
      deliver_now: "`MailerName.email(arg: val).deliver_now` delivers an email immediately (webhook, `MAIL_LOG_DIR`, or memory) and records it in `/rails/mails` in dev/test.",
      deliver_later: "`MailerName.email(arg: val).deliver_later` enqueues a durable delivery job when `database` is declared, or spawns an async task otherwise."
    }.freeze

    # Top-level error group and error kinds raised by bodies/statements.
    # Hover `raises:` lines and N-RESCUE identify kinds by these keys.
    ERROR_GROUP = "StandardError"
    ERROR_KINDS = {
      "RecordNotUnique" => ["ActiveRecord::RecordNotUnique", "a write violated a UNIQUE or PRIMARY KEY constraint"],
      "RecordNotFound" => ["ActiveRecord::RecordNotFound", "a lookup expected a row and found none"],
      "RecordInvalid" => ["ActiveRecord::RecordInvalid", "a model validation failed (e.g. blank password for `has_secure_password`)"],
      "InvalidSignature" => ["ActiveSupport::MessageVerifier::InvalidSignature", "a signed token failed verification"],
      "KeyError" => ["KeyError", "`fetch` looked up a missing map key"],
      "Runtime" => ["RuntimeError", "explicit `raise \"message\"`"],
      "Other" => [ERROR_GROUP, "any other runtime failure (database error, overflow, failed `to_i`, unreadable file)"]
    }.freeze

    def self.error_class(kind) = ERROR_KINDS.fetch(kind).first

    # "RecordNotUnique (ActiveRecord::RecordNotUnique)", for hover tooltips.
    def self.error_label(kind) = "#{kind} (#{error_class(kind)})"

    # Block description for `query` and `execute` (parsed by Db::Chain, not the body compiler).
    RELATION_BLOCK = "a relation chain (e.g. `where(id: arg(:id)).select(:id)`) used instead of `sql:` inside a `model` with `table:`"

    module_function

    def call(name) = CALLS[name.to_sym]

    # Custom block description when it differs from the default SIG block kind, else nil.
    def block(name) = (RELATION_BLOCK if %i[query execute].include?(name.to_sym))

    # Route verbs share keyword docs under `:route`.
    def keyword(call, keyword)
      c = call.to_sym
      c = :route if ROUTE_VERBS.include?(c)
      KEYWORDS[[c, keyword.to_sym]]
    end

    def choices(call, keyword) = CHOICES[[call.to_sym, keyword.to_sym]]
  end
end
