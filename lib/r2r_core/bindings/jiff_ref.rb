# frozen_string_literal: true

require "date"
require "time"
require_relative "../binding_dsl"

# Runtime value backing for Jiff's opaque classes so sorbet-runtime `sig` checks pass when
# running jiff.rb's Ruby reference methods directly. Superclass matches jiff.rb (`R2rCore::Opaque`).
module Jiff
  class Timestamp < R2rCore::Opaque
    attr_reader :secs, :nanos

    def initialize(secs:, nanos:)
      @secs = secs
      @nanos = nanos
    end
  end

  class Date < R2rCore::Opaque
    attr_reader :year, :month, :day

    def initialize(year:, month:, day:)
      @year = year
      @month = month
      @day = day
    end
  end

  class Time < R2rCore::Opaque
    attr_reader :hour, :minute, :second, :nanos

    def initialize(hour:, minute:, second:, nanos:)
      @hour = hour
      @minute = minute
      @second = second
      @nanos = nanos
    end
  end

  class DateTime < R2rCore::Opaque
    attr_reader :date, :time

    def initialize(date:, time:)
      @date = date
      @time = time
    end
  end

  class Span < R2rCore::Opaque
    attr_reader :years, :months, :weeks, :days, :hours, :minutes, :seconds

    def initialize(years:, months:, weeks:, days:, hours:, minutes:, seconds:)
      @years = years
      @months = months
      @weeks = weeks
      @days = days
      @hours = hours
      @minutes = minutes
      @seconds = seconds
    end
  end

  class SignedDuration < R2rCore::Opaque
    attr_reader :nanos

    def initialize(nanos:)
      @nanos = nanos
    end
  end

  class TimeZone < R2rCore::Opaque
    attr_reader :name, :fixed_offset, :tzif

    def initialize(name:, fixed_offset:, tzif:)
      @name = name
      @fixed_offset = fixed_offset
      @tzif = tzif
    end
  end

  class Zoned < R2rCore::Opaque
    attr_reader :ts, :tz

    def initialize(ts:, tz:)
      @ts = ts
      @tz = tz
    end
  end

  class Clock < R2rCore::Opaque
    attr_reader :kind, :value

    def initialize(kind:, value:)
      @kind = kind
      @value = value
    end
  end
end

module R2rCore
  # Pure-Ruby reference implementation for the shared `jiff` binding (jiff.rb and jiff_ui.rb).
  # Uses only Ruby stdlib (Date, Time) plus a small RFC 8536 TZif reader for IANA zones so tests
  # can exercise every Jiff method deterministically without spawning Rust or mutating ENV["TZ"].
  module JiffRef
    MIN_TIMESTAMP_SEC = -377_705_023_201
    MAX_TIMESTAMP_SEC = 253_402_207_200
    MIN_OFFSET_SEC = -93_599
    MAX_OFFSET_SEC = 93_599
    MIN_I64 = -(1 << 63)
    MAX_I64 = (1 << 63) - 1
    MIN_DUR_NANOS = MIN_I64 * 1_000_000_000 - 999_999_999
    MAX_DUR_NANOS = MAX_I64 * 1_000_000_000 + 999_999_999
    DAY_NANOS = 86_400 * 1_000_000_000

    SPAN_LIMITS = {
      years: 19_998,
      months: 239_976,
      weeks: 1_043_497,
      days: 7_304_484,
      hours: 175_307_616,
      minutes: 10_518_456_960,
      seconds: 631_107_417_600
    }.freeze

    TimestampVal = ::Jiff::Timestamp
    DateVal = ::Jiff::Date
    TimeVal = ::Jiff::Time
    DateTimeVal = ::Jiff::DateTime
    SpanVal = ::Jiff::Span
    DurationVal = ::Jiff::SignedDuration
    TimeZoneVal = ::Jiff::TimeZone
    ZonedVal = ::Jiff::Zoned
    ClockVal = ::Jiff::Clock

    @tzif_cache = {}

    class << self
      # --- Clock ---

      def clock_system
        ClockVal.new(kind: :system, value: DurationVal.new(nanos: 0))
      end

      def clock_fixed(ts)
        ClockVal.new(kind: :fixed, value: ts)
      end

      def clock_now(clock)
        if clock.kind == :fixed
          clock.value
        else
          now = now_timestamp
          timestamp_add_duration(now, clock.value) || now
        end
      end

      def clock_now_in(clock, tz)
        timestamp_in_tz(clock_now(clock), tz)
      end

      def clock_advance(clock, dur)
        if clock.kind == :fixed
          ClockVal.new(kind: :fixed, value: timestamp_add_duration(clock.value, dur) || clock.value)
        else
          ClockVal.new(kind: :system, value: duration_add(clock.value, dur) || clock.value)
        end
      end

      # --- TimeZone ---

      def tz_utc
        @tz_utc ||= TimeZoneVal.new(name: "UTC", fixed_offset: 0, tzif: nil)
      end

      def tz_fixed(offset_secs)
        return nil unless offset_secs.is_a?(Integer) && offset_secs >= MIN_OFFSET_SEC && offset_secs <= MAX_OFFSET_SEC

        TimeZoneVal.new(name: nil, fixed_offset: offset_secs, tzif: nil)
      end

      def tz_get(name)
        return nil unless name.is_a?(String) && !name.empty?
        return tz_utc if name == "UTC"
        return nil unless name.match?(/\A[A-Za-z0-9_+\-]+(?:\/[A-Za-z0-9_+\-]+)*\z/) && !name.include?("..")

        tzif = load_tzif(name)
        return TimeZoneVal.new(name: name, fixed_offset: nil, tzif: tzif) if tzif
        return TimeZoneVal.new(name: name, fixed_offset: 0, tzif: nil) if %w[Etc/UTC GMT Etc/GMT Etc/GMT+0 Etc/GMT-0].include?(name)

        nil
      end

      def tz_name(tz)
        tz.name
      end

      def tz_offset_secs(tz, ts)
        offset_at(tz, ts.secs)
      end

      # --- Timestamp ---

      def timestamp_from_second(secs)
        return nil unless secs.is_a?(Integer) && secs >= MIN_TIMESTAMP_SEC && secs <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: secs, nanos: 0)
      end

      def timestamp_from_millisecond(ms)
        return nil unless ms.is_a?(Integer)

        secs, rem_ms = ms.divmod(1000)
        return nil unless secs >= MIN_TIMESTAMP_SEC && secs <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: secs, nanos: rem_ms * 1_000_000)
      end

      def timestamp_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A([+-]?\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2}(?::\d{2})?)\z/i)
        return nil unless m

        y = m[1].to_i
        mo = m[2].to_i
        d = m[3].to_i
        h = m[4].to_i
        mi = m[5].to_i
        sec = m[6].to_i
        return nil unless valid_civil?(y, mo, d, h, mi, sec)

        nanos = m[7] ? m[7].ljust(9, "0").to_i : 0
        off = parse_offset(m[8])
        return nil if off.nil?

        utc_sec = civil_to_utc_secs(y, mo, d, h, mi, sec) - off
        return nil unless utc_sec >= MIN_TIMESTAMP_SEC && utc_sec <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: utc_sec, nanos: nanos)
      end

      def timestamp_to_string(ts)
        dt = utc_secs_to_datetime(ts.secs, ts.nanos)
        "#{date_to_string(dt.date)}T#{time_to_string(dt.time)}Z"
      end

      def timestamp_as_second(ts)
        ts.secs
      end

      def timestamp_as_millisecond(ts)
        ts.secs * 1000 + ts.nanos / 1_000_000
      end

      def timestamp_httpdate(ts)
        ::Time.at(ts.secs, ts.nanos, :nanosecond, in: "+00:00").httpdate
      end

      def timestamp_parse_httpdate(s)
        return nil unless s.is_a?(String)

        t = ::Time.rfc2822(s.strip)
        secs = t.to_i
        return nil unless secs >= MIN_TIMESTAMP_SEC && secs <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: secs, nanos: t.nsec)
      rescue ArgumentError
        nil
      end

      def timestamp_in_tz(ts, tz)
        ZonedVal.new(ts: ts, tz: tz)
      end

      def timestamp_add_duration(ts, dur)
        total = ts.secs * 1_000_000_000 + ts.nanos + dur.nanos
        secs, nanos = total.divmod(1_000_000_000)
        return nil unless secs >= MIN_TIMESTAMP_SEC && secs <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: secs, nanos: nanos)
      end

      def timestamp_sub_duration(ts, dur)
        total = ts.secs * 1_000_000_000 + ts.nanos - dur.nanos
        secs, nanos = total.divmod(1_000_000_000)
        return nil unless secs >= MIN_TIMESTAMP_SEC && secs <= MAX_TIMESTAMP_SEC

        TimestampVal.new(secs: secs, nanos: nanos)
      end

      def timestamp_duration_until(a, b)
        diff = (b.secs - a.secs) * 1_000_000_000 + (b.nanos - a.nanos)
        DurationVal.new(nanos: diff)
      end

      def timestamp_cmp(a, b)
        [a.secs, a.nanos] <=> [b.secs, b.nanos]
      end

      # --- Zoned ---

      def zoned_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A([+-]?\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2}(?::\d{2})?)?\[([^\]]+)\]\z/i)
        return nil unless m

        y = m[1].to_i
        mo = m[2].to_i
        d = m[3].to_i
        h = m[4].to_i
        mi = m[5].to_i
        sec = m[6].to_i
        return nil unless valid_civil?(y, mo, d, h, mi, sec)

        nanos = m[7] ? m[7].ljust(9, "0").to_i : 0
        off_str = m[8]
        tz_str = m[9]
        tz = if tz_str.match?(/\A[+-]\d{2}:\d{2}(?::\d{2})?\z/)
               parsed = parse_offset(tz_str)
               parsed ? tz_fixed(parsed) : nil
             else
               tz_get(tz_str)
             end
        return nil unless tz

        if off_str
          off = parse_offset(off_str)
          return nil if off.nil?

          utc_sec = civil_to_utc_secs(y, mo, d, h, mi, sec) - off
          return nil unless utc_sec >= MIN_TIMESTAMP_SEC && utc_sec <= MAX_TIMESTAMP_SEC
          return nil unless off_str.casecmp?("Z") || offset_at(tz, utc_sec) == off

          ZonedVal.new(ts: TimestampVal.new(secs: utc_sec, nanos: nanos), tz: tz)
        else
          dt = DateTimeVal.new(date: DateVal.new(year: y, month: mo, day: d),
                               time: TimeVal.new(hour: h, minute: mi, second: sec, nanos: nanos))
          datetime_in_tz(dt, tz)
        end
      end

      def zoned_to_string(z)
        off = zoned_offset_secs(z)
        dt = zoned_datetime(z)
        tz_label = z.tz.name || format_offset(off)
        "#{date_to_string(dt.date)}T#{time_to_string(dt.time)}#{format_offset(off)}[#{tz_label}]"
      end

      def zoned_timestamp(z)
        z.ts
      end

      def zoned_datetime(z)
        off = zoned_offset_secs(z)
        utc_secs_to_datetime(z.ts.secs + off, z.ts.nanos)
      end

      def zoned_date(z)
        zoned_datetime(z).date
      end

      def zoned_time(z)
        zoned_datetime(z).time
      end

      def zoned_timezone(z)
        z.tz
      end

      def zoned_offset_secs(z)
        offset_at(z.tz, z.ts.secs)
      end

      def zoned_with_tz(z, tz)
        ZonedVal.new(ts: z.ts, tz: tz)
      end

      def zoned_add_span(z, span)
        dt = zoned_datetime(z)
        cal_span = SpanVal.new(years: span.years, months: span.months, weeks: span.weeks, days: span.days,
                               hours: 0, minutes: 0, seconds: 0)
        d2 = date_add_span(dt.date, cal_span)
        return nil unless d2

        z2 = datetime_in_tz(DateTimeVal.new(date: d2, time: dt.time), z.tz)
        return nil unless z2

        time_secs = span.hours * 3600 + span.minutes * 60 + span.seconds
        return z2 if time_secs == 0

        zoned_add_duration(z2, duration_from_secs(time_secs))
      end

      def zoned_sub_span(z, span)
        zoned_add_span(z, span_negate(span))
      end

      def zoned_add_duration(z, dur)
        ts2 = timestamp_add_duration(z.ts, dur)
        ts2 ? ZonedVal.new(ts: ts2, tz: z.tz) : nil
      end

      def zoned_start_of_day(z)
        d = zoned_date(z)
        datetime_in_tz(DateTimeVal.new(date: d, time: TimeVal.new(hour: 0, minute: 0, second: 0, nanos: 0)), z.tz)
      end

      def zoned_strftime(z, fmt)
        return nil unless valid_strtime_fmt?(fmt)

        off = zoned_offset_secs(z)
        ::Time.at(z.ts.secs, z.ts.nanos, :nanosecond, in: off).strftime(fmt)
      rescue ArgumentError
        nil
      end

      def zoned_cmp(a, b)
        timestamp_cmp(a.ts, b.ts)
      end

      # --- Date ---

      def date(year, month, day)
        return nil unless year >= -9999 && year <= 9999 && month >= 1 && month <= 12 && day >= 1 && day <= 31
        return nil unless ::Date.valid_date?(year, month, day)

        DateVal.new(year: year, month: month, day: day)
      end

      def date_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A([+-]?\d{4})-(\d{2})-(\d{2})\z/)
        return nil unless m

        date(m[1].to_i, m[2].to_i, m[3].to_i)
      end

      def date_to_string(d)
        if d.year < 0
          format("-%04d-%02d-%02d", -d.year, d.month, d.day)
        else
          format("%04d-%02d-%02d", d.year, d.month, d.day)
        end
      end

      def date_year(d) = d.year
      def date_month(d) = d.month
      def date_day(d) = d.day

      def date_weekday(d)
        ::Date.new(d.year, d.month, d.day).cwday
      end

      def date_in_leap_year?(d)
        ::Date.gregorian_leap?(d.year)
      end

      def date_days_in_month(d)
        ::Date.new(d.year, d.month, -1).day
      end

      def date_add_span(d, span)
        return nil if span.hours != 0 || span.minutes != 0 || span.seconds != 0

        rd = ::Date.new(d.year, d.month, d.day)
        rd = rd >> (span.years * 12 + span.months)
        rd += span.weeks * 7 + span.days
        return nil unless rd.year >= -9999 && rd.year <= 9999

        DateVal.new(year: rd.year, month: rd.month, day: rd.day)
      end

      def date_sub_span(d, span)
        date_add_span(d, span_negate(span))
      end

      def date_days_until(a, b)
        (::Date.new(b.year, b.month, b.day) - ::Date.new(a.year, a.month, a.day)).to_i
      end

      def date_at(d, t)
        DateTimeVal.new(date: d, time: t)
      end

      def date_in_tz(d, tz)
        datetime_in_tz(DateTimeVal.new(date: d, time: TimeVal.new(hour: 0, minute: 0, second: 0, nanos: 0)), tz)
      end

      def date_cmp(a, b)
        [a.year, a.month, a.day] <=> [b.year, b.month, b.day]
      end

      # --- Time ---

      def time(hour, minute, second, nanosecond)
        return nil unless hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59 &&
                          second >= 0 && second <= 59 && nanosecond >= 0 && nanosecond <= 999_999_999

        TimeVal.new(hour: hour, minute: minute, second: second, nanos: nanosecond)
      end

      def time_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?\z/)
        return nil unless m

        h = m[1].to_i
        mi = m[2].to_i
        sec = m[3] ? m[3].to_i : 0
        nanos = m[4] ? m[4].ljust(9, "0").to_i : 0
        time(h, mi, sec, nanos)
      end

      def time_to_string(t)
        base = format("%02d:%02d:%02d", t.hour, t.minute, t.second)
        return base if t.nanos == 0

        frac = format("%09d", t.nanos).sub(/0+\z/, "")
        "#{base}.#{frac}"
      end

      def time_hour(t) = t.hour
      def time_minute(t) = t.minute
      def time_second(t) = t.second
      def time_nanosecond(t) = t.nanos

      def time_add_duration(t, dur)
        total = ((t.hour * 3600 + t.minute * 60 + t.second) * 1_000_000_000 + t.nanos + dur.nanos) % DAY_NANOS
        secs, nanos = total.divmod(1_000_000_000)
        h, rem = secs.divmod(3600)
        m, s = rem.divmod(60)
        TimeVal.new(hour: h, minute: m, second: s, nanos: nanos)
      end

      def time_cmp(a, b)
        [a.hour, a.minute, a.second, a.nanos] <=> [b.hour, b.minute, b.second, b.nanos]
      end

      # --- DateTime ---

      def datetime(year, month, day, hour, minute, second)
        d = date(year, month, day)
        t = time(hour, minute, second, 0)
        return nil unless d && t

        DateTimeVal.new(date: d, time: t)
      end

      def datetime_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A([+-]?\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?\z/)
        return nil unless m

        d = date(m[1].to_i, m[2].to_i, m[3].to_i)
        return nil unless d

        t = time(m[4].to_i, m[5].to_i, m[6] ? m[6].to_i : 0, m[7] ? m[7].ljust(9, "0").to_i : 0)
        return nil unless t

        DateTimeVal.new(date: d, time: t)
      end

      def datetime_to_string(dt)
        "#{date_to_string(dt.date)}T#{time_to_string(dt.time)}"
      end

      def datetime_date(dt) = dt.date
      def datetime_time(dt) = dt.time

      def datetime_in_tz(dt, tz)
        utc_sec = resolve_civil_in_tz(dt, tz, reject: false)
        return nil unless utc_sec && utc_sec >= MIN_TIMESTAMP_SEC && utc_sec <= MAX_TIMESTAMP_SEC

        ZonedVal.new(ts: TimestampVal.new(secs: utc_sec, nanos: dt.time.nanos), tz: tz)
      end

      def datetime_in_tz_reject(dt, tz)
        utc_sec = resolve_civil_in_tz(dt, tz, reject: true)
        return nil unless utc_sec && utc_sec >= MIN_TIMESTAMP_SEC && utc_sec <= MAX_TIMESTAMP_SEC

        ZonedVal.new(ts: TimestampVal.new(secs: utc_sec, nanos: dt.time.nanos), tz: tz)
      end

      def datetime_add_span(dt, span)
        cal_span = SpanVal.new(years: span.years, months: span.months, weeks: span.weeks, days: span.days,
                               hours: 0, minutes: 0, seconds: 0)
        d2 = date_add_span(dt.date, cal_span)
        return nil unless d2

        time_nanos = (dt.time.hour * 3600 + dt.time.minute * 60 + dt.time.second +
                      span.hours * 3600 + span.minutes * 60 + span.seconds) * 1_000_000_000 + dt.time.nanos
        day_delta, rem_nanos = time_nanos.divmod(DAY_NANOS)
        if day_delta != 0
          rd = ::Date.new(d2.year, d2.month, d2.day) + day_delta
          return nil unless rd.year >= -9999 && rd.year <= 9999

          d2 = DateVal.new(year: rd.year, month: rd.month, day: rd.day)
        end
        secs, nanos = rem_nanos.divmod(1_000_000_000)
        h, rem = secs.divmod(3600)
        m, s = rem.divmod(60)
        DateTimeVal.new(date: d2, time: TimeVal.new(hour: h, minute: m, second: s, nanos: nanos))
      end

      def datetime_strftime(dt, fmt)
        return nil unless valid_strtime_fmt?(fmt)

        utc_sec = civil_to_utc_secs(dt.date.year, dt.date.month, dt.date.day, dt.time.hour, dt.time.minute, dt.time.second)
        ::Time.at(utc_sec, dt.time.nanos, :nanosecond, in: "+00:00").strftime(fmt)
      rescue ArgumentError
        nil
      end

      def datetime_cmp(a, b)
        c = date_cmp(a.date, b.date)
        c != 0 ? c : time_cmp(a.time, b.time)
      end

      # --- Span ---

      def span_parse(s)
        return nil unless s.is_a?(String)

        m = s.match(/\A([+-])?P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?\z/i)
        return nil unless m

        parts = m[2..8]
        return nil if parts.all?(&:nil?)

        sign = m[1] == "-" ? -1 : 1
        vals = parts.map { |p| p ? sign * p.to_i : 0 }
        keys = %i[years months weeks days hours minutes seconds]
        keys.zip(vals).each do |k, v|
          return nil if v.abs > SPAN_LIMITS.fetch(k)
        end
        SpanVal.new(years: vals[0], months: vals[1], weeks: vals[2], days: vals[3],
                    hours: vals[4], minutes: vals[5], seconds: vals[6])
      end

      def span_to_string(sp)
        return "PT0S" if span_is_zero?(sp)

        neg = [sp.years, sp.months, sp.weeks, sp.days, sp.hours, sp.minutes, sp.seconds].any?(&:negative?)
        out = +(neg ? "-P" : "P")
        out << "#{sp.years.abs}Y" if sp.years != 0
        out << "#{sp.months.abs}M" if sp.months != 0
        out << "#{sp.weeks.abs}W" if sp.weeks != 0
        out << "#{sp.days.abs}D" if sp.days != 0
        if sp.hours != 0 || sp.minutes != 0 || sp.seconds != 0
          out << "T"
          out << "#{sp.hours.abs}H" if sp.hours != 0
          out << "#{sp.minutes.abs}M" if sp.minutes != 0
          out << "#{sp.seconds.abs}S" if sp.seconds != 0
        end
        out
      end

      def span_years(n) = make_span(:years, n)
      def span_months(n) = make_span(:months, n)
      def span_weeks(n) = make_span(:weeks, n)
      def span_days(n) = make_span(:days, n)
      def span_hours(n) = make_span(:hours, n)
      def span_minutes(n) = make_span(:minutes, n)
      def span_seconds(n) = make_span(:seconds, n)

      def span_negate(sp)
        SpanVal.new(years: -sp.years, months: -sp.months, weeks: -sp.weeks, days: -sp.days,
                    hours: -sp.hours, minutes: -sp.minutes, seconds: -sp.seconds)
      end

      def span_is_zero?(sp)
        sp.years == 0 && sp.months == 0 && sp.weeks == 0 && sp.days == 0 &&
          sp.hours == 0 && sp.minutes == 0 && sp.seconds == 0
      end

      def span_get_years(sp) = sp.years
      def span_get_months(sp) = sp.months
      def span_get_weeks(sp) = sp.weeks
      def span_get_days(sp) = sp.days
      def span_get_hours(sp) = sp.hours
      def span_get_minutes(sp) = sp.minutes
      def span_get_seconds(sp) = sp.seconds

      # --- SignedDuration ---

      def duration_from_secs(secs)
        DurationVal.new(nanos: secs * 1_000_000_000)
      end

      def duration_from_millis(ms)
        DurationVal.new(nanos: ms * 1_000_000)
      end

      def duration_parse(s)
        return nil unless s.is_a?(String)

        if (m = s.match(/\A([+-])?PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)(?:\.(\d{1,9}))?S)?\z/i))
          return nil if m[2].nil? && m[3].nil? && m[4].nil?

          sign = m[1] == "-" ? -1 : 1
          secs = (m[2] ? m[2].to_i * 3600 : 0) + (m[3] ? m[3].to_i * 60 : 0) + (m[4] ? m[4].to_i : 0)
          nanos = m[5] ? m[5].ljust(9, "0").to_i : 0
          total = sign * (secs * 1_000_000_000 + nanos)
          return nil unless total >= MIN_DUR_NANOS && total <= MAX_DUR_NANOS

          return DurationVal.new(nanos: total)
        end
        nil
      end

      def duration_to_string(d)
        return "PT0S" if d.nanos == 0

        neg = d.nanos < 0
        total_ns = d.nanos.abs
        secs, ns = total_ns.divmod(1_000_000_000)
        hours, rem = secs.divmod(3600)
        mins, sec = rem.divmod(60)
        out = +(neg ? "-PT" : "PT")
        out << "#{hours}H" if hours > 0
        out << "#{mins}M" if mins > 0
        if sec > 0 || ns > 0
          if ns > 0
            frac = format("%09d", ns).sub(/0+\z/, "")
            out << "#{sec}.#{frac}S"
          else
            out << "#{sec}S"
          end
        end
        out
      end

      def duration_as_secs(d)
        sign = d.nanos < 0 ? -1 : 1
        sign * (d.nanos.abs / 1_000_000_000)
      end

      def duration_as_millis(d)
        sign = d.nanos < 0 ? -1 : 1
        ms = sign * (d.nanos.abs / 1_000_000)
        ms.clamp(MIN_I64, MAX_I64)
      end

      def duration_add(a, b)
        total = a.nanos + b.nanos
        return nil unless total >= MIN_DUR_NANOS && total <= MAX_DUR_NANOS

        DurationVal.new(nanos: total)
      end

      def duration_sub(a, b)
        total = a.nanos - b.nanos
        return nil unless total >= MIN_DUR_NANOS && total <= MAX_DUR_NANOS

        DurationVal.new(nanos: total)
      end

      def duration_negate(d)
        total = -d.nanos
        total >= MIN_DUR_NANOS && total <= MAX_DUR_NANOS ? DurationVal.new(nanos: total) : d
      end

      def duration_abs(d)
        d.nanos < 0 ? duration_negate(d) : d
      end

      def duration_is_zero?(d)
        d.nanos == 0
      end

      def duration_cmp(a, b)
        a.nanos <=> b.nanos
      end

      # --- UI-safe scalar helpers (for jiff_ui.rb) ---

      def ui_now_ms
        timestamp_as_millisecond(now_timestamp)
      end

      def ui_clock_ms(fixed_ms)
        fixed_ms >= 0 ? fixed_ms : ui_now_ms
      end

      def ui_parse_timestamp_ms(s)
        ts = timestamp_parse(s)
        ts ? timestamp_as_millisecond(ts) : MIN_I64
      end

      def ui_valid_timestamp(s)
        !timestamp_parse(s).nil?
      end

      def ui_valid_timezone(name)
        !tz_get(name).nil?
      end

      def ui_format_timestamp_rfc3339(ms)
        ts = timestamp_from_millisecond(ms)
        ts ? timestamp_to_string(ts) : ""
      end

      def ui_format_timestamp_in_tz(ms, tz, fmt)
        ts = timestamp_from_millisecond(ms)
        zone = tz_get(tz)
        return "" unless ts && zone

        zoned_strftime(timestamp_in_tz(ts, zone), fmt) || ""
      end

      def ui_zoned_iso(ms, tz)
        ts = timestamp_from_millisecond(ms)
        zone = tz_get(tz)
        return "" unless ts && zone

        zoned_to_string(timestamp_in_tz(ts, zone))
      end

      def ui_format_httpdate(ms)
        ts = timestamp_from_millisecond(ms)
        ts ? timestamp_httpdate(ts) : ""
      end

      def ui_date_add_days(iso_date, days)
        d = date_parse(iso_date)
        sp = span_days(days)
        return "" unless d && sp

        res = date_add_span(d, sp)
        res ? date_to_string(res) : ""
      end

      def ui_date_days_between(a_iso, b_iso)
        a = date_parse(a_iso)
        b = date_parse(b_iso)
        return 0 unless a && b

        date_days_until(a, b)
      end

      def ui_date_is_leap_year(year)
        return false unless year >= -9999 && year <= 9999

        ::Date.gregorian_leap?(year)
      end

      def ui_date_weekday(iso_date)
        d = date_parse(iso_date)
        d ? date_weekday(d) : 0
      end

      def ui_format_duration_secs(secs)
        duration_to_string(duration_from_secs(secs))
      end

      def ui_tz_offset_secs(ms, tz)
        ts = timestamp_from_millisecond(ms)
        zone = tz_get(tz)
        return 0 unless ts && zone

        tz_offset_secs(zone, ts)
      end

      private

      def now_timestamp
        t = ::Time.now.utc
        TimestampVal.new(secs: t.to_i, nanos: t.nsec)
      end

      def make_span(field, n)
        return nil unless n.is_a?(Integer) && n.abs <= SPAN_LIMITS.fetch(field)

        args = { years: 0, months: 0, weeks: 0, days: 0, hours: 0, minutes: 0, seconds: 0 }
        args[field] = n
        SpanVal.new(**args)
      end

      def valid_civil?(y, mo, d, h, mi, sec)
        y >= -9999 && y <= 9999 && mo >= 1 && mo <= 12 && d >= 1 && d <= 31 &&
          h >= 0 && h <= 23 && mi >= 0 && mi <= 59 && sec >= 0 && sec <= 59 &&
          ::Date.valid_date?(y, mo, d)
      end

      def civil_to_utc_secs(y, mo, d, h, mi, sec)
        days = (::Date.new(y, mo, d) - ::Date.new(1970, 1, 1)).to_i
        days * 86_400 + h * 3600 + mi * 60 + sec
      end

      def utc_secs_to_datetime(secs, nanos)
        days, rem = secs.divmod(86_400)
        rd = ::Date.new(1970, 1, 1) + days
        h, rem2 = rem.divmod(3600)
        m, s = rem2.divmod(60)
        DateTimeVal.new(date: DateVal.new(year: rd.year, month: rd.month, day: rd.day),
                        time: TimeVal.new(hour: h, minute: m, second: s, nanos: nanos))
      end

      def parse_offset(str)
        return 0 if str.casecmp?("Z")

        m = str.match(/\A([+-])(\d{2}):(\d{2})(?::(\d{2}))?\z/)
        return nil unless m

        sign = m[1] == "-" ? -1 : 1
        h = m[2].to_i
        mi = m[3].to_i
        sec = m[4] ? m[4].to_i : 0
        return nil unless h <= 25 && mi <= 59 && sec <= 59

        off = sign * (h * 3600 + mi * 60 + sec)
        off >= MIN_OFFSET_SEC && off <= MAX_OFFSET_SEC ? off : nil
      end

      def format_offset(secs)
        sign = secs < 0 ? "-" : "+"
        a = secs.abs
        h, rem = a.divmod(3600)
        m, s = rem.divmod(60)
        s == 0 ? format("%s%02d:%02d", sign, h, m) : format("%s%02d:%02d:%02d", sign, h, m, s)
      end

      def valid_strtime_fmt?(fmt)
        return false unless fmt.is_a?(String)

        # Reject trailing unescaped '%'
        i = 0
        while i < fmt.length
          if fmt[i] == "%"
            return false if i + 1 >= fmt.length

            i += 2
          else
            i += 1
          end
        end
        true
      end

      def offset_at(tz, epoch_secs)
        return tz.fixed_offset unless tz.fixed_offset.nil?

        tzif = tz.tzif
        transitions = tzif[:transitions]
        ttinfos = tzif[:ttinfos]
        return ttinfos[0][0] if transitions.empty?

        if epoch_secs < transitions[0]
          std = ttinfos.find { |t| !t[1] } || ttinfos[0]
          return std[0]
        end

        idx = transitions.bsearch_index { |t| t > epoch_secs }
        pos = idx ? idx - 1 : transitions.length - 1
        ttinfos[tzif[:type_idxs][pos]][0]
      end

      def resolve_civil_in_tz(dt, tz, reject:)
        c_sec = civil_to_utc_secs(dt.date.year, dt.date.month, dt.date.day, dt.time.hour, dt.time.minute, dt.time.second)
        return c_sec - tz.fixed_offset unless tz.fixed_offset.nil?

        # Candidate offsets: distinct offsets appearing in the zone's ttinfos
        offsets = tz.tzif[:ttinfos].map(&:first).uniq
        matches = []
        offsets.each do |o|
          u = c_sec - o
          matches << u if offset_at(tz, u) == o
        end
        matches.uniq!
        matches.sort!

        if matches.size == 1
          matches[0]
        elsif matches.size > 1
          # Fold (ambiguous): reject returns nil; compatible picks the earlier instant.
          reject ? nil : matches.first
        else
          # Gap (nonexistent local time): reject returns nil; compatible shifts forward using offset before gap.
          return nil if reject

          off_before = offset_at(tz, c_sec - offsets.min - 86_400)
          c_sec - off_before
        end
      end

      def load_tzif(name)
        return @tzif_cache[name] if @tzif_cache.key?(name)

        dirs = [ENV["TZDIR"], "/usr/share/zoneinfo"].compact.uniq
        path = dirs.map { |d| File.join(d, name) }.find { |p| File.file?(p) }
        parsed = path ? parse_tzif(File.binread(path)) : nil
        @tzif_cache[name] = parsed
      end

      def parse_tzif(bytes)
        return nil unless bytes.bytesize >= 44 && bytes.byteslice(0, 4) == "TZif"

        ver = bytes.getbyte(4)
        off = 0
        wide = false
        if ver == 50 || ver == 51
          isut, isstd, leap, timecnt, typecnt, charcnt = bytes.byteslice(20, 24).unpack("N6")
          v1_len = 44 + timecnt * 4 + timecnt + typecnt * 6 + charcnt + leap * 8 + isstd + isut
          if v1_len + 44 <= bytes.bytesize && bytes.byteslice(v1_len, 4) == "TZif"
            off = v1_len
            wide = true
          end
        end
        _isut, _isstd, _leap, timecnt, typecnt, _charcnt = bytes.byteslice(off + 20, 24).unpack("N6")
        return nil if typecnt == 0

        pos = off + 44
        t_size = wide ? 8 : 4
        transitions = timecnt > 0 ? bytes.byteslice(pos, timecnt * t_size).unpack(wide ? "q>*" : "l>*") : []
        pos += timecnt * t_size
        type_idxs = timecnt > 0 ? bytes.byteslice(pos, timecnt).unpack("C*") : []
        pos += timecnt
        ttinfos = Array.new(typecnt) do
          utoff, isdst, abbr_idx = bytes.byteslice(pos, 6).unpack("l>CC")
          pos += 6
          [utoff, isdst != 0, abbr_idx]
        end
        { transitions: transitions, type_idxs: type_idxs, ttinfos: ttinfos }
      end
    end
  end
end
