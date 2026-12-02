# frozen_string_literal: true

# Direct-buffer json_object and exact-capacity json_array codegen + runtime parity tests:
#   ruby -Ilib -Itest test/test_json_object.rb
#   AXUM_CARGO=1 ruby -Ilib -Itest test/test_json_object.rb
require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require "axum_dsl"

class TestJsonObject < Minitest::Test
  def compile(body, workspace: false)
    Dir.mktmpdir("json_obj") do |dir|
      path = File.join(dir, "app.rbst")
      head = <<~RUBY
        server "json_demo", version: "0.1.0"
        set :port, 8080
        #{"set :workspace, true" if workspace}
      RUBY
      File.write(path, "#{head}\n#{body}")
      ir = AxumDsl.read(path)
      AxumDsl::Emit.files(ir, path)
    end
  end

  def refusal(body)
    assert_raises(AxumDsl::CompileError) { compile(body) }.message
  end

  def test_direct_buffer_codegen_and_helpers_single_and_workspace
    dsl = <<~RUBY
      params :Q do
        field :s, :string, in: :query, optional: true
        field :n, :i64, in: :query, optional: true
        field :f, :f64, in: :query, optional: true
        field :b, :bool, in: :query, optional: true
      end

      get "/item", params: :Q do
        text(
          json_object(
            "z_first" => 42,
            "a_second" => "hello",
            "opt_s" => params[:s],
            "opt_n" => params[:n],
            "opt_f" => params[:f],
            "opt_b" => params[:b],
            "flag" => true,
            "nested" => json_object("inner" => "ok", "empty" => json_object())
          )
        )
      end

      get "/empty" do
        text(json_object())
      end
    RUBY

    single = compile(dsl, workspace: false)
    main = single["src/main.rs"]
    assert_includes main, "fn axum_dsl_json_push_str(out: &mut String, s: &str)"
    assert_includes main, "fn axum_dsl_json_push_i64(out: &mut String, v: i64)"
    assert_includes main, "fn axum_dsl_json_push_f64(out: &mut String, v: f64)"
    refute_includes main, "::serde_json::json!({"
    assert_includes main, "\"{\\\"z_first\\\":\""
    assert_includes main, "\",\\\"a_second\\\":\""
    assert_includes main, "\"{\\\"inner\\\":\""
    assert_includes main, "__j.push_str(\"{}\")"
    assert_includes main, "\"{}\".to_string()"
    # Written key order preserved (z_first appears before a_second)
    assert_operator main.index("z_first"), :<, main.index("a_second")

    ws = compile(dsl, workspace: true)
    runtime_rs = ws["crates/runtime/src/lib.rs"]
    app_rs = ws["crates/app/src/main.rs"]
    assert_includes runtime_rs, "pub fn axum_dsl_json_push_str(out: &mut String, s: &str)"
    assert_includes runtime_rs, "pub fn axum_dsl_json_push_i64(out: &mut String, v: i64)"
    assert_includes runtime_rs, "pub fn axum_dsl_json_push_f64(out: &mut String, v: f64)"
    refute_includes app_rs, "fn axum_dsl_json_push_str"
    assert_includes app_rs, "axum_dsl_json_push_str(&mut __j,"
  end

  def test_json_object_escapes_special_keys_at_compile_time
    main = compile(<<~'RUBY')["src/main.rs"]
      get "/k" do
        text(json_object("a\"b\\c\nd" => 1))
      end
    RUBY
    assert_includes main, '__j.push_str("{\\"a\\\\\\"b\\\\\\\\c\\\\nd\\":")'
  end

  def test_json_array_uses_exact_capacity_single_buffer
    main = compile(<<~RUBY)["src/main.rs"]
      get "/arr" do
        items = ["a", "b"].map { |x| json_object("x" => x) }
        text(json_array(items), content_type: "application/json")
      end
    RUBY
    assert_includes main, "String::with_capacity(__cap)"
    refute_includes main, "format!(\"[{}]\", "
  end

  def test_json_object_and_array_helpers_omitted_when_unused
    main = compile(<<~RUBY)["src/main.rs"]
      get "/plain" do
        text("ok")
      end
    RUBY
    refute_includes main, "axum_dsl_json_push_str"
  end

  def test_refusals_still_enforced
    assert_includes refusal("get \"/x\" do\n  text(json_object(1 => 2))\nend\n"), "string literal"
    assert_includes refusal("get \"/x\" do\n  text(json_array(1))\nend\n"), "list of strings"
  end

  if ENV["AXUM_CARGO"] == "1"
    def test_cargo_runtime_byte_for_byte_parity_single_and_workspace
      [false, true].each do |ws|
        label = ws ? "workspace" : "single"
        Dir.mktmpdir("json_obj_cargo_#{label}") do |dir|
          app = File.join(dir, "app.rbst")
          out = File.join(dir, "out")
          src = <<~'RUBY'
            server "json_parity", version: "0.1.0"
            set :port, 8080
            __WS_LINE__

            helper :build_nested, args: [:string, :i64, :f64, :bool], returns: :string do |s, n, f, b|
              opt_some = s.empty? ? nil : s
              opt_num = n == 0 ? nil : n
              opt_flt = f == 0.0 ? nil : f
              opt_bool = b ? true : nil
              json_object(
                "z_text" => s,
                "a_num" => n,
                "flt" => f,
                "flag" => b,
                "opt_s" => opt_some,
                "opt_n" => opt_num,
                "opt_f" => opt_flt,
                "opt_b" => opt_bool,
                "nested" => json_object("k\"1" => s, "empty" => json_object())
              )
            end

            helper :build_array, args: [:i64], returns: :string do |count|
              if count == 0
                empty = ["x"].select { |v| v == "never" }
                json_array(empty)
              else
                items = ["a\"b", "line1\nline2", "emoji🦀中文"].map { |x| json_object("v" => x) }
                json_array(items)
              end
            end

            helper :build_temp_array, args: [], returns: :string do
              json_array(["one", "two"].map { |x| json_object("k" => x) })
            end

            get "/up" do
              text(build_nested("hi", 1, 1.5, true) + build_array(1) + build_temp_array() + json_object())
            end

            rust_item <<~'RUST'
              #[cfg(test)]
              mod json_object_parity_tests {
                  use super::*;

                  #[test]
                  fn push_str_matches_serde_json_on_all_controls_quotes_and_unicode() {
                      let mut all_ctrl = String::new();
                      for b in 0u8..=0x7fu8 {
                          all_ctrl.push(b as char);
                      }
                      let cases = [
                          "",
                          "plain ascii 123",
                          "quote \" slash \\ tab \t cr \r lf \n bs \x08 ff \x0c",
                          "unicode: café naïve 日本語 🦀🚀\u{2028}\u{2029}",
                          all_ctrl.as_str(),
                      ];
                      for s in cases {
                          let mut got = String::new();
                          axum_dsl_json_push_str(&mut got, s);
                          let expected = ::serde_json::to_string(s).unwrap();
                          assert_eq!(got, expected, "mismatch for {s:?}");
                      }
                  }

                  #[test]
                  fn push_i64_and_f64_edge_cases() {
                      for n in [i64::MIN, -1_000_000_000_000i64, -1, 0, 1, 42, i64::MAX] {
                          let mut got = String::new();
                          axum_dsl_json_push_i64(&mut got, n);
                          assert_eq!(got, n.to_string());
                      }
                      for f in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
                          let mut got = String::new();
                          axum_dsl_json_push_f64(&mut got, f);
                          assert_eq!(got, "null");
                      }
                      for (f, exp) in [(0.0f64, "0.0"), (-0.0f64, "-0.0"), (1.0f64, "1.0"), (3.25f64, "3.25")] {
                          let mut got = String::new();
                          axum_dsl_json_push_f64(&mut got, f);
                          assert_eq!(got, exp);
                      }
                  }

                  #[test]
                  fn nested_object_order_nils_and_arrays() {
                      let s1 = helper_build_nested("a\"b\nc".to_string(), 7, 2.5, true);
                      assert_eq!(s1, r#"{"z_text":"a\"b\nc","a_num":7,"flt":2.5,"flag":true,"opt_s":"a\"b\nc","opt_n":7,"opt_f":2.5,"opt_b":true,"nested":{"k\"1":"a\"b\nc","empty":{}}}"#);
                      let s2 = helper_build_nested(String::new(), 0, 0.0, false);
                      assert_eq!(s2, r#"{"z_text":"","a_num":0,"flt":0.0,"flag":false,"opt_s":null,"opt_n":null,"opt_f":null,"opt_b":null,"nested":{"k\"1":"","empty":{}}}"#);
                      assert_eq!(helper_build_array(0), "[]");
                      assert_eq!(helper_build_array(1), r#"[{"v":"a\"b"},{"v":"line1\nline2"},{"v":"emoji🦀中文"}]"#);
                      assert_eq!(helper_build_temp_array(), r#"[{"k":"one"},{"k":"two"}]"#);
                  }
              }
            RUST
          RUBY
          File.write(app, src.sub("__WS_LINE__", ws ? "set :workspace, true" : ""))

          exe = File.expand_path("../exe/axum_dsl", __dir__)
          _eo, ee, est = Open3.capture3(RbConfig.ruby, exe, "build", "--emit-only", app, "-o", out)
          assert est.success?, "json_object #{label} emit failed:\n#{ee}"

          co, ce, cst = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "test", "--locked", chdir: out)
          assert cst.success?, "json_object #{label} cargo test failed:\n#{co}\n#{ce}"
        end
      end
    end
  end
end
