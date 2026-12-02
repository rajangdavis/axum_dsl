# frozen_string_literal: true

require "yaml"

module AxumDsl
  # Generates the `axum_dsl skill` documentation bundle: SKILL.md plus reference pages
  # derived directly from the compiler tables (SIG, TYPES, FIELD_LISTS, Body::ALLOWED_METHODS,
  # Notify::CODES, and the shim catalog) so the skill stays in sync with the compiler.
  module Skill
    NAME = "axum-dsl"
    CATALOG = File.expand_path("../../spec/shims/string.yml", __dir__)
    DESCRIPTION = "Write an HTTP service in the axum_dsl Ruby DSL and compile it to Rust with " \
                  "`axum_dsl`. Use when creating, editing, checking, building, or debugging a " \
                  "service file (`server` / `application` and `get`/`post`/... routes). Covers " \
                  "DSL declarations, route bodies, escape hatches (bindings, subprocesses, " \
                  "injected Rust), and the check/build/run workflow."

    BASIC = <<~'RB'
      # typed: true
      server "calculator", version: "0.1.0"
      set :port, 8080

      params :AddParams do
        field :a, :i32, in: :query
        field :b, :i32, in: :query
      end

      get "/add", params: :AddParams, description: "Add two integers" do
        text((params[:a] + params[:b]).to_s)
      end
    RB

    TEXT = <<~'RB'
      server "labeler", version: "0.1.0"

      params :TextParams do
        field :text, :string, in: :query, description: "The text to classify"
      end

      get "/label", params: :TextParams, description: "Say what kind of URL a string looks like" do
        if params[:text].start_with?("https://")
          "secure"
        elsif params[:text].match?(/\Ahttp:/)
          "plain"
        else
          "other"
        end
      end
    RB

    CMD = <<~'RB'
      server "shouter", version: "0.1.0"

      cmd_fn :run_upper, program: "tr", argv: ["a-z", "A-Z"], args: [:string], returns: :string, pass: :stdin

      params :TextParams do
        field :text, :string, in: :query
      end

      get "/upper", params: :TextParams, description: "Uppercase text with tr" do
        rust(:run_upper, params[:text])
      end
    RB

    EXAMPLES = { "basic" => BASIC, "text" => TEXT, "cmd" => CMD }.freeze

    SKILL_TEXT = <<~'MD'
      # axum-dsl

      `axum_dsl` compiles a strict Ruby DSL file into a standalone Rust axum HTTP service crate. The
      file is never executed as Ruby: it is parsed, type-checked, and translated. Unsupported constructs
      fail with `FILE:LINE:COL: reason`.

      ```ruby
      %EXAMPLE%```

      ## Workflow

      1. Edit the DSL file. See [references/dsl.md](references/dsl.md) for declarations,
         [references/body-language.md](references/body-language.md) for route bodies, and
         [references/bindings.md](references/bindings.md) for Rust-backed bindings.
      2. Validate: `axum_dsl check FILE.rbst --format json`. On error, inspect `error.file`,
         `error.line`, `error.col`, and `error.message`; iterate until `"ok": true`. Warnings and
         notices appear in `notes`.
      3. Build: `axum_dsl build FILE.rbst` generates `build/NAME` and runs `cargo build`. Rustc
         errors in generated code map back to the originating DSL line.
      4. Run: `axum_dsl run FILE.rbst` builds and starts the HTTP server.

      Full CLI options are in [references/cli.md](references/cli.md).

      ## Key Rules

      - Route bodies use restricted Ruby; the final expression is the response (plain text unless a
        response helper specifies otherwise). On a compiler refusal, check the reference lists rather
        than guessing alternative Ruby.
      - Route bodies take no block parameters; read inputs via `params[:field]`.
      - Unused locals, declarations, helpers, and params are compile errors.
      - Put logic shared across routes into a `helper`.
      - Signal request errors with `raise "message"`, handled by the `error` filter or a default 500.
      - Annotate fields with `description:` and validation constraints (`enum:`, `min:`, `max:`,
        `pattern:`, length/item limits). Specify `in:` when the HTTP verb default does not match.
      - Prefer body-language Ruby. When an escape hatch is required, prefer this order:
        1. `use_bindings` (typed binding)
        2. `cmd_fn` / `script_fn` (subprocess)
        3. `rust_file` (external `.rs` module)
        4. `rust_item` (inline Rust)
        Each escape hatch emits a notice because the compiler cannot verify external code.
    MD

    DSL_INTRO = <<~'MD'
      # DSL Reference

      A DSL file names a crate with `server` (or `application` / `set :name` + `set :version`) and
      declares settings (`set`, `setting`), `params`, routes, filters (`before_action`, `not_found`,
      `error`), typed `helper`s, `use_layer` middleware, and escape hatches (`use_bindings`, `rust_*`,
      `file`). Route paths use Sinatra `:name` syntax, compiled to axum 0.8 `{name}` captures.

      ## Middleware (`use_layer`)

      Layers apply to every route regardless of declaration order:

      - **tower-http:** `:compression`, `:trace`, `:cors` (`origins:`), `:timeout` (`secs:`).
      - **`:rate_limit`:** Fixed-window per-IP limiter (`per:`, `burst:`, optional `path:`, `enabled:`).
      - **`:private_cache`:** Adds `Cache-Control: private, no-cache` and `Vary: Cookie` unless a
        response sets `Cache-Control: public` or matches `except:` (declared `static` mount prefixes).
      - **`:rack_defaults`:** Rails-style HTML headers (`security_headers:`, `version:`, `revision:`,
        `etag:`, `vary_accept:`, `preload:`, `refresh_cookies:`, `session_cookie:`, `except:`).
      - **`:front`:** Gzip compression (`Vary: accept-encoding`) plus in-memory caching for public
        `max-age` responses (`X-Cache`, `cache_mb:`, `enabled:`).
      - **`:method_override`:** Rewrites POST requests carrying a `_method` form/multipart field or
        `X-HTTP-Method-Override` header before `:csrf` and `:fetch_metadata`.
      - **`:fetch_metadata` / `:csrf`:** Reject cross-site writes or missing/invalid CSRF tokens with
        403 (`:csrf` requires `cookies secret:`; emit form tokens with `{{ csrf_token }}`).
      - **`:format_extension`:** Rewrites `.json`, `.turbo_stream`, etc. path suffixes into `format=`
        and the matching `Accept` header.

      ## Parameters (`params` & `field`)

      A `params` block defines a typed request struct attached to routes via `params:` and read via
      `params[:field]`.

      - **Types:** Scalars (`:i32`, `:i64`, `:f64`, `:bool`, `:string`), lists (`:string_list`,
        `:i64_list`, `:f64_list`, `list(:T)`), typed string-keyed maps (`map(:i64)`,
        `map(list(:string))`, `map(map(:i64))`), uploads (`:upload`), or another CamelCase `params`
        name (nested object, accessed via `address.city` or `address&.city` when optional).
      - **Sources (`in:`):** `:path`, `:query`, `:body`, or `:form` (always explicit). Defaults to
        `:body` for POST/PUT/PATCH and `:query` otherwise. Mixed-source groups must specify `in:` on
        every field.
      - **Options & validation:** `description:`, `optional: true`, `default:`, `min:`/`max:`,
        `exclusive_min:`/`exclusive_max:`, `multiple_of:`, `min_length:`/`max_length:`, `pattern:`
        (Ruby regex compiled to Rust `regex`), `enum:`, and `min_items:`/`max_items:`. `format:`
        (`:email`, `:uri`, ...) is an OpenAPI hint only.

      ## Responses & Filters

      The final expression of a route body is returned as plain text unless a response helper is used:
      `text(s)`, `html(s)`, `json(value)`, `redirect_to(path)` (302), `render(name, locals: {...})`,
      `render plain: body, status:`, or `head :status`. Views are compiled `.html` templates wrapped in
      `set :layout` unless overridden by `layout:` or `layout: false`, with inline partials via
      `{{ partial :name, key: value }}`. `text`, `html`, `json`, and `render` accept `status:` and
      `content_type:`. `headers "Key" => "Val"` adds response headers; `content_type(...)` sets a
      default in `before_action`. `not_found` handles unmatched routes; `error` handles raised strings.

      ## Database Transactions

      With `database`, wrap queries and executes in `transaction do ... end` to run on one connection
      and roll back on any database error. Only local query assignments, bare `query`/`execute` calls,
      and the final return expression are allowed (`return`, `raise`, and guards are refused). Because
      the Rust closure is `move`, clone or extract values beforehand if needed after the block.

      ## Helpers, Settings & Sessions

      - `helper :name, args: [:string], returns: :string do |s| ... end` declares a typed function
        (order-independent; recursion and unused helpers are refused).
      - `setting :name, env: "VAR"` loads startup config (`default:`, `optional:`, `secret:`, `type:`),
        read via `setting(:name)`.
      - `cookies secret: :secret_key` enables signed cookies (`format:` `:hmac`, `:rails`, or
        `:rails7`), read with `cookie(:name)` and written with `set_cookie`/`delete_cookie`.
      - Built-in auth helpers: `current :user, returns: :User?` (with optional `required:` filter),
        `Bcrypt.hash`/`Bcrypt.verify`, `random_token`, `request_ip`, `request_base_url`, `user_agent`,
        and `turbo_frame_request?`. Use `set :rust, :none` to forbid injected Rust.

      ## Splitting Files & Escape Hatches

      - `use_dsl "dsl/routes.rbst"` splices in a `fragment do ... end` file (diagnostics keep original
        file and line numbers).
      - Escape hatches: `use_bindings :name`, injected Rust (`rust_crate`, `rust_item`, `rust_fn`,
        `rust_file`), subprocesses (`cmd_fn`, `script_fn`), and external files (`file "path", as: :name`,
        read with `file_text(:name)`).

      Declarations below are generated directly from the compiler signature table.
    MD

    BODY_INTRO = <<~'MD'
      # Route Bodies

      A route body is a `do ... end` block with no parameters; inputs come from `params[:field]` at
      their declared types. Statements before the final expression may be local assignments
      (`name = expr`), guard clauses (`return "x" if cond`, `raise "msg" unless cond`),
      `status(...)`/`headers(...)` statements, `content_type(...)` (in `before` filters), and
      `.each { ... }` loops. The final expression is the response; `return` exits immediately (even
      from inside blocks), and `raise "message"` invokes the `error` filter or returns 500.

      ## Current Values, Escaping & Validation Errors

      - **Currents:** A `current(:user)` declared with `required: :authenticate` is non-nil in routes
        that run that filter; routes skipping it cannot read that current.
      - **HTML escaping:** Use `h(value)` to escape `&`, `<`, `>`, `"`, and `'`, or `raw(value)` to
        skip escaping explicitly (easy to audit). Neither is URL-context-aware (`javascript:` is not
        stripped).
      - **Validation errors:** Reading `errors[:field]` yields the generated `check()` violation text
        (or `""` if valid) and runs the route body on a 400 validation failure instead of returning
        early. Extractor 422s never reach the body. Refused if the route has no constrained `params:`.

      ## Expressions & Types

      - **Control flow:** `if`/`elsif`/`else`, `unless` (value expressions require `else`),
        `case x when "a", /re/ then ... else ... end`, ternary `c ? a : b`, `&&`, `||`, `!`,
        interpolation, `rust(:name, args)`, and `Module.method(args)` (from `use_bindings`).
      - **Integers:** `:i32` and `:i64` use overflow-checked arithmetic with Ruby floor division
        (`/` and `%`). Wrap in `Rust::Int32(x)` or `Rust::Int64(x)` for Rust truncating ops.
      - **Strings:** Standard methods match Ruby semantics (`strip` != Rust `trim`). Wrap in
        `Rust::Str(s)` for Rust `str` methods (`trim`, `strip`, `to_lowercase`, `to_uppercase`,
        `len` in bytes, `lines`, `split`, `contains`, `starts_with?`, `replace`), then call `to_s`
        before returning.
      - **Nil-ables:** `xs[i]`, `xs.first`, `xs.last`, `s.index(x)`, `s =~ /re/` (character index),
        and `optional: true` fields are nil-able. Handle them with `|| default`, `|| raise("msg")`,
        `.nil?`, `.to_s`, or `&.` on optional nested params (`address&.city`).
      - **Lists:** `split`, `chars`, `lines`, `n.times`, `a.upto(b)`/`a.downto(b)`, `(a..b)`, and
        array literals support `map`, `join`, `length`, `size`, `uniq`, `reverse`, `first`, `last`,
        `[]`, `empty?`, `include?`, `count`, `sort`, `partition`, `select`, `reject`, `find`, `any?`,
        `all?`, `each`, plus `sum`/`min`/`max` on numeric lists. Nested object lists (`list(:Address)`)
        omit ordering, equality, and stringification.
      - **Maps:** Read-only typed maps (`m["k"]` is nil-able) support `fetch`, `key?`, `has_key?`,
        `member?`, `keys`, `values`, `size`, `length`, `empty?`, `merge`, and `|k, v|` blocks for
        `map`, `select`, `reject`, and `each`.

      ## Helpers, Settings, Files & Errors

      - **Helpers:** Declare `helper :name, args: [...], returns: :type` (plus optional
        `kw: { sep: [:string, false] }`). Trailing `?` marks nil-able types. Recursion and unused
        helpers are refused. Run `axum_dsl rbi FILE...` to update `sorbet/rbi/axum_dsl/dsl_helpers.rbi`.
      - **Settings & files:** `setting(:name)` reads a typed startup env setting; `file_text(:name)`
        and `file_path(:name)` access declared files; `entry(:name, :fn)` and
        `entry_args(:name, :fn, ...)` reference checked entries.
      - **Errors:** `raise "msg"` aborts the request (type-compatible in any expression position,
        e.g. `cond ? raise("bad") : value`). Overflow and division by zero also fail the request.

      Unused locals, declarations, helpers, and params are refused to keep generated Rust warning-free.
    MD

    NOTIFY_TEXT = <<~'MD'
      Notifications never alter generated code or fail builds; only output filtering changes.
      Configure `AXUM_DSL_WARN` or `AXUM_DSL_NOTICE` (or `--warn` / `--notice`) to `all`, `none`, or
      a comma-separated list of codes. Unknown codes are rejected.
    MD

    BODY_LIMITS = <<~'MD'
      ## Current Limitations

      Refused today (compiler diagnostics are authoritative if this list lags behind):

      - `def` inside route bodies, and `while`/`for` loops.
      - Regex literals outside `gsub`, `sub`, `match?`, `=~`, and `when`.
      - `status(...)` parses but does not yet modify the emitted response status.
      - `entry_args(...)` and typed map `to_json` still emit `rmcp::serde_json` and fail `rustc`.
      - Content-block builders (`image`, `audio`, `resource_link`, `embedded_text`, `embedded_blob`)
        reference `rmcp::model` types unavailable in axum crates.
      - Map values may be scalars, lists, params objects, or one level of nested map; deeper nesting
        is refused.

      Workarounds: `s.sub(/\Ahttp/, "") != s` tests a prefix, and two `sub` calls with lazy dot-all
      patterns (`/\A.*?<title[^>]*>/mi`) extract text between tags.
    MD

    CLI_TEXT = <<~'MD'
      # Command Line

      ```
      axum_dsl check FILE.rbst [--format json] [--types]
      axum_dsl build FILE.rbst [-o DIR] [--release] [--emit-only]
      axum_dsl run   FILE.rbst [-o DIR] [--release]
      axum_dsl init  NAME [-o DIR] [--force] [--no-bindings]
      axum_dsl rbi   FILE.rbst... [-o DIR]
      axum_dsl lsp
      axum_dsl skill [-o DIR]
      axum_dsl FILE.rbst -o DIR | --dump-ir | --check   (legacy form)
      ```

      - **`check`:** Validates without writing files (exit 1 on error). `--format json` outputs
        `{"ok":true,"file":...,"notes":[{code,level,line,col,message,file}],"hidden":N}` or
        `{"ok":false,"file":...,"error":{file,line,col,message,suggestions}}`. Add `--types` to
        include inferred spans (`[{line,col,end_line,end_col,kind,type,name?}]`, 1-based, `end_col`
        exclusive).
      - **`rbi`:** Generates Sorbet helper signatures in `sorbet/rbi/axum_dsl/dsl_helpers.rbi`.
      - **`lsp`:** Starts the stdio language server (diagnostics, hover, completion); see
        [Editor support](editor-support.md). Name DSL files `*.rbst` so editors attach automatically.
      - **`build`:** Emits a standalone Cargo workspace to `-o DIR` (default `build/NAME`) and runs
        `cargo build` (`--emit-only` skips Cargo; `--release` builds release). Rustc errors map back
        as `FILE:LINE: error: ... (in `what`)`.
      - **`run`:** Builds and starts the service.
      - **`init`:** Scaffolds a minimal service file and a `bindings/` folder (with `.gitkeep`) in
        `-o DIR` (default `.`). Refuses to overwrite without `--force`; `--no-bindings` skips the
        folder.
      - **`skill`:** Writes this skill bundle to `-o DIR/axum-dsl/` (default `.`).
      - **`--warn SPEC` / `--notice SPEC`:** Filter notifications (`all`, `none`, or code list).
      - **`--dump-ir`:** Prints the compiled IR as JSON.

      `build` and `run` require `cargo` on `PATH`; `check` requires only Ruby.
    MD

    BINDINGS_INTRO = <<~'MD'
      # Bindings

      A binding declares typed functions backed by a Rust crate or compiled from Ruby. Store binding
      files in a `bindings/` directory next to the DSL file (no other paths are searched).
      `use_bindings :words` parses `bindings/words.rb` without executing it, exposing
      `Module.method(args)` to route bodies.

      ```ruby
      BINDING_EXAMPLE_HERE
      ```

      - **`sig` types:** `String`, `Float`, `I32`, `I64`, `T::Boolean`, `T::Array[String]`,
        `T::Array[I64]`, `T::Array[Float]`, and `T.nilable(...)` variants.
      - **Implementation:** Without `rust "..."`, the Ruby body compiles to Rust. With
        `rust "heck::ToSnakeCase::to_snake_case(s)"` above the method, the Rust expression runs and
        the Ruby body serves as the test reference. Use `no_reference "reason"` when no Ruby
        equivalent exists.
      - **Crates & examples:** `crate "heck", "0.5"` adds a Cargo dependency. `example :method, ...`
        declares test cases used by repository test generators (ignored by the compiler).
      - **Opaque & record types:** Declare `class Value < AxumDsl::Opaque; type_rust "serde_json::Value", wire: true; end`
        to pass opaque values across binding calls (and accept them as `field`s with `wire: true`).
        Add `field :text, String` lines after `type_rust` to expose readable fields (`row.text`),
        verified against the Rust struct.

      Nil-able returns represent missing or unparseable values and never abort the request on their
      own. Handle them in the body with `|| default`, `|| raise("message")`, `|| []`, or `.nil?`.
    MD

    TYPE_NAMES = { string: "String", f64: "Float", i32: "I32", i64: "I64", bool: "T::Boolean",
                   strs: "T::Array[String]", i64s: "T::Array[I64]", f64s: "T::Array[Float]", ostr: "T.nilable(String)",
                   oi32: "T.nilable(I32)", oi64: "T.nilable(I64)", of64: "T.nilable(Float)",
                   obool: "T.nilable(T::Boolean)", ostrs: "T.nilable(T::Array[String])",
                   oi64s: "T.nilable(T::Array[I64])", of64s: "T.nilable(T::Array[Float])" }.freeze

    # Example binding validated by the loader in tests so this page stays accurate.
    BINDING_EXAMPLE = <<~'RB'
      # bindings/words.rb, in the same directory as the DSL file
      module Words
        extend T::Sig
        extend AxumDsl::BindingDsl

        sig { params(s: String).returns(String) }
        def self.shout(s) = s.upcase + "!"
        example :shout, "hello", expect: "HELLO!"
      end
    RB

    module_function

    # { path relative to the output directory => text }
    def files
      { "#{NAME}/SKILL.md" => skill_md,
        "#{NAME}/references/dsl.md" => dsl_md,
        "#{NAME}/references/body-language.md" => body_md,
        "#{NAME}/references/bindings.md" => bindings_md,
        "#{NAME}/references/cli.md" => CLI_TEXT }
    end

    def skill_md
      front = ["---", "name: #{NAME}", "description: #{DESCRIPTION.inspect}", "---", ""].join("\n")
      "#{front}\n#{SKILL_TEXT.sub('%EXAMPLE%', BASIC)}\n_Generated by axum_dsl #{VERSION}._\n"
    end

    def dsl_md
      types = TYPES.map { |k, v| "- `:#{k}` maps to Rust `#{v}`" }
      calls = AxumDsl.each_sig.flat_map { |name, sig| call_lines(name, sig) }
      [DSL_INTRO, "## Types", "", *types, "", "## Declarations", "", *calls,
       "## Examples", "", "String route:", "", fence(TEXT), "",
       "Subprocess route (no injected Rust):", "", fence(CMD), ""].join("\n")
    end

    def body_md
      methods = Body::ALLOWED_METHODS.map { |m| "`#{m}`" }.join(", ")
      helpers = Docs::BODY_HELPERS.map { |_name, text| "- #{text}" }
      shims = catalog.select { |e| e["receiver"] == "native_ruby" }.map { |e| shim_line(e) }
      codes = Notify::CODES.map { |code, level| "- `#{code}` (#{level})" }
      [BODY_INTRO, "## Methods", "", "Allowed: #{methods}, plus `rust(:name, args)` for declared functions.", "",
       "## Body Helpers", "", *helpers, "",
       "String methods in detail:", "", *shims, "", "## Notifications", "", NOTIFY_TEXT, *codes, "", BODY_LIMITS].join("\n")
    end

    def bindings_md = BINDINGS_INTRO.sub("BINDING_EXAMPLE_HERE", BINDING_EXAMPLE.chomp)

    def catalog = YAML.safe_load_file(CATALOG)

    def fence(code) = "```ruby\n#{code.chomp}\n```"

    def shim_line(entry)
      bits = [entry["notes"], entry["notify"] && "Prints #{entry['notify']['code']} (#{entry['notify']['level']})."].compact
      "- `#{entry['name']}`#{bits.empty? ? '' : ": #{bits.join(' ')}"}"
    end

    def call_lines(name, sig)
      optional = sig[:optional_pos] || 0
      pos = sig[:names].each_with_index.map do |n, i|
        mark = i >= sig[:names].size - optional ? ", optional" : ""
        "`#{n}` (#{kind(sig[:pos][i])}#{mark})"
      end
      kws = sig[:kw].map { |n, (k, req)| "`#{n}:` (#{kind(k)}, #{req ? 'required' : 'optional'})" }
      block = Docs.block(name) || { nil => "no block", decls: "a block of DSL declarations", body: "a block of restricted Ruby" }.fetch(sig[:block])
      about = Docs.call(name)
      kw_docs = sig[:kw].keys.filter_map { |kw| (text = Docs.keyword(name, kw)) && "  - `#{kw}:` #{text}" }
      ["### `#{name}`", "", *(about ? [about, ""] : []),
       "- Allowed inside: #{Array(sig[:in]).map { |c| c == :top ? 'the top level' : "`#{c}`" }.join(' or ')}",
       "- Positional arguments: #{pos.empty? ? 'none' : pos.join(', ')}",
       "- Keyword arguments: #{kws.empty? ? 'none' : kws.join(', ')}", *kw_docs,
       "- Block: #{block}", ""]
    end

    # Human-readable description for a SIG argument kind.
    def kind(kind)
      case kind
      when :str then "string literal"
      when :bool then "true or false"
      when :lit then "string, number, or boolean literal"
      when :setting then "string, number, boolean literal, or target symbol (e.g. layout name for `set :layout`)"
      when :default then "string, number, boolean literal, or array of literals"
      when :fieldtype then "type symbol (#{(TYPES.keys + FIELD_LISTS + FIELD_UPLOADS).map(&:inspect).join(', ')}, map(...), list(...), or CamelCase params name)"
      when :errclass then "Rails error class (e.g. ActiveRecord::RecordNotFound, ActiveSupport::MessageVerifier::InvalidSignature)"
      when :num then "number literal"
      when :uint then "non-negative integer literal"
      when :snake then "snake_case symbol"
      when :column then "snake_case table column symbol (Rust keywords allowed)"
      when :camel then "CamelCase symbol"
      when :camel_or_actions then "CamelCase symbol for all actions, or action hash (e.g. `{ edit: :BotPath, update: :BotUpdate }`)"
      when :str_or_actions then "string for all actions, or action hash (e.g. `{ index: \"Chat bots\", new: \"New chat bot\" }`)"
      when :private_or_actions then "`:private` for all actions, or action hash (e.g. `{ index: :private }`)"
      when :snakes_or_actions then "array of snake_case symbols for all actions, or action hash (e.g. `{ new: [:authenticate] }`)"
      when :actions then "hash mapping action names to controller defs (e.g. `{ create: :test_notification }`)"
      when :model_name then "model name (symbol like :Room or string like \"Account::Bot\")"
      when :callback_body then "block or lambda assigning columns (e.g. `{ self.token ||= Random.uuid }`)"
      when :condition then "predicate def symbol (e.g. `:safe_request?`) or lambda (e.g. `-> { request.get? }`)"
      when :lambda then "lambda (e.g. `-> { where(...) }` or `->(arg) { where(...) }`)"
      when :enum_values then "symbol array (`%i[member bot]`), hash (`{ active: 0, deactivated: 1 }` or `{ a: \"a\" }`), or `%w[a b].index_by(&:itself)`"
      when :enum_prefix then "snake_case symbol (e.g. `:involved_in`) or `true` for the column name"
      when :htypes then "array of helper type symbols (e.g. `[:string, :i64?]`)"
      when :types then "array of type symbols"
      when :helper_kw then "hash of `name: [type, required]` keyword parameters"
      when :strs then "array of string literals"
      when :hash then "hash literal of string/symbol keys to strings, symbols, integers, or lists thereof"
      when :snakes then "array of snake_case symbols (e.g. `%i[place look]`)"
      when :file_checks then "array of check names: #{FILE_CHECKS.map(&:inspect).join(', ')}"
      when :sqlargs then "hash of query argument scalar types (e.g. `{ limit: :i64 }`)"
      when :qreturns then "`list(:Record)`, `:Record?`, or scalar type (`?` for nil-able)"
      when :creturns then "`list(:Record)`, `:Record?`, `:Record` with `missing:`, or scalar type (`?` for nil-able)"
      when Array then "one of #{kind.map(&:inspect).join(', ')}"
      else kind.to_s
      end
    end
  end
end
