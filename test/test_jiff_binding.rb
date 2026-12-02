# frozen_string_literal: true

# Shared vetted `jiff` binding (`use_bindings :jiff`) in axum_dsl: resolves from r2r-core with no
# local bindings/ folder, emits `jiff = "0.2"` plus `R2rJiffClock` support items and `jiff_*` wrappers
# for all 9 opaque types, generates Sorbet RBI declarations, integrates with vetted pinning, and runs
# law tests covering fixed clocks, DST gap/fold handling, and HTTP-date formatting.
#
#   ruby -Ilib test/test_jiff_binding.rb
#   AXUM_CARGO=1 ruby -Ilib test/test_jiff_binding.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "axum_dsl"

class TestJiffBinding < Minitest::Test
  ALL_TYPES_DSL = <<~'RUBY'
    # typed: true
    server "jiff_demo", version: "0.1.0"
    set :port, 8080

    use_bindings :jiff

    params :TimeInput do
      field :iso, :string, in: :query
      field :tz, :string, in: :query
    end

    helper :format_epoch, args: [:i64], returns: :string do |secs|
      ts = Jiff.timestamp_from_second(secs) || raise("invalid epoch")
      Jiff.timestamp_httpdate(ts)
    end

    get "/all", params: :TimeInput do
      sys = Jiff.clock_system
      now_ts = Jiff.clock_now(sys)
      fixed = Jiff.clock_fixed(now_ts)
      dur = Jiff.duration_from_secs(60)
      later_clk = Jiff.clock_advance(fixed, dur)
      later_ts = Jiff.clock_now(later_clk)

      tz = Jiff.tz_get(params[:tz]) || Jiff.tz_utc
      z = Jiff.timestamp_in_tz(later_ts, tz)

      d = Jiff.date(2024, 3, 10) || raise("bad date")
      t = Jiff.time(2, 30, 0, 0) || raise("bad time")
      dt = Jiff.date_at(d, t)
      sp = Jiff.span_days(1) || raise("bad span")
      dt2 = Jiff.datetime_add_span(dt, sp) || dt

      z_compat = Jiff.datetime_in_tz(dt, tz)
      z_strict = Jiff.datetime_in_tz_reject(dt, tz)
      status_tag = z_strict.nil? ? "rejected" : "ok"

      z_compat_s = z_compat.nil? ? "" : Jiff.zoned_to_string(z)
      text("#{params[:iso]}|#{format_epoch(0)}|#{Jiff.datetime_to_string(dt2)}|#{status_tag}|#{z_compat_s}")
    end
  RUBY

  LAW_DSL = <<~RUBY
    # typed: true
    server "jiff_laws", version: "0.1.0"
    set :port, 8080

    use_bindings :jiff

    params :Delta do
      field :delta, :i64, min: -86_400, max: 86_400
    end

    get "/now" do
      clk = Jiff.clock_system
      text(Jiff.timestamp_to_string(Jiff.clock_now(clk)))
    end

    law :fixed_clock_and_advance, forall: :Delta, cases: 16 do |delta|
      ts0 = Jiff.timestamp_from_second(1_700_000_000)
      if ts0.nil?
        false
      else
        clk = Jiff.clock_fixed(ts0)
        clk2 = Jiff.clock_advance(clk, Jiff.duration_from_secs(delta))
        Jiff.timestamp_as_second(Jiff.clock_now(clk)) == 1_700_000_000 &&
          Jiff.timestamp_as_second(Jiff.clock_now(clk2)) == 1_700_000_000 + delta
      end
    end

    law :dst_spring_forward_gap_and_fall_back_fold do
      ny = Jiff.tz_get("America/New_York")
      if ny.nil?
        false
      else
        # Spring-forward gap: 2024-03-10T02:30:00 does not exist in America/New_York
        gap = Jiff.datetime(2024, 3, 10, 2, 30, 0)
        # Fall-back fold: 2024-11-03T01:30:00 occurs twice in America/New_York
        fold = Jiff.datetime(2024, 11, 3, 1, 30, 0)
        # Unambiguous civil time
        ok_dt = Jiff.datetime(2024, 7, 4, 12, 0, 0)
        if gap.nil?
          false
        else
          compat = Jiff.datetime_in_tz(gap, ny)
          if compat.nil?
            false
          elsif fold.nil?
            false
          elsif ok_dt.nil?
            false
          else
            !Jiff.zoned_to_string(compat).empty? &&
              Jiff.datetime_in_tz_reject(gap, ny).nil? &&
              Jiff.datetime_in_tz_reject(fold, ny).nil? &&
              !Jiff.datetime_in_tz_reject(ok_dt, ny).nil?
          end
        end
      end
    end

    law :httpdate_roundtrip do
      epoch = Jiff.timestamp_from_second(0)
      if epoch.nil?
        false
      else
        http = Jiff.timestamp_httpdate(epoch)
        parsed = Jiff.timestamp_parse_httpdate(http)
        if parsed.nil?
          false
        else
          http == "Thu, 01 Jan 1970 00:00:00 GMT" && Jiff.timestamp_cmp(epoch, parsed) == 0
        end
      end
    end
  RUBY

  def with_dsl(src, filename: "app.rbst")
    Dir.mktmpdir("axum_jiff") do |dir|
      # Deliberately NO bindings/ folder in dir: must resolve via R2rCore.shared_binding_path(:jiff).
      path = File.join(dir, filename)
      File.write(path, src)
      yield path, dir
    end
  end

  def test_compiles_without_local_bindings_folder_and_emits_all_nine_types_and_support_items
    with_dsl(ALL_TYPES_DSL) do |path, _dir|
      AxumDsl::Notify.reset!
      ir = AxumDsl.read(path)
      notes = AxumDsl::Notify.notes.map(&:code)
      assert_includes notes, "N-BINDING"
      refute_includes notes, "N-RUST-INJECTED", "binding rust_item must not trigger N-RUST-INJECTED"

      files = AxumDsl::Emit.files(ir, path)
      cargo = files["Cargo.toml"]
      main = files["src/main.rs"]

      assert_includes cargo, 'jiff = "0.2"'
      assert_includes main, "enum R2rJiffClock {"
      assert_includes main, "impl R2rJiffClock {"

      # All 9 opaque types appear in emitted wrapper signatures
      assert_includes main, "fn jiff_clock_system() -> R2rJiffClock {"
      assert_includes main, "fn jiff_clock_fixed(ts: &jiff::Timestamp) -> R2rJiffClock {"
      assert_includes main, "fn jiff_clock_advance(clock: &R2rJiffClock, dur: &jiff::SignedDuration) -> R2rJiffClock {"
      assert_includes main, "fn jiff_tz_get(name: &str) -> Option<jiff::tz::TimeZone> {"
      assert_includes main, "fn jiff_tz_utc() -> jiff::tz::TimeZone {"
      assert_includes main, "fn jiff_timestamp_from_second(secs: i64) -> Option<jiff::Timestamp> {"
      assert_includes main, "fn jiff_timestamp_httpdate(ts: &jiff::Timestamp) -> String {"
      assert_includes main, "fn jiff_timestamp_in_tz(ts: &jiff::Timestamp, tz: &jiff::tz::TimeZone) -> jiff::Zoned {"
      assert_includes main, "fn jiff_zoned_to_string(z: &jiff::Zoned) -> String {"
      assert_includes main, "fn jiff_date(year: i32, month: i32, day: i32) -> Option<jiff::civil::Date> {"
      assert_includes main, "fn jiff_time(hour: i32, minute: i32, second: i32, nanosecond: i32) -> Option<jiff::civil::Time> {"
      assert_includes main, "fn jiff_date_at(d: &jiff::civil::Date, t: &jiff::civil::Time) -> jiff::civil::DateTime {"
      assert_includes main, "fn jiff_span_days(n: i64) -> Option<jiff::Span> {"
      assert_includes main, "fn jiff_datetime_add_span(dt: &jiff::civil::DateTime, span: &jiff::Span) -> Option<jiff::civil::DateTime> {"
      assert_includes main, "fn jiff_datetime_in_tz(dt: &jiff::civil::DateTime, tz: &jiff::tz::TimeZone) -> Option<jiff::Zoned> {"
      assert_includes main, "fn jiff_datetime_in_tz_reject(dt: &jiff::civil::DateTime, tz: &jiff::tz::TimeZone) -> Option<jiff::Zoned> {"
      assert_includes main, "fn jiff_duration_from_secs(secs: i64) -> jiff::SignedDuration {"
    end
  end

  def test_rbi_generate_succeeds_on_jiff_rbst
    with_dsl(ALL_TYPES_DSL, filename: "app.rbst") do |path, _dir|
      rbi = AxumDsl::Rbi.generate([path])
      assert_match(/\A# typed: strict\n/, rbi)
      assert_includes rbi, "def format_epoch(secs); end"
      %w[Timestamp Zoned Date Time DateTime Span SignedDuration TimeZone Clock].each do |t|
        assert_includes rbi, "class Jiff::#{t}; end"
      end
    end
  end

  def test_vet_fixture_reads_and_emits_jiff_crate
    vet_path = File.expand_path("vet/jiff.axum.rb", __dir__)
    assert File.file?(vet_path)
    ir = AxumDsl.read(vet_path)
    assert_equal [{ "name" => "jiff", "version" => "0.2" }], ir["crates"]
    files = AxumDsl::Emit.files(ir, vet_path)
    assert_includes files["Cargo.toml"], 'jiff = "0.2"'
    assert_includes files["src/main.rs"], "enum R2rJiffClock {"
  end

  def test_pinned_check_respects_vetted_lock_contents
    assert AxumDsl::Emit.pinned?({ "crates" => [] })
    refute AxumDsl::Emit.pinned?({ "crates" => [{ "name" => "heck", "version" => "0.5" }] })
    refute AxumDsl::Emit.pinned?({ "crates" => [{ "name" => "jiff", "version" => "0.1" }] })
    refute AxumDsl::Emit.pinned?({ "crates" => [{ "name" => "jiff", "version" => "0.2", "features" => ["tz-system"] }] })

    has_jiff = AxumDsl::Lockfile.parse(File.read(AxumDsl::Emit::VETTED_LOCK)).any? { |p| p["name"] == "jiff" }
    assert_equal has_jiff, AxumDsl::Emit.pinned?({ "crates" => [{ "name" => "jiff", "version" => "0.2" }] })
  end

  def test_laws_emit_and_mark_law_only_jiff_wrappers
    with_dsl(LAW_DSL, filename: "laws.rbst") do |path, _dir|
      ir = AxumDsl.read(path)
      files = AxumDsl::Emit.files(ir, path)
      main = files["src/main.rs"]

      assert_includes files["Cargo.toml"], 'jiff = "0.2"'
      assert_includes main, "#[cfg(test)]\nmod laws {"
      assert_includes main, "fn law_fixed_clock_and_advance(delta: i64) -> Result<bool, String> {"
      assert_includes main, "fn law_dst_spring_forward_gap_and_fall_back_fold() -> Result<bool, String> {"
      assert_includes main, "fn law_httpdate_roundtrip() -> Result<bool, String> {"

      attr = "#[cfg_attr(not(test), allow(dead_code))]"
      assert_includes main, "#{attr}\nfn jiff_clock_fixed("
      assert_includes main, "#{attr}\nfn jiff_datetime_in_tz_reject("
      refute_includes main, "#{attr}\nfn jiff_clock_system(", "route /now calls clock_system"
    end
  end

  def test_cargo_runs_jiff_laws
    skip "set AXUM_CARGO=1 to compile and run jiff laws with cargo" unless ENV["AXUM_CARGO"]

    with_dsl(LAW_DSL, filename: "laws.rbst") do |path, dir|
      ir = AxumDsl.read(path)
      out = File.join(dir, "crate")
      AxumDsl::Emit.files(ir, path).each do |rel, text|
        dest = File.join(out, rel)
        FileUtils.mkdir_p(File.dirname(dest))
        File.write(dest, text)
      end
      locked = AxumDsl::Emit.pinned?(ir)
      AxumDsl::Lockfile.pin(out, AxumDsl::Emit::VETTED_LOCK) if locked
      flags = locked ? ["--locked"] : []
      env = { "RUSTFLAGS" => "-Dwarnings", "CARGO_TARGET_DIR" => File.join(Dir.tmpdir, "axum_dsl_laws_target") }
      build, st0 = Open3.capture2e(env, "cargo", "build", "--quiet", *flags, chdir: out)
      assert st0.success?, build
      test_out, st1 = Open3.capture2e(env, "cargo", "test", "--quiet", *flags, chdir: out)
      assert st1.success?, test_out
      assert_match(/test result: ok\. 3 passed/, test_out)
    end
  end
end
