# frozen_string_literal: true

require "erb"
require_relative "tag_attrs"

module AxumDsl
  # The view language: a view is a `.html` file beside the DSL file, read at compile time and compiled into
  # the emitted Rust, so the crate carries no template and no template engine -- that is what separates a
  # view from `static`, which copies a file for the running service to serve.
  #
  # A view holds twelve markers and nothing else: `{{ name }}` (an escaped local), `{{ name|raw }}` (the same
  # value with no escaping), `{{ name|sanitize }}` (the same value cleaned as HTML; only for a string),
  # `{{ yield }}` (a layout's child output, legal only in a layout), `{{ yield :nav }}` (a layout's named
  # region, filled by the page's `{% content_for :nav %}...{% endcontent_for %}`, empty when it fills none),
  # `{% raw %}...{% endraw %}` (copied byte for byte, which is also how a literal `{{` is written),
  # `{{ partial :name, key: value }}` (a partial inlined here), `{% for x in xs %}...{% endfor %}` (the
  # body repeated for each element of a list local, as Askama's `{% for x in xs %}` is),
  # `{% if name %}...{% else %}...{% endif %}` (one of two branches, taken when the bool or nil-able `name`
  # is true), `{{ csrf_token }}` (the token `use_layer :csrf` puts on the request, for a form's hidden
  # `authenticity_token`) and `{{ asset_path "campfire.css" }}` (the fingerprinted path of a file under a
  # `static ... digest: true` mount). `partial` grows the marker grammar only as far as an attribute list,
  # `for` only as far as one list name and one new name, and `if` as far as a condition: terms joined by `&&` or
  # by `||`, each a name, a negation, a comparison or one of `.empty?`, `.any?`, `.length` (COND_FORMS below), with
  # one optional `else`. A name may be `local.field` of a record local. There are no filters beyond `|raw` and
  # `|sanitize`, no parentheses, no arithmetic and no `elsif`: anything larger is decided in the route body.
  #
  # A page whose `{{ }}` belongs to a client framework (Vue, Handlebars) is not a view but a static asset:
  # the browser evaluates the user data inside a live client template, which HTML escaping cannot prevent.
  # `{% raw %}` is for the region of a server-rendered page that such a framework owns.
  #
  # See docs/views.md for the surface, and Body#render_response for the Rust a view compiles to.
  module Views
    # The folder a `render` reads from when `set :views` names none.
    DEFAULT_DIR = "views"
    # What every refusal about the SHAPE of a marker ends with: the whole surface rather than the one
    # negated form, so a reader is told what to write instead of only what they wrote.
    FORMS = "a marker is one of `{{ name }}` (an escaped local), `{{ name|raw }}` (the same value " \
            "unescaped), `{{ name|sanitize }}` (the same value cleaned as HTML by the compiler's sanitiser), " \
            "`{{ yield }}` (a layout's child output), `{{ yield :nav }}` (a layout's named region, filled by the " \
            "view's `{% content_for :nav %}...{% endcontent_for %}`), `{% raw %}...{% endraw %}` (copied byte " \
            "for byte, which is also how a literal `{{` is written), `{{ partial :name, key: value }}` " \
            "(a partial inlined here, whose markers read the arguments), `{% for x in xs %}...{% endfor %}` " \
            "(the body repeated for each element of the list `xs`) or `{% if name %}...{% else %}...{% endif %}` " \
            "(one of two branches, taken when the bool or nil-able `name` is true; a condition may also compare, " \
            "negate and join terms), `{{ csrf_token }}` " \
            "(the token of `use_layer :csrf`, written into a form's `authenticity_token`) or " \
            "`{{ asset_path \"campfire.css\" }}` (the fingerprinted path of a file under a `static ... " \
            "digest: true` mount) or `{{ rails_signed_id user_id, purpose: \"user/avatar\", secret: :secret_key }}` " \
            "(the Rails signed id of an integer local), `{% link_to \"/path\", class: \"btn\" %}...{% endlink_to %}` " \
            "(an `<a>` whose `href` is written last) or `{% form_with url: \"/path\", method: \"post\" %}...{% endform_with %}` (a `<form>`)"
    # No loop variable in sight: the scope a marker is read in when it is not inside a `{% for %}`.
    NO_SCOPE = { open: [], closed: [] }.freeze
    # A loop variable: a new snake_case name.
    LOOP_VAR = /\A[a-z][a-z0-9_]*\z/
    # A local's name: what a marker can spell, and what a `locals:` key must be to be readable by one.
    NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    # `{{ @x }}` reads what a controller assigned to `@x` (Rails' `<%= @x %>`). The parser spells such a name
    # `__iv_x` inside markers, so every marker form that takes a name takes an instance variable with no second grammar;
    # Body binds `__iv_x` from the exported values only (an action's `@x`, a layout_locals/page_locals `@x`, a `locals:` entry).
    IVAR_PREFIX = "__iv_"
    IVAR_TOKEN = /"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?<![A-Za-z0-9_])@([A-Za-z_][A-Za-z0-9_]*)/

    # The marker text with each `@x` (outside string literals) spelled `__iv_x`.
    def self.mangle(s) = s.gsub(IVAR_TOKEN) { $1 ? "#{IVAR_PREFIX}#{$1}" : $& }

    def self.ivar?(name) = name.to_s.start_with?(IVAR_PREFIX)

    # The name as the template spells it: `@x` for `__iv_x`.
    def self.show(name) = ivar?(name) ? "@#{name.to_s.delete_prefix(IVAR_PREFIX)}" : name.to_s
    # A name that carries an extension is written `.html`. The extension is where a template engine infers
    # the escaping context from (Askama does); this DSL has one context, so a `.vue`, `.erb` or `.md` file is
    # not a view, and saying so by name beats reading it as HTML.
    EXT = /\.[A-Za-z0-9]+\z/

    # One loaded view: its path relative to the DSL file (for messages, and `--print-inputs`), its absolute
    # path, its markers in order, the local names they read in marker order (a `{{ partial }}` reads the
    # caller's locals its argument values name), and whether it writes `yield`.
    # `args` is the partial's `{% args %}` declaration -- [{ "name", "default" }] with a nil default for a
    # required argument -- or nil when the file declares none.
    # `fills` is the `{% content_for %}` segments it writes and `region_yields` the `{{ yield :name }}` ones.
    Loaded = Struct.new(:rel, :real, :segments, :names, :yields, :args, :fills, :region_yields, keyword_init: true)

    # The folder a `render` reads its views from: the server file's folder. `set :views` is a server setting,
    # so a route in a `use_dsl` fragment (controllers/rooms.axum.rb) still reads views/ beside the file being
    # built, not a views/ folder beside the fragment. Every other relative path (use_dsl, rust_file, file,
    # openapi) resolves against the fragment that names it; only views are server-relative.
    def self.folder(path)
      File.realpath(R2rCore::Layout.app_root(R2rCore::Layout::AXUM, path))
    end

    # The views folder when `set :views` names none: `views` beside a legacy root, `app/views` in a tree.
    def self.default_dir(path) = R2rCore::Layout.folder(R2rCore::Layout::AXUM, path, :views)

    # The path of a view relative to the DSL file, from the name a `render`/`set :layout` names and the
    # folder `set :views` gives. Nil when the name carries an extension that is not `.html`. `bad` raises in
    # the caller's coordinates -- the declaration that named the view -- because that is the position the
    # emitted diagnostic can point at; the view's own line travels in the message.
    def self.rel(name, dir, bad:)
      n = name.to_s
      if n.empty? || n.start_with?("/") || n.include?("\0") || n.split("/").include?("..")
        bad.call("a view name is a path inside the DSL file's folder, without a leading /, without .., got #{n.inspect}")
      end
      base = dir.to_s.empty? ? n : "#{dir}/#{n}"
      return base if base.end_with?(".html")
      return nil if base.split("/").last.match?(EXT)

      "#{base}.html"
    end

    # Load and parse the view `name`: the file must be there (a view is read when the compiler runs, so it is
    # part of the source, not of the built crate) and it must be `.html` (`dir` is the folder `set :views`
    # named, `folder` the absolute folder of the DSL file or fragment that named the view).
    def self.load(name, dir, folder, bad:)
      rel = self.rel(name, dir, bad: bad)
      if rel.nil?
        bare = name.to_s.sub(EXT, "")
        bad.call("#{name.to_s.inspect} is not an `.html` file: the escaping context is inferred from the " \
                 "extension, as Askama does, so a view is only ever `.html`. Write `render :#{bare}` and the " \
                 "compiler reads #{dir}/#{bare}.html; a page whose `{{ }}` belongs to a client framework is a " \
                 "static asset, not a view")
      end
      real = File.expand_path(rel, folder)
      bad.call(not_found(rel, real)) unless File.file?(real) || Lsp::Sources[real]
      # An open editor buffer stands in for the file on disk, as it does for every other input the compiler
      # reads (Lsp::Sources): the language server then compiles the view the user is editing.
      text = Lsp::Sources[real] || File.read(real, encoding: "UTF-8")
      bad.call("#{rel} is not valid UTF-8 text; a view is read as its own text, so it must be valid text") unless text.valid_encoding?
      segments = parse(text, rel, bad: bad)
      decls = segments.select { |s| s["kind"] == "args" }
      if decls.size > 1
        bad.call("#{rel}:#{decls[1]['line']}: a file writes `{% args %}` once; the other is at line #{decls[0]['line']}")
      end
      segments -= decls
      names = read_names(segments)
      args = decls.first && decls.first["args"]
      check_args(args, names, segments, rel, decls.first["line"], bad: bad) if args
      Loaded.new(rel: rel, real: real, segments: segments, names: names,
                 yields: segments.any? { |s| s["kind"] == "yield" }, args: args,
                 fills: segments.select { |s| s["kind"] == "content_for" },
                 region_yields: flat(segments).select { |s| s["kind"] == "yield_region" })
    end

    # `{% args %}` against the markers: a partial that declares its arguments declares exactly the names its
    # markers read, so a marker reading an undeclared name and a declared name nothing reads are both refused.
    def self.check_args(args, names, segments, rel, line, bad:)
      declared = args.map { |a| a["name"] }
      if (undeclared = names - declared).any?
        name = undeclared.first
        at = flat(segments).find { |s| reads(s).include?(name) }["line"]
        bad.call("#{rel}:#{at}: `#{show(name)}` is read here but `{% args %}` (line #{line}) does not declare it; " \
                 "`{% args %}` lists exactly the names the markers read")
      end
      return if (unread = declared - names).empty?

      bad.call("#{rel}:#{line}: `{% args %}` declares `#{unread.first}` but no marker reads it; " \
               "`{% args %}` lists exactly the names the markers read")
    end

    # The parameter list of `{% args label:, hint: "" %}`, read as Ruby keyword parameters (Prism parses it
    # as `def _(label:, hint: "")`): `label:` is required, `hint: ""` has a literal default -- a string, an
    # integer or true/false, the values a partial call can pass. Anything else is refused with what is allowed.
    def self.args_decl(src, rel, line, bad:)
      allowed = "`{% args %}` takes keyword parameters only: `label:` is required, `hint: \"\"` has a default, " \
                "and a default is a string, an integer or true/false"
      res = Prism.parse("def _(#{src}\n); end")
      bad.call("#{rel}:#{line}: `{% args #{src.strip} %}` is not a parameter list; #{allowed}") unless res.errors.empty?
      params = res.value.statements.body.first.parameters
      return [] if params.nil?

      unless params.requireds.empty? && params.posts.empty? && params.rest.nil? && params.keyword_rest.nil? &&
             params.block.nil? && params.optionals.empty?
        bad.call("#{rel}:#{line}: `{% args #{src.strip} %}` has a parameter that is not a keyword; #{allowed}")
      end
      params.keywords.map do |k|
        name = k.name.to_s
        bad.call("#{rel}:#{line}: `#{name}` cannot be an argument name; #{allowed}") unless name.match?(NAME)
        next { "name" => name, "default" => nil } if k.is_a?(Prism::RequiredKeywordParameterNode)

        v = k.value
        default =
          case v
          when Prism::StringNode then { "kind" => "string", "text" => v.unescaped }
          when Prism::IntegerNode then { "kind" => "int", "text" => v.value.to_s }
          when Prism::TrueNode, Prism::FalseNode then { "kind" => "bool", "text" => v.slice }
          else bad.call("#{rel}:#{line}: the default of `#{name}:` is `#{v.slice}`, which is not a literal; #{allowed}")
          end
        { "name" => name, "default" => default }
      end
    end

    # The local names a view reads, in marker order: a plain marker's own name, and a `{{ partial }}`'s
    # bare-name argument values, which are the caller's locals the call resolves against. A `{% for %}`
    # reads the list it loops over; its loop variable is no local, so a marker of it reads nothing.
    def self.read_names(segments) = flat(segments).flat_map { |s| reads(s) }.uniq

    # Every segment in marker order, with a loop's or an `{% if %}`'s segments after the block itself. Both
    # branches of an `{% if %}` are here: the locals rule counts every name either one reads, whether or not
    # that branch is taken at run time.
    def self.flat(segments)
      segments.flat_map do |s|
        case s["kind"]
        when "for", "content_for" then [s] + flat(s["body"])
        when "if" then [s] + flat(s["then"]) + flat(s["else"])
        else [s]
        end
      end
    end

    # The locals one segment reads (see read_names).
    def self.reads(seg)
      case seg["kind"]
      when "partial" then seg["names"]
      when "for" then seg["over_field"] ? [] : [seg["over"]]
      when "if" then if_reads(seg)
      when "text", "yield", "yield_region", "content_for", "args", "csrf", "asset" then []
      when "t" then seg["args"].values.flat_map { |a| reads(a) }
      else [(seg["var"] ? nil : seg["name"]), seg["host"], seg["mentions"]].compact
      end
    end

    # The locals an `{% if %}` reads: its one name, the right side of `a == b`, or every name operand of a compound
    # or literal condition (a loop variable is no local).
    def self.if_reads(seg)
      if (cond = seg["cond"])
        return cond["terms"].flat_map { |t| [t["a"], t["b"]] }.compact.select { |o| o["name"] && !o["var"] }.map { |o| o["name"] }
      end

      [(seg["var"] ? nil : seg["name"]), (seg["eq"] && !seg["eq"]["var"] ? seg["eq"]["name"] : nil)].compact
    end

    # Why a view file is not there. A sibling that differs only in its extension is named, because that is the
    # extension rule seen from the other side: the escaping context is inferred from the extension (Askama's
    # idea), so `signup.erb` is not a view and is refused by name rather than read as HTML.
    def self.not_found(rel, real)
      dir = File.dirname(real)
      base = File.basename(real, ".html")
      sibling =
        begin
          File.directory?(dir) ? Dir.children(dir).sort.find { |c| c.start_with?("#{base}.") && File.file?(File.join(dir, c)) } : nil
        rescue SystemCallError
          nil
        end
      return "no view at #{rel}: a view is read at compile time and compiled into the emitted Rust, so the " \
             "file must be there when the compiler runs" unless sibling

      "#{rel} is not a view: #{File.dirname(rel)}/#{sibling} is there instead, and its extension is not " \
        "`.html`. The escaping context is inferred from the extension, as Askama does, so a view is only " \
        "ever `.html`"
    end

    # Split a view's text into segments, in order, keeping everything outside a marker verbatim. A refusal
    # names the view's own line, because a malformed marker is in the view and not in the DSL file; `bad`
    # still reports the position of the declaration, which is the only position a diagnostic has.
    def self.parse(text, rel, bad:)
      segments = []
      out = segments # the list a segment is added to: segments, or the body of the innermost open loop
      frames = []    # one frame per open `{% for %}` or `{% if %}`: { kind:, out:, seg:, else: }
      scope = { open: [], closed: [] } # the loop variables in scope, and those whose loop has ended
      helpers = [] # one entry per open `{% link_to %}` or `{% form_with %}`: { name:, line:, depth: }
      buf = +""
      flush = lambda do
        next if buf.empty?

        out << { "kind" => "text", "text" => buf }
        buf = +""
      end
      i = 0
      while (open = text.index(/\{\{|\{%/, i))
        buf << text[i...open]
        line = line_at(text, open)
        if text[open, 2] == "{{"
          close = close_brace(text, open + 2)
          bad.call("#{rel}:#{line}: the `{{` here is never closed; #{FORMS}") unless close
          flush.call
          seg = marker(mangle(text[(open + 2)...close]), rel, line, scope: scope, bad: bad)
          if seg["kind"] == "yield" && !frames.empty?
            bad.call("#{rel}:#{line}: `{{ yield }}` is a layout's child output, written once; it cannot sit inside a `{% for %}` or a `{% if %}`")
          end
          if seg["kind"] == "yield_region" && !frames.empty?
            bad.call("#{rel}:#{line}: `{{ yield :#{seg['name']} }}` is a layout's region, written once; it cannot sit inside a `{% for %}`, a `{% if %}` or a `{% content_for %}`")
          end
          if seg["kind"] == "image_tag"
            # not one segment: the tag's text around the fingerprinted path, which is an `asset` segment
            buf << seg["pre"]
            flush.call
            out << seg["asset"]
            buf << seg["post"]
            i = close + 2
            next
          end
          out << seg
          i = close + 2
        else
          close = text.index("%}", open + 2)
          bad.call("#{rel}:#{line}: the `{%` here is never closed; #{FORMS}") unless close
          directive = mangle(text[(open + 2)...close]).strip
          if directive == "raw"
            after, stop = raw_region(text, close + 2)
            if after.nil?
              bad.call("#{rel}:#{line}: this `{% raw %}` is never closed; a raw region ends with " \
                       "`{% endraw %}`, and what it holds is copied byte for byte")
            end
            buf << text[(close + 2)...stop]
            i = after
          elsif directive.match?(/\Afor(\s|\z)/)
            flush.call
            seg = for_directive(directive, rel, line, scope, bad: bad)
            out << seg
            frames << { kind: "for", out: out, seg: seg }
            out = seg["body"]
            scope[:open] << seg["var"]
            i = close + 2
          elsif directive.match?(/\Aif(\s|\z)/)
            flush.call
            seg = if_directive(directive, rel, line, scope, bad: bad)
            out << seg
            frames << { kind: "if", out: out, seg: seg, else: false }
            out = seg["then"]
            i = close + 2
          elsif directive.match?(/\A(link_to|form_with|button_to)(\s|\z)/)
            # Text expansion: the open tag is written here and re-read from `open`, so a `{{ }}` in a value is
            # tokenised as any other escaped local. No segment, no emitter change.
            name = directive[/\A\w+/]
            expansion = tag_helper_open(name, text[(open + 2)...close].strip.delete_prefix(name), rel, line, bad: bad)
            helpers << { name: name, line: line, depth: frames.size }
            text = text[0, open] + expansion + text[(close + 2)..]
            i = open
          elsif directive == "endlink_to" || directive == "endform_with" || directive == "endbutton_to"
            name = directive.delete_prefix("end")
            helper = helpers.last
            if helper.nil?
              bad.call("#{rel}:#{line}: `{% #{directive} %}` here has no `{% #{name} %}` before it")
            elsif helper[:name] != name
              bad.call("#{rel}:#{line}: `{% #{directive} %}` here closes the `{% #{helper[:name]} %}` of line #{helper[:line]}; close that with `{% end#{helper[:name]} %}` first")
            elsif helper[:depth] != frames.size
              bad.call("#{rel}:#{line}: `{% #{directive} %}` here is inside a `{% for %}`, `{% if %}` or `{% content_for %}` that the `{% #{name} %}` of line #{helper[:line]} is not in; close both in the same block")
            end
            helpers.pop
            buf << { "link_to" => "</a>", "form_with" => "</form>", "button_to" => "</button></form>" }[name]
            i = close + 2
          elsif directive.match?(/\Acontent_for(\s|\z)/)

            seg = content_for_directive(directive, rel, line, frames, bad: bad)
            flush.call
            out << seg
            frames << { kind: "content_for", out: out, seg: seg }
            out = seg["body"]
            i = close + 2
          elsif directive == "endcontent_for"
            frame = frames.last
            unless frame && frame[:kind] == "content_for"
              if frame
                bad.call("#{rel}:#{line}: `{% endcontent_for %}` here closes a `{% content_for %}` that is outside the open `{% #{frame[:kind]} %}`; close the `{% #{frame[:kind]} %}` with `{% end#{frame[:kind]} %}` first")
              end
              bad.call("#{rel}:#{line}: `{% endcontent_for %}` here has no `{% content_for %}` before it; a region is `{% content_for :nav %}...{% endcontent_for %}`")
            end
            flush.call
            frames.pop
            out = frame[:out]
            i = close + 2
          elsif directive.match?(/\Aelse(\s|\z)/)
            frame = frames.last
            unless frame && frame[:kind] == "if"
              bad.call("#{rel}:#{line}: `{% else %}` here has no `{% if %}` before it; an `{% else %}` sits between `{% if name %}` and `{% endif %}`")
            end
            if directive != "else"
              bad.call("#{rel}:#{line}: `{% #{directive} %}` takes nothing; an `{% else %}` is written on its own, between the two branches")
            end
            if frame[:else]
              bad.call("#{rel}:#{line}: this `{% else %}` is a second one for the same `{% if %}`; a conditional has one optional `{% else %}`")
            end
            flush.call
            frame[:else] = true
            out = frame[:seg]["else"]
            i = close + 2
          elsif directive.match?(/\Aelsif(\s|\z)/)
            bad.call("#{rel}:#{line}: `{% #{directive} %}` is not a directive: there is no `{% elsif %}`; a " \
                     "conditional is `{% if name %}...{% else %}...{% endif %}`, one condition and one optional else")
          elsif directive == "endif"
            frame = frames.last
            unless frame && frame[:kind] == "if"
              bad.call("#{rel}:#{line}: `{% endif %}` here has no `{% if %}` before it; a conditional is `{% if name %}...{% endif %}`")
            end
            flush.call
            frames.pop
            out = frame[:out]
            i = close + 2
          elsif directive == "endfor"
            frame = frames.last
            unless frame && frame[:kind] == "for"
              if frame
                bad.call("#{rel}:#{line}: `{% endfor %}` here closes a `{% for %}` that is outside the open `{% #{frame[:kind]} %}`; close the `{% #{frame[:kind]} %}` with `{% end#{frame[:kind]} %}` first")
              end
              bad.call("#{rel}:#{line}: `{% endfor %}` here has no `{% for %}` before it; a loop is `{% for x in xs %}...{% endfor %}`")
            end
            flush.call
            frames.pop
            out = frame[:out]
            scope[:open].pop
            scope[:closed] << frame[:seg]["var"]
            i = close + 2
          elsif directive.match?(/\Aargs(\s|\z)/)
            bad.call("#{rel}:#{line}: `{% args %}` declares the whole partial's arguments, so it sits outside any `{% for %}` or `{% if %}`") unless frames.empty?
            flush.call
            segments << { "kind" => "args", "line" => line, "args" => args_decl(directive.delete_prefix("args"), rel, line, bad: bad) }
            i = close + 2
            # A declaration alone on its line emits nothing, newline included, as an ERB comment line does under
            # Erubi's trim mode (a line holding only `<%# %>` leaves no blank line behind).
            if (open.zero? || text[open - 1] == "\n") && (nl = text[i..].match(/\A\r?\n/))
              i += nl[0].length
            end
          elsif directive == "endraw"
            bad.call("#{rel}:#{line}: `{% endraw %}` here has no `{% raw %}` before it; a raw region is " \
                     "`{% raw %}...{% endraw %}`")
          else
            bad.call("#{rel}:#{line}: `{% #{directive} %}` is not a directive: the only directives are " \
                     "`{% raw %}`, `{% endraw %}`, `{% args %}`, `{% for %}`, `{% endfor %}`, `{% if %}`, " \
                     "`{% else %}`, `{% endif %}`, `{% content_for %}`, `{% endcontent_for %}`, `{% link_to %}`, " \
                     "`{% endlink_to %}`, `{% form_with %}`, `{% endform_with %}`, `{% button_to %}` and `{% endbutton_to %}`. #{FORMS}")
          end
        end
      end
      buf << text[i..text.length] if i < text.length
      flush.call
      unless helpers.empty?
        bad.call("#{rel}:#{helpers.last[:line]}: this `{% #{helpers.last[:name]} %}` is never closed; it ends with `{% end#{helpers.last[:name]} %}`")
      end
      unless frames.empty?
        frame = frames.last
        seg = frame[:seg]

        if frame[:kind] == "content_for"
          bad.call("#{rel}:#{seg['line']}: this `{% content_for :#{seg['name']} %}` is never closed; a region ends with `{% endcontent_for %}`")
        elsif frame[:kind] == "if"
          shown = seg["field"] ? "#{seg['name']}.#{seg['field']}" : seg["name"]
          shown = seg["text"] if seg["cond"]
          shown = "#{shown} == #{seg['eq']['field'] ? "#{seg['eq']['name']}.#{seg['eq']['field']}" : seg['eq']['name']}" if seg["eq"]
          bad.call("#{rel}:#{seg['line']}: this `{% if #{shown} %}` is never closed; a conditional ends with `{% endif %}`")
        else
          bad.call("#{rel}:#{seg['line']}: this `{% for #{seg['var']} in ... %}` is never closed; a loop ends with `{% endfor %}`")
        end
      end
      segments
    end

    # The attributes `{% link_to %}` and `{% form_with %}` take besides `aria:` and `data:` (plain attributes of the tag).
    TAG_HELPER_OPTIONS = %w[class id title style role target rel tabindex name hidden].freeze
    FORM_WITH_OPTIONS = (%w[url method multipart accept_charset] + TAG_HELPER_OPTIONS).freeze
    FORM_METHODS = %w[post get dialog].freeze
    # `{% button_to %}` takes the verbs Rails writes: get is the form's own method, the rest ride a hidden `_method`.
    BUTTON_TO_METHODS = %w[post get patch put delete].freeze

    # One double-quoted string at the start of `s`: [inner, rest] or nil. A whole `{{ ... }}` marker may sit in it and
    # hold quotes of its own, so the closing quote is found by skipping markers rather than by `"[^"]*"`.
    def self.scan_tag_string(s)
      return nil unless s.start_with?('"')

      j = 1
      while j < s.length
        if s[j, 2] == "{{"
          stop = s.index("}}", j + 2)
          return nil unless stop

          j = stop + 2
        elsif s[j] == '"'
          return [s[1...j], s[(j + 1)..]]
        else
          j += 1
        end
      end
      nil
    end

    # `{% link_to "/path", class: "btn", data: { turbo_frame: "x" } %}` and `{% form_with url: "/path", method: "post" %}`
    # as the open tag Rails' helper writes, as text: `<a class="btn" data-turbo-frame="x" href="/path">` (href last, the
    # other attributes in the order given) or `<form action="/path" method="post">`. `rest` is the directive's text after
    # its name, with any `@` unmangled. A `{{ }}` marker in a value is kept as it is, so the parser reads it afterwards.
    def self.tag_helper_open(name, rest, rel, line, bad:)
      usage = case name
              when "link_to" then "`{% link_to \"/path\", class: \"btn\", data: { turbo_frame: \"x\" } %}`"
              when "button_to" then "`{% button_to \"/path\", method: \"delete\", class: \"btn\", data: { turbo_confirm: \"Sure?\" } %}`"
              else "`{% form_with url: \"/path\", method: \"post\", class: \"x\" %}`"
              end
      fail_with = ->(why) { bad.call("#{rel}:#{line}: `#{name}` #{why}, as in #{usage}") }
      allowed = { "link_to" => TAG_HELPER_OPTIONS, "button_to" => %w[method] + TAG_HELPER_OPTIONS, "form_with" => FORM_WITH_OPTIONS }[name]
      s = rest.strip
      path = nil
      if name == "link_to" || name == "button_to"
        path, s = scan_tag_string(s)
        fail_with.call("takes the path as a double-quoted string first") unless path
        s = s.strip
        fail_with.call("has `#{s}` where `, name: value` belongs") unless s.empty? || s.start_with?(",")
        s = s.delete_prefix(",").strip
      end
      pairs = []
      until s.empty?
        m = s.match(/\A([a-z_]+):\s*/)
        fail_with.call("has `#{s}` where `name: value` belongs") unless m
        key = m[1]
        s = m.post_match
        fail_with.call("gets `#{key}:` twice") if pairs.any? { |k, _| k == key }
        fail_with.call("does not take `#{key}:` (it takes #{(allowed + %w[aria data]).join(', ')})") unless allowed.include?(key) || %w[aria data].include?(key)
        if s.start_with?('"')
          value, s = scan_tag_string(s)
          fail_with.call("has a `\"` never closed in `#{key}:`") unless value
        elsif s.match?(/\Atrue(?=[\s,]|\z)/) && %w[hidden multipart].include?(key)
          value = true
          s = s.delete_prefix("true")
        elsif s.start_with?("{") && %w[aria data].include?(key)
          value = []
          s = s[1..].strip
          until s.start_with?("}")
            e = s.match(/\A([a-z_]+):\s*/)
            fail_with.call("has `#{s}` where `name: \"text\"` belongs in `#{key}:`") unless e
            v, s = scan_tag_string(e.post_match)
            fail_with.call("`#{key}:` takes `name: \"text\"` pairs") unless v
            value << [e[1], v]
            s = s.strip
            s = s[1..].strip if s.start_with?(",")
            fail_with.call("has a `{` never closed in `#{key}:`") if s.empty?
          end
          s = s[1..]
        else
          fail_with.call("`#{key}:` takes a double-quoted string#{%w[hidden multipart].include?(key) ? ', or true' : ''}#{%w[aria data].include?(key) ? ', or a `{ name: \"text\" }` hash' : ''}")
        end
        pairs << [key, value]
        s = s.strip
        fail_with.call("has `#{s}` where `, name: value` belongs") unless s.empty? || s.start_with?(",")
        s = s.delete_prefix(",").strip
      end
      if name == "form_with"
        pairs = pairs.flat_map do |key, value|
          case key
          when "url" then [["action", value]]
          when "accept_charset" then [["accept-charset", value]]
          when "multipart" then value == true ? [["enctype", "multipart/form-data"]] : []
          when "method"
            unless FORM_METHODS.include?(value)
              fail_with.call("takes `method:` #{FORM_METHODS.join(', ')} only; `#{value}` is written with `method: \"post\"` and a hand-written `<input type=\"hidden\" name=\"_method\" value=\"#{value}\">`")
            end
            [[key, value]]
          else [[key, value]]
          end
        end
      elsif name == "link_to"
        pairs << ["href", path]
      else
        verb = pairs.assoc("method")&.last || "post"
        unless BUTTON_TO_METHODS.include?(verb)
          fail_with.call("takes `method:` #{BUTTON_TO_METHODS.join(", ")} only, not `#{verb}`")
        end
        pairs = pairs.reject { |k, _| k == "method" } << ["type", "submit"]
        form = [["class", "button_to"], ["method", verb == "get" ? "get" : "post"], ["action", path]]
      end
      # A `{{ }}` marker is set aside while the attributes are written, so its quotes are not escaped.
      held = []
      keep = ->(str) { str.is_a?(String) ? str.gsub(/\{\{.*?\}\}/m) { |mk| held << mk; "\u0001#{held.size - 1}\u0001" } : str }
      pairs = pairs.map { |k, v| [k, v.is_a?(Array) ? v.map { |a, b| [a, keep.call(b)] }.to_h : keep.call(v)] }
      release = ->(str) { str.gsub(/\u0001(\d+)\u0001/) { held[$1.to_i] } }
      attrs = release.call(TagAttrs.write(pairs))
      if name == "button_to"
        # Rails' `button_to`: the form carries `class="button_to"`, a verb other than get/post rides a hidden `_method`,
        # and the options are the button's own attributes, `type="submit"` last.
        form_attrs = release.call(TagAttrs.write(form.map { |k, v| [k, keep.call(v)] }))
        hidden = %w[get post].include?(verb) ? "" : %(<input type="hidden" name="_method" value="#{verb}">)
        return "<form#{form_attrs}>#{hidden}<button#{attrs}>"
      end
      "#{name == 'link_to' ? '<a' : '<form'}#{attrs}>"
    end

    # One `{% content_for :name %}`: an empty region segment whose body parse fills in. A region is written
    # once at the top level of a view (the layout writes it where its `{{ yield :name }}` is), so it cannot sit
    # inside a `{% for %}`, an `{% if %}` or another `{% content_for %}`.
    def self.content_for_directive(directive, rel, line, frames, bad:)
      m = directive.match(/\Acontent_for\s+:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `{% #{directive} %}` is not a region; a region is `{% content_for :nav %}` " \
                 "... `{% endcontent_for %}`, named by a symbol")
      end
      unless frames.empty?
        inside = frames.last[:kind] == "content_for" ? "another `{% content_for %}`" : "a `{% #{frames.last[:kind]} %}`"
        bad.call("#{rel}:#{line}: `{% content_for :#{m[1]} %}` cannot sit inside #{inside}; a region is filled once, " \
                 "at the top level of the view")
      end
      { "kind" => "content_for", "name" => m[1], "line" => line, "body" => [] }
    end

    # One `{% for x in name %}` (or `{% for x in y.field %}` over a field of an enclosing loop variable `y`):
    # an empty loop segment whose body parse fills in. `x` is a new snake_case name, so it may not be an
    # open loop variable; whether it is a local is checked where the locals are known (Body#view_loop).
    def self.for_directive(directive, rel, line, scope, bad:)
      m = directive.match(/\Afor\s+(\S+)\s+in\s+(\S+)\z/)
      unless m
        bad.call("#{rel}:#{line}: `{% #{directive} %}` is not a loop; a loop is `{% for note in notes %}` " \
                 "... `{% endfor %}`, over one list")
      end
      var, over = m[1], m[2]
      unless var.match?(LOOP_VAR) && var != "yield"
        bad.call("#{rel}:#{line}: `#{var}` cannot be a loop variable: a loop variable is a new snake_case name, as in `{% for note in notes %}`")
      end
      if scope[:open].include?(var)
        bad.call("#{rel}:#{line}: the loop variable `#{var}` is already the variable of an enclosing `{% for %}`; a loop variable is a new name")
      end
      base, dot, field = over.partition(".")
      unless base.match?(NAME) && (dot.empty? || field.match?(NAME))
        bad.call("#{rel}:#{line}: `#{over}` is not a list to loop over; write a local's name (`{% for note in notes %}`) " \
                 "or a field of an enclosing loop variable (`{% for tag in note.tags %}`)")
      end
      outside = ->(name) { bad.call("#{rel}:#{line}: `#{name}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`") }
      if dot.empty?
        if scope[:open].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable, not a list; loop over one of its fields (`{% for #{var} in #{base}.field %}`)")
        end
        outside.call(base) if scope[:closed].include?(base)
        return { "kind" => "for", "var" => var, "over" => base, "over_field" => nil, "line" => line, "body" => [] }
      end
      unless scope[:open].include?(base)
        outside.call(base) if scope[:closed].include?(base)
        bad.call("#{rel}:#{line}: `#{over}` is not a list to loop over: `#{base}` is not a loop variable, and only a field of one is read with a dot")
      end
      { "kind" => "for", "var" => var, "over" => base, "over_field" => field, "line" => line, "body" => [] }
    end

    # One `{% if name %}`: the condition is one name -- a bool or nil-able local, or a bool or nil-able field
    # of an enclosing loop variable (or the bool loop variable itself). There are no expressions, comparisons
    # or negation; the branch is chosen by Ruby truthiness (nil and false are false) and nothing else. An
    # empty if segment whose `then` and `else` bodies the caller's parse fills in. Whether the name is a
    # bool at all is checked where the locals are known (Body#view_if).
    def self.if_directive(directive, rel, line, scope, bad:)
      m = directive.match(/\Aif(?:\s+(.+))?\z/)
      form = m && m[1] && m[1].strip
      unless form && !form.empty?
        bad.call("#{rel}:#{line}: `{% #{directive} %}` has no condition; a conditional is `{% if name %}` " \
                 "... `{% endif %}`, over one bool or nil-able name")
      end
      tokens = form.scan(COND_TOKEN)
      if tokens.include?("(") || tokens.include?(")")
        bad.call("#{rel}:#{line}: `{% if #{form} %}` has parentheses; #{COND_FORMS}")
      end
      joins = tokens.select { |t| t == "&&" || t == "||" }.uniq
      if joins.size > 1
        bad.call("#{rel}:#{line}: `{% if #{form} %}` mixes `&&` and `||`, and there are no parentheses to say which binds first; #{COND_FORMS}")
      end
      return cond_directive(form, tokens, joins.first, rel, line, scope, bad: bad) if joins.any?
      if form.match?(/\A#{NAMEISH}\s*==\s*#{NAMEISH}\z/) && form.split("==").none? { |s| %w[true false].include?(s.strip) }
        return equality_directive(form, rel, line, scope, bad: bad)
      end

      test = nil
      if form.include?("|") && tokens.none? { |t| t.start_with?("\"") }
        form, _, test = form.partition("|")
        form = form.strip
        test = test.strip
        profile = test[/\Asound\s+:([A-Za-z_][A-Za-z0-9_]*)\z/, 1]
        unless test == "all_emoji" || profile
          bad.call("#{rel}:#{line}: `{% if #{form}|#{test} %}`: `|all_emoji` (true when the HTML string `#{form}` has plain text that is only emoji) " \
                   "and `|sound :profile` (true when it is `/play NAME` for a sound the sanitizer declares) are the only condition filters")
        end
        test = "sound" if profile
      end
      base, dot, field = form.partition(".")
      if form == "yield"
        bad.call("#{rel}:#{line}: `{% if yield %}` is not a condition; `yield` is a layout's child output, not a local")
      end
      outside = ->(name) { bad.call("#{rel}:#{line}: `#{name}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`") }
      if form.match?(NAME)
        outside.call(form) if scope[:closed].include?(form)
        seg = { "kind" => "if", "name" => form, "field" => nil, "var" => scope[:open].include?(form),
                "line" => line, "then" => [], "else" => [] }
        seg["test"] = test if test
        seg["profile"] = profile if profile
        return seg
      end
      bad.call("#{rel}:#{line}: `|#{test}` reads a plain local, not a loop variable's field") if test
      outside.call(base) if base.match?(NAME) && scope[:closed].include?(base)
      if base.match?(NAME) && !dot.empty? && field.match?(NAME) && !tokens.include?("==") && !%w[empty? any? length size].include?(field)
        return { "kind" => "if", "name" => base, "field" => field, "var" => scope[:open].include?(base),
                 "line" => line, "then" => [], "else" => [] }
      end
      cond_directive(form, tokens, nil, rel, line, scope, bad: bad)
    end

    # Compare, test and negate: the operators of a condition that is more than one name.
    COND_TOKEN = /"[^"]*"|-?\d+|[A-Za-z_][A-Za-z0-9_]*\??|==|!=|<=|>=|&&|\|\||[<>!.()]|\S/
    NAMEISH = /[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?/
    COND_FORMS = "a condition is one or more terms joined by `&&` or by `||` (not both: there are no parentheses), left to right; " \
                 "a term is `name`, `!name`, `a == b` or `a != b` (a name, a \"string\", an integer or true/false on each side), " \
                 "`a < b`, `a <= b`, `a > b` or `a >= b` (integers), `name.empty?` (string or list), `name.any?` (list) " \
                 "or `name.length` / `name.size` (string or list) in a comparison; a name is a local, `local.field` of a record, " \
                 "or a loop variable and its field".freeze
    COND_METHODS = %w[empty? any? length size].freeze

    # `{% if a != b %}`, `{% if !a %}`, `{% if n > 3 && ok %}` ...: the condition as a list of terms joined by
    # `join` (`&&`, `||`, or nil for one term). A term is `{ "t" => "test" | "not" | "cmp", "a" =>, "b" =>, "op" => }`
    # over operands (a name with an optional field and method, or a literal). Types are checked where the locals
    # are known (Body#cond_expr). The segment has no name of its own: Views.if_reads lists what it reads.
    def self.cond_directive(form, tokens, join, rel, line, scope, bad:)
      groups = [[]]
      tokens.each { |t| join && t == join ? groups << [] : groups.last << t }
      terms = groups.map { |g| cond_term(g, form, rel, line, scope, bad: bad) }
      { "kind" => "if", "name" => nil, "field" => nil, "var" => false, "text" => form,
        "cond" => { "join" => join, "terms" => terms }, "line" => line, "then" => [], "else" => [] }
    end

    def self.cond_term(tokens, form, rel, line, scope, bad:)
      no = ->(why) { bad.call("#{rel}:#{line}: `{% if #{form} %}` is not a condition: #{why}; #{COND_FORMS}") }
      no.call("a term is empty (a `&&`, `||` or comparison with nothing beside it)") if tokens.empty?
      neg = tokens.first == "!"
      tokens = tokens.drop(1) if neg
      cmps = tokens.each_index.select { |i| %w[== != < <= > >=].include?(tokens[i]) }
      no.call("it has more than one comparison (`==`, `!=`, `<`, `<=`, `>`, `>=`) in one term") if cmps.size > 1
      if cmps.empty?
        return { "t" => neg ? "not" : "test", "a" => cond_operand(tokens, form, rel, line, scope, no, bad) }
      end
      no.call("`!` cannot be put before a comparison; write the opposite comparison (`a != b`)") if neg
      i = cmps.first
      { "t" => "cmp", "op" => tokens[i], "a" => cond_operand(tokens[0...i], form, rel, line, scope, no, bad),
        "b" => cond_operand(tokens[(i + 1)..], form, rel, line, scope, no, bad) }
    end

    def self.cond_operand(tokens, form, rel, line, scope, no, bad)
      one = tokens.first.to_s
      return { "lit" => "str", "text" => one[1...-1] } if tokens.size == 1 && one.match?(/\A"[^"]*"\z/)
      return { "lit" => "int", "text" => one } if tokens.size == 1 && one.match?(/\A-?\d+\z/)
      return { "lit" => "bool", "text" => one } if tokens.size == 1 && %w[true false].include?(one)

      shape = tokens.each_with_index.all? { |t, i| i.odd? ? t == "." : t.match?(/\A[A-Za-z_][A-Za-z0-9_]*\??\z/) }
      unless shape && tokens.size.odd? && tokens.size <= 5 && !tokens[0].end_with?("?")
        no.call("`#{tokens.join}` is not a name, a literal (\"text\", an integer, true or false), `local.field` or a method (#{COND_METHODS.join(", ")})")
      end
      names = tokens.each_slice(2).map(&:first)
      base = names[0]
      no.call("`yield` is a layout's child output, not a local") if base == "yield"
      if scope[:closed].include?(base)
        bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`")
      end
      method = nil
      method = names.pop if names.size > 1 && COND_METHODS.include?(names.last) && (names.last.end_with?("?") || names.size == 3)
      if names.size > 2 || names.any? { |n| n.end_with?("?") }
        no.call("`#{tokens.join}` is not `local`, `local.field` or either followed by a method (#{COND_METHODS.join(", ")})")
      end
      { "name" => base, "field" => names[1], "method" => method, "var" => scope[:open].include?(base) }
    end

    # `{% if a == b %}`: equality between two names, each a local, a loop variable or a field of one. The
    # segment is the left name as a one-name condition has it, plus `eq`, the right name in the same shape.
    # Whether the two have one scalar type is checked where the locals are known (Body#if_equality).
    def self.equality_directive(form, rel, line, scope, bad:)
      sides = form.split("==", -1)
      if sides.size != 2
        bad.call("#{rel}:#{line}: `{% if #{form} %}` has more than one `==`; a condition is one name, or `a == b` between two names")
      end
      names = sides.map do |text|
        text = text.strip
        base, dot, field = text.partition(".")
        side =
          if text.match?(NAME)
            { "name" => text, "field" => nil, "var" => scope[:open].include?(text) }
          elsif base.match?(NAME) && !dot.empty? && field.match?(NAME)
            { "name" => base, "field" => field, "var" => scope[:open].include?(base) }
          end
        if base.match?(NAME) && scope[:closed].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`")
        end
        side or bad.call("#{rel}:#{line}: `{% if #{form} %}`: `#{text}` is not a name; a condition is one name, or `a == b` between " \
                         "two names (a local, or a loop variable's field `x.field`), with no literal, call, filter or negation")
      end
      { "kind" => "if", "name" => names[0]["name"], "field" => names[0]["field"], "var" => names[0]["var"], "eq" => names[1],
        "line" => line, "then" => [], "else" => [] }
    end

    # The end of a raw region: the next `{% endraw %}` after `from`, as [the position after it, the position
    # it starts at]. A `{%` inside the region that is not `endraw` is text like any other, so one client
    # framework's template syntax may hold another's. [nil, nil] when the region never closes.
    def self.raw_region(text, from)
      j = from
      while (k = text.index("{%", j))
        m = text.index("%}", k + 2)
        break if m.nil?

        return [m + 2, k] if text[(k + 2)...m].strip == "endraw"

        j = m + 2
      end
      [nil, nil]
    end

    # The 1-based line of an offset in the view's own text, for a message that points into the view.
    def self.line_at(text, at) = text[0...at].count("\n") + 1

    # One `{{ ... }}` marker: `name` (escaped), `name|raw` (unescaped), `name|sanitize` (cleaned HTML; `name|sanitize :profile`
    # with the allowlist a top-level `sanitizer :profile` declares), `name|editable :profile, host: h, mentions: m` (the
    # editor's `value="..."` attribute for a body, drawn with that sanitizer's attachment partials),
    # `yield` or `partial`. The body holds no expression -- a name is a local, `|raw` and `|sanitize` are the
    # only filters and a partial takes literals and bare names -- so anything else is refused with the forms
    # rather than parsed as Ruby.
    def self.marker(text, rel, line, bad:, scope: NO_SCOPE)
      form = text.strip
      return partial(form, rel, line, scope, bad: bad) if form.match?(/\Apartial\s*:/)
      return { "kind" => "csrf", "line" => line } if form == "csrf_token"
      return asset_path_marker(form, rel, line, bad: bad) if form.match?(/\Aasset_path(\s|\z)/)
      return image_tag_marker(form, rel, line, bad: bad) if form.match?(/\Aimage_tag(\s|\z)/)
      return t_marker(form, rel, line, scope, bad: bad) if form.match?(/\At\s+"/)
      return signed_global_id_marker(form, rel, line, scope, bad: bad) if form.match?(/\Arails_signed_global_id(\s|\z)/)
      return signed_id_marker(form, rel, line, scope, bad: bad) if form.match?(/\Arails_signed_id(\s|\z)/)
      return variation_marker(form, rel, line, scope, bad: bad) if form.match?(/\Aactive_storage_variation(\s|\z)/)
      return blob_id_marker(form, rel, line, scope, bad: bad) if form.match?(/\Aactive_storage_blob_id(\s|\z)/)

      return yield_region(form, rel, line, bad: bad) if form.match?(/\Ayield[\s:]/)

      if form.include?("|")
        name, _, filter = form.partition("|")
        name = name.strip
        filter = filter.strip
        profile = nil
        host = nil
        mentions = nil
        if (m = filter.match(/\A(sanitize|editable)\s+:([A-Za-z_][A-Za-z0-9_]*)(?:\s*,\s*host:\s*([A-Za-z_][A-Za-z0-9_]*))?(?:\s*,\s*mentions:\s*([A-Za-z_][A-Za-z0-9_]*))?\z/))
          filter = m[1]
          profile = m[2]
          host = m[3]
          mentions = m[4]
        end
        unless %w[raw sanitize editable].include?(filter)
          bad.call("#{rel}:#{line}: `|#{filter}` is not a filter; `|raw`, `|sanitize` and `|editable` are the only ones " \
                   "(`{{ #{name}|raw }}` writes the value with no escaping, `{{ #{name}|sanitize }}` cleans it as HTML, " \
                   "`{{ #{name}|sanitize :profile }}` cleans it with a declared `sanitizer :profile`, " \
                   "`{{ #{name}|editable :profile, host: base_url, mentions: users }}` writes the editor's `value=\"...\"` attribute for a body). #{FORMS}")
        end
        seg = named(name, filter, rel, line, scope, bad: bad)
        seg["profile"] = profile if profile
        seg["host"] = host if host # the local holding the request host (a sanitizer that renders attachments needs it)
        seg["mentions"] = mentions if mentions # the local holding the users a sanitizer that draws mentions looks up
        return seg
      end
      return { "kind" => "yield", "line" => line } if form == "yield"

      named(form, "escaped", rel, line, scope, bad: bad)
    end

    # One `{{ yield :nav }}`: the markup the page filled with `{% content_for :nav %}`, empty when it filled none.
    def self.yield_region(form, rel, line, bad:)
      m = form.match(/\Ayield\s+:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `{{ #{form} }}` is not a marker; a layout writes the page with `{{ yield }}` and " \
                 "one of its named regions with `{{ yield :nav }}`, a symbol with no filter")
      end
      { "kind" => "yield_region", "name" => m[1], "line" => line }
    end

    # One `{{ t ".title" }}` or `{{ t "greeting", name: user_name }}`: Rails' translation lookup, written escaped like any
    # other string. The key is a double-quoted string (a leading `.` is Rails' lazy form, relative to this view's path),
    # each keyword is a local or a loop variable's field, read exactly as `{{ name }}` reads it. Whether the key is in the
    # locale files and the keywords match the text's `%{name}`s is checked where the render is compiled (Body#i18n_call).
    def self.t_marker(form, rel, line, scope, bad:)
      rest = form.sub(/\At\s+/, "")
      name = /[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?/
      unless rest.match?(/\A"[^"]+"(?:\s*,\s*[a-z_][a-z0-9_]*:\s*#{name})*\z/)
        bad.call("#{rel}:#{line}: `t` takes a double-quoted key and keywords naming locals, as in " \
                 "`{{ t \".title\" }}` or `{{ t \"greeting\", name: user_name }}`")
      end
      key = rest[/\A"([^"]+)"/, 1]
      args = {}
      rest.scan(/,\s*([a-z_][a-z0-9_]*):\s*(#{name})/) do |arg, value|
        bad.call("#{rel}:#{line}: `t` passes `#{arg}:` twice") if args.key?(arg)
        args[arg] = named(value, "escaped", rel, line, scope, bad: bad)
      end
      { "kind" => "t", "key" => key, "args" => args, "line" => line }
    end

    # One `{{ asset_path "campfire.css" }}`: a file under the one `static ... digest: true` mount. The path
    # is relative to that mount's directory, as a double-quoted string with no expressions -- the digest is
    # computed at compile time, so there is nothing to compute here. Whether the mount exists and has the
    # file is checked where the render is compiled (Body#segment_parts), with the view's own line.
    def self.asset_path_marker(form, rel, line, bad:)
      rest = form.delete_prefix("asset_path").strip
      m = rest.match(/\A"([^"]*)"\z/)
      unless m
        bad.call("#{rel}:#{line}: `asset_path` takes a file's path as a double-quoted string, as in " \
                 "`{{ asset_path \"campfire.css\" }}`; the path is relative to a `static ... digest: true` directory")
      end
      name = m[1]
      if name.empty? || name.start_with?("/") || name.include?("\0") || name.split("/").include?("..")
        bad.call("#{rel}:#{line}: `#{name}` is not a file under the digest mount's directory: an asset_path " \
                 "is relative, without a leading / and without ..")
      end
      { "kind" => "asset", "name" => name, "line" => line }
    end

    # The options `{{ image_tag }}` takes besides `size:`, `aria:` and `data:`: plain attributes of an `<img>`.
    IMAGE_TAG_OPTIONS = %w[alt class id title style role loading decoding width height hidden].freeze
    IMAGE_TAG_VALUE = /"([^"]*)"|(-?\d+)/

    # One `{{ image_tag "person-add.svg", size: 20, class: "colorize--black", aria: { hidden: "true" } }}`: Rails'
    # `image_tag` of a file under the digest mount, written at compile time as the bytes Rails writes: the options in
    # the order given (`aria:`/`data:` hashes as `aria-hidden="true"` in place, `_` becoming `-`), then `src`, then
    # the `width`/`height` of `size:` (`20` or `"20x30"`), the tag closed with ` />`, every value escaped as Rails
    # escapes it. Values are double-quoted strings or integers, literal; the file is checked as `asset_path` checks
    # it. The marker is not one segment but the text around an `asset` segment: { "kind" => "image_tag", pre, asset, post }.
    def self.image_tag_marker(form, rel, line, bad:)
      usage = "as in `{{ image_tag \"person-add.svg\", size: 20, class: \"colorize--black\", aria: { hidden: \"true\" } }}` " \
              "(a file under the digest mount, then options as `name: \"text\"` or `name: 7`, or `hidden: true`; `aria:` and `data:` take a " \
              "`{ ... }` of the same, with a space before its closing brace; options: size, #{IMAGE_TAG_OPTIONS.join(', ')}, aria, data)"
      rest = form.delete_prefix("image_tag").strip
      m = rest.match(/\A"([^"]*)"/)
      bad.call("#{rel}:#{line}: `image_tag` takes a file's path as a double-quoted string first, #{usage}") unless m
      asset = asset_path_marker("asset_path \"#{m[1]}\"", rel, line, bad: bad)
      rest = m.post_match
      attrs = []
      size = nil
      seen = []
      until rest.strip.empty?
        m = rest.match(/\A\s*,\s*([a-z_]+):\s*/)
        bad.call("#{rel}:#{line}: `image_tag` has `#{rest.strip}` where `, name: value` belongs, #{usage}") unless m
        key = m[1]
        rest = m.post_match
        bad.call("#{rel}:#{line}: `image_tag` gets `#{key}:` twice") if seen.include?(key)
        seen << key
        if %w[aria data].include?(key)
          h = rest.match(/\A\{([^{}]*)\}/)
          bad.call("#{rel}:#{line}: `image_tag` `#{key}:` takes a `{ name: \"text\" }` hash closed by `}` (leave a space before the `}}` that ends the marker), #{usage}") unless h
          rest = h.post_match
          inner = h[1]
          until inner.strip.empty?
            e = inner.match(/\A\s*([a-z_]+):\s*#{IMAGE_TAG_VALUE}\s*(?:,|\z)/)
            bad.call("#{rel}:#{line}: `image_tag` `#{key}:` holds `#{inner.strip}` where `name: \"text\"` belongs, #{usage}") unless e
            attrs << ["#{key}-#{e[1].tr('_', '-')}", e[2] || e[3]]
            inner = e.post_match
          end
          next
        end
        if key == "hidden"
          t = rest.match(/\Atrue(?=[\s,]|\z)/)
          bad.call("#{rel}:#{line}: `image_tag` `hidden:` takes `true`, #{usage}") unless t
          rest = t.post_match
          attrs << [key, true]
          next
        end
        v = rest.match(/\A#{IMAGE_TAG_VALUE}/)
        bad.call("#{rel}:#{line}: `image_tag` `#{key}:` takes a double-quoted string or an integer, #{usage}") unless v
        rest = v.post_match
        value = v[1] || v[2]
        if key == "size"
          dims = value.match(/\A(\d+)x(\d+)\z/)&.captures || (value.match?(/\A\d+\z/) ? [value, value] : nil)
          bad.call("#{rel}:#{line}: `image_tag` `size:` is `20` or `\"20x30\"`, #{usage}") unless dims
          size = dims
        elsif IMAGE_TAG_OPTIONS.include?(key)
          attrs << [key, value]
        else
          bad.call("#{rel}:#{line}: `image_tag` has no option `#{key}:`, #{usage}")
        end
      end
      if size && seen.intersect?(%w[width height])
        bad.call("#{rel}:#{line}: `image_tag` takes `size:` or `width:`/`height:`, not both")
      end
      pre = "<img#{TagAttrs.write(attrs)} src=\""
      post = +'"'
      post << %( width="#{size[0]}" height="#{size[1]}") if size
      post << " />"
      { "kind" => "image_tag", "pre" => pre, "asset" => asset, "post" => post }
    end

    # One `{{ rails_signed_id user_id, purpose: "user/avatar", secret: :secret_key }}`: the Rails 8 signed id
    # (`record.signed_id(purpose:)`) of an integer local, written as its token. The same token the body call
    # `rails_signed_id_for` makes, for a value that is only known where a view is written (an avatar partial
    # inside a loop). The purpose is a string with no quotes in it, the secret a setting name; whether the
    # local is an integer and the setting is a required string is checked where the render is compiled.
    def self.signed_id_marker(form, rel, line, scope, bad:)
      rest = form.delete_prefix("rails_signed_id").strip
      m = rest.match(/\A([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)\s*,\s*purpose:\s*"([^"]+)"\s*,\s*secret:\s*:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `rails_signed_id` takes an integer local (or a loop variable's field), a purpose and a " \
                 "secret setting, as in `{{ rails_signed_id user_id, purpose: \"user/avatar\", secret: :secret_key }}`")
      end
      base, dot, field = m[1].partition(".")
      if dot.empty?
        if scope[:closed].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`")
        end
        if scope[:open].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable, not an integer; sign one of its fields (`{{ rails_signed_id #{base}.id, ... }}`)")
        end
        return { "kind" => "signed_id", "name" => base, "field" => nil, "purpose" => m[2], "secret" => m[3], "line" => line }
      end
      unless scope[:open].include?(base)
        bad.call("#{rel}:#{line}: `#{m[1]}` is not an integer to sign: `#{base}` is not a loop variable, and only a field of one is read with a dot")
      end
      { "kind" => "signed_id", "name" => base, "field" => field, "var" => true, "purpose" => m[2], "secret" => m[3], "line" => line }
    end

    # One `{{ rails_signed_global_id "User", user.id, app: "campfire", purpose: "attachable", secret: :secret_key }}`:
    # `record.attachable_sgid`, the signed GlobalID an Action Text mention attachment and an autocomplete
    # prompt item carry. The model and app are string literals, the purpose optional ("attachable"); the id is
    # an integer local or a loop variable's field, checked where the render is compiled.
    def self.signed_global_id_marker(form, rel, line, scope, bad:)
      rest = form.delete_prefix("rails_signed_global_id").strip
      m = rest.match(/\A"([^"]+)"\s*,\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)\s*,\s*app:\s*"([^"]+)"(?:\s*,\s*purpose:\s*"([^"]+)")?\s*,\s*secret:\s*:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `rails_signed_global_id` takes a model, an integer local or loop field, `app:`, an optional `purpose:` and a secret setting, as in " \
                 "`{{ rails_signed_global_id \"User\", user.id, app: \"campfire\", secret: :secret_key }}`")
      end
      base, dot, field = m[2].partition(".")
      if dot.empty?
        if scope[:closed].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`")
        end
        if scope[:open].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable, not an integer; sign one of its fields (`{{ rails_signed_global_id \"#{m[1]}\", #{base}.id, ... }}`)")
        end
        return { "kind" => "signed_global_id", "model" => m[1], "name" => base, "field" => nil, "app" => m[3], "purpose" => m[4] || "attachable", "secret" => m[5], "line" => line }
      end
      unless scope[:open].include?(base)
        bad.call("#{rel}:#{line}: `#{m[2]}` is not an integer to sign: `#{base}` is not a loop variable, and only a field of one is read with a dot")
      end
      { "kind" => "signed_global_id", "model" => m[1], "name" => base, "field" => field, "var" => true, "app" => m[3], "purpose" => m[4] || "attachable", "secret" => m[5], "line" => line }
    end

    # One `{{ active_storage_variation format, resize_to_limit: [1200, 800], secret: :secret_key }}`: the signed
    # variation key Active Storage puts in a representation URL (`ActiveStorage::Variation#key`), for the string
    # local (or loop variable field) `format` and the two integer limits. Whether the local is a string and the
    # setting is a required string is checked where the render is compiled.
    def self.variation_marker(form, rel, line, scope, bad:)
      rest = form.delete_prefix("active_storage_variation").strip
      m = rest.match(/\A([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)\s*,\s*resize_to_limit:\s*\[\s*(\d+)\s*,\s*(\d+)\s*\]\s*,\s*secret:\s*:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `active_storage_variation` takes a string local (or a loop variable's field), the " \
                 "limits and a secret setting, as in `{{ active_storage_variation format, resize_to_limit: [1200, 800], secret: :secret_key }}`")
      end
      base, dot, field = m[1].partition(".")
      limit = [m[2].to_i, m[3].to_i]
      if dot.empty?
        if scope[:closed].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`")
        end
        if scope[:open].include?(base)
          bad.call("#{rel}:#{line}: `#{base}` is a loop variable, not a string; use one of its fields (`{{ active_storage_variation #{base}.format, ... }}`)")
        end
        return { "kind" => "variation", "name" => base, "field" => nil, "limit" => limit, "secret" => m[4], "line" => line }
      end
      unless scope[:open].include?(base)
        bad.call("#{rel}:#{line}: `#{m[1]}` is not a string: `#{base}` is not a loop variable, and only a field of one is read with a dot")
      end
      { "kind" => "variation", "name" => base, "field" => field, "var" => true, "limit" => limit, "secret" => m[4], "line" => line }
    end

    # One `{{ active_storage_blob_id blob.id, secret: :secret_key }}`: `blob.signed_id`, the token of a blob in an
    # Active Storage URL (signed by ActiveStorage.verifier, so not a record `rails_signed_id`). The integer local or
    # loop variable field is checked where the render is compiled.
    def self.blob_id_marker(form, rel, line, scope, bad:)
      rest = form.delete_prefix("active_storage_blob_id").strip
      m = rest.match(/\A([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?)\s*,\s*secret:\s*:([A-Za-z_][A-Za-z0-9_]*)\z/)
      unless m
        bad.call("#{rel}:#{line}: `active_storage_blob_id` takes an integer local (or a loop variable's field) and a secret " \
                 "setting, as in `{{ active_storage_blob_id blob_id, secret: :secret_key }}`")
      end
      base, dot, field = m[1].partition(".")
      if dot.empty?
        bad.call("#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`") if scope[:closed].include?(base)
        bad.call("#{rel}:#{line}: `#{base}` is a loop variable, not an integer; use one of its fields") if scope[:open].include?(base)
        return { "kind" => "blob_id", "name" => base, "field" => nil, "secret" => m[2], "line" => line }
      end
      bad.call("#{rel}:#{line}: `#{m[1]}` is not an integer: `#{base}` is not a loop variable") unless scope[:open].include?(base)
      { "kind" => "blob_id", "name" => base, "field" => field, "var" => true, "secret" => m[2], "line" => line }
    end

    # One `{{ partial :name, key: value, ... }}`: the partial to inline and its flat arguments. An argument

    # value is a literal -- a string, an integer or true/false -- or a bare name, which is a local of the
    # caller that holds the marker; there are no expressions and no nesting. The arguments are exactly the
    # names the partial's own markers read, checked when the partial is loaded (Body#expand_partial).
    def self.partial(form, rel, line, scope, bad:)
      rest = form.delete_prefix("partial")
      m = rest.match(/\A\s*:([A-Za-z_][A-Za-z0-9_]*)/)
      unless m
        bad.call("#{rel}:#{line}: `partial` takes the partial's name as a symbol, as in " \
                 "`{{ partial :field, label: \"Name\" }}`; the name is `field.html` beside the views")
      end
      args = partial_args(rest[m.end(0)..] || "", rel, line, scope, bad: bad)
      { "kind" => "partial", "name" => m[1], "args" => args, "line" => line,
        "names" => args.filter_map { |a| a["value"]["text"] if a["value"]["kind"] == "name" && !a["value"]["var"] } }
    end

    # The `key: value` list after a partial's name, comma-separated. An empty list is legal: a partial whose
    # markers read nothing takes no arguments. A key is a bare word, and the same key twice is refused here.
    def self.partial_args(rest, rel, line, scope, bad:)
      args = []
      seen = {}
      s = rest
      until s.empty?
        s = s.lstrip
        break if s.empty?

        unless s.start_with?(",")
          bad.call("#{rel}:#{line}: a partial's arguments are a flat `key: value` list separated by commas, " \
                   "as in `{{ partial :field, label: \"Name\" }}`")
        end
        s = (s[1..] || "").lstrip
        m = s.match(/\A([A-Za-z_][A-Za-z0-9_]*)\s*:/)
        unless m
          bad.call("#{rel}:#{line}: an argument is named by a bare word and a colon, as in `label: \"Name\"`")
        end
        key = m[1]
        value, s = partial_value((s[m.end(0)..] || ""), rel, line, scope, bad: bad)
        bad.call("#{rel}:#{line}: duplicate partial argument `#{key}`") if seen.key?(key)

        seen[key] = true
        args << { "name" => key, "value" => value }
      end
      args
    end

    # One argument value: a double-quoted string (no escape sequences -- the marker is text, not Ruby), an
    # integer, true/false, or a bare name that resolves among the caller's locals -- or, inside a `{% for %}`,
    # the loop variable `x` or its field `x.field`. Returns [the value, what follows it].
    def self.partial_value(s, rel, line, scope, bad:)
      s = s.lstrip
      if s.start_with?('"')
        close = s.index('"', 1)
        bad.call("#{rel}:#{line}: this string is never closed; a partial's string value is double-quoted " \
                 "with no escape sequences, as in label: \"Name\"") if close.nil?
        [{ "kind" => "string", "text" => s[1...close] }, s[(close + 1)..] || ""]
      elsif (m = s.match(/\A-?[0-9]+\b/))
        [{ "kind" => "int", "text" => m[0] }, s[m.end(0)..] || ""]
      elsif (m = s.match(/\A(true|false)\b/))
        [{ "kind" => "bool", "text" => m[0] }, s[m.end(0)..] || ""]
      elsif (m = s.match(/\A[A-Za-z_][A-Za-z0-9_]*/))
        rest = s[m.end(0)..] || ""
        unless scope[:open].include?(m[0])
          # `page.name`: a field of a record local.
          dotted = rest.match(/\A\.([A-Za-z_][A-Za-z0-9_]*)/)
          return [{ "kind" => "name", "text" => m[0] }, rest] unless dotted

          return [{ "kind" => "name", "text" => m[0], "field" => dotted[1] }, rest[dotted.end(0)..] || ""]
        end

        field = rest.match(/\A\.([A-Za-z_][A-Za-z0-9_]*)/)
        [{ "kind" => "name", "text" => m[0], "var" => true, "field" => field && field[1] }, field ? rest[field.end(0)..] || "" : rest]
      else
        bad.call("#{rel}:#{line}: a partial's argument value is a string, a number, true/false or a bare " \
                 "name (a local of the caller), not an expression")
      end
    end

    # The `}}` that ends a `{{ ... }}` marker: the first one that is not inside a double-quoted string, so a
    # partial's `label: "a }} b"` is one argument and not an early end. Character offsets, as parse's are;
    # nil when the marker never closes.
    def self.close_brace(text, from)
      j = from
      while j < text.length
        case text[j]
        when '"'
          j += 1
          j += 1 while j < text.length && text[j] != '"'
          j += 1
        when "}"
          return j if text[j, 2] == "}}"

          j += 1
        else
          j += 1
        end
      end
      nil
    end

    # A marker naming a local. `yield` is not a local but the layout's child output, so the filtered spelling
    # of it is refused too; its plain form is handled by `marker` above.
    def self.named(name, kind, rel, line, scope, bad:)
      if name == "csrf_token"
        bad.call("#{rel}:#{line}: `{{ csrf_token }}` takes no filter; write it on its own, as a form's " \
                 "`authenticity_token` value")
      end
      if name == "yield"
        bad.call("#{rel}:#{line}: `{{ yield }}` is a layout's child output, not a local; write it with no filter, in a layout")
      end
      base, dot, field = name.partition(".")
      outside = "#{rel}:#{line}: `#{base}` is a loop variable used outside its `{% for %}`; it exists only between `{% for %}` and `{% endfor %}`"
      if !dot.empty? && base.match?(NAME) && (scope[:open].include?(base) || scope[:closed].include?(base))
        bad.call(outside) unless scope[:open].include?(base)
        unless field.match?(NAME)
          bad.call("#{rel}:#{line}: `{{ #{name} }}` has more than one dot; a loop variable is read as `{{ #{base} }}` or `{{ #{base}.field }}`")
        end
        return { "kind" => kind, "name" => base, "field" => field, "var" => true, "line" => line }
      end
      if name.match?(NAME) && scope[:open].include?(name)
        return { "kind" => kind, "name" => name, "field" => nil, "var" => true, "line" => line }
      end
      bad.call(outside) if name.match?(NAME) && scope[:closed].include?(name)
      if !dot.empty? && base.match?(NAME) && field.match?(NAME)
        # `{{ page.name }}`: a field of a record local, checked where the locals are known (Body#record_marker).
        return { "kind" => kind, "name" => base, "field" => field, "var" => false, "line" => line }
      end
      bad.call("#{rel}:#{line}: `{{ #{name} }}` is not a marker; #{FORMS}") unless name.match?(NAME)

      { "kind" => kind, "name" => name, "line" => line }
    end
  end
end
