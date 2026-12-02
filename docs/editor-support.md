# Editor support

_See also: [Getting started](getting-started.md), [Ruby* language guide](ruby-star.md), [Namespaces](namespaces.md), [README](../README.md)._

Name DSL files `*.rbst` (legacy `*.axum.rb` is still accepted) and connect your editor to **`r2r lsp`** —
the unified multi-dialect language server forwarder that inspects each file's top-level keyword and routes
`application`, `model`, `controller`, `concern`, `application_controller`, and `fragment dsl: :web`
files to `axum_dsl lsp` (while handling `compose` files itself). Legacy flat `server` files (which share
the `server` keyword with other dialects) and single-dialect setups can attach directly to `axum_dsl lsp`.
There are two ways to get the compiler's opinion into an editor.

## The working path: `check --format json --types`

`axum_dsl check FILE --format json` prints one document for a tool to consume: `{ok, file, inputs, notes,
hidden}` or `{ok: false, file, error: {file, line, col, message, suggestions}}`, with exit status 1 on
failure. The error names the valid choices and, for a likely typo, suggests the nearest name
(`suggestions`), which a quick fix can apply.

`--types` adds `types`: `[{line, col, end_line, end_col, kind, type, name?}]`, the type the compiler
inferred for every parameter, local and expression. Lines and columns are 1-based and `end_col` is
exclusive; types read like Sorbet (`String`, `Integer (i64)`, `T.nilable(String)`). This is what an
editor needs to show inferred types over a body. It reads the file named on the command line; the language
server populates `AxumDsl::Lsp::Sources` with the open buffers, so a query about an unsaved file is about
the text being typed.

## The `lsp` subcommand

`axum_dsl lsp` starts a language server on stdin/stdout, Content-Length framed JSON-RPC 2.0, with
**nothing else written to stdout** (diagnostics about the server itself go to stderr). It reports what the
compiler says about the **buffer** you are editing, not the file on disk:

- a non-root document (a `controller`, `model`, `concern`, `application_controller`, or `fragment` file) is
  compiled **from its app root**, with all open buffers laid over the files on disk. Root discovery checks
  two places in order (see `lib/axum_dsl/lsp/axum_source.rb`):
  1. **`use_dsl` root first:** walk up from the document's directory and try every root-capable `*.rbst` /
     `*.axum.rb` file in name order; the first whose `use_dsl` graph reaches the document wins.
  2. **Autoload tree root (`config/application.rbst`):** if no `use_dsl` root claims the file and the buffer
     is a non-root file (`model`, `controller`, `concern`, `application_controller`, `fragment`), walk up
     ancestor directories for `config/application.rbst` and compile the whole autoloaded tree from there.
  The answer is cached per document (rechecked on every compile; "no root" is kept until reopened). A file
  with no root is compiled alone. Only diagnostics belonging to the open document are published for it; if
  compilation stopped on an error in another file, the document gets one information-level note at line 1
  naming that file, line, and message;
- it compiles the open document on `didOpen`, `didChange` and `didSave`, and publishes the compiler's
  errors with their "did you mean" suggestions (also carried in the diagnostic's `data.suggestions`),
  plus the warnings and notices the gates allow; a document that becomes valid publishes an empty list;
- hover comes from the declaration table (`SIG`), so it cannot drift from the compiler: a call's own name
  shows the shape it accepts — arguments, keywords, block, enclosing context — an argument shows the kind
  accepted there, a keyword shows its kind, and a symbol naming a `params` group shows the line it was
  declared at;
- hover inside a body (a route, helper or controller `def`) answers the type the compiler inferred for the
  smallest `--types` entry covering the position: the name (if any), its kind (`parameter`, `local`,
  `expression`, ...) and its type in the spelling `--types` uses. Hover on the name of a call to a declared
  `query` or `execute` shows its kind, `args`, result, where it is declared and the SQL the compiler holds
  (a relation block's SQL is the rendered text; a `destroy` lists its statements in the order they run). The
  statement table comes from the compiled result, so it exists while the project compiles;
- hover on anything the compiler derived (a record field, an association, an attachment, a statement, a derived path
  param, an expr) lists the nodes it takes its type from and the rule that did it (`select`, `widen bool->i64`,
  `has_one_attached ...`, `include`), the same chain as `axum_dsl graph --why NODE` ([the command line](cli.md));
  hover on an `@x` view input lists the views that read it;
- definition (`textDocument/definition`) answers, in the file that holds it: a call to a `query`/`execute`
  -> its declaration; a call to a `def` -> the def (the open file's first); `render :name` -> the view file;
  `params: :Group` and `skip: [:filter]` -> their declarations; `before_action :name` -> the `def` of that name;
  route `controller: "Rooms"`, `action: :show`, and `resources :rooms` -> the controller file/action; a
  `current` reader (`current_user`) -> its `current` declaration; a derived thing -> where the thing it takes its type
  from is written, such as the column a relation selects. Anything else answers `null`;
- references (`textDocument/references`) answers reverse TypeGraph edges on a column or `expr`, plus cross-file
  references for `query`/`execute`, `params`, `current` readers, and `def`/`before_action` names;
- document symbols (`textDocument/documentSymbol`) builds a hierarchical outline of `application`/`model`/`controller`/
  `concern`/`params`/`table`/`record` blocks, routes, queries/executes, fields, and `def` methods;
- inlay hints (`textDocument/inlayHint`) shows inferred `: Type` annotations on parameter declarations and local
  variable assignments inside bodies;
- code actions (`textDocument/codeAction`) turns compiler "did you mean" diagnostic suggestions into one-click
  quick-fix edits;
- completion is by context: declarations allowed in the enclosing block (`top`, `model`, `controller`, `concern`,
  `params`, `resources`, `cable`, `channel`), field types/keywords inside `params`, and inside bodies: view names
  after `render :`, params keys after `params[:`, record/table fields after `var.`, declared queries/executes,
  `current` readers, defs, and `WebBody` built-ins;
- unimplemented standard requests (formatting, rename, ...) answer `null` or an empty list, and unknown requests
  answer "method not found".

Set `R2R_LSP_LOG=FILE` (for `r2r lsp`) or `AXUM_DSL_LSP_LOG=FILE` (for `axum_dsl lsp`) to append every
JSON-RPC message, start/stop line, and crash trace to `FILE`.

## Editor configuration

Map `*.rbst` (and legacy `*.axum.rb`) to Ruby syntax highlighting and attach **`r2r lsp`** over stdio
(or `axum_dsl lsp` if you only edit `axum_dsl` files).

### Neovim

For Neovim 0.11+ (`vim.lsp.config` / `vim.lsp.enable`):

```lua
vim.filetype.add({
  extension = { rbst = "ruby" },
  pattern = { [".*%.axum%.rb"] = "ruby" },
})

vim.lsp.config("r2r", {
  cmd = { "r2r", "lsp" },
  filetypes = { "ruby" },
  root_markers = { "config/application.rbst", ".git" },
})
vim.lsp.enable("r2r")
```

With `nvim-lspconfig` on older Neovim versions, register the same `cmd = { "r2r", "lsp" }` and `root_dir`
via `require("lspconfig.configs").r2r` and call `require("lspconfig").r2r.setup({})`.

### VS Code

Add Ruby syntax highlighting for `*.rbst` in `.vscode/settings.json`:

```json
{
  "files.associations": {
    "*.rbst": "ruby",
    "*.axum.rb": "ruby"
  }
}
```

To attach the stdio language server in VS Code, use a generic LSP client extension (or a local workspace
extension using `vscode-languageclient`) configured with command `r2r` and args `["lsp"]` for `**/*.rbst`
(and optionally `**/*.html` under `app/views/` so unsaved view edits re-diagnose `render` calls).

### Zed

In `~/.config/zed/settings.json`:

```json
{
  "languages": {
    "Ruby": {
      "file_types": ["rb", "rbst", "axum.rb"],
      "language_servers": ["r2r", "..."]
    }
  },
  "lsp": {
    "r2r": {
      "binary": {
        "path": "r2r",
        "arguments": ["lsp"]
      }
    }
  }
}
```

### `raj_gpui`

`raj_gpui` has built-in `r2r lsp` integration out of the box: opening any `.rbst` file automatically starts
and routes buffers through `r2r lsp` for live compiler diagnostics, hover, go-to-definition, references,
inlay hints, completion, and quick-fix code actions.

## Sorbet RBI support (`# typed: true`)

`r2r lsp` is the primary editor experience — it runs the full `axum_dsl` compiler over unsaved buffers,
giving inferred body types, SQL/schema validation, view-local checking, and cross-file navigation.
Sorbet (`srb tc`) complements it as an optional Ruby-side static structural check:

- `rbi/dsl.rbi` (generated from `SIG` via `bin/gen_rbi`) provides Sorbet signatures for all built-in DSL
  declarations and body helpers.
- Because Sorbet does not know user-declared `helper` names, run `axum_dsl rbi` to generate
  `sorbet/rbi/axum_dsl/dsl_helpers.rbi`:

```sh
axum_dsl rbi config/application.rbst   # writes sorbet/rbi/axum_dsl/dsl_helpers.rbi
srb tc                                 # checks # typed: true DSL files
```

Note that files calling user-declared SQL queries directly (like `recent_notes`) typically use
`# typed: false` for Sorbet and rely on `r2r lsp` / `axum_dsl check` for full type-checking.

## Updating the installed LSP gems

**The editor runs the INSTALLED gems**, not the working checkout, so a change to the compiler or LSP
reaches the editor only after a reinstall. Build and install `r2r-core`, `r2r-laws`, and `axum_dsl` in order:

```sh
(cd ../r2r-core && gem build r2r-core.gemspec --output /tmp/r2r-core.gem && gem install --no-document /tmp/r2r-core.gem)
(cd ../r2r-laws && gem build r2r-laws.gemspec --output /tmp/r2r-laws.gem && gem install --no-document /tmp/r2r-laws.gem)
gem build axum_dsl.gemspec --output /tmp/axum_dsl.gem && gem install --no-document /tmp/axum_dsl.gem
```

Restart the language server (usually the editor) afterwards.

## What the server reads

The compiler's signature table (`SIG` in `lib/axum_dsl/schema.rb`) and `Body::ALLOWED_METHODS` already
hold every call, keyword and body method with one sentence each (`lib/axum_dsl/docs.rb`), which is what
the language server, the generated skill and completion read. Diagnostics, hover, completion (declarations and bodies), definition, references, document symbols, inlay hints,
and quick-fix code actions are implemented (`test/test_lsp.rb` and `test/test_lsp_incremental.rb` drive the server
over stdio and against `campfire_axum_dsl`); formatting and rename are still to come.
