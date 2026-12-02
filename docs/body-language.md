# The body language

The Ruby subset a route body may use, and the helpers it can call.

_See also: [Ruby* language guide](ruby-star.md), [Getting started](getting-started.md), [Namespaces](namespaces.md), [README](../README.md), [Views](views.md)._

## What a route body may contain

Ordinary Ruby from a deliberately small subset. Anything else is a compile error that says what to use
instead. `axum_dsl skill` writes the complete, generated reference; the outline:

- **Reading the inputs.** A route body takes no block parameters; it reads the fields its `params:` group
  declared with `params[:field]` (a symbol, or the same name as a string), at the declared type. An
  `optional: true` field is nil-able (see below). A route that names `params:` also reads
  `errors[:field]`: the message the generated `check()` has for that field, and an empty string when the
  request passed it (or that field had no violation), so a page interpolates it with no conditional. A
  request that breaks several constraints fills one entry per field, where `check()` itself reports only
  the first, so a body that renders one field still gets what it asked for. It carries only the
  `check()`'s own violations, so a request axum's extractor rejects — a missing field, a value that is
  not the field's type — never reaches the body: that is axum's own 422, the same split the form body has
  (see [Coverage](coverage.md)). A body that reads `errors` runs on a violation, and its response keeps
  the 400 the violation always answered with, unless the body sets `status(...)`, which decides for
  itself. A route that never reads it is answered 400 before its body runs, exactly as before. `errors`
  in a route with no `params:`, or in one whose group declares no constraint for the check() to report,
  is refused.
- **Params are the typed allowlist.** A `params` group is this language's strong parameters: the
  declared fields are the inputs the route accepts, and any other key in the query, form or JSON body is
  ignored (serde's default), the way Rails' `permit` drops unpermitted keys after filtering. There is no
  `require(:name)` envelope: a Rails bracket name is declared on the field with `name: "message[body]"`.
  A missing or mistyped declared field is axum's 422 before the body runs; a constraint violation is the
  generated `check()`'s 400. There is no dynamic `permit` call and no `deny_unknown_fields` switch.
- **Syntax:** literals, locals (`name = expr`, no reassignment; a name must be snake_case and not a Rust
  keyword), arithmetic and comparisons, `&& || !`, `if`/`elsif`/`else`, `unless`, ternary,
  `case`/`when` (with string, integer and regex subjects), string interpolation, guard clauses
  (`return "x" if cond`, `raise "msg" unless cond`), and blocks with one parameter.
- **Statements before the last expression:** only `name = expr`, a guard clause, a conditional statement,
  `status(...)`, `content_type(...)`, `headers(...)`, `etag(...)`, a bare `execute`/`query` call (its value dropped)
  or `.each { ... }`. A conditional statement is an `if`/`unless` with no else whose body is only bare
  `execute`/`query` calls, calls of a def, local assignments or nested conditional statements; it compiles to a Rust `if` block and
  the route continues afterwards. A body that leaves with `return`/`raise` is still a guard clause.
  A response helper (`head`, `render`, `redirect_to`, `json`, `text`, `html`, `send_file`) written as a
  statement answers the request, so a statement after it is refused (Rails' DoubleRenderError): write
  `return head ...` or make it the last statement.
  The last expression is the response.
- **Required currents.** `current(:user)` has the nil-able type its `current` declares, except in a route that
  does not skip the filter named by `required: :authenticate`: there it reads as the non-nil type, so no
  `nil?`/`||` is needed. A route that skips that filter and reads the current is refused (see
  [Sessions](sessions.md)).
- **Transactions.** With a `database`, `transaction do ... end` runs declared statement calls on one
  connection and is the block's value: `name = query/execute call` locals, bare calls, conditional statements
  whose bodies are those calls, and a final call or local. A database error rolls the block back. A nested
  `transaction`, `return`, `raise`, guard clause or non-SQL statement inside is refused: a `return` would bypass
  the rollback, and non-SQL work does not belong in a retried/rolled-back unit. In Rust the block is a `move` closure, so a value it uses is moved into it;
  clone it or compute it outside if the route needs it afterwards.
- **Strings:** `upcase downcase strip capitalize length split partition chars lines reverse tr delete
  squeeze index start_with? end_with? include? empty? match? =~ gsub sub to_i`, slicing `s[start, len]`
  and `s[i]`, `s * n`, and `Integer(text, 10)`. `gsub`/`sub` take a string or regex literal, or a block;
  `=~` takes a regex literal and gives the character index of the first match (nil when none). A string
  literal is a borrowed `str`: `s + "x"` concatenates, but `"x" + s` is refused; use interpolation or
  `.to_s` when the literal comes first.
- **Lists:** `split`, `chars`, `lines`, `n.times`, `a.upto(b)`/`a.downto(b)`, ranges `(a..b)`, array
  literals, and `map select reject find any? all? count sort uniq reverse first last [] join include? empty?
  partition to_a`; `sum`, `min` and `max` are for integer and float lists; `each` runs its block for side
  effects and returns the list. Blocks
  may use arithmetic, `to_i`, `raise` and `return`. A `list(:Address)` supports `length size empty? first
  last [] each map select reject find any? all? count reverse`; ordering, equality and stringification
  (`sort`, `uniq`, `include?`, `join`, `sum`, `min`, `max`) are refused, because an object has none.
- **Maps.** A typed map is read-only. `m["k"]` is nil-able, and `fetch key? has_key? member? keys values
  size length empty? merge` read it; `map`, `select`, `reject` and `each` take a `|k, v|` block (the
  String key and the value). `to_json` writes a map as a JSON string through `serde_json`, a dependency of every emitted crate;
  no example or test exercises it yet (see [Coverage](coverage.md)).
- **Nil-able values.** Methods that return nil in Ruby (`first`, `last`, `xs[i]`, `index`, `=~`, optional
  fields) must be used through `|| default`, `|| raise("msg")`, `.nil?` (which narrows, below) or `.to_s`, so a missing value is
  never silently used. `||` is for nil-able values only: on a required one it is refused, so a required
  list takes no `|| []` fallback. An optional nested object is read with `&.` (`address&.city`). After `.nil?` a local is
  non-nil where the test says so: the `else` of `if x.nil?` (or the body of `if !x.nil?` / `unless x.nil?`), the
  other arm of `x.nil? ? a : b`, and the rest of the body after a guard such as `return head :not_found if x.nil?`
  or `raise "msg" if x.nil?`. Only a plain local narrows, and only a bare `.nil?` test, with one exception:
  `x.nil?` as the **left** operand of `||`. In `x.nil? || rest`, `rest` sees x non-nil (`user.nil? || !Bcrypt.verify(p, user.password_digest)`),
  and a guard `return head :unauthorized if x.nil? || rest` (or `raise ... if`) narrows x for the statements after it, like the
  plain guard; `unless x.nil? || rest` proves nothing, and `!x.nil? || rest` and `&&` do not narrow. The compiled test is a
  `match` whose `Some` arm binds x, so there is no unwrap and nothing that can panic. Nothing more general than that shape narrows.

  ```ruby
  note = find_note(id: params[:id])
  if note.nil?
    render plain: "no such note", status: :not_found
  else
    json(note)
  end
  ```
- **Integers follow Ruby:** `/` rounds down and `%` takes the sign of the divisor. `Rust::Int32(a) / b`
  opts into Rust's truncating behaviour. Arithmetic is overflow-checked and a result that does not fit
  comes back as an error that says what, where and how to fix.
- **Strings follow Ruby:** `strip` is not Rust's `trim`. `Rust::Str(s)` opts into Rust's `str` behaviour:
  `trim`, `strip` (the same as `trim`, with notice `N-STR-STRIP-RUST`), `to_lowercase`, `to_uppercase`,
  `len` (bytes), `lines`, `split(pat)`, `contains(pat)`, `starts_with?(pat)` and `replace(from, to)`;
  `to_s` leaves it for a plain string, which a body must do before returning it.
- **Response helpers.** `text(s)`, `html(s)`, `json(value)`, `redirect_to(path)`, `render plain: body, status: :sym`, `head :sym` (`halt` is refused: write the Rails form) and
  `render(name, locals: {...})` are values, and the body's last expression is the response; a render
  answers with a view, a `.html` file the compiler reads and compiles into the Rust (see [Views](views.md)).
  `redirect_to` answers 302 by default and takes `status:` (301, 302, 303, 307, 308); `text`, `html`, `json`
  and `render` take `status:` (an integer literal, such as `status: 401`) and `content_type:` (a string
  literal MIME type, such as `content_type: "text/vnd.turbo-stream.html"`), which travel on the value as
  its status and Content-Type header, so a `return` can carry them. A `redirect_to` path is written in the
  source: a string literal, or a literal
  interpolating only numbers, bools or a `url_encode(...)` call (`redirect_to("/rooms/#{room_id}")`). It becomes the `Location`
  header, and a computed string could carry a byte the header rejects, so it is refused. Its literal text
  is visible ASCII (0x20-0x7E, or a tab), with no leading or trailing whitespace, because that text is the
  header value. A body may not use both `status(code)` and a helper's `status:`: the statement applies
  to the final response and the helper's status belongs to the value it returns, so the two together are
  refused. Nor may it use both `content_type(:name)` (the default for the routes that follow) and a
  helper's `content_type:` (on that value). `status(code)`,
  `content_type(:name)` and `headers "Cache-Control" => "no-store"` are statements, not values: `headers`
  puts header lines on the response this body produces, or, in a `before` filter that passes the request
  on, on the response that follows it. `etag(value)` is a route statement beside them: `value` is a string
  computed at run time (a helper, an interpolation, a query field), the response carries `ETag: value`, and
  a request whose `If-None-Match` lists the value (comma-separated, compared after trimming) is answered
  304 with no body and the ETag still set. Only a strong, exact tag matches today: `If-None-Match: *` and a
  weak `W/"v1"` are not matched, and a non-GET request with a matching tag still answers 304 rather than
  412. An empty value writes no ETag (Rails' `stale?(etag: nil)`).
  `headers` stays literal; `etag` is the computed header, and a body sets it once. A body that ends in
  a plain string is a 200 text response. `send_file(path, content_type: "image/webp")` is the response for
  bytes chosen while the request runs: it awaits `tokio::fs::read` on the path (a string expression), puts the
  bytes on the response with the literal Content-Type, and answers a plain 500 if the read fails. The file is
  not declared beside the DSL file and is not copied into the crate; a path that comes from a request is the
  application's trust decision, so check the row or the prefix first and answer 404 yourself.
  `send_file(path, content_type: "image/webp", disposition: :inline)` (or `:attachment`) is Rails' `send_file` disposition: the
  response also carries `Content-Disposition: inline; filename="<last path segment>"; filename*=UTF-8''<segment>`
  (ASCII `filename=`, other non-ASCII characters as `?`, the full name percent-encoded) and `Content-Transfer-Encoding: binary`;
  without `disposition:` neither header is added.
  `find_signed(token, purpose: "user/avatar", secret: :secret_key)` (Rails' `find_signed`, named for what it finds: the id)
  is a value, not a response: it is the integer id inside a Rails 8 `signed_id` token, or nil when the token is malformed, unsigned with that key,
  for another purpose, carries an expiry without `check_expiry: true`, or its payload is not an integer. `secret:` names a required string
  setting (usually SECRET_KEY_BASE); `purpose:` is the full `"<model>/<purpose>"` string Rails composes.
  `rails_signed_id_for(id, purpose: "user/avatar", secret: :secret_key)` is the other direction: the token
  Rails' `user.signed_id(purpose: :avatar)` writes for an integer id (the same envelope, url-safe unpadded
  base64 and HMAC-SHA256 hex), so both `find_signed` and Rails verify it. `expires_in: 14400` (a positive integer
  literal of seconds, Rails' `expires_in: 4.hours`) adds the `exp` the clock gives at signing, written as
  `iso8601(3)` between `data` and `pur`. `find_signed!` is the same id, never nil: a token that does not verify raises ActiveSupport::MessageVerifier::InvalidSignature
  (`rescue_from` it in the controller, or `begin ... rescue` around it). By default `find_signed` refuses an expiring token (it does not check
  the expiry); `check_expiry: true` is Rails' `signed_id_verifier.verified(token, purpose:)` / `User.find_signed`:
  a token with no `exp` is accepted, one whose `exp` is still in the future returns the id, and one whose `exp` is
  now or in the past is nil. A view writes the same token with
  `{{ rails_signed_id user_id, purpose: "user/avatar", secret: :secret_key }}` (see [Views](views.md)).
  `turbo_signed_stream_name(*parts, secret: :secret_key)` is turbo-rails' `Turbo::StreamsChannel.signed_stream_name`:
  the parts (strings or symbols) are joined with `:` as `stream_name_from` does, JSON-dumped, strict-base64
  encoded and signed with the key derived for `"turbo/signed_stream_verifier_key"`, giving
  `<base64>--<hex digest>`. `global_id_param("Rooms::Open", room.id, app: "campfire")` is `record.to_gid_param`
  (the url-safe unpadded base64 of `gid://campfire/Rooms::Open/<id>`), the part a record becomes in a stream
  name, so `turbo_stream_from @room, :messages` is
  `turbo_signed_stream_name(global_id_param("Rooms::Open", room.id, app: "campfire"), :messages, secret: :secret_key)`.
  `urlsafe_base64(text)` is Ruby's `Base64.urlsafe_encode64` (padded with `=`), as the QR link
  `/qr_code/<urlsafe_base64(url)>` uses. `url_encode(text)` is Ruby's `URI.encode_www_form_component`
  (Rack::Utils.escape), the escaping Rails writes for a query parameter: `new_session_url(email_address:
  "david@37signals.com")` carries `david%4037signals.com`. All three signing calls must name the same `secret:`.
  `rails_signed_global_id("User", user.id, app: "campfire", purpose: "attachable", secret: :secret_key)` is
  `record.attachable_sgid`: the `SignedGlobalID` token over `gid://<app>/<model>/<id>?expires_in` with purpose
  `attachable`, JSON `_rails` metadata, padded URL-safe base64 and an HMAC-SHA1 digest under
  `key_generator.generate_key("signed_global_ids")`. `purpose:` defaults to `attachable`; the token is what an
  Action Text mention attachment and a `<lexxy-prompt-item>` carry. `json_object("name" => value, ...)` writes
  one JSON object as a string and `json_array([...])` joins already-serialized objects into a JSON array; they
  are for a JSON response built from records, where a map literal's keys must share one value type.
  `urlsafe_decode64(text)` is `Base64.urlsafe_decode64` as text (nil where Ruby raises or the bytes are not UTF-8), and
  `qr_code_svg(text)` is `RQRCode::QRCode.new(text).as_svg(viewbox: true, fill: :white, color: :black)` byte for byte (nil
  past version 40): together they are Campfire's `GET /qr_code/:id`. `crc32(text)` is Ruby's `Zlib.crc32(text)`, the unsigned 32-bit CRC-32 the Campfire avatar palette indexes with.
  `plain_text(html)` is Action Text's `to_plain_text` of a stored body (the conversion a sanitizer's `attachments:` uses, with the
  trailing newlines removed). `request_body` is the whole request body as UTF-8 text (`request.body.read.force_encoding("UTF-8")`),
  for a route; the route cannot also read params `in: :body` or `in: :form` (a friendly compile error), because axum lets one
  extractor consume the body. `request_upload(:attachment)` is the file part of that name in a multipart body, read like
  an `:upload` field, or nil (not multipart, malformed, no such file): it reads the same bytes, so a route may read both
  (Rack's `params[:attachment]` beside `raw_request_body`). `image_variant(path, filename, width, height)` is Active
  Storage's `variant(resize_to_limit: [width, height])` of the image at `path`, made with libvips as ImageProcessing::Vips
  makes it (autorot, `thumbnail_image` with `size: :down`, its sharpen mask, the saver `filename`'s extension picks), as an
  `:upload` value named `filename`: `.store(root)` writes it, and its `size`, `checksum` and `metadata` are the variant
  blob's. It is nil when the image cannot be read, or when libvips (`libvips.so.42`, opened at run time) is missing; with
  the same libvips the bytes are Rails' (fuzzed in Campfire's `test/differential/fuzz_image_variant`). `action_text_html(html)` is the body Action Text stores when
  given `html` (stripped, parsed as an HTML5 fragment and serialized back: `&` becomes `&amp;`, CRLF becomes LF), with
  scraper's `deterministic` feature so attributes keep their source order, as Nokogiri's do. `request_path` is the URI path, for a `before` filter. `request_method` is the HTTP method
  in upper case (`"GET"`, `"POST"`), for a route and a `before` filter (Rails' `request.get?`/`request.head?`), and it sees
  `use_layer :method_override`'s rewrite. A route's `headers` value may be a string
  expression (`headers "X-Total-Count" => count.to_s`), computed before the response is built like `etag(value)`; an empty
  value leaves the header off (Rack drops a nil header), and a value no header may carry is dropped. A `json_object` value may
  itself be a `json_object(...)`, which nests as an object.
  `broadcast name, "key" => value, ...` is `ActionCable.server.broadcast`: it sends a JSON object (keys in the order written) to every
  Action Cable subscription listening on the broadcasting name, `broadcast_to "key" => value` does so for the stream a channel's
  `stream_for` made, and `broadcast_turbo(*stream_parts, action: :append, target: "id", html: render_to_string(:view, locals: {...}),
  maintain_scroll: true)` sends a `<turbo-stream>` tag (turbo-rails' `broadcast_<action>_to`; `:remove` takes no `html:`). They are
  statements for a route, a `before` filter or a channel callback, never wait for a socket, and need a `cable` declaration (see
  [Action Cable](cable.md)). `close_remote_connections(user.id, reconnect: true)` (Rails' `User#close_remote_connections`) makes every open
  connection of that user id send `{"type":"disconnect","reason":"remote","reconnect":true}` and close; it is a statement of the same kind. `render_to_string(:view, locals: {...})` renders a view to a String, with no layout, instead of answering with it.
  `opengraph_unfurl(url)` is Campfire's `Opengraph::Metadata.from_url(url)` as UnfurlLinksController#create answers
  it: the metadata's JSON when it validates, nil (Rails' `head :no_content`) when it does not. It fetches only http(s)
  URLs that resolve to a public address (pinned, no proxy), follows at most 10 redirects, reads at most 5 MB of a 200
  text/html document, keeps the og: title, url, image and description, and checks the image with a HEAD; it is async,
  so it belongs to a route body.
  `web_push(endpoint, p256dh, auth, payload, vapid_public, vapid_private, subject)` is one Web Push delivery as
  Campfire's WebPush::Pool sends it (RFC 8291 aes128gcm, a VAPID ES256 JWT, pinned to the endpoint's public address):
  1 when the subscription is to be invalidated (404, 410, or a key that is not a P-256 point), else 0.
  `webhook_post(url, payload)` is Campfire's Webhook#deliver for one bot: the JSON payload POSTed with seven-second
  timeouts and no proxy, and the reply text the bot posts back (a 200 text/html or text/plain body, or "Failed to
  respond within 7 seconds" on a timeout), nil otherwise. A `json_object` value may be nil-able (nil is JSON's null),
  and the crate's serde_json keeps the keys in the order they are written, as Ruby's `to_json` does.
  `later do ... end` runs its statements after the route has answered, as a spawned task (Rails' `perform_later`
  jobs and thread pools): locals, queries, transactions, broadcasts, `each` loops and conditional calls, but no
  response; the task owns clones of the locals, params fields and request values it reads, and a failure is logged
  with the block's line.

- **Escaping.** `h(value)` escapes `&`, `<`, `>`, `"` and `'` and gives a string: it is what a page
  interpolates, inside `html(...)` or a string. `raw(value)` is the same value with no escaping, and is
  the XSS door, named so a review can grep for `raw(`; a view's `{{ name }}` and `{{ name|raw }}` are exactly
  these two functions (see [Views](views.md)). Escaping is by value, not by context: a
  `javascript:` URL in an `href` survives `h`, and nothing is sanitised (see [Coverage](coverage.md)).
- **Errors.** `raise "msg"` and integer overflow end the request with an error: the `error` filter
  answers it, or the generated service answers a plain 500. `return value` ends it with that string, even
  from inside a list block. The failure is a typed `AppError` in the generated Rust (`raise` is `Runtime`; a
  database error is `RecordNotUnique` for a UNIQUE or PRIMARY KEY violation and `Other` for the rest); its
  text is what the response and the log carry, so nothing changes for a service yet. The compiler also records which kinds each body can
  raise and through which call (a statement call, a `raise`, a map `fetch`, a helper, a `transaction`); a statement's hover shows
  them, and the quiet notice `N-RESCUE` lists them per route ([notifications](notifications.md)). `begin ... rescue Kind[, Kind] [=> e] ... end` (a statement or a value, and under a `def`) answers a kind the
  region can raise: the kinds are Rails' (`ActiveRecord::RecordNotUnique`, `ActiveRecord::RecordNotFound`,
  `ActiveSupport::MessageVerifier::InvalidSignature`, `KeyError`, `RuntimeError`; `StandardError` or a bare `rescue` is all of
  those, not a database or arithmetic failure, which stay 500s), `e` has `e.message` and `e.class.name` only, a bare `raise`
  re-raises inside a clause and `raise Kind[, "msg"]` raises a framework kind. A kind no clause takes goes on. `else`,
  `ensure`, `retry` and `rescue Exception` are refused, and so is a clause for a kind nothing in the region can raise or one an
  earlier clause covers. A controller answers a kind for all its actions with `rescue_from` ([Controllers](controllers.md)).
  A retry is still written as data (`a = attempt(x); b = if a == "" then attempt(y) else "" end`).
- **Settings, files and bindings.** `setting(:name)` reads a value the service declared with a top-level
  `setting :name, env: "..."`, resolved once when the server starts; a route or filter body may read it, a
  helper or a binding body may not (see [Coverage](coverage.md)). `file_text(:name)`
  is the text of a file declared with `file "path", as: :name`, read from disk on each call (an error if
  it cannot be read); `file_path(:name)` is the path it is read from. A file declared `binary: true` (an image a
  route sends with `send_file(file_path(:name), ...)`) is copied into the crate byte for byte and has no `file_text`. `entry(:name, :fn)` is the string
  `"fn"`, refused unless `:fn` is in the file's `entries:`; `entry_args(:name, :fn, key: value, ...)`
  builds the arguments as JSON text through `serde_json`, a dependency of every emitted crate; no example
  or test exercises it yet (see [Coverage](coverage.md)).
  `rust(:name, args)` calls a declared `rust_fn`/`cmd_fn`/`script_fn`, and `Module.method(args)` calls a
  binding loaded with `use_bindings`.

The DSL is strict on purpose so the file says exactly what the service does and the generated Rust stays
warning-free. Unused locals, declarations, helpers and params are all compile errors. Regex literals are
translated to Rust's `regex` crate; features the engines disagree on (lookaround, backreferences, `\h`,
`\Z`, possessive quantifiers) are rejected. Regex literals are only accepted by `gsub`, `sub`, `match?`,
`=~` and `when`.

`make probe` runs about fifty one-line bodies through the compiler and prints which Ruby it accepts today.

## Helpers

Logic that more than one route needs goes in a helper, with its types written out:

```ruby
helper :checked_id, args: [:string], returns: :i64 do |raw|
  raise "not a number: #{raw}" unless raw.match?(/\A\d+\z/)
  raw.to_i
end

params :UserParams do
  field :id, :string, in: :path
end

get "/users/:id", params: :UserParams do
  text(checked_id(params[:id]).to_s)
end
```

Types are `:string :i32 :i64 :f64 :bool :string_list :i64_list :f64_list`, and a trailing `?` makes an
argument or a result nil-able (`:string?`, `:i64_list?`, ...). A helper may also take keyword parameters,
declared with `kw: { limit: [:i32, false] }` and a literal default in the block
(`do |text, limit: 0| ... end`), called by name in any order (`h(text, limit: 3)`) or omitted for the
default. A helper may call helpers declared above or below it, but a helper that reaches itself is refused, so recursion cannot happen. A helper whose body cannot fail compiles to a plain
function; one that can (a `raise`, checked arithmetic, `to_i`, or a helper that can fail) returns a
`Result`, and its call site propagates the failure to the request's error. A helper that nothing calls is an error. Sorbet cannot know names declared in the
DSL, so `axum_dsl rbi FILE...` writes their signatures to `sorbet/rbi/axum_dsl/dsl_helpers.rbi`
(`make rbi-helpers`; `make rbi-helpers-check` fails if it is stale) and files that call helpers stay
`# typed: true`. Two files declaring one helper with different types are refused. The compiler checks
every call regardless. `setting(:x)` works in a route or a filter body but not in a helper, so a helper that needs one takes
it as an argument.

## Not supported yet

These are refused today; the compiler's message is the authority if this list is out of date.

- `def` inside a body, and `while`/`for` loops.
- Regex literals anywhere other than `gsub`, `sub`, `match?`, `=~` and `when`.
- The content-block builders (`image`, `audio`, `resource_link`, `embedded_text`, `embedded_blob`) are
  refused: an axum service answers with `text(...)`, `json(...)` or `html(...)` and has no content blocks.
- A path capture (`in: :path`) must be a scalar; a list or a map there is refused.
- A map value may be a scalar, a list, another params object or one nested map; deeper nesting is
  refused.
