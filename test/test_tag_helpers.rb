# frozen_string_literal: true

# `{% link_to %}` and `{% form_with %}`: compile-time text expansion to the open tag Rails' helpers write
# (docs/views.md, "Tag helpers"). Each case compiles a small DSL string beside its view and asserts on the
# emitted Rust, or on the refusal. No cargo and no HTTP.
#
#   ruby -Ilib test/test_tag_helpers.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "axum_dsl"

class TestTagHelpers < Minitest::Test
  HEAD = <<~RB
    server "helpers", version: "0.1.0"
    set :port, 8080
  RB

  ROUTE = %(get "/" do\n  render :home, locals: { id: "5" }\nend\n)
  BARE = %(get "/" do\n  render :home\nend\n)

  def compile(view, body: ROUTE)
    Dir.mktmpdir("helpers") do |dir|
      FileUtils.mkdir_p(File.join(dir, "views"))
      File.write(File.join(dir, "views", "home.html"), view)
      file = File.join(dir, "helpers.axum.rb")
      File.write(file, HEAD + body)
      AxumDsl::Emit.files(AxumDsl.read(file), file)["src/main.rs"]
    end
  end

  # The emitted Rust writes a literal as a string, so a quote in the markup is `\"` there.
  def rs(markup) = markup.gsub('"', '\\"')

  def refusal(view)

    assert_raises(AxumDsl::CompileError) { compile(view, body: BARE) }.message
  end

  def test_link_to_writes_href_last_after_the_other_attributes_in_order
    main = compile(%({% link_to "/u", class: "btn", data: { turbo_frame: "x" } %}go{% endlink_to %}{{ id }}\n))
    assert_includes main, rs('<a class="btn" data-turbo-frame="x" href="/u">go</a>5')
  end

  def test_link_to_with_only_a_path
    assert_includes compile(%({% link_to "/u" %}go{% endlink_to %}{{ id }}\n)), rs('<a href="/u">go</a>5')
  end

  def test_button_to_writes_rails_button_to_with_a_hidden_method_and_the_options_on_the_button
    main = compile(%({% button_to "/m/{{ id }}", method: "delete", class: "btn", data: { turbo_confirm: "Sure?" } %}x{% endbutton_to %}\n))
    assert_includes main, rs('<form class="button_to" method="post" action="/m/5"><input type="hidden" name="_method" value="delete">' \
                             '<button class="btn" data-turbo-confirm="Sure?" type="submit">x</button></form>')
  end

  def test_button_to_post_has_no_hidden_method_and_get_is_the_forms_own_method
    assert_includes compile(%({% button_to "/m" %}x{% endbutton_to %}{{ id }}\n)),
                    rs('<form class="button_to" method="post" action="/m"><button type="submit">x</button></form>5')
    assert_includes compile(%({% button_to "/m", method: "get" %}x{% endbutton_to %}{{ id }}\n)),
                    rs('<form class="button_to" method="get" action="/m"><button type="submit">x</button></form>5')
  end

  def test_button_to_refuses_an_unknown_verb
    assert_includes refusal(%({% button_to "/m", method: "head" %}x{% endbutton_to %}\n)), "takes `method:`"
  end

  def test_a_marker_in_a_value_is_read_as_a_local_and_a_literal_at_sign_survives
    main = compile(%({% link_to "/u/{{ id }}?a=@b", class: "{{ id }}" %}x{% endlink_to %}\n))
    assert_includes main, rs('<a class="5" href="/u/5?a=@b">x</a>')
  end

  def test_form_with_writes_attributes_in_order_and_expands_url_and_multipart
    view = %({% form_with url: "/m", method: "post", class: "f", multipart: true, accept_charset: "UTF-8", data: { controller: "x" } %}{{ id }}{% endform_with %}\n)
    main = compile(view)
    assert_includes main, rs('<form action="/m" method="post" class="f" enctype="multipart/form-data" accept-charset="UTF-8" data-controller="x">5</form>')
  end

  # byte for byte: the Campfire boost form and the download/edit links (campfire_axum_dsl/views/message_actions.html)
  # compile to what the hand-written markup they replaced compiled to.
  def test_the_campfire_boost_form_and_links_emit_what_the_hand_written_markup_emits
    old = <<~HTML
      <form data-turbo-frame="boosting_message_{{ id }}" data-action="popup#close" action="/messages/{{ id }}/boosts" accept-charset="UTF-8" method="post">{{ id }}</form>
      <a class="btn message__action-btn center full-width hide-in-ios-pwa" title="Download" aria-label="Download" href="/rails/blobs/{{ id }}?disposition=attachment">d</a>
      <a class="btn message__action-btn center full-width message__edit-btn" data-turbo-frame="edit_message_{{ id }}" title="Edit" aria-label="Edit" href="/rooms/{{ id }}/messages/{{ id }}/edit">e</a>
    HTML
    new = <<~HTML
      {% form_with data: { turbo_frame: "boosting_message_{{ id }}", action: "popup#close" }, url: "/messages/{{ id }}/boosts", accept_charset: "UTF-8", method: "post" %}{{ id }}{% endform_with %}
      {% link_to "/rails/blobs/{{ id }}?disposition=attachment", class: "btn message__action-btn center full-width hide-in-ios-pwa", title: "Download", aria: { label: "Download" } %}d{% endlink_to %}
      {% link_to "/rooms/{{ id }}/messages/{{ id }}/edit", class: "btn message__action-btn center full-width message__edit-btn", data: { turbo_frame: "edit_message_{{ id }}" }, title: "Edit", aria: { label: "Edit" } %}e{% endlink_to %}
    HTML
    assert_equal compile(old), compile(new)
  end

  def test_form_with_refuses_a_rails_only_method

    msg = refusal(%({% form_with url: "/m", method: "patch" %}{% endform_with %}\n))
    assert_includes msg, "_method"
  end

  def test_an_unknown_option_is_refused
    assert_includes refusal(%({% link_to "/u", onclick: "x" %}a{% endlink_to %}\n)), "onclick"
  end

  def test_link_to_needs_a_path_first
    assert_includes refusal(%({% link_to class: "x" %}a{% endlink_to %}\n)), "path"
  end

  def test_pairing_errors_are_refused
    assert_includes refusal(%({% endlink_to %}\n)), "no `{% link_to %}`"
    assert_includes refusal(%({% link_to "/u" %}a\n)), "never closed"
    assert_includes refusal(%({% link_to "/u" %}a{% endform_with %}\n)), "close that with"
  end
end
