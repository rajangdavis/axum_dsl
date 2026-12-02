# frozen_string_literal: true

# AES-256-GCM encrypted cookies (lib/axum_dsl/cookies.rb, AxumDsl::Cookies::Encrypted).
# Verifies emitted Rust structure, AAD cookie-name binding, vetted Cargo.lock crate versions,
# and (under AXUM_CARGO=1) compiles and runs encrypt/decrypt round-trip + tamper + wrong-name
# + wrong-key + malformed payload tests under RUSTFLAGS=-Dwarnings.
#
#   ruby -Ilib test/test_encrypted_cookies.rb
#   AXUM_CARGO=1 ruby -Ilib test/test_encrypted_cookies.rb
require "minitest/autorun"
require "tmpdir"
require "open3"
require "axum_dsl"

class TestEncryptedCookies < Minitest::Test
  def test_encrypted_deps_match_vetted_cargo_lock_versions
    vetted = AxumDsl::Lockfile.parse(File.read(AxumDsl::Emit::VETTED_LOCK))
    by_name = Hash.new { |h, k| h[k] = [] }
    vetted.each { |pkg| by_name[pkg["name"]] << pkg["version"] }

    deps = AxumDsl::Cookies::Encrypted.deps
    refute_empty deps
    assert_equal deps, AxumDsl::Cookies.encrypted_deps

    deps.each do |line|
      match = line.match(/\A([a-z0-9_-]+)\s*=\s*"(\d+\.\d+)"\z/)
      assert match, "expected `crate = \"major.minor\"` line, got #{line.inspect}"
      crate, req = match[1], match[2]
      versions = by_name[crate]
      refute_empty versions, "crate #{crate.inspect} must exist in vetted/Cargo.lock"
      assert versions.any? { |v| v == req || v.start_with?("#{req}.") },
             "crate #{crate} #{req} not covered by vetted/Cargo.lock versions: #{versions.inspect}"
    end

    assert_includes deps, 'aes-gcm = "0.11"'
    assert_includes deps, 'pbkdf2 = "0.12"'
    assert_includes deps, 'hmac = "0.12"'
    assert_includes deps, 'sha2 = "0.10"'
    assert_includes deps, 'base64 = "0.22"'
    assert_includes deps, 'rand = "0.9"'
  end

  def test_emitted_rust_structure_aad_binding_and_nonce_handling
    rust = AxumDsl::Cookies::Encrypted.items(read: true, set: true).join("\n")
    assert_equal rust, AxumDsl::Cookies.encrypted_items(read: true, set: true).join("\n")

    assert_includes rust, "fn axum_dsl_cookie_encrypted_derive_key(secret: &[u8]) -> [u8; 32]"
    assert_includes rust, "::pbkdf2::pbkdf2::<::hmac::Hmac<::sha2::Sha256>>"
    assert_includes rust, 'b"authenticated encrypted cookie"'
    assert_includes rust, "static KEY: ::std::sync::OnceLock<[u8; 32]>"
    assert_includes rust, "fn axum_dsl_cookie_encrypt(key: &[u8; 32], name: &str, value: &str) -> String"
    assert_includes rust, "fn axum_dsl_cookie_decrypt(key: &[u8; 32], name: &str, encrypted: &str) -> Option<String>"
    assert_includes rust, "::aes_gcm::Aes256Gcm::new"
    assert_includes rust, "::rand::rng().fill_bytes(&mut nonce)"
    assert_includes rust, "URL_SAFE_NO_PAD"
    assert_equal 2, rust.scan("aad: name.as_bytes()").length,
                 "both encrypt and decrypt must bind the cookie name as AAD"
    assert_includes rust, "if ciphertext.len() < 16"
    refute_includes rust, ".unwrap()"
    refute_includes rust, ".expect("
  end

  def test_read_and_set_flags_emit_only_needed_functions
    assert_empty AxumDsl::Cookies::Encrypted.items(read: false, set: false)

    read_only = AxumDsl::Cookies::Encrypted.items(read: true, set: false).join("\n")
    assert_includes read_only, "fn axum_dsl_cookie_decrypt("
    refute_includes read_only, "fn axum_dsl_cookie_encrypt("

    set_only = AxumDsl::Cookies::Encrypted.items(read: false, set: true).join("\n")
    assert_includes set_only, "fn axum_dsl_cookie_encrypt("
    refute_includes set_only, "fn axum_dsl_cookie_decrypt("
  end

  def test_cookies_runtime_lines_and_backend_seam_for_encrypted_format
    # Signed FORMATS registry stays untouched for existing signed-format tests.
    assert_equal %w[hmac rails rails7], AxumDsl::Cookies::FORMATS.keys
    assert_equal %w[hmac rails rails7 encrypted], AxumDsl::Cookies::ALL_FORMATS.keys
    assert_equal AxumDsl::Cookies::Encrypted, AxumDsl::Cookies.backend("encrypted")
    assert_equal "axum_dsl_cookie_encrypted", AxumDsl::Cookies.read_fn("encrypted")
    assert_equal "axum_dsl_set_cookie_encrypted", AxumDsl::Cookies.set_fn("encrypted")

    ir = {
      "cookies" => {
        "secret" => "secret_key",
        "env" => "SECRET_KEY_BASE",
        "format" => "encrypted",
        "read_formats" => ["encrypted"],
        "set_formats" => ["encrypted"]
      }
    }
    deps = AxumDsl::Cookies.deps(ir)
    assert_includes deps, 'aes-gcm = "0.11"'
    assert_includes deps, 'rand = "0.9"'

    runtime = AxumDsl::Cookies.runtime_lines(ir).join("\n")
    assert_includes runtime, "fn axum_dsl_cookie_encrypted(headers: &::axum::http::HeaderMap, name: &str) -> Option<String>"
    assert_includes runtime, "axum_dsl_cookie_decrypt(axum_dsl_cookie_encrypted_key(), name, signed)"
    assert_includes runtime, "fn axum_dsl_set_cookie_encrypted(name: &str, value: &str, http_only: bool, same_site: &str, secure: bool, max_age: Option<i64>) -> String"
    assert_includes runtime, "axum_dsl_cookie_encrypt(axum_dsl_cookie_encrypted_key(), name, value)"
    refute_includes runtime, "fn axum_dsl_cookie_quote(", "base64url encrypted values need no percent-encoding"
    refute_includes runtime, "fn axum_dsl_cookie_unquote("
  end

  def test_rust_encrypted_cookie_roundtrip_tamper_aad_and_wrong_key
    skip "set AXUM_CARGO=1 to compile and run encrypted cookie Rust tests" unless ENV["AXUM_CARGO"] == "1"
    skip "no cargo" unless system("cargo --version", out: File::NULL, err: File::NULL)

    Dir.mktmpdir("enc_cookie_rt") do |dir|
      Dir.mkdir(File.join(dir, "src"))
      File.write(File.join(dir, "Cargo.toml"), <<~TOML)
        [package]
        name = "enc_cookie_rt"
        version = "0.1.0"
        edition = "2021"

        [dependencies]
        #{AxumDsl::Cookies::Encrypted.deps.join("\n")}
      TOML

      items = AxumDsl::Cookies::Encrypted.items(read: true, set: true).join("\n")
      main_rs = <<~'RS'.sub("%ITEMS%", items)
        fn axum_dsl_cookie_key() -> &'static [u8] {
            b"0123456789abcdef0123456789abcdef0123456789abcdef"
        }

        %ITEMS%

        fn main() {
            let key = axum_dsl_cookie_encrypted_key();
            let other_key = axum_dsl_cookie_encrypted_derive_key(b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");

            // 1. Round-trip ASCII, empty string, and Unicode
            for value in ["user_42", "", "hello 🌍 café & 100%"] {
                let token = axum_dsl_cookie_encrypt(key, "session", value);
                assert!(!token.contains('='), "wire format must have no base64 padding: {token}");
                let parts: Vec<&str> = token.split('.').collect();
                assert_eq!(parts.len(), 2, "wire format must be <nonce>.<ciphertext>");
                assert_eq!(axum_dsl_cookie_decrypt(key, "session", &token).as_deref(), Some(value));
            }

            // 2. Fresh random nonce per encryption
            let a = axum_dsl_cookie_encrypt(key, "session", "same-value");
            let b = axum_dsl_cookie_encrypt(key, "session", "same-value");
            assert_ne!(a, b, "encrypting the same value twice must produce distinct ciphertexts");
            assert_eq!(axum_dsl_cookie_decrypt(key, "session", &a).as_deref(), Some("same-value"));
            assert_eq!(axum_dsl_cookie_decrypt(key, "session", &b).as_deref(), Some("same-value"));

            // 3. AAD mismatch (transplanting cookie to another cookie name)
            assert_eq!(axum_dsl_cookie_decrypt(key, "other_cookie", &a), None);

            // 4. Wrong key
            assert_eq!(axum_dsl_cookie_decrypt(&other_key, "session", &a), None);

            // 5. Tampered ciphertext
            let (nonce_part, cipher_part) = a.split_once('.').unwrap();
            let mut cipher_chars: Vec<char> = cipher_part.chars().collect();
            let last = cipher_chars.len() - 1;
            cipher_chars[last] = if cipher_chars[last] == 'A' { 'B' } else { 'A' };
            let tampered_ct = format!("{nonce_part}.{}", cipher_chars.into_iter().collect::<String>());
            assert_eq!(axum_dsl_cookie_decrypt(key, "session", &tampered_ct), None);

            // 6. Tampered nonce
            let mut nonce_chars: Vec<char> = nonce_part.chars().collect();
            nonce_chars[0] = if nonce_chars[0] == 'A' { 'B' } else { 'A' };
            let tampered_nonce = format!("{}.{cipher_part}", nonce_chars.into_iter().collect::<String>());
            assert_eq!(axum_dsl_cookie_decrypt(key, "session", &tampered_nonce), None);

            // 7. Malformed / truncated inputs (zero panics)
            for bad in ["", "nodot", "a.b.c", "!!!.!!!", "AAAA.AAAA", "AAAAAAAAAAAAAAAA.AAAA"] {
                assert_eq!(axum_dsl_cookie_decrypt(key, "session", bad), None, "must reject {bad:?}");
            }

            println!("ALL_OK");
        }
      RS
      File.write(File.join(dir, "src/main.rs"), main_rs)
      AxumDsl::Lockfile.pin(dir, AxumDsl::Emit::VETTED_LOCK)
      out, err, status = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "run", "--quiet", "--locked", chdir: dir)
      assert status.success?, "cargo run failed:\n#{err}"
      assert_equal "ALL_OK", out.strip
    end
  end
end
