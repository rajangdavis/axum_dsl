# frozen_string_literal: true

# Compile-time form helpers, `turbo_frame_tag`, `dom_id` and `form_with multipart:` (docs/views.md).
# Each case compiles a small DSL string beside its view and asserts on the emitted Rust or on the refusal.
# No cargo and no HTTP.
#
#   ruby -Ilib test/test_form_helpers.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestFormHelpers < Minitest::Test
  HEAD = <<~RB
    server "forms", version: "0.1.0"
    set :port, 8080
  RB

  PARAMS = <<~RB
    params :Post do
      field :id, :i64
      field :title, :string
      field :body, :string
      field :status, :string
      field :priority, :i64
      field :published, :bool
    end

    params :Page do
      field :title, :string
      field :body, :string
      field :status, :string
      field :priority, :i64
      field :published, :bool
      field :locked, :bool
      field :frame_id, :string
      field :post, :Post
      field :posts, list(:Post)
    end
  RB

  BARE = %(get "/" do\n  render :home\nend\n)

  def compile(view, body: BARE, extra: "")
    Dir.mktmpdir("forms") do |dir|
      FileUtils.mkdir_p(File.join(dir, "views"))
      File.write(File.join(dir, "views", "home.html"), view)
      file = File.join(dir, "forms.axum.rb")
      File.write(file, HEAD + extra + body)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  def compile_with_page(view, locals:)
    mapped = locals.gsub(/body\.([a-z_]+)/, "params[:\\1]")
    body = <<~RB
      post "/p", params: :Page do
        render :home, locals: { #{mapped} }
      end
    RB
    compile(view, extra: PARAMS, body: body)
  end

  def rs(markup) = markup.gsub('"', '\\"')

  def refusal(view, body: BARE, extra: "")
    assert_raises(AxumDsl::CompileError) { compile(view, body: body, extra: extra) }.message
  end

  # --- form_with multipart ---

  def test_form_with_multipart_true_and_false
    main_true = compile(%({% form_with url: "/upload", method: "post", multipart: true %}{{ file_field_tag "post[avatar]", accept: "image/*" }}{% endform_with %}\n))
    assert_includes main_true, rs('<form action="/upload" method="post" enctype="multipart/form-data"><input type="file" name="post[avatar]" id="post_avatar" accept="image/*" /></form>')

    main_false = compile(%({% form_with url: "/upload", method: "post", multipart: false %}ok{% endform_with %}\n))
    assert_includes main_false, rs('<form action="/upload" method="post">ok</form>')
    refute_includes main_false, "multipart/form-data"
  end

  def test_form_with_multipart_refuses_string_value
    msg = refusal(%({% form_with url: "/upload", multipart: "yes" %}{% endform_with %}\n))
    assert_includes msg, "views/home.html:1:"
    assert_includes msg, "`multipart:` takes `true` or `false`"
  end

  # --- turbo_frame_tag ---

  def test_turbo_frame_tag_literal_and_attributes
    view = %({% turbo_frame_tag "posts", src: "/posts", loading: "lazy", target: "_top", class: "frame", data: { turbo_action: "advance" }, aria: { live: "polite" } %}hi{% endturbo_frame_tag %}\n)
    main = compile(view)
    assert_includes main, rs('<turbo-frame id="posts" src="/posts" loading="lazy" target="_top" class="frame" data-turbo-action="advance" aria-live="polite">hi</turbo-frame>')
  end

  def test_turbo_frame_tag_interpolated_and_bare_ids
    main = compile_with_page(
      %({% turbo_frame_tag "post_{{ post.id }}", src: "/posts/{{ post.id }}" %}x{% endturbo_frame_tag %}\n),
      locals: "post: body.post"
    )
    assert_includes main, rs('<turbo-frame id="post_')
    assert_includes main, rs('" src="/posts/')
    assert_includes main, rs('">x</turbo-frame>')

    main_bare = compile_with_page(
      %({% turbo_frame_tag frame_id, loading: "eager" %}y{% endturbo_frame_tag %}\n),
      locals: "frame_id: body.frame_id"
    )
    assert_includes main_bare, rs('<turbo-frame id="')
    assert_includes main_bare, rs('" loading="eager">y</turbo-frame>')
  end

  def test_turbo_frame_tag_with_dom_id
    main = compile_with_page(
      %({% turbo_frame_tag "{{ dom_id post }}" %}body{% endturbo_frame_tag %}\n),
      locals: "post: body.post"
    )
    assert_includes main, rs('<turbo-frame id="post_')
    assert_includes main, rs('">body</turbo-frame>')
    assert_includes main, "post.id"
  end

  def test_turbo_frame_tag_refusals
    assert_includes refusal(%({% turbo_frame_tag "posts" %}x\n)), "never closed"
    assert_includes refusal(%({% endturbo_frame_tag %}\n)), "no `{% turbo_frame_tag %}`"
    assert_includes refusal(%({% turbo_frame_tag "posts" %}x{% endlink_to %}\n)), "close that with"
    assert_includes refusal(%({% turbo_frame_tag src: "/posts" %}x{% endturbo_frame_tag %}\n)), "takes an id"
    assert_includes refusal(%({% turbo_frame_tag "" %}x{% endturbo_frame_tag %}\n)), "non-empty id"
    assert_includes refusal(%({% turbo_frame_tag "posts", onclick: "x" %}x{% endturbo_frame_tag %}\n)), "onclick"
    assert_includes refusal(%({% turbo_frame_tag "posts", id: "other" %}x{% endturbo_frame_tag %}\n)), "does not take `id:`"
    assert_includes refusal(%({% turbo_frame_tag "posts", loading: "fast" %}x{% endturbo_frame_tag %}\n)), "eager or lazy"
  end

  # --- dom_id ---

  def test_dom_id_explicit_model_and_id_with_and_without_prefix
    main = compile_with_page(
      %(<div id="{{ dom_id "post", post.id }}"></div><div id="{{ dom_id "post", post.id, "edit" }}"></div><div id="{{ dom_id "post", post.id, prefix: "new" }}"></div>\n),
      locals: "post: body.post"
    )
    assert_includes main, rs('<div id="post_')
    assert_includes main, rs('<div id="edit_post_')
    assert_includes main, rs('<div id="new_post_')
    assert_includes main, "post.id"

    lit = compile(%(<div id="{{ dom_id "post", 42 }}"></div><div id="{{ dom_id "post", 42, "edit" }}"></div>\n))
    assert_includes lit, rs('<div id="post_42"></div><div id="edit_post_42"></div>')
  end

  def test_dom_id_record_local_and_loop_variable
    main = compile_with_page(
      %(<article id="{{ dom_id post }}"></article><article id="{{ dom_id post, "edit" }}"></article>\n),
      locals: "post: body.post"
    )
    assert_includes main, rs('<article id="post_')
    assert_includes main, rs('<article id="edit_post_')

    loop_main = compile_with_page(
      %({% for item in posts %}<li id="{{ dom_id item }}"></li><li id="{{ dom_id "post", item.id, "row" }}"></li>{% endfor %}\n),
      locals: "posts: body.posts"
    )
    assert_includes loop_main, rs('<li id="item_')
    assert_includes loop_main, rs('<li id="row_post_')
  end

  def test_dom_id_escapes_literal_prefix_and_enforces_locals
    lit = compile(%(<span>{{ dom_id "a<b", 7, "x&y" }}</span>\n))
    assert_includes lit, rs('<span>x&amp;y_a&lt;b_7</span>')

    msg = refusal(%(<div id="{{ dom_id post }}"></div>\n))
    assert_includes msg, "views/home.html:1:"
    assert_includes msg, "post"
  end

  def test_dom_id_refusals_and_bare_local_compat
    plain = compile(%(<div id="{{ dom_id }}"></div>\n), body: %(get "/" do\n  render :home, locals: { dom_id: "room_1" }\nend\n))
    assert_includes plain, rs('<div id="room_1"></div>')
    assert_includes refusal(%({{ dom_id "" , 1 }}\n)), "non-empty model name"
    assert_includes refusal(%({{ dom_id "post" }}\n)), "takes an id as the second argument"
    assert_includes refusal(%({{ dom_id "post", 1, "edit", "extra" }}\n)), "unexpected trailing"
  end

  # --- label_tag / label ---

  def test_label_tag_and_label_alias_and_plain_label_local
    main = compile(%(
{{ label_tag "post[title]", "Title & <More>", for: "post_title", class: "lbl" }}
{{ label_tag "post[body]", "Body" }}
{{ label "post[slug]", "Slug", class: "s" }}
{{ label_tag "email" }}
).gsub("\n", "") + "\n")
    assert_includes main, rs('<label for="post_title" class="lbl">Title &amp; &lt;More&gt;</label>')
    assert_includes main, rs('<label for="post_body">Body</label>')
    assert_includes main, rs('<label for="post_slug" class="s">Slug</label>')
    assert_includes main, rs('<label for="email">Email</label>')

    # Plain `{{ label }}` remains an ordinary local variable
    plain = compile(%(<p>{{ label }}</p>\n), body: %(get "/" do\n  render :home, locals: { label: "Hello" }\nend\n))
    assert_includes plain, rs("<p>Hello</p>")
  end

  # --- *_field_tag ---

  def test_text_field_tag_and_all_sibling_input_types
    main = compile_with_page(
      [
        '{{ text_field_tag "post[title]", title, id: "post_title", placeholder: "Enter title", required: true, class: "inp" }}',
        '{{ text_field_tag "post[subtitle]", placeholder: "Optional" }}',
        '{{ password_field_tag "user[password]", nil, autocomplete: "current-password" }}',
        '{{ email_field_tag "user[email]", "a@b.com" }}',
        '{{ number_field_tag "post[priority]", priority, min: 1, max: 10, step: 0.5 }}',
        '{{ hidden_field_tag "post[id]", post.id }}',
        '{{ search_field_tag "q", nil, placeholder: "Search..." }}',
        '{{ time_field_tag "event[at]", "09:30" }}',
        '{{ date_field_tag "event[on]", "2026-12-02" }}',
        '{{ color_field_tag "theme[hex]", "#ff00aa" }}',
        '{{ file_field_tag "post[file]", accept: "image/png", multiple: true }}'
      ].join + "\n",
      locals: "title: body.title, priority: body.priority, post: body.post"
    )
    assert_includes main, rs('<input type="text" name="post[title]" value="')
    assert_includes main, rs('" id="post_title" placeholder="Enter title" required="required" class="inp" />')
    assert_includes main, rs('<input type="text" name="post[subtitle]" id="post_subtitle" placeholder="Optional" />')
    assert_includes main, rs('<input type="password" name="user[password]" id="user_password" autocomplete="current-password" />')
    assert_includes main, rs('<input type="email" name="user[email]" id="user_email" value="a@b.com" />')
    assert_includes main, rs('<input type="number" name="post[priority]" id="post_priority" value="')
    assert_includes main, rs('" min="1" max="10" step="0.5" />')
    assert_includes main, rs('<input type="hidden" name="post[id]" id="post_id" value="')
    assert_includes main, rs('<input type="search" name="q" id="q" placeholder="Search..." />')
    assert_includes main, rs('<input type="time" name="event[at]" id="event_at" value="09:30" />')
    assert_includes main, rs('<input type="date" name="event[on]" id="event_on" value="2026-12-02" />')
    assert_includes main, rs('<input type="color" name="theme[hex]" id="theme_hex" value="#ff00aa" />')
    assert_includes main, rs('<input type="file" name="post[file]" id="post_file" accept="image/png" multiple="multiple" />')
  end

  def test_input_escaping_and_data_aria_and_dynamic_disabled
    main = compile_with_page(
      %({{ text_field_tag "post[title]", "A & <B>", disabled: locked, data: { controller: "field", count: 2 }, aria: { label: "Title" } }}\n),
      locals: "locked: body.locked"
    )
    assert_includes main, rs('value="A &amp; &lt;B&gt;"')
    assert_includes main, rs(' disabled="disabled"')
    assert_includes main, "if locked"
    assert_includes main, rs(' data-controller="field" data-count="2" aria-label="Title" />')
  end

  # --- text_area_tag ---

  def test_text_area_tag_dynamic_literal_and_size
    main = compile_with_page(
      %({{ text_area_tag "post[body]", body_text, rows: 4, cols: 40, placeholder: "Write..." }}{{ text_area_tag "notes", "a < b & c", size: "30x5" }}\n),
      locals: "body_text: body.body"
    )
    assert_includes main, rs('<textarea name="post[body]" id="post_body" rows="4" cols="40" placeholder="Write...">')
    assert_includes main, rs('</textarea><textarea name="notes" id="notes" cols="30" rows="5">a &lt; b &amp; c</textarea>')
  end

  # --- check_box_tag & radio_button_tag ---

  def test_check_box_tag_static_and_dynamic_checked
    main = compile_with_page(
      [
        '{{ check_box_tag "post[published]", "1", published, class: "cb" }}',
        '{{ check_box_tag "post[featured]", "yes", true }}',
        '{{ check_box_tag "post[draft]", checked: post.published }}'
      ].join + "\n",
      locals: "published: body.published, post: body.post"
    )
    assert_includes main, rs('<input type="checkbox" name="post[published]" id="post_published" value="1"')
    assert_includes main, "if published"
    assert_includes main, rs(' checked="checked"')
    assert_includes main, rs('<input type="checkbox" name="post[featured]" id="post_featured" value="yes" checked="checked" />')
    assert_includes main, "if post.published"
  end

  def test_radio_button_tag_static_and_dynamic
    main = compile_with_page(
      [
        '{{ radio_button_tag "post[status]", "published", published, class: "rb" }}',
        '{{ radio_button_tag "post[status]", "draft", true }}'
      ].join + "\n",
      locals: "published: body.published"
    )
    assert_includes main, rs('<input type="radio" name="post[status]" id="post_status_published" value="published"')
    assert_includes main, "if published"
    assert_includes main, rs('<input type="radio" name="post[status]" id="post_status_draft" value="draft" checked="checked" />')
  end

  # --- select_tag ---

  def test_select_tag_pairs_dynamic_selected_and_include_blank
    main = compile_with_page(
      %({{ select_tag "post[status]", [["Draft", "draft"], ["Published & Live", "pub&live"]], selected: status, include_blank: "Choose...", class: "sel" }}\n),
      locals: "status: body.status"
    )
    assert_includes main, rs('<select name="post[status]" id="post_status" class="sel"><option value="">Choose...</option><option value="draft"')
    assert_includes main, "status.as_str() == \"draft\""
    assert_includes main, rs(' selected="selected"')
    assert_includes main, rs('>Draft</option><option value="pub&amp;live"')
    assert_includes main, "status.as_str() == \"pub&live\""
    assert_includes main, rs('>Published &amp; Live</option></select>')
  end

  def test_select_tag_flat_list_static_selected_and_integer_values
    lit = compile(%({{ select_tag "post[status]", ["draft", "published"], selected: "published", include_blank: true }}\n))
    assert_includes lit, rs('<select name="post[status]" id="post_status"><option value=""></option><option value="draft">draft</option><option value="published" selected="selected">published</option></select>')

    ints = compile_with_page(
      %({{ select_tag "post[priority]", [["Low", 1], ["High", 2]], selected: priority, prompt: "Pick one" }}\n),
      locals: "priority: body.priority"
    )
    assert_includes ints, rs('<option value="">Pick one</option><option value="1"')
    assert_includes ints, "priority == 1"
    assert_includes ints, "priority == 2"
  end

  # --- submit_tag ---

  def test_submit_tag_options_and_disable_with
    main = compile(%(
{{ submit_tag "Save Post", class: "btn", disable_with: "Saving..." }}
{{ submit_tag }}
{{ submit_tag "Go", name: nil, formnovalidate: true }}
).gsub("\n", "") + "\n")
    assert_includes main, rs('<input type="submit" name="commit" value="Save Post" class="btn" data-disable-with="Saving..." />')
    assert_includes main, rs('<input type="submit" name="commit" value="Save changes" />')
    assert_includes main, rs('<input type="submit" value="Go" formnovalidate="formnovalidate" />')
  end

  # --- locals enforcement & refusals ---

  def test_form_helpers_enforce_locals_at_compile_time
    msg = refusal(%({{ text_field_tag "post[title]", missing_title }}\n))
    assert_includes msg, "views/home.html:1:"
    assert_includes msg, "missing_title"

    msg_sel = refusal(%({{ select_tag "post[status]", ["a", "b"], selected: missing_status }}\n))
    assert_includes msg_sel, "views/home.html:1:"
    assert_includes msg_sel, "missing_status"
  end

  def test_form_helper_refusals_report_file_and_line
    assert_includes refusal(%({{ label_tag }}\n)), "views/home.html:1:"
    assert_includes refusal(%({{ text_field_tag }}\n)), "takes a field name"
    assert_includes refusal(%({{ text_field_tag "x", onclick: "alert(1)" }}\n)), "does not take `onclick:`"
    assert_includes refusal(%({{ text_field_tag "x", required: "yes" }}\n)), "`required:` takes `true`, `false`, or a boolean local"
    assert_includes refusal(%({{ text_field_tag "x", "a", value: "b" }}\n)), "both a positional value and `value:`"
    assert_includes refusal(%({{ file_field_tag "x", "secret.txt" }}\n)), "does not take a value argument"
    assert_includes refusal(%({{ text_area_tag "x", size: "big" }}\n)), "`size:` must be"
    assert_includes refusal(%({{ check_box_tag "x", "1", "yes" }}\n)), "boolean local"
    assert_includes refusal(%({{ check_box_tag "x", "1", true, checked: true }}\n)), "both a positional checked argument and `checked:`"
    assert_includes refusal(%({{ radio_button_tag "x" }}\n)), "takes a value as the second argument"
    assert_includes refusal(%({{ select_tag "x", "not_array" }}\n)), "literal array of options"
    assert_includes refusal(%({{ select_tag "x", [["OnlyOne"]] }}\n)), "each option pair"
  end
end
