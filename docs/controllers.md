# Controllers

_See also: [Getting started](getting-started.md), [Namespaces](namespaces.md), [Ruby* language guide](ruby-star.md), [The DSL](dsl.md)._

A `controller` groups routes the way a Rails controller does, with its own `before` filters and private methods. A `controller do` with no name takes it from its file under `controllers/`, and a last segment ending in `_controller` drops that suffix, so `app/controllers/accounts/bots_controller.rbst` (or `accounts/bots.rb`) is `"Accounts::Bots"` and `resources :rooms` finds `rooms_controller.rb`.

```ruby
controller "Accounts::Bots" do
  before_action :ensure_can_administer
  before_action :set_bot_or_not_found, only: %i[edit destroy]

  get "/account/bots", action: :index do
    render :account_bots, locals: { bots: active_bots }
  end

  get "/account/bots/:id/edit", params: :BotPath, action: :edit do
    bot = set_bot
    render :account_bot_edit, locals: { bot: bot }
  end

  private

  def ensure_can_administer
    return head(403) unless administrator?
  end

  def set_bot
    account_bot(id: params[:id]) || raise("checked by set_bot_or_not_found")
  end
end
```

- **`def`** declares a method. A call to it is expanded inline: its statements compile where it is called, in a
  Rust block of their own, so its locals stay inside it. Its parameters are bound from the call's arguments
  (`deactivate_user(params[:id])`). A `return` in it answers the request, as a Rails `before_action`'s `head` or
  `render` halts the action. Used as a value (`bot = set_bot`), its last expression is the value. A def sees its
  parameters, `params[...]`, `current(...)`, settings, queries and helpers, but not the caller's locals. A
  filter's def also sees the values the filters declared before it provided to the same action. In a **before
  filter's def**, a bare `head`/`render`/`redirect_to` stops the chain as in Rails, as the def's last
  statement or as a guard (`head :forbidden unless ok`); the action does not run. In an action body a bare helper
  guard is refused: write `return head :forbidden unless ok`.
- **Values are explicit.** A `before` filter without `provides:` guards: it answers the request or lets it through,
  and sets nothing a route reads. An action that needs a record calls the def that finds it (`bot = set_bot`), or
  a filter provides it (below).
- **Page and layout locals.** A controller may declare `page_locals do title = "Campfire" end` for the
  values its pages read, and `layout_locals do account_css = account_custom_styles end` for the values its
  layouts read (or a `view_local :name do ... end` for either): each is lowered in the routes whose render
  reads the name. A page local the layout reads is refused; a layout local may also feed a page. A controller
  entry wins over a top-level one. See [Views](views.md#layout-locals). Entries and action locals a view reads may
  be written `@x = ...` and read as `{{ @x }}` ([Views](views.md#instance-variables-x-and--x)).
- **`before_action :name, only: [...], provides: :room`** names a def run first in the controller's routes, in
  declaration order, after the top-level `before` filters (ApplicationController's). `only:`/`except:` name
  actions; without `provides:` the filter only guards (answers or passes on). With `provides:` the def's value
  is a local in the action and in later filters, so `before_action :set_room, provides: :room` is Rails'
  `before_action :set_room` plus `@room`. A filter's def, guarding or providing, reads the values provided by filters
  declared before it that run for the same action (never the action's own locals); a guard that reads a provided
  name its action does not get (the provider's `only:`/`except:` skips the action, or it is declared after the
  guard) is refused, naming the filter, the name and the action. A provided value read inside a `transaction`
  block is a plain local there: it is already computed. A top-level `before` is a layer and cannot provide.
- **`before_action :name, if: ..., unless: ...`** runs the filter only when the condition holds (`if:`) or does not
  (`unless:`), as in Rails. The condition is a symbol naming a def (`unless: :safe_request?`, a def that returns
  a boolean; a def may end in `?`) or a one-line lambda (`unless: -> { request.get? || request.head? }`). `if:` and
  `unless:` together, and a condition on a filter that `provides:`, are refused (the provided local would not
  always exist). The condition runs after `only:`/`except:` select the action.
- **Actions as defs.** `get "/rooms/:id", action: :show` with no block uses `def show` as the action; `action:` with
  a block is the inline action, named for the filters. A route with neither is refused. An action def takes no
  parameters (read inputs with `params[...]`).
- **Routes in a file.** A `fragment do` file (such as autoloaded `config/routes.rbst`, or spliced with `use_dsl "routes.rbst"` in a flat app) may hold routes with
  `controller: "Rooms", action: :show` and no block; the action def and its `before` filters are the
  controller's. The route table and the controller files stay in step at compile time.
- **Resources.** `resources :rooms, only: [:show], params: :RoomPath` in a routes file (or at the top level)
  declares the Rails resource routes and reaches this controller's defs, with its `before` filters. A member
  route captures `:id`, whose type is derived: the model declared with `table: :rooms` names the table, and its `id`
  column is the type (see [Resources and scopes](dsl.md)). `params:` is then only for the group the route also reads query or
  form fields from, and without a model for the table it still needs `field :id, :i64, in: :path`. `model: :User` names
  the model when the resource is not named for its table (`resources :bots, model: :User`). `params:` and `description:` also
  take a hash by action, `params: { edit: :BotPath, update: :BotUpdate }`, for a resource whose actions read different
  groups; a group a resource derives its `:id` for may leave that `field :id, ..., in: :path` line out. The resource also declares
  `room_path`/`rooms_path` and their `_url` forms. `scope path:` prefixes the routes in its block (`as:` prefixes the helpers' names,
  `account_bots_path`); `scope module:` also puts the controllers in a module (`Accounts::Bots`; `namespace :accounts do ... end` is `scope path:`, `as:` and `module:` all from the name), and a block of `resources` nests
  (`resources :rooms do resources :messages end` is `/rooms/:room_id/messages/:id`; see [Resources and scopes](dsl.md)). `resource :account, only: %i[edit update]` is the singular form (no `index`, no `:id`, the controller the
  plural of the name), and `collection do ... end` / `member do ... end` in a `resources` block add extra routes
  (`delete :clear` is `DELETE /searches/clear`); see [Singular resources and extra routes](dsl.md).
- **Top-level defs** (outside any controller, for example in a `models/` file) are shared by every route: model and
  concern methods. A controller's defs are its own, so two controllers may each have a `set_user`.
- `private` is a marker for the reader of the file, as in Rails; every def is private already.

Refused: `action:` outside a controller, a duplicate action, `only:`/`except:` naming an action the controller does
not have (or both on one filter), a filter naming no def, a `do ... end` filter inside a controller (that is a
top-level filter) and a top-level `before` without one, `provides:` on a top-level filter, two filters providing one
name to one action, a route with neither a block nor `action:`, an `action:` naming no controller def, an action def
with parameters, a duplicate def, a def with the name of a helper, a def that calls itself (directly or through
others), a call with the wrong number of arguments, a def used as a value that ends in `return` or `raise`, and a
controller name not shaped like a Rails one (`"Accounts::Bots"`).

`examples/controllers/config/application.rbst` has a controller with laws over its routes (see [Laws](laws.md)).

## Strong params: `params.expect`

Rails' `params.expect(user: [:name, :email_address])` (the successor of `params.require(:user).permit(...)`, which is
accepted too and means exactly the same: `params.require(:user).permit(:name, :email_address)`) is a
statement in an action def or route body; the compiler derives the extractor from it, so no `params` group is declared
for the form:

```ruby
def create
  user_params = params.expect(user: [:name, :email_address, :password, :avatar])
  sign_up_user(user_params[:name].to_s, user_params[:email_address].to_s, user_params[:password].to_s, user_params[:avatar])
end
```

- **A group is added to the route.** Each key becomes a form field `user[name]` of the route's `params:` group (or of a group
  of its own, named for the controller and the action when the route names none), in the order written, after the path
  captures. A declared group keeps the fields it already has: `params :JoinCreate do field :join_code, :string, in: :path end`
  and `params.expect(user: [...])` together are the join form.
- **Types are derived.** The envelope names the model (`user` is `User`, `push_subscription` is `PushSubscription`) and its
  table; a key is that table's column and takes its type; a name the model declares with `has_one_attached` is an `:upload`;
  `password` is a `:string` because the table has `password_digest` (`has_secure_password`). The type graph shows each as a
  `param:` node derived from a `column:` or `attached:` node by the rule `expect user`. A key that is none of these is typed
  in the call: `params.expect(account: [:name, { logo: :upload }])` (`:string`, `:i32`, `:i64`, `:f64`, `:bool`, `:upload`),
  and an envelope with no model types every key so.
- **Every key is nil-able**: a key the form did not send is nil, so `user_params[:name]` is `Option<String>` (`.to_s`, `.nil?` or
  `|| default`). Read a key with `user_params[:name]`; a key the call did not list is refused with a suggestion.
- **A missing envelope answers 400**, as Rails' `expect` does: the statement answers 400 when none of the route's nil-able form
  fields came (the envelope's keys and any such field the declared group has, such as a nested `account[settings][...]` key
  that stays declared). The extractor is lenient (no key is required), so a form without a key is the body's to judge.
- **Refused**: `params.expect` that is not assigned to a local, more than one envelope in a call, a second nesting level
  (`expect(account: [settings: [...]])`), a column that is not a scalar (type it), a key that clashes with a field of the group,
  an unknown key (with the model's columns), `params.expect` outside a route body or action def.
- **`def user_params`**: Rails' own shape works too. A controller def with no parameters whose one statement is a `params.expect(...)`
  or `params.require(:x).permit(...)` (`private`, then `def user_params` or `def user_params = params.expect(...)`) is an
  envelope def; `user_params[:name]` in an action reads the key, so one def serves `create` and `update` with the same fields, wire
  names, types and 400. The call is the expect local: its 400 guard runs before the first statement that names it. The value as a
  whole (`x = user_params`) is not readable, only `user_params[:key]`; both spellings stay.
- **Not yet**: `user.update(user_params)` writing only the keys that came.

## Files: `controller do`, `model do`, `fragment do`

A file `use_dsl` includes holds one top-level call, which says what kind of file it is:

```ruby
# app/controllers/accounts/bots_controller.rbst   # app/models/room.rbst
controller do      # "Accounts::Bots"             model do      # "Room"
  before_action :ensure_can_administer                     record :Room do ... end
  get "/account/bots", action: :index do ... end    query :room_for_user, ... sql: "..."
end                                                 def visible_rooms(user_id) ... end
                                                  end
```

- **`controller do`** takes its name from its path under `controllers/`, camelized with `::` between folders, as
  Rails names a controller after its file; `controller "Name" do` names one anywhere. It holds routes, `before_action :def`
  filters, params, defs, helpers and laws, and never SQL.
- **`model do`** takes its name the same way from `models/`. It holds records, `query`/`execute`, `current`, helpers,
  laws and model methods (defs, shared by every route). A route, a filter or a controller in it is refused.
- **`fragment do`** holds anything a file holds: a concern's named `before` filters and shared defs, settings, params.

The kind is checked by the signature table: a call a kind does not allow is refused with the kinds that do.

## `application_controller do`

In a tree (a root at `config/application.rbst`), what every controller shares is written in `app/controllers/application_controller.rbst`,
whose one top-level call is `application_controller do ... end`:

```ruby
# app/controllers/application_controller.rbst
application_controller do
  include :Authentication
  use_layer :csrf
  before_action :set_current_request do ... end
end
```

- It holds only `include`, `before`, `use_layer`, `not_found` and `error`, declared as if written at the top level, in the order
  written. Anything else in it is refused, and so is the keyword anywhere but that file.
- It is the first file autoloaded from `app/controllers`, so its filters come before any controller's. Every controller includes
  ApplicationController implicitly.
- **`skip_before_action`.** `skip_before_action :authenticate, only: [:index]` in a `controller do` is Rails' own: the filter
  named (a `before_action :authenticate` that `application_controller do` or the top level declares) is stepped aside for that
  controller's routes, or for the actions `only:` names, or all but those `except:` names (give one of the two). It is the
  route `skip:` written once for the controller; a name no `before_action` declares, and an action the controller does not have, are refused.
- **Confinement.** In a tree, a top-level `include` or `before` is written only in `application_controller do`;
  config/application.rbst holds neither, and in any other autoloaded or `use_dsl` file they are refused, with a hint naming
  application_controller.rbst. `use_layer` (Rack middleware, Rails' `config.middleware`) is written in config/application.rbst, its
  Rails home; the root's `use_layer`s come before everything `application_controller do` declares, the chain a legacy root gives with
  its `use_layer`s above its `include`s. `use_layer` inside `application_controller do` still works, and an autoloaded or
  `use_dsl` file still refuses it. A controller's own `before` inside `controller do` is not affected, and a legacy root has no such rule.

## `respond_to`

```ruby
get "/messages/:id" do
  respond_to do |format|
    format.html { html "<p>page</p>" }
    format.json { json({ "ok" => true }) }
    format.turbo_stream { text "stream" }
    format.any { head 204 }
  end
end
```

Rails' `respond_to` in a route: one answer per request format, in the order written. The format is the `format=` query
(`use_layer :format_extension` sets it from a path extension) when present, else the Accept header by quality; a request with
no Accept header, or `*/*`, takes the first branch. A format no branch names is answered by `format.any`, else by a 406 with
an empty body. The known formats are `html`, `json`, `turbo_stream` and `any`; every branch needs a block ending in a response.
It is refused outside a route, nested, with arguments, with a bare `format.html` (no implicit templates), or with a format twice.

## `rescue_from`

```ruby
controller "Users::Avatars" do
  rescue_from(ActiveSupport::MessageVerifier::InvalidSignature) { head :not_found }   # or: rescue_from Kind, with: :a_def
  ...
end
```

The response a controller (or a concern included at the top level, for every controller) answers a failure of one kind with. The
kinds are the ones a body can raise (`ActiveRecord::RecordNotUnique`, `ActiveRecord::RecordNotFound`,
`ActiveSupport::MessageVerifier::InvalidSignature`, `KeyError`, `RuntimeError`, `StandardError` for the group). The handler is a
response body (`head`, `redirect_to`, `html`); it cannot call a query. It is resolved per route when the compiler lowers it: only
an action that can raise the kind gets the arm, so a `rescue_from` no action can raise is refused, and so are two for one kind
across a controller and its concerns. A `rescue` inside a body answers first. A kind nothing answers: `ActiveRecord::RecordNotFound`
gets Rails' default (the `not_found` body if declared, else a plain 404, as `config.action_dispatch.rescue_responses`), every
other kind goes on to the `error` filter or a 500. `N-RESCUE` names the `rescue_from` that answers.

## Concerns


Rails' `ApplicationController` includes concerns (`include Authentication`, `include Authorization`). The DSL spells them as a
model's concerns are spelled, `concern :Name do ... end` and `include :Name`:

```ruby
# app/controllers/concerns/authentication.rbst (autoloaded in trees)
concern :Authentication do
  before_action :authenticate do
    return redirect_to("/session/new") if current_user.nil?
    "continue"
  end
end

# app/controllers/application_controller.rbst (or in a flat root: use_dsl "controllers/concerns/authentication.rbst")
include :Authentication
```

- **A controller concern** is a `concern` that holds `before`, `def`, `helper`, `layout_locals`, `page_locals`, `view_local`,
  `not_found` or `error`, everything the top level holds for every controller. (A concern that holds only `expr`s is a model's,
  [Database](database.md); a concern holds one kind, not both.) Declaring it declares nothing: a concern nobody includes is refused.
- **`include :Name` at the top level** declares the concern's contents at that line, as if written there; the concern may be
  declared above or below the include. There is no
  `ApplicationController` to inherit from (no class inheritance in this DSL): the top level of the service already is what every
  controller shares, so its includes are the Rails `ApplicationController` includes, and they run in declaration order as its
  `before_action`s do (the filter declared first is the innermost layer, see the filter order above). A concern holds the `def`s
  its filters and the controllers call, and the same name in two concerns is a duplicate `def`.
- **An include whose concern is declared further down** runs once the file is read. Its filters keep the include's place in the
  filter order; its `def`s, `rescue_from`s and laws are declared at the end of the read, after everything written in the file.
- **Not yet: `include` inside one `controller`.** A concern's filters are layers of every request, so it is included once, at the
  top level; a controller's own `before_action :name` filters stay its own.
- **`not_found do ... end` and `error do ... end`** in a concern are the service's fallback and failure bodies (what Rails serves for
  a routing error and for an exception), not Rails' `rescue_from`: the DSL has no exception to rescue, so a record that is not
  there is answered where it is looked up, with a `def not_found` the action calls (`return not_found if bot.nil?`).
- Refused: an `include` of a concern no file declares (with a "did you mean"), a cycle of includes, an include twice, a concern with both `expr`s and
  controller declarations, a controller concern never included, `include` of a model's concern at the top level.
