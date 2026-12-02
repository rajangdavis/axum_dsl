# frozen_string_literal: true

require "openssl"
require "securerandom"
require "yaml"
require "tempfile"
require "fileutils"
require "shellwords"

module AxumDsl
  # Rails-compatible encrypted credentials backed by AES-256-GCM (Ruby stdlib OpenSSL,
  # zero external gems; matches `aes-gcm` in VETTED_LOCK).
  #
  # Wire format: `<base64(iv_12)>--<base64(ciphertext)>--<base64(auth_tag_16)>`.
  # Default paths: `config/credentials.yml.enc` + `config/master.key`.
  # Environment-specific paths (`env: "production"`):
  # `config/credentials/production.yml.enc` + `config/credentials/production.key`.
  # Key resolution order: explicit `key:` -> `RRAILS_MASTER_KEY` -> `RAILS_MASTER_KEY` -> key file.
  module Credentials
    CIPHER = "aes-256-gcm"
    KEY_BYTES = 32
    IV_BYTES = 12
    TAG_BYTES = 16
    DELIMITER = "--"
    ENV_RE = /\A[A-Za-z0-9][A-Za-z0-9_-]*\z/

    class Error < StandardError; end
    class MissingKeyError < Error; end
    class InvalidKeyError < Error; end
    class DecryptError < Error; end
    class InvalidYamlError < Error; end

    module_function

    # Generate a fresh 32-byte (256-bit) master key encoded as 64 lowercase hex characters.
    def generate_key
      SecureRandom.hex(KEY_BYTES)
    end

    def credentials_path(dir = ".", env: nil)
      e = normalize_env(env)
      if e
        File.join(dir, "config", "credentials", "#{e}.yml.enc")
      else
        File.join(dir, "config", "credentials.yml.enc")
      end
    end

    def key_path(dir = ".", env: nil)
      e = normalize_env(env)
      if e
        File.join(dir, "config", "credentials", "#{e}.key")
      else
        File.join(dir, "config", "master.key")
      end
    end

    def resolve_key(dir = ".", env: nil, key: nil)
      raw = key
      raw = ENV["RRAILS_MASTER_KEY"] if raw.nil? || raw.to_s.strip.empty?
      raw = ENV["RAILS_MASTER_KEY"] if raw.nil? || raw.to_s.strip.empty?
      if raw.nil? || raw.to_s.strip.empty?
        kp = key_path(dir, env: env)
        unless File.file?(kp)
          raise MissingKeyError, "missing credentials key: expected #{kp}, RRAILS_MASTER_KEY, or RAILS_MASTER_KEY"
        end
        raw = File.read(kp)
      end
      decode_key_hex(raw)
    end

    # Encrypt UTF-8 plaintext with AES-256-GCM. Returns `<b64(iv)>--<b64(ct)>--<b64(tag)>`.
    def encrypt(plaintext, key_hex:)
      raw_key = decode_key_hex(key_hex)
      iv = SecureRandom.random_bytes(IV_BYTES)
      cipher = OpenSSL::Cipher.new(CIPHER)
      cipher.encrypt
      cipher.key = raw_key
      cipher.iv = iv
      cipher.auth_data = ""
      data = plaintext.to_s.b
      ct = (data.empty? ? +"".b : cipher.update(data)) + cipher.final
      tag = cipher.auth_tag(TAG_BYTES)
      [iv, ct, tag].map { |part| [part].pack("m0") }.join(DELIMITER)
    end

    # Decrypt `<b64(iv)>--<b64(ct)>--<b64(tag)>` with AES-256-GCM. Raises DecryptError on tampering or wrong key.
    def decrypt(payload, key_hex:)
      raw_key = decode_key_hex(key_hex)
      parts = payload.to_s.strip.split(DELIMITER, -1)
      raise DecryptError, "malformed credentials payload (expected iv--ciphertext--tag)" unless parts.length == 3

      iv, ct, tag = parts.map { |part| part.unpack1("m0") }
      raise DecryptError, "invalid IV length (expected #{IV_BYTES} bytes)" unless iv.bytesize == IV_BYTES
      raise DecryptError, "invalid auth tag length (expected #{TAG_BYTES} bytes)" unless tag.bytesize == TAG_BYTES

      cipher = OpenSSL::Cipher.new(CIPHER)
      cipher.decrypt
      cipher.key = raw_key
      cipher.iv = iv
      cipher.auth_tag = tag
      cipher.auth_data = ""
      plain = (ct.empty? ? +"".b : cipher.update(ct)) + cipher.final
      plain.force_encoding(Encoding::UTF_8)
    rescue ArgumentError => e
      raise DecryptError, "malformed base64 in credentials payload: #{e.message}"
    rescue OpenSSL::Cipher::CipherError
      raise DecryptError, "could not decrypt credentials (wrong key or tampered ciphertext/tag)"
    end

    # Initialize a master key (0600) and starter encrypted credentials file.
    def init(dir = ".", env: nil, force: false)
      kp = key_path(dir, env: env)
      cp = credentials_path(dir, env: env)

      if File.exist?(cp) && !force
        raise Error, "#{cp} already exists; pass --force to overwrite"
      end

      key_hex =
        if File.exist?(kp) && !force
          raw = File.read(kp).strip
          decode_key_hex(raw)
          raw
        else
          fresh = generate_key
          write_key_file(kp, fresh)
          fresh
        end

      starter = <<~YAML
        # Used as the base secret for all signed cookies and message verifiers.
        secret_key_base: #{SecureRandom.hex(64)}
      YAML

      write_encrypted(cp, starter, key_hex: key_hex)
      ensure_gitignored(dir, kp)
      { key_path: kp, credentials_path: cp, key: key_hex }
    end

    # Decrypt and return the raw YAML string.
    def show(dir = ".", env: nil, key: nil)
      cp = credentials_path(dir, env: env)
      raise Error, "credentials file not found: #{cp}" unless File.file?(cp)

      raw_key = resolve_key(dir, env: env, key: key)
      decrypt(File.read(cp), key_hex: raw_key.unpack1("H*"))
    end

    # Decrypt and parse YAML into a Hash (keys as strings).
    def read(dir = ".", env: nil, key: nil)
      yaml = show(dir, env: env, key: key)
      parse_yaml_hash(yaml)
    end

    # Read a nested value by string or symbol keys (e.g. `dig(dir, :database, :password)`).
    def dig(dir = ".", *keys, env: nil, key: nil)
      cur = read(dir, env: env, key: key)
      keys.each do |k|
        return nil unless cur.is_a?(Hash)

        cur = cur.key?(k.to_s) ? cur[k.to_s] : cur[k.to_sym]
      end
      cur
    end

    # Scriptable/agent-friendly key update (supports dotted nested paths like `stripe.secret_key`).
    def set(dir = ".", dotted_key, value, env: nil, key: nil)
      parts = dotted_key.to_s.split(".").reject(&:empty?)
      raise Error, "credential key cannot be blank" if parts.empty?

      cp = credentials_path(dir, env: env)
      raw_key = resolve_key(dir, env: env, key: key)
      key_hex = raw_key.unpack1("H*")
      data = File.file?(cp) ? parse_yaml_hash(decrypt(File.read(cp), key_hex: key_hex)) : {}

      cur = data
      parts[0..-2].each do |seg|
        cur[seg] = {} unless cur[seg].is_a?(Hash)
        cur = cur[seg]
      end
      cur[parts.last] = value

      yaml = YAML.dump(data).sub(/\A---\s*\n/, "")
      write_encrypted(cp, yaml, key_hex: key_hex)
      cp
    end

    # Decrypt to a 0600 tempfile, launch $EDITOR, validate YAML, and re-encrypt on change.
    def edit(dir = ".", env: nil, key: nil, editor: ENV["EDITOR"] || ENV["VISUAL"] || "vi")
      cp = credentials_path(dir, env: env)
      raw_key = resolve_key(dir, env: env, key: key)
      key_hex = raw_key.unpack1("H*")
      original = File.file?(cp) ? decrypt(File.read(cp), key_hex: key_hex) : "# Add secrets as YAML key: value pairs\n"

      tmp = Tempfile.new(["axum_dsl_credentials", ".yml"])
      changed = false
      begin
        File.chmod(0o600, tmp.path)
        tmp.write(original)
        tmp.flush
        tmp.close

        cmd = Shellwords.split(editor.to_s)
        raise Error, "no editor configured; set $EDITOR" if cmd.empty?

        ok = system(*cmd, tmp.path)
        raise Error, "editor exited with status #{$?&.exitstatus || 1}" unless ok

        updated = File.read(tmp.path, encoding: "UTF-8")
        parse_yaml_hash(updated)
        if updated != original || !File.file?(cp)
          write_encrypted(cp, updated, key_hex: key_hex)
          changed = true
        end
      ensure
        if tmp&.path && File.exist?(tmp.path)
          File.write(tmp.path, "") rescue nil
          File.delete(tmp.path) rescue nil
        end
      end
      changed
    end

    def normalize_env(env)
      return nil if env.nil?

      s = env.to_s.strip
      return nil if s.empty?
      raise Error, "invalid environment name #{s.inspect}" unless s.match?(ENV_RE)

      s
    end
    private_class_method :normalize_env

    def decode_key_hex(key_hex)
      hex = key_hex.to_s.strip
      unless hex.match?(/\A[0-9a-fA-F]{#{KEY_BYTES * 2}}\z/)
        raise InvalidKeyError, "invalid master key (expected #{KEY_BYTES * 2} hex characters / #{KEY_BYTES} bytes)"
      end
      [hex].pack("H*")
    end
    private_class_method :decode_key_hex

    def parse_yaml_hash(yaml)
      parsed = YAML.safe_load(yaml.to_s, permitted_classes: [Symbol], aliases: true)
      return {} if parsed.nil?
      raise InvalidYamlError, "credentials YAML must be a mapping (got #{parsed.class})" unless parsed.is_a?(Hash)

      stringify_keys(parsed)
    rescue Psych::SyntaxError => e
      raise InvalidYamlError, "invalid credentials YAML: #{e.message}"
    end
    private_class_method :parse_yaml_hash

    def stringify_keys(obj)
      case obj
      when Hash then obj.each_with_object({}) { |(k, v), h| h[k.to_s] = stringify_keys(v) }
      when Array then obj.map { |v| stringify_keys(v) }
      else obj
      end
    end
    private_class_method :stringify_keys

    def write_key_file(path, key_hex)
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write("#{key_hex}\n") }
      File.chmod(0o600, path)
    end
    private_class_method :write_key_file

    def write_encrypted(path, plaintext, key_hex:)
      FileUtils.mkdir_p(File.dirname(path))
      payload = encrypt(plaintext, key_hex: key_hex)
      tmp = "#{path}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.write(tmp, "#{payload}\n")
      File.rename(tmp, path)
    ensure
      File.delete(tmp) if tmp && File.exist?(tmp)
    end
    private_class_method :write_encrypted

    def ensure_gitignored(dir, kp)
      gitignore = File.join(dir, ".gitignore")
      return unless File.file?(gitignore)

      rel = kp.sub(/\A#{Regexp.escape(dir.chomp("/") + "/")}/, "")
      content = File.read(gitignore)
      return if content.lines.any? { |l| [rel, "/#{rel}", "/config/*.key", "/config/credentials/*.key"].include?(l.strip) }

      sep = content.end_with?("\n") || content.empty? ? "" : "\n"
      File.write(gitignore, "#{content}#{sep}/#{rel}\n")
    end
    private_class_method :ensure_gitignored
  end
end
