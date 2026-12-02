# frozen_string_literal: true

require "json"

module AxumDsl
  # Opt-in modular multi-crate Cargo workspace codegen (`set :workspace, true` or `--workspace`).
  #
  # Splits the generated crate into a strictly acyclic 3-crate DAG so edits to routes, filters,
  # helpers, or views recompile only `crates/app` while `crates/runtime` and `crates/db` keep their
  # mtime and Cargo artifacts:
  #
  #   crates/runtime (axum_dsl_runtime, lib) -> no internal dependencies
  #     AppError, disable_transparent_huge_pages, shutdown_signal, run_subprocess, checked ints,
  #     scalar/time/HTML helpers, Settings, FileEntry/check_files, AXUM_DSL_CACHE_ROUTES, Cookies,
  #     SignedId, Crc32, Url, Qr, Opengraph, ImageVariant, WebPush, Webhook, Sessions runtime
  #     (excluding rusqlite-typed bcrypt_digest), Locales, Csrf, Sanitize core runtime, Multipart
  #     core runtime, RackDefaults, MethodOverride, FormatExtension, Front, private_cache,
  #     rate_limit, profile/trace span helpers.
  #
  #   crates/db (axum_dsl_db, lib; emitted only when `database` is declared) -> axum_dsl_runtime
  #     Records (pub structs, fields, methods), Db::Sqlite pool/writer/reader/checkpointer/migrations/
  #     schema-check/console, query_*/execute_* statements, sync bcrypt_digest (uses rusqlite::Result),
  #     and ResponseCache (mutually coupled with db_open, db_write, and db_table_gen_bump_all).
  #
  #   crates/app (ir["name"], bin) -> axum_dsl_runtime (+ axum_dsl_db when database is declared)
  #     Params structs/validators/form extras, regex statics (unless referenced by a record method),
  #     rust_file modules (crates/app/src/<mod>.rs), rust_item, subproc wrappers, bindings, opaque
  #     record checks, Sanitize declared profiles & partial renderers, user helpers, Sessions
  #     currents, Cable, error/openapi/route/before/not_found handlers, #[global_allocator], main(),
  #     and tests/laws.
  #
  # Static and serve_file assets stay at the workspace root so ServeDir::new("public") resolves when
  # the binary runs from the output directory.
  module EmitWorkspace
    RUNTIME_FILE = "crates/runtime/src/lib.rs"
    DB_FILE = "crates/db/src/lib.rs"
    APP_FILE = "crates/app/src/main.rs"

    # Structs in crates/runtime whose fields are read or constructed directly by crates/db or crates/app.
    PUBLIC_FIELD_STRUCTS = %w[Settings AxumDslFlash AxumDslUpload AxumDslStored AxumDslMention].freeze

    module_function

    def files(ir, src)
      plan = Emit.route_plan(ir)
      has_db = !ir["database"].nil?
      ranges = []

      runtime_rs = build_runtime_rs(ir, plan, src)
      db_rs = has_db ? build_db_rs(ir, src, ranges) : nil
      app_rs = build_app_rs(ir, plan, src, ranges)

      map = { "source" => src, "ranges" => ranges }

      out = {
        "Cargo.toml" => workspace_cargo(has_db),
        R2rCore::Toolchain::FILE => R2rCore::Toolchain::TEXT,
        "crates/runtime/Cargo.toml" => runtime_cargo(ir),
        RUNTIME_FILE => runtime_rs,
        "crates/app/Cargo.toml" => app_cargo(ir, has_db),
        APP_FILE => app_rs,
        CargoBuild::MAP => "#{JSON.pretty_generate(map)}\n"
      }
      if has_db
        out["crates/db/Cargo.toml"] = db_cargo(ir)
        out[DB_FILE] = db_rs
      end
      ir["modules"].to_a.each { |m| out["crates/app/src/#{m['name']}.rs"] = m["source"] }
      ir["assets"].to_a.each { |a| out[a["path"]] = a["text"] }
      out
    end

    def workspace_cargo(has_db)
      members = ["crates/runtime", *("crates/db" if has_db), "crates/app"]
      <<~TOML
        [workspace]
        members = [#{members.map { |m| "\"#{m}\"" }.join(", ")}]
        default-members = ["crates/app"]
        resolver = "2"

        # One codegen unit with fat LTO; not `panic = "abort"`, so a panicking request still answers 500.
        [profile.release]
        lto = "fat"
        codegen-units = 1
      TOML
    end

    def record_uses_regex?(ir)
      ir["records"].to_a.any? do |r|
        r["methods"].to_a.any? { |m| (m["locals"].to_a + [m["expr"].to_s]).any? { |l| l.include?("REGEX_") } }
      end
    end

    def runtime_uses_axum?(ir)
      !ir["cookies"].nil? ||
        Emit.layer?(ir, "csrf") ||
        Emit.layer?(ir, "private_cache") ||
        Emit.layer?(ir, "rate_limit") ||
        Emit.layer?(ir, "fetch_metadata") ||
        RackDefaults.used?(ir) ||
        Multipart.used?(ir) ||
        MethodOverride.used?(ir) ||
        FormatExtension.used?(ir) ||
        ForceSsl.used?(ir) ||
        SendFile.send_data_used?(ir) ||
        HttpParity.used?(ir) ||
        Front.used?(ir) ||
        !Front.header_statics(ir).empty? ||
        ir["serve_files"].to_a.any? { |f| f["max_age"] } ||
        Emit.profile?(ir) ||
        Emit.forwarded?(ir) ||
        SignedId.used?(ir) ||
        %w[request_ip request_base_url user_agent request_referrer turbo_frame_request? turbo_stream_request? respond_to].any? { |b| Sessions.builtin?(ir, b) }
    end

    def runtime_axum_features(ir)
      feats = %w[http1 tokio]
      feats.push("query", "form") if Multipart.uploads_used?(ir)
      feats
    end

    def runtime_tokio_features(ir)
      feats = %w[macros signal]
      needs_rt = Sessions.builtin?(ir, "bcrypt_verify") || Sessions.builtin?(ir, "bcrypt_hash") || ImageVariant.used?(ir)
      feats.unshift("rt-multi-thread") if needs_rt
      feats.push("net", "time") if Opengraph.used?(ir) || WebPush.used?(ir)
      feats << "fs" if Multipart.stores?(ir) || SignedId.flag?(ir, SignedId::DISK_UPLOAD)
      feats
    end

    def runtime_cargo(ir)
      deps = []
      deps << "axum = { version = \"0.8\", default-features = false, features = [#{runtime_axum_features(ir).map { |f| "\"#{f}\"" }.join(', ')}] }" if runtime_uses_axum?(ir)
      deps << "tokio = { version = \"1\", features = [#{runtime_tokio_features(ir).map { |f| "\"#{f}\"" }.join(', ')}] }"
      deps << 'serde = { version = "1", features = ["derive"] }' if Multipart.uploads_used?(ir) || ir["cookies"]
      deps << Emit.serde_json_dep(ir) if ir["cookies"] || SignedId.used?(ir) || Opengraph.used?(ir) || WebPush.used?(ir)
      deps << 'tracing = "0.1"' if Emit.profile?(ir) || Emit.forwarded?(ir)

      extra_groups = [
        (ir["all_emoji"] || record_uses_regex?(ir) ? "\nregex = \"1\"" : ""),
        (Front.used?(ir) ? "\nhttpdate = \"1\"\nflate2 = { version = \"1\", default-features = false, features = [\"zlib-rs\", \"runtime_detection\"] }" : ""),
        (Sessions.builtin?(ir, "random_token") ? "\nrand = \"0.9\"" : ""),
        (Sessions.builtin?(ir, "bcrypt_verify") || Sessions.builtin?(ir, "bcrypt_hash") ? "\nbcrypt = \"0.17\"" : ""),
        Cookies.deps(ir),
        SignedId.deps(ir),
        Sanitize.deps(ir),
        Multipart.deps(ir),
        Opengraph.deps(ir),
        ImageVariant.deps(ir),
        WebPush.deps(ir),
        Webhook.deps(ir)
      ]
      extra = Emit.dependency_lines(*extra_groups)

      <<~TOML
        [package]
        name = "axum_dsl_runtime"
        version = "#{ir['version']}"
        edition = "2021"

        [dependencies]
        #{deps.join("\n")}#{extra}

        [target.'cfg(target_os = "linux")'.dependencies]
        libc = "0.2"
      TOML
    end

    def db_cargo(ir)
      deps = ['axum_dsl_runtime = { path = "../runtime" }']
      deps << 'tokio = { version = "1", features = ["sync"] }'
      deps << 'serde = { version = "1", features = ["derive"] }' if ir["records"].to_a.any?
      deps << Emit.serde_json_dep(ir)
      deps << 'tracing = "0.1"' if Emit.profile?(ir)
      deps << 'bcrypt = "0.17"' if Sessions.builtin?(ir, "bcrypt_digest")
      if ResponseCache.used?(ir)
        deps << 'axum = { version = "0.8", default-features = false, features = ["http1", "tokio"] }'
      end
      extra = Emit.dependency_lines(Emit.database_deps(ir), ResponseCache.deps(ir))

      <<~TOML
        [package]
        name = "axum_dsl_db"
        version = "#{ir['version']}"
        edition = "2021"

        [dependencies]
        #{deps.join("\n")}#{extra}
      TOML
    end

    def app_cargo(ir, has_db)
      deps = [
        'axum_dsl_runtime = { path = "../runtime" }',
        *('axum_dsl_db = { path = "../db" }' if has_db),
        "axum = { version = \"0.8\", default-features = false, features = [#{Emit.axum_features(ir).map { |f| "\"#{f}\"" }.join(', ')}] }",
        "tokio = { version = \"1\", features = [#{Emit.tokio_features_line(ir)}] }",
        'serde = { version = "1", features = ["derive"] }',
        Emit.serde_json_dep(ir),
        'anyhow = "1"',
        'tikv-jemallocator = "0.6"'
      ]
      app_regex = !ir["regexes"].to_a.empty? && !record_uses_regex?(ir) ? Emit.regex_dep(ir) : ""
      # User Rust hatches (rust_file / rust_item / binding_rust_items) may name rusqlite directly when a database exists.
      app_db_dep = has_db && (ir["modules"].to_a.any? || ir["items"].to_a.any? || ir["binding_rust_items"].to_a.any?) ? Emit.database_deps(ir) : ""
      app_cable_dep = Cable.used?(ir) && ir["cable"]["channels"].to_a.any? { |c| c["signed_stream"] } ? "\nbase64 = \"0.22\"" : ""
      extra = Emit.dependency_lines(app_regex, Emit.tower_http_dep(ir), Emit.tracing_deps(ir), Emit.crate_deps(ir), app_db_dep, app_cable_dep, Mailers.deps(ir))

      <<~TOML
        [package]
        name = "#{ir['name']}"
        version = "#{ir['version']}"
        edition = "2021"

        [dependencies]
        #{deps.join("\n")}#{extra}
        #{Emit.laws_dev_dep(ir).empty? ? "" : "\n#{Emit.laws_dev_dep(ir).chomp}\n"}
      TOML
    end

    # Splits Emit::ALLOCATOR into [global_allocator_lines (for crates/app), thp_lines (for crates/runtime)].
    def split_allocator
      lines = Emit::ALLOCATOR.lines.map(&:chomp)
      cut = lines.index { |l| l.include?("With transparent huge pages") }
      [lines[0...cut].reverse.drop_while(&:empty?).reverse, lines[cut..]]
    end

    def build_runtime_rs(ir, plan, src)
      o = ["// Generated by axum_dsl #{VERSION} from #{File.basename(src)}. Do not edit."]
      if record_uses_regex?(ir) && !ir["regexes"].to_a.empty?
        o << "use regex::Regex;"
        o << "use std::sync::LazyLock;"
        o << ""
        ir["regexes"].each do |r|
          o << "pub static #{r['id']}: LazyLock<Regex> = LazyLock::new(|| Regex::new(#{AxumDsl.rstr(r['pattern'])}).unwrap());"
        end
        o << ""
      end
      if Emit.app_error_used?(ir, plan)
        o << "// the error type of a body that can fail: written by the compiler"
        o.concat(Emit::APP_ERROR.lines.map(&:chomp))
        o << ""
        if ir["app_error_class_name"]
          o.concat(Emit::APP_ERROR_CLASS_NAME.lines.map(&:chomp))
          o << ""
        end
      end
      if ir["subprocs"].to_a.any? || ir["modules"].to_a.any? { |m| m["uses"] == "subprocess" }
        o << "// subprocess helper (cmd_fn / script_fn): written by the compiler"
        o.concat(Emit::RUN_SUBPROCESS.lines.map(&:chomp))
        o << ""
      end
      unless ir["checked"].to_a.empty?
        o << "// overflow-checked integer arithmetic (only what this server uses): written by the compiler"
        o.concat(Emit.checked_int_lines(ir["checked"], ir["law_only_runtime"].to_a))
      end
      { "str_to_i" => ["String#to_i", Emit::STR_TO_I], "str_to_int" => ["Integer(text, 10)", Emit::STR_TO_INT],
        "time_number" => ["Time#to_fs(:number)", Emit::TIME_NUMBER], "time_iso8601" => ["Time#iso8601", Emit::TIME_ISO8601],
        "time_ms" => ["a :time in milliseconds", Emit::TIME_MS],
        "utc_stamp" => ["current UTC timestamp (SQLite strftime format)", Emit::UTC_STAMP] }.each do |key, (what, rust)|
        next unless ir["helpers"].to_a.include?(key)

        o << "// #{what} (Ruby rules, i64 result): written by the compiler"
        o << Emit::LAW_ONLY if ir["law_only_runtime"].to_a.include?(key)
        o.concat(rust.lines.map(&:chomp))
        o << ""
      end
      if ir["html_escape"]
        o << "// HTML escaping for h(...) (raw(...) is the unescaped door): written by the compiler"
        o.concat(Emit::HTML_ESCAPE.lines.map(&:chomp))
        o << ""
      end
      if ir["html_escape_into"]
        o << "// HTML escaping for a view's `{{ name }}`, written into the render's buffer: written by the compiler"
        o.concat(Emit::HTML_ESCAPE_INTO.lines.map(&:chomp))
        o << ""
      end
      if ir["builtins"].to_a.include?("json_object")
        o << "// Direct-buffer JSON serialization helpers for json_object(...): written by the compiler"
        o.concat(Emit::JSON_OBJECT_HELPERS.lines.map(&:chomp))
        o << ""
      end
      o.concat(Sanitize.runtime_items(ir))
      o.concat([*Emit.settings_runtime(ir), ""]) if Emit.settings?(ir)
      if ResponseCache.used?(ir)
        list = ResponseCache.routes(ir).map { |r| AxumDsl.rstr(r["path"]) }.uniq.join(", ")
        o << "// routes cached by ResponseCache (shared with Front in crates/runtime and ResponseCache in crates/db)"
        o << "pub const AXUM_DSL_CACHE_ROUTES: &[&str] = &[#{list}];"
        o << ""
      end
      o.concat([*Cookies.runtime_lines(ir), ""]) if ir["cookies"]
      o.concat([*Cookies.flash_lines(ir["flash"]), ""]) if ir["flash_used"]
      o.concat([*SignedId.items(ir), ""]) if SignedId.used?(ir)
      o.concat([*Crc32.items(ir), ""]) if Crc32.used?(ir)
      o.concat([*Url.items(ir), ""]) if Url.used?(ir)
      o.concat([*Qr.items(ir), ""]) if Qr.used?(ir)
      o.concat(Opengraph.items(ir))
      o.concat(ImageVariant.items(ir))
      o.concat(WebPush.items(ir))
      o.concat(Webhook.items(ir))
      o.concat(Sessions.items(ir, include_bcrypt_digest: false))
      o.concat(Locales.items(ir))
      o.concat(Csrf.items(ir))
      o.concat([*Emit.private_cache_runtime(ir), ""]) if Emit.layer?(ir, "private_cache")
      o.concat([*RackDefaults.runtime(ir), ""]) if RackDefaults.used?(ir)
      o.concat(Multipart.items(ir))
      o.concat([*MethodOverride.runtime, ""]) if MethodOverride.used?(ir)
      o.concat([*FormatExtension.runtime(ir), ""]) if FormatExtension.used?(ir)
      o.concat([*ForceSsl.runtime_lines(ir), ""]) if ForceSsl.used?(ir)
      o.concat([*SendFile.send_data_items(ir), ""]) if SendFile.send_data_used?(ir)
      o.concat([*HttpParity.runtime_lines(ir), ""]) if HttpParity.used?(ir)
      o.concat(Front.items(ir)) if Front.used?(ir)
      o.concat(Front.static_items(ir))
      o.concat(Front.serve_file_items(ir))
      o.concat([*Emit.rate_limit_runtime(ir), ""]) if Emit.layer?(ir, "rate_limit")
      o.concat(Emit.files_runtime(ir))
      if Emit.profile?(ir)
        o << "// The root span of every request, for `set :profile, true`: written by the compiler"
        o.concat(Emit::PROFILE_REQUEST.lines.map(&:chomp))
        o << ""
      end
      if Emit.forwarded?(ir)
        o << "// The request span of `use_layer :trace, forwarded: true`: written by the compiler"
        o.concat(Emit::CLIENT_SPAN.lines.map(&:chomp))
        o << ""
      end
      o << "// Resolves on ctrl-c or SIGTERM, so the server stops taking connections and drains: written by the compiler"
      o.concat(Emit::SHUTDOWN_SIGNAL.lines.map(&:chomp))
      o << ""
      _, thp_lines = split_allocator
      o.concat(thp_lines)
      "#{publish_rust(o).join("\n")}\n"
    end

    def build_db_rs(ir, src, ranges)
      o = [
        "// Generated by axum_dsl #{VERSION} from #{File.basename(src)}. Do not edit.",
        "#[allow(unused_imports)]",
        "use axum_dsl_runtime::*;",
        ""
      ]
      raw_ranges = []
      Db.backend(ir["database"]["adapter"]).items(ir, pub_items: true).each do |decl, what, lines|
        if decl
          Emit.mapped(o, raw_ranges, decl, what) { o.concat(lines) }
        else
          o.concat(lines)
        end
        o << ""
      end
      bcrypt = Sessions.bcrypt_digest_items(ir)
      o.concat(publish_rust(bcrypt)) unless bcrypt.empty?
      if ResponseCache.used?(ir)
        rc = ResponseCache.items(ir).reject { |l| l.start_with?("const AXUM_DSL_CACHE_ROUTES:") }
        o.concat(publish_rust(rc))
      end
      if Jobs.db_backed?(ir)
        o.concat(Jobs.db_store_items(ir, pub: true))
      end
      Emit.source_map(o, raw_ranges, src)["ranges"].each { |r| ranges << r.merge("file" => DB_FILE) }
      "#{o.join("\n")}\n"
    end

    def build_app_rs(ir, plan, src, ranges)
      regexes = ir["regexes"].to_a
      o = [
        "// Generated by axum_dsl #{VERSION} from #{File.basename(src)}. Do not edit.",
        "#[allow(unused_imports)]",
        "use axum_dsl_runtime::*;",
        *(ir["database"] ? ["#[allow(unused_imports)]", "use axum_dsl_db::*;"] : []),
        ""
      ]
      raw_ranges = []
      ir["modules"].to_a.each { |m| o << "mod #{m['name']};" }
      o << "" unless ir["modules"].to_a.empty?
      checks, error_impls = Emit.struct_check_sets(plan, ir)
      clones = Emit.clone_structs(ir)
      plan["structs"].each do |s|
        Emit.mapped(o, raw_ranges, s, "params `#{s['owner']}`") do
          derives = []
          derives << "Clone" if clones.key?(s["owner"])
          derives << "serde::Serialize" << "serde::Deserialize"
          o << "#[derive(#{derives.join(', ')})]"
          o << "struct #{s['name']} {"
          s["fields"].each do |f|
            Emit.field_attrs(f, s["name"]).each { |a| o << "    #{a}" }
            ty = Emit.field_rust_type(f["type"])
            o << "    #{f['name']}: #{f['optional'] ? "Option<#{ty}>" : ty},"
          end
          o << "}"
        end
        s["fields"].select { |f| f.key?("default") }.each { |f| o.concat(["", *Emit.default_fn(s["name"], f)]) }
        o << ""
      end
      plan["structs"].each do |s|
        want_check = checks.include?(s["name"])
        want_errors = error_impls.include?(s["name"])
        next unless want_check || want_errors

        Emit.mapped(o, raw_ranges, s, "params `#{s['owner']}` (constraints)") { o.concat(Emit.check_impl(s, ir, check: want_check, errors: want_errors)) }
        o << ""
      end
      o.concat(Multipart.struct_impls(plan))
      unless regexes.empty?
        if record_uses_regex?(ir)
          o << "#[cfg(test)]"
          o << "use std::sync::LazyLock;"
          o << ""
        else
          o << "use regex::Regex;"
          o << "use std::sync::LazyLock;"
          o << ""
          regexes.each do |r|
            o << "static #{r['id']}: LazyLock<Regex> = LazyLock::new(|| Regex::new(#{AxumDsl.rstr(r['pattern'])}).unwrap());"
          end
          o << ""
        end
      end
      ir["items"].to_a.each do |code|
        o << "// injected Rust (rust_item): written by hand, not generated"
        o.concat(code.lines.map(&:chomp))
        o << ""
      end
      ir["subprocs"].to_a.each do |sp|
        Emit.mapped(o, raw_ranges, sp, "subprocess `#{sp['name']}`") { o.concat(Emit.subproc_fn(sp)) }
        o << ""
      end
      ir["binding_rust_items"].to_a.each do |code|
        o << "// binding support items (see bindings/): written by the compiler"
        o.concat(code.lines.map(&:chomp))
        o << ""
      end
      ir["binding_fns"].to_a.each do |b|
        o << "// binding function (see bindings/): written by the compiler"
        o << Emit::LAW_ONLY if b["law_only"]
        o.concat(Emit.binding_fn(b))
        o << ""
      end
      CompositeTypes::Opaque.types.reject { |t| t.fields.to_a.empty? }.each { |t| Emit.record_check(o, raw_ranges, t) }
      o.concat(Sanitize.profile_items(ir))
      ir["user_helpers"].to_a.each do |h|
        Emit.mapped(o, raw_ranges, h, "helper `#{h['name']}`") do
          o << Emit::LAW_ONLY if ir["law_only_helpers"].to_a.include?(h["name"])
          o.concat(Emit.helper_fn(h))
        end
        o << ""
      end
      if Sessions.currents?(ir)
        o.concat(Sessions.currents_lines(ir))
        cacheable = Sessions.cacheable_currents(ir)
        ir["currents"].each do |c|
          Emit.mapped(o, raw_ranges, c, "current `#{c['name']}`") { o.concat(Sessions.current_fn(c, cache_mask: cacheable[c["name"]])) }
          o << ""
        end
      end
      if Cable.used?(ir)
        Emit.mapped(o, raw_ranges, ir["cable"], "cable `#{ir['cable']['path']}`") { o.concat(Cable.items(ir)) }
        o << ""
      end
      if Jobs.used?(ir)
        o.concat(Jobs.worker_items(Emit.prepare_jobs_ir(ir)))
      end
      if Mailers.used?(ir)
        o.concat(Mailers.runtime_items(ir))
      end
      if Emit.error_needed?(ir, plan)
        if ir["error"] && ir["error"]["line"]
          Emit.mapped(o, raw_ranges, ir["error"], "error filter") { o.concat(Emit.error_runtime(ir)) }
        else
          o.concat(Emit.error_runtime(ir))
        end
        o << ""
      end
      if ir["openapi"]
        o.concat(Emit.openapi_fns(ir))
        o << ""
      end
      plan["routes"].each_with_index do |entry, i|
        Emit.mapped(o, raw_ranges, entry["route"], "route `#{entry['route']['method']} #{entry['route']['path']}`") do
          o.concat(Emit.route_fn(entry, "route_#{i + 1}", profile: (Emit.profile_at(entry["route"], src) if Emit.profile?(ir))))
        end
        o << ""
      end
      ir["before"].to_a.each_with_index do |b, i|
        Emit.mapped(o, raw_ranges, b, "before filter") { o.concat(Emit.before_fn(ir, b, "before_#{i + 1}")) }
        o << ""
      end
      if ir["not_found"]
        Emit.mapped(o, raw_ranges, ir["not_found"], "not_found filter") { o.concat(Emit.not_found_fn(ir["not_found"])) }
        o << ""
      end
      global_alloc, = split_allocator
      o << "// jemalloc as the global allocator: written by the compiler"
      o.concat(global_alloc)
      o << ""
      o.concat(Emit.main_fn(ir, plan))
      o.concat(Emit.regex_test(regexes))
      o.concat(Emit.laws_mod(ir, src))
      Emit.source_map(o, raw_ranges, src)["ranges"].each { |r| ranges << r.merge("file" => APP_FILE) }
      "#{o.join("\n")}\n"
    end

    # Splits comma-separated Rust type arguments at nesting depth 0 so generic types like HashMap<String, i64> stay intact.
    def split_top_level_commas(text)
      parts = []
      buf = +""
      depth = 0
      text.each_char do |ch|
        case ch
        when "<", "(", "["
          depth += 1
          buf << ch
        when ">", ")", "]"
          depth -= 1 if depth > 0
          buf << ch
        when ","
          if depth == 0
            parts << buf
            buf = +""
          else
            buf << ch
          end
        else
          buf << ch
        end
      end
      parts << buf unless buf.empty?
      parts
    end

    # Advances Rust lexical state (multiline strings, raw strings, nested block comments, char literals, brace depth)
    # across a single line so publish_rust never rewrites inside string literals, comments, or nested blocks.
    def advance_rust_lex(line, state)
      i = 0
      len = line.length
      while i < len
        if state[:block_comment] > 0
          if line[i, 2] == "/*"
            state[:block_comment] += 1
            i += 2
          elsif line[i, 2] == "*/"
            state[:block_comment] -= 1
            i += 2
          else
            i += 1
          end
        elsif !state[:raw_hashes].nil?
          close = %Q("#{"#" * state[:raw_hashes]})
          if line[i, close.length] == close
            state[:raw_hashes] = nil
            i += close.length
          else
            i += 1
          end
        elsif state[:in_string]
          if line[i] == "\\"
            i += 2
          elsif line[i] == '"'
            state[:in_string] = false
            i += 1
          else
            i += 1
          end
        elsif line[i, 2] == "//"
          break
        elsif line[i, 2] == "/*"
          state[:block_comment] += 1
          i += 2
        elsif (i == 0 || !line[i - 1].match?(/[A-Za-z0-9_]/)) && (rm = line[i..].match(/\A[bc]?r(#*)"/))
          state[:raw_hashes] = rm[1].length
          i += rm[0].length
        elsif line[i] == '"'
          state[:in_string] = true
          i += 1
        elsif line[i] == "'"
          if (cm = line[i..].match(/\A'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F_]+\}|.)|[^'\\])'/))
            i += cm[0].length
          else
            i += 1
          end
        elsif line[i] == "{"
          state[:brace_depth] += 1
          i += 1
        elsif line[i] == "}"
          state[:brace_depth] -= 1 if state[:brace_depth] > 0
          i += 1
        else
          i += 1
        end
      end
    end

    # Promotes top-level Rust items (and fields of PUBLIC_FIELD_STRUCTS, tuple structs, and inherent impl methods)
    # to `pub` so crates/db and crates/app can import them via `use axum_dsl_runtime::*;` / `use axum_dsl_db::*;`
    # with zero `private_interfaces` warnings under `RUSTFLAGS=-Dwarnings`.
    def publish_rust(lines)
      lex = { in_string: false, raw_hashes: nil, block_comment: 0, brace_depth: 0 }
      in_pub_fields_struct = false
      in_inherent_impl = false
      lines.map do |line|
        out = line
        if !lex[:in_string] && lex[:raw_hashes].nil? && lex[:block_comment] == 0
          depth = lex[:brace_depth]
          if in_pub_fields_struct && depth == 1
            out = line.sub(/\A(    )((?:r#)?[a-z_][a-z0-9_]*: )/, "\\1pub \\2")
          elsif in_inherent_impl && depth == 1
            out = line.sub(/\A(    )((?:(?:async|unsafe)\s+)*fn\b)/, "\\1pub \\2")
          elsif depth == 0
            if (m = line.match(/\Astruct\s+(\w+(?:<[^>]+>)?)\((.+)\);\z/))
              fields = split_top_level_commas(m[2]).map { |f| f.strip.start_with?("pub ") ? f.strip : "pub #{f.strip}" }.join(", ")
              out = "pub struct #{m[1]}(#{fields});"
            elsif (m = line.match(/\A(?:pub\s+)?struct\s+(\w+)(?:<[^>]+>)?\s*\{\z/))
              in_pub_fields_struct = true if PUBLIC_FIELD_STRUCTS.include?(m[1])
              out = line.start_with?("pub ") ? line : "pub #{line}"
            elsif line.match?(/\Aimpl(?:<[^>]+>)?\s+(?:[A-Za-z_]\w*::)*[A-Za-z_]\w*(?:<[^>]+>)?\s*\{\z/) && !line.include?(" for ")
              in_inherent_impl = true
            elsif line.match?(/\A(?:(?:async|unsafe)\s+)*(?:fn|const|static|struct|enum|trait|type)\b/)
              out = "pub #{line}"
            end
          end
        end
        advance_rust_lex(line, lex)
        if lex[:brace_depth] == 0
          in_pub_fields_struct = false
          in_inherent_impl = false
        end
        out
      end
    end
  end
end
