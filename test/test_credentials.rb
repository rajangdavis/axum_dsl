# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"
require "axum_dsl"
require "axum_dsl/credentials"

class TestCredentials < Minitest::Test
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  def with_env(overrides)
    saved = overrides.keys.to_h { |k| [k, ENV[k]] }
    overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def test_encrypt_decrypt_round_trip_and_wire_format
    key = AxumDsl::Credentials.generate_key
    assert_equal 64, key.length
    plain = "secret_key_base: abc123\nstripe:\n  api_key: sk_test_123\n"
    enc = AxumDsl::Credentials.encrypt(plain, key_hex: key)
    parts = enc.split("--")
    assert_equal 3, parts.length
    assert_equal plain, AxumDsl::Credentials.decrypt(enc, key_hex: key)
  end

  def test_wrong_key_refused
    k1 = AxumDsl::Credentials.generate_key
    k2 = AxumDsl::Credentials.generate_key
    enc = AxumDsl::Credentials.encrypt("api_key: secret\n", key_hex: k1)
    assert_raises(AxumDsl::Credentials::DecryptError) do
      AxumDsl::Credentials.decrypt(enc, key_hex: k2)
    end
  end

  def test_tampered_ciphertext_and_tag_refused
    key = AxumDsl::Credentials.generate_key
    enc = AxumDsl::Credentials.encrypt("api_key: secret\n", key_hex: key)
    iv_b64, ct_b64, tag_b64 = enc.split("--")

    bad_ct = ct_b64.unpack1("m0").dup
    bad_ct.setbyte(0, bad_ct.getbyte(0) ^ 0xff)
    tampered_ct = [iv_b64, [bad_ct].pack("m0"), tag_b64].join("--")
    assert_raises(AxumDsl::Credentials::DecryptError) do
      AxumDsl::Credentials.decrypt(tampered_ct, key_hex: key)
    end

    bad_tag = tag_b64.unpack1("m0").dup
    bad_tag.setbyte(0, bad_tag.getbyte(0) ^ 0x01)
    tampered_tag = [iv_b64, ct_b64, [bad_tag].pack("m0")].join("--")
    assert_raises(AxumDsl::Credentials::DecryptError) do
      AxumDsl::Credentials.decrypt(tampered_tag, key_hex: key)
    end
  end

  def test_init_permissions_show_set_read_dig_and_cli
    with_env("RAILS_MASTER_KEY" => nil, "RRAILS_MASTER_KEY" => nil) do
      Dir.mktmpdir("creds") do |dir|
        out, err, st = Open3.capture3(RbConfig.ruby, EXE, "credentials:init", "-o", dir)
        assert st.success?, err
        assert_includes out, "master.key"
        assert_includes out, "credentials.yml.enc"

        kp = File.join(dir, "config/master.key")
        assert_equal 0o600, File.stat(kp).mode & 0o777

        _o2, err2, st2 = Open3.capture3(RbConfig.ruby, EXE, "credentials:set", "stripe.secret_key", "sk_live_999", "-o", dir)
        assert st2.success?, err2

        shown, err3, st3 = Open3.capture3(RbConfig.ruby, EXE, "credentials:show", "-o", dir)
        assert st3.success?, err3
        assert_includes shown, "sk_live_999"
        assert_equal "sk_live_999", AxumDsl::Credentials.dig(dir, :stripe, :secret_key)
        assert_equal "sk_live_999", AxumDsl::Credentials.read(dir).dig("stripe", "secret_key")
      end
    end
  end

  def test_empty_credentials_round_trip
    key_hex = AxumDsl::Credentials.generate_key
    encrypted = AxumDsl::Credentials.encrypt("", key_hex: key_hex)
    assert_equal "", AxumDsl::Credentials.decrypt(encrypted, key_hex: key_hex)
  end

  def test_environment_credentials_and_rails_master_key_env_var
    with_env("RAILS_MASTER_KEY" => nil, "RRAILS_MASTER_KEY" => nil) do
      Dir.mktmpdir("creds_env") do |dir|
        res = AxumDsl::Credentials.init(dir, env: "production")
        assert File.file?(File.join(dir, "config/credentials/production.key"))
        assert File.file?(File.join(dir, "config/credentials/production.yml.enc"))
        AxumDsl::Credentials.set(dir, "db.password", "prod_s3cr3t", env: "production")

        File.delete(res[:key_path])
        assert_raises(AxumDsl::Credentials::MissingKeyError) do
          AxumDsl::Credentials.show(dir, env: "production")
        end

        with_env("RAILS_MASTER_KEY" => res[:key]) do
          assert_equal "prod_s3cr3t", AxumDsl::Credentials.dig(dir, :db, :password, env: "production")
          out, err, st = Open3.capture3({ "RAILS_MASTER_KEY" => res[:key] }, RbConfig.ruby, EXE, "credentials:show", "-e", "production", "-o", dir)
          assert st.success?, err
          assert_includes out, "prod_s3cr3t"
        end
      end
    end
  end
end
