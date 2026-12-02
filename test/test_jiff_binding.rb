# frozen_string_literal: true

require "minitest/autorun"
require "prism"
require "tmpdir"
require "r2r_core"
require "r2r_core/binding_dsl"
require "r2r_core/bindings/jiff_ref"
require "r2r_core/bindings/jiff"

# Minimal dialect host with real R2rCore::Body::OPT / OPT_OF so opaque & nilable binding types parse.
module JiffTestHost
  class CompileError < R2rCore::CompileError; end

  def self.rstr(str) = "\"#{str}\""
  def self.canon(path) = path
  def self.read(path) = @ir_by_path.fetch(path)
  def self.register_ir(path, ir) = (@ir_by_path ||= {})[path] = ir

  SOURCE_FILES = {}.compare_by_identity

  module Body
    OPT = R2rCore::Body::OPT
    OPT_OF = R2rCore::Body::OPT_OF
  end
  module Lsp
    Sources = {}.freeze
  end
  module Diag
    def nodename(node) = node.class.name.split("::").last
    def bad(_node, msg) = raise(CompileError, msg)
  end
  SNAKE = /\A[a-z][a-z0-9_]*\z/
  RUST_KW = [].freeze
  CAMEL = /\A[A-Z]\w*\z/

  Suggest = R2rCore::Suggest
  CompositeTypes = R2rCore::CompositeTypes
  Opaque = R2rCore::Opaque
  BindingDsl = R2rCore::BindingDsl
  RegexTranslate = R2rCore::RegexTranslate
  R2rCore.install(self, :bindings)
  R2rCore.install(self, :rbi)
end

class TestJiffBinding < Minitest::Test
  EXPECTED_TYPES = %w[Timestamp Zoned Date Time DateTime Span SignedDuration TimeZone Clock].freeze

  def test_shared_binding_path_and_vetted_crates
    path = R2rCore.shared_binding_path(:jiff)
    refute_nil path
    assert File.file?(path)
    assert path.end_with?("/bindings/jiff.rb")

    ui_path = R2rCore.shared_binding_path(:jiff, ui: true)
    refute_nil ui_path
    assert File.file?(ui_path)
    assert ui_path.end_with?("/bindings/jiff_ui.rb")

    assert_nil R2rCore.shared_binding_path(:does_not_exist)
    assert_nil R2rCore.shared_binding_path(:does_not_exist, ui: true)

    assert R2rCore.vetted_binding_crate?("jiff")
    assert R2rCore.vetted_binding_crate?(:jiff)
    assert R2rCore.vetted_binding_crate?("jiff", "0.2")
    refute R2rCore.vetted_binding_crate?("jiff", "0.1")
    refute R2rCore.vetted_binding_crate?("unvetted_crate", "1.0")
  end

  def test_bindings_load_falls_back_to_shared_jiff_binding
    Dir.mktmpdir do |dir|
      file = JiffTestHost::Bindings.load(:jiff, root: dir)
      assert_equal "jiff", file.name
      assert_equal "Jiff", file.module_name
      assert_equal R2rCore.shared_binding_path(:jiff), file.path
      assert_equal [["jiff", "0.2"]], file.crates
      assert_equal 1, file.rust_items.size
      assert_includes file.rust_items.first, "enum R2rJiffClock"
      assert_equal EXPECTED_TYPES, file.types.keys
      file.types.each_value { |t| refute t.wire, "#{t.name} must have wire: false" }
      assert_equal "jiff::Timestamp", file.types["Timestamp"].rust
      assert_equal "R2rJiffClock", file.types["Clock"].rust
      assert_operator file.fns.size, :>=, 100
      assert_equal :"ext<Jiff::Clock>", file.fns["clock_system"].returns
      assert_equal [["secs", :i64]], file.fns["timestamp_from_second"].params
      assert_equal :"opt<ext<Jiff::Timestamp>>", file.fns["timestamp_from_second"].returns
    end
  end

  def test_project_local_binding_overrides_shared_jiff_binding
    Dir.mktmpdir do |dir|
      local = File.join(dir, "jiff.rb")
      File.write(local, <<~RUBY)
        module Jiff
          extend T::Sig
          extend R2rCore::BindingDsl

          rust "42i64"
          sig { returns(I64) }
          def self.custom_answer = 42
        end
      RUBY
      file = JiffTestHost::Bindings.load(:jiff, root: dir)
      assert_equal local, file.path
      assert_equal %w[custom_answer], file.fns.keys
      assert_empty file.types
    end
  end

  def test_unknown_binding_raises_env_error
    Dir.mktmpdir do |dir|
      err = assert_raises(JiffTestHost::CompileError) { JiffTestHost::Bindings.load(:missing_binding, root: dir) }
      assert_equal "E-ENV", err.diagnostics.first.code
      assert_includes err.message, "no binding named missing_binding"
    end
  end

  def test_rbi_emits_plain_opaque_types_without_duplicating_records
    ir = {
      "user_helpers" => [],
      "opaque_types" => [
        { "name" => "Rows::Row", "rust" => "rows::Row", "wire" => true, "fields" => [["text", "string", 10]] },
        { "name" => "Jiff::Timestamp", "rust" => "jiff::Timestamp", "wire" => false },
        { "name" => "Jiff::Clock", "rust" => "R2rJiffClock", "wire" => false }
      ]
    }
    JiffTestHost.register_ir("fake.rbst", ir)
    rbi = JiffTestHost::Rbi.generate(["fake.rbst"])
    assert_includes rbi, "class Rows::Row\n  sig { returns(String) }\n  def text; end\nend"
    assert_includes rbi, "class Jiff::Timestamp; end"
    assert_includes rbi, "class Jiff::Clock; end"
    refute_includes rbi, "class Rows::Row; end"
    assert_equal "Jiff::Timestamp", JiffTestHost::Rbi.ruby_type("ext<Jiff::Timestamp>")
    assert_equal "T.nilable(Jiff::Timestamp)", JiffTestHost::Rbi.ruby_type("opt<ext<Jiff::Timestamp>>")
    assert_equal "T::Array[Jiff::Timestamp]", JiffTestHost::Rbi.ruby_type("list<ext<Jiff::Timestamp>>")
  end

  def test_shipped_rbi_covers_all_types_and_methods_in_jiff_rb
    rbi_path = File.expand_path("../rbi/jiff.rbi", __dir__)
    assert File.file?(rbi_path)
    src = File.read(rbi_path, encoding: "UTF-8")
    assert src.start_with?("# typed: strict\n")

    parsed = Prism.parse(src)
    assert_empty parsed.errors

    mod = parsed.value.statements.body.first
    assert_instance_of Prism::ModuleNode, mod
    rbi_classes = mod.body.body.grep(Prism::ClassNode).map { |c| c.constant_path.name.to_s }
    rbi_methods = mod.body.body.grep(Prism::DefNode).map { |d| d.name.to_s }

    Dir.mktmpdir do |dir|
      binding = JiffTestHost::Bindings.load(:jiff, root: dir)
      assert_equal binding.types.keys.sort, rbi_classes.sort
      assert_equal binding.fns.keys.sort, rbi_methods.sort
    end
  end

  def test_jiff_ref_clock_and_timezone
    ts0 = Jiff.timestamp_from_second(1_700_000_000)
    refute_nil ts0

    clk = Jiff.clock_fixed(ts0)
    assert_equal 1_700_000_000, Jiff.timestamp_as_second(Jiff.clock_now(clk))

    clk2 = Jiff.clock_advance(clk, Jiff.duration_from_secs(90))
    assert_equal 1_700_000_090, Jiff.timestamp_as_second(Jiff.clock_now(clk2))
    # Original clock is immutable
    assert_equal 1_700_000_000, Jiff.timestamp_as_second(Jiff.clock_now(clk))

    sys = Jiff.clock_system
    assert_operator Jiff.timestamp_as_second(Jiff.clock_now(sys)), :>, 1_700_000_000

    utc = Jiff.tz_utc
    assert_equal "UTC", Jiff.tz_name(utc)
    assert_equal 0, Jiff.tz_offset_secs(utc, ts0)

    z = Jiff.clock_now_in(clk, utc)
    assert_equal "2023-11-14T22:13:20+00:00[UTC]", Jiff.zoned_to_string(z)

    plus2 = Jiff.tz_fixed(7200)
    refute_nil plus2
    assert_nil Jiff.tz_name(plus2)
    assert_equal 7200, Jiff.tz_offset_secs(plus2, ts0)
    assert_nil Jiff.tz_fixed(200_000)

    assert_equal "UTC", Jiff.tz_name(Jiff.tz_get("UTC"))
    assert_nil Jiff.tz_get("No/Such_Zone")

    if (ny = Jiff.tz_get("America/New_York"))
      assert_equal "America/New_York", Jiff.tz_name(ny)
      summer = Jiff.timestamp_parse("2024-07-04T12:00:00Z")
      winter = Jiff.timestamp_parse("2024-01-15T12:00:00Z")
      assert_equal(-14_400, Jiff.tz_offset_secs(ny, summer))
      assert_equal(-18_000, Jiff.tz_offset_secs(ny, winter))
    end
  end

  def test_jiff_ref_timestamp
    ts = Jiff.timestamp_parse("2024-07-04T12:30:45.123Z")
    refute_nil ts
    assert_equal "2024-07-04T12:30:45.123Z", Jiff.timestamp_to_string(ts)
    assert_equal 1_720_096_245, Jiff.timestamp_as_second(ts)
    assert_equal 1_720_096_245_123, Jiff.timestamp_as_millisecond(ts)
    assert_nil Jiff.timestamp_parse("not-a-timestamp")

    ts_ms = Jiff.timestamp_from_millisecond(1_720_096_245_123)
    assert_equal 0, Jiff.timestamp_cmp(ts, ts_ms)

    epoch = Jiff.timestamp_from_second(0)
    assert_equal "1970-01-01T00:00:00Z", Jiff.timestamp_to_string(epoch)
    http = Jiff.timestamp_httpdate(epoch)
    assert_equal "Thu, 01 Jan 1970 00:00:00 GMT", http
    parsed_http = Jiff.timestamp_parse_httpdate(http)
    assert_equal 0, Jiff.timestamp_cmp(epoch, parsed_http)
    assert_nil Jiff.timestamp_parse_httpdate("invalid")

    later = Jiff.timestamp_add_duration(epoch, Jiff.duration_from_secs(3600))
    assert_equal 3600, Jiff.timestamp_as_second(later)
    back = Jiff.timestamp_sub_duration(later, Jiff.duration_from_secs(3600))
    assert_equal 0, Jiff.timestamp_cmp(epoch, back)
    assert_equal 3600, Jiff.duration_as_secs(Jiff.timestamp_duration_until(epoch, later))
    assert_equal(-1, Jiff.timestamp_cmp(epoch, later))
    assert_equal 1, Jiff.timestamp_cmp(later, epoch)
  end

  def test_jiff_ref_zoned
    z = Jiff.zoned_parse("2024-07-04T12:30:00+00:00[UTC]")
    refute_nil z
    assert_equal "2024-07-04T12:30:00+00:00[UTC]", Jiff.zoned_to_string(z)
    assert_equal "2024-07-04", Jiff.date_to_string(Jiff.zoned_date(z))
    assert_equal "12:30:00", Jiff.time_to_string(Jiff.zoned_time(z))
    assert_equal "2024-07-04T12:30:00", Jiff.datetime_to_string(Jiff.zoned_datetime(z))
    assert_equal "UTC", Jiff.tz_name(Jiff.zoned_timezone(z))
    assert_equal 0, Jiff.zoned_offset_secs(z)
    assert_equal "2024-07-04T12:30:00Z", Jiff.timestamp_to_string(Jiff.zoned_timestamp(z))

    plus2 = Jiff.tz_fixed(7200)
    z2 = Jiff.zoned_with_tz(z, plus2)
    assert_equal "2024-07-04T14:30:00+02:00[+02:00]", Jiff.zoned_to_string(z2)
    assert_equal 0, Jiff.zoned_cmp(z, z2)

    z_next = Jiff.zoned_add_span(z, Jiff.span_days(2))
    assert_equal "2024-07-06T12:30:00+00:00[UTC]", Jiff.zoned_to_string(z_next)
    z_back = Jiff.zoned_sub_span(z_next, Jiff.span_days(2))
    assert_equal 0, Jiff.zoned_cmp(z, z_back)

    z_plus = Jiff.zoned_add_duration(z, Jiff.duration_from_secs(1800))
    assert_equal "2024-07-04T13:00:00+00:00[UTC]", Jiff.zoned_to_string(z_plus)
    assert_equal(-1, Jiff.zoned_cmp(z, z_plus))

    sod = Jiff.zoned_start_of_day(z)
    assert_equal "2024-07-04T00:00:00+00:00[UTC]", Jiff.zoned_to_string(sod)
    assert_equal "2024/07/04 12:30", Jiff.zoned_strftime(z, "%Y/%m/%d %H:%M")
    assert_nil Jiff.zoned_parse("bad")
  end

  def test_jiff_ref_date_time_datetime
    d2024 = Jiff.date(2024, 2, 1)
    d2023 = Jiff.date(2023, 2, 1)
    assert_nil Jiff.date(2023, 2, 29)
    refute_nil Jiff.date(2024, 2, 29)

    assert_equal 2024, Jiff.date_year(d2024)
    assert_equal 2, Jiff.date_month(d2024)
    assert_equal 1, Jiff.date_day(d2024)
    assert_equal 4, Jiff.date_weekday(d2024) # 2024-02-01 is Thursday
    assert Jiff.date_in_leap_year?(d2024)
    refute Jiff.date_in_leap_year?(d2023)
    assert_equal 29, Jiff.date_days_in_month(d2024)
    assert_equal 28, Jiff.date_days_in_month(d2023)

    d_parsed = Jiff.date_parse("2024-02-01")
    assert_equal 0, Jiff.date_cmp(d2024, d_parsed)
    assert_equal "2024-03-01", Jiff.date_to_string(Jiff.date_add_span(d2024, Jiff.span_months(1)))
    assert_equal "2024-01-01", Jiff.date_to_string(Jiff.date_sub_span(d2024, Jiff.span_months(1)))
    assert_equal 29, Jiff.date_days_until(d2024, Jiff.date(2024, 3, 1))
    assert_equal "2024-02-01T00:00:00+00:00[UTC]", Jiff.zoned_to_string(Jiff.date_in_tz(d2024, Jiff.tz_utc))

    t = Jiff.time(23, 30, 15, 500_000_000)
    refute_nil t
    assert_equal 23, Jiff.time_hour(t)
    assert_equal 30, Jiff.time_minute(t)
    assert_equal 15, Jiff.time_second(t)
    assert_equal 500_000_000, Jiff.time_nanosecond(t)
    assert_equal "23:30:15.5", Jiff.time_to_string(t)
    assert_equal 0, Jiff.time_cmp(t, Jiff.time_parse("23:30:15.5"))
    t_wrapped = Jiff.time_add_duration(t, Jiff.duration_from_secs(3600))
    assert_equal "00:30:15.5", Jiff.time_to_string(t_wrapped)
    assert_equal 1, Jiff.time_cmp(t, t_wrapped)

    dt = Jiff.date_at(d2024, Jiff.time(10, 20, 30, 0))
    dt2 = Jiff.datetime(2024, 2, 1, 10, 20, 30)
    assert_equal 0, Jiff.datetime_cmp(dt, dt2)
    assert_equal "2024-02-01T10:20:30", Jiff.datetime_to_string(dt)
    assert_equal 0, Jiff.datetime_cmp(dt, Jiff.datetime_parse("2024-02-01T10:20:30"))
    assert_equal "2024-02-01", Jiff.date_to_string(Jiff.datetime_date(dt))
    assert_equal "10:20:30", Jiff.time_to_string(Jiff.datetime_time(dt))
    assert_equal "2024-02-01T10:20:30+00:00[UTC]", Jiff.zoned_to_string(Jiff.datetime_in_tz(dt, Jiff.tz_utc))
    assert_equal "2024-02-01T10:20:30+00:00[UTC]", Jiff.zoned_to_string(Jiff.datetime_in_tz_reject(dt, Jiff.tz_utc))
    assert_equal "2024-02-02T10:20:30", Jiff.datetime_to_string(Jiff.datetime_add_span(dt, Jiff.span_days(1)))
    assert_equal "2024-02-01 10:20", Jiff.datetime_strftime(dt, "%Y-%m-%d %H:%M")

    if (ny = Jiff.tz_get("America/New_York"))
      # 2024-03-10 02:30 is in the spring-forward DST gap in America/New_York
      gap = Jiff.datetime(2024, 3, 10, 2, 30, 0)
      assert_nil Jiff.datetime_in_tz_reject(gap, ny)
      refute_nil Jiff.datetime_in_tz(gap, ny)
    end
  end

  def test_jiff_ref_span_and_duration
    sp = Jiff.span_parse("P1Y2M3W4DT5H6M7S")
    refute_nil sp
    assert_equal "P1Y2M3W4DT5H6M7S", Jiff.span_to_string(sp)
    assert_equal 1, Jiff.span_get_years(sp)
    assert_equal 2, Jiff.span_get_months(sp)
    assert_equal 3, Jiff.span_get_weeks(sp)
    assert_equal 4, Jiff.span_get_days(sp)
    assert_equal 5, Jiff.span_get_hours(sp)
    assert_equal 6, Jiff.span_get_minutes(sp)
    assert_equal 7, Jiff.span_get_seconds(sp)
    refute Jiff.span_is_zero?(sp)

    neg = Jiff.span_negate(sp)
    assert_equal "-P1Y2M3W4DT5H6M7S", Jiff.span_to_string(neg)
    assert Jiff.span_is_zero?(Jiff.span_days(0))
    assert_equal 2, Jiff.span_get_years(Jiff.span_years(2))
    assert_equal 3, Jiff.span_get_months(Jiff.span_months(3))
    assert_equal 4, Jiff.span_get_weeks(Jiff.span_weeks(4))
    assert_equal 5, Jiff.span_get_hours(Jiff.span_hours(5))
    assert_equal 6, Jiff.span_get_minutes(Jiff.span_minutes(6))
    assert_equal 7, Jiff.span_get_seconds(Jiff.span_seconds(7))
    assert_nil Jiff.span_parse("P")

    d1 = Jiff.duration_from_secs(90)
    d2 = Jiff.duration_from_millis(1500)
    assert_equal "PT1M30S", Jiff.duration_to_string(d1)
    assert_equal 90, Jiff.duration_as_secs(d1)
    assert_equal 90_000, Jiff.duration_as_millis(d1)
    assert_equal 1, Jiff.duration_as_secs(d2)
    assert_equal 1500, Jiff.duration_as_millis(d2)
    assert_equal "PT1.5S", Jiff.duration_to_string(d2)

    parsed_d = Jiff.duration_parse("PT1M30S")
    assert_equal 0, Jiff.duration_cmp(d1, parsed_d)
    sum = Jiff.duration_add(d1, d2)
    assert_equal 91_500, Jiff.duration_as_millis(sum)
    diff = Jiff.duration_sub(sum, d2)
    assert_equal 0, Jiff.duration_cmp(d1, diff)

    neg_d = Jiff.duration_negate(d1)
    assert_equal(-90, Jiff.duration_as_secs(neg_d))
    assert_equal 90, Jiff.duration_as_secs(Jiff.duration_abs(neg_d))
    assert Jiff.duration_is_zero?(Jiff.duration_from_secs(0))
    refute Jiff.duration_is_zero?(d1)
    assert_equal(-1, Jiff.duration_cmp(neg_d, d1))
  end

  def test_jiff_ui_binding_parses_strictly_and_all_examples_match_ruby_bodies
    ui_path = R2rCore.shared_binding_path(:jiff, ui: true)
    file = JiffTestHost::Bindings::Parser.new("jiff", ui_path).parse
    assert_equal "Jiff", file.module_name
    assert_equal [["jiff", "0.2"]], file.crates
    assert_empty file.types
    assert_operator file.examples.size, :>=, 15

    # UI-safe invariants: snake_case without ?/!, only non-nilable scalars (string/i64/f64/bool).
    allowed = %i[string i64 f64 bool]
    file.fns.each do |name, fn|
      assert_match(/\A[a-z][a-z0-9_]*\z/, name, "UI method `#{name}` must be plain snake_case")
      assert_includes allowed, fn.returns, "UI method `#{name}` must return non-nilable scalar"
      fn.params.each do |pname, ptype|
        assert_includes allowed, ptype, "UI method `#{name}` param `#{pname}` must be non-nilable scalar"
      end
    end

    # Load jiff_ui.rb in an isolated namespace so ::Jiff (from jiff.rb) is untouched.
    ns = Module.new
    ns.module_eval(File.read(ui_path, encoding: "UTF-8"), ui_path, 1)
    ui_jiff = ns::Jiff

    file.examples.each do |ex|
      actual = ui_jiff.public_send(ex[:method], *ex[:args])
      assert_equal ex[:expect], actual, "jiff_ui example #{ex[:method]}(#{ex[:args].inspect}) mismatch"
    end

    # Exercise non-example paths too (now_ms, invalid inputs, dynamic clock_ms).
    assert_operator ui_jiff.now_ms, :>, 1_700_000_000_000
    assert_operator ui_jiff.clock_ms(-1), :>, 1_700_000_000_000
    assert_equal(-(1 << 63), ui_jiff.parse_timestamp_ms("bad"))
    assert_equal "", ui_jiff.format_timestamp_in_tz(0, "No/Zone", "%Y")
    assert_equal "", ui_jiff.zoned_iso(0, "No/Zone")
    assert_equal "", ui_jiff.date_add_days("bad", 1)
    assert_equal 0, ui_jiff.date_days_between("bad", "2024-01-01")
    assert_equal 0, ui_jiff.date_weekday("bad")
    assert_equal 0, ui_jiff.tz_offset_secs(0, "No/Zone")
  end
end
