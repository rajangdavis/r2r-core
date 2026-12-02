# typed: strict

module Jiff
  class Timestamp; end
  class Zoned; end
  class Date; end
  class Time; end
  class DateTime; end
  class Span; end
  class SignedDuration; end
  class TimeZone; end
  class Clock; end

  # --- Clock ---

  sig { returns(Jiff::Clock) }
  def self.clock_system; end

  sig { params(ts: Jiff::Timestamp).returns(Jiff::Clock) }
  def self.clock_fixed(ts); end

  sig { params(clock: Jiff::Clock).returns(Jiff::Timestamp) }
  def self.clock_now(clock); end

  sig { params(clock: Jiff::Clock, tz: Jiff::TimeZone).returns(Jiff::Zoned) }
  def self.clock_now_in(clock, tz); end

  sig { params(clock: Jiff::Clock, dur: Jiff::SignedDuration).returns(Jiff::Clock) }
  def self.clock_advance(clock, dur); end

  # --- TimeZone ---

  sig { returns(Jiff::TimeZone) }
  def self.tz_utc; end

  sig { params(offset_secs: Integer).returns(T.nilable(Jiff::TimeZone)) }
  def self.tz_fixed(offset_secs); end

  sig { params(name: String).returns(T.nilable(Jiff::TimeZone)) }
  def self.tz_get(name); end

  sig { params(tz: Jiff::TimeZone).returns(T.nilable(String)) }
  def self.tz_name(tz); end

  sig { params(tz: Jiff::TimeZone, ts: Jiff::Timestamp).returns(Integer) }
  def self.tz_offset_secs(tz, ts); end

  # --- Timestamp ---

  sig { params(secs: Integer).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_from_second(secs); end

  sig { params(ms: Integer).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_from_millisecond(ms); end

  sig { params(s: String).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_parse(s); end

  sig { params(ts: Jiff::Timestamp).returns(String) }
  def self.timestamp_to_string(ts); end

  sig { params(ts: Jiff::Timestamp).returns(Integer) }
  def self.timestamp_as_second(ts); end

  sig { params(ts: Jiff::Timestamp).returns(Integer) }
  def self.timestamp_as_millisecond(ts); end

  sig { params(ts: Jiff::Timestamp).returns(String) }
  def self.timestamp_httpdate(ts); end

  sig { params(s: String).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_parse_httpdate(s); end

  sig { params(ts: Jiff::Timestamp, tz: Jiff::TimeZone).returns(Jiff::Zoned) }
  def self.timestamp_in_tz(ts, tz); end

  sig { params(ts: Jiff::Timestamp, dur: Jiff::SignedDuration).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_add_duration(ts, dur); end

  sig { params(ts: Jiff::Timestamp, dur: Jiff::SignedDuration).returns(T.nilable(Jiff::Timestamp)) }
  def self.timestamp_sub_duration(ts, dur); end

  sig { params(a: Jiff::Timestamp, b: Jiff::Timestamp).returns(Jiff::SignedDuration) }
  def self.timestamp_duration_until(a, b); end

  sig { params(a: Jiff::Timestamp, b: Jiff::Timestamp).returns(Integer) }
  def self.timestamp_cmp(a, b); end

  # --- Zoned ---

  sig { params(s: String).returns(T.nilable(Jiff::Zoned)) }
  def self.zoned_parse(s); end

  sig { params(z: Jiff::Zoned).returns(String) }
  def self.zoned_to_string(z); end

  sig { params(z: Jiff::Zoned).returns(Jiff::Timestamp) }
  def self.zoned_timestamp(z); end

  sig { params(z: Jiff::Zoned).returns(Jiff::DateTime) }
  def self.zoned_datetime(z); end

  sig { params(z: Jiff::Zoned).returns(Jiff::Date) }
  def self.zoned_date(z); end

  sig { params(z: Jiff::Zoned).returns(Jiff::Time) }
  def self.zoned_time(z); end

  sig { params(z: Jiff::Zoned).returns(Jiff::TimeZone) }
  def self.zoned_timezone(z); end

  sig { params(z: Jiff::Zoned).returns(Integer) }
  def self.zoned_offset_secs(z); end

  sig { params(z: Jiff::Zoned, tz: Jiff::TimeZone).returns(Jiff::Zoned) }
  def self.zoned_with_tz(z, tz); end

  sig { params(z: Jiff::Zoned, span: Jiff::Span).returns(T.nilable(Jiff::Zoned)) }
  def self.zoned_add_span(z, span); end

  sig { params(z: Jiff::Zoned, span: Jiff::Span).returns(T.nilable(Jiff::Zoned)) }
  def self.zoned_sub_span(z, span); end

  sig { params(z: Jiff::Zoned, dur: Jiff::SignedDuration).returns(T.nilable(Jiff::Zoned)) }
  def self.zoned_add_duration(z, dur); end

  sig { params(z: Jiff::Zoned).returns(T.nilable(Jiff::Zoned)) }
  def self.zoned_start_of_day(z); end

  sig { params(z: Jiff::Zoned, fmt: String).returns(T.nilable(String)) }
  def self.zoned_strftime(z, fmt); end

  sig { params(a: Jiff::Zoned, b: Jiff::Zoned).returns(Integer) }
  def self.zoned_cmp(a, b); end

  # --- Date ---

  sig { params(year: Integer, month: Integer, day: Integer).returns(T.nilable(Jiff::Date)) }
  def self.date(year, month, day); end

  sig { params(s: String).returns(T.nilable(Jiff::Date)) }
  def self.date_parse(s); end

  sig { params(d: Jiff::Date).returns(String) }
  def self.date_to_string(d); end

  sig { params(d: Jiff::Date).returns(Integer) }
  def self.date_year(d); end

  sig { params(d: Jiff::Date).returns(Integer) }
  def self.date_month(d); end

  sig { params(d: Jiff::Date).returns(Integer) }
  def self.date_day(d); end

  sig { params(d: Jiff::Date).returns(Integer) }
  def self.date_weekday(d); end

  sig { params(d: Jiff::Date).returns(T::Boolean) }
  def self.date_in_leap_year?(d); end

  sig { params(d: Jiff::Date).returns(Integer) }
  def self.date_days_in_month(d); end

  sig { params(d: Jiff::Date, span: Jiff::Span).returns(T.nilable(Jiff::Date)) }
  def self.date_add_span(d, span); end

  sig { params(d: Jiff::Date, span: Jiff::Span).returns(T.nilable(Jiff::Date)) }
  def self.date_sub_span(d, span); end

  sig { params(a: Jiff::Date, b: Jiff::Date).returns(Integer) }
  def self.date_days_until(a, b); end

  sig { params(d: Jiff::Date, t: Jiff::Time).returns(Jiff::DateTime) }
  def self.date_at(d, t); end

  sig { params(d: Jiff::Date, tz: Jiff::TimeZone).returns(T.nilable(Jiff::Zoned)) }
  def self.date_in_tz(d, tz); end

  sig { params(a: Jiff::Date, b: Jiff::Date).returns(Integer) }
  def self.date_cmp(a, b); end

  # --- Time ---

  sig { params(hour: Integer, minute: Integer, second: Integer, nanosecond: Integer).returns(T.nilable(Jiff::Time)) }
  def self.time(hour, minute, second, nanosecond); end

  sig { params(s: String).returns(T.nilable(Jiff::Time)) }
  def self.time_parse(s); end

  sig { params(t: Jiff::Time).returns(String) }
  def self.time_to_string(t); end

  sig { params(t: Jiff::Time).returns(Integer) }
  def self.time_hour(t); end

  sig { params(t: Jiff::Time).returns(Integer) }
  def self.time_minute(t); end

  sig { params(t: Jiff::Time).returns(Integer) }
  def self.time_second(t); end

  sig { params(t: Jiff::Time).returns(Integer) }
  def self.time_nanosecond(t); end

  sig { params(t: Jiff::Time, dur: Jiff::SignedDuration).returns(Jiff::Time) }
  def self.time_add_duration(t, dur); end

  sig { params(a: Jiff::Time, b: Jiff::Time).returns(Integer) }
  def self.time_cmp(a, b); end

  # --- DateTime ---

  sig { params(year: Integer, month: Integer, day: Integer, hour: Integer, minute: Integer, second: Integer).returns(T.nilable(Jiff::DateTime)) }
  def self.datetime(year, month, day, hour, minute, second); end

  sig { params(s: String).returns(T.nilable(Jiff::DateTime)) }
  def self.datetime_parse(s); end

  sig { params(dt: Jiff::DateTime).returns(String) }
  def self.datetime_to_string(dt); end

  sig { params(dt: Jiff::DateTime).returns(Jiff::Date) }
  def self.datetime_date(dt); end

  sig { params(dt: Jiff::DateTime).returns(Jiff::Time) }
  def self.datetime_time(dt); end

  sig { params(dt: Jiff::DateTime, tz: Jiff::TimeZone).returns(T.nilable(Jiff::Zoned)) }
  def self.datetime_in_tz(dt, tz); end

  sig { params(dt: Jiff::DateTime, tz: Jiff::TimeZone).returns(T.nilable(Jiff::Zoned)) }
  def self.datetime_in_tz_reject(dt, tz); end

  sig { params(dt: Jiff::DateTime, span: Jiff::Span).returns(T.nilable(Jiff::DateTime)) }
  def self.datetime_add_span(dt, span); end

  sig { params(dt: Jiff::DateTime, fmt: String).returns(T.nilable(String)) }
  def self.datetime_strftime(dt, fmt); end

  sig { params(a: Jiff::DateTime, b: Jiff::DateTime).returns(Integer) }
  def self.datetime_cmp(a, b); end

  # --- Span ---

  sig { params(s: String).returns(T.nilable(Jiff::Span)) }
  def self.span_parse(s); end

  sig { params(sp: Jiff::Span).returns(String) }
  def self.span_to_string(sp); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_years(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_months(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_weeks(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_days(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_hours(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_minutes(n); end

  sig { params(n: Integer).returns(T.nilable(Jiff::Span)) }
  def self.span_seconds(n); end

  sig { params(sp: Jiff::Span).returns(Jiff::Span) }
  def self.span_negate(sp); end

  sig { params(sp: Jiff::Span).returns(T::Boolean) }
  def self.span_is_zero?(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_years(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_months(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_weeks(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_days(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_hours(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_minutes(sp); end

  sig { params(sp: Jiff::Span).returns(Integer) }
  def self.span_get_seconds(sp); end

  # --- SignedDuration ---

  sig { params(secs: Integer).returns(Jiff::SignedDuration) }
  def self.duration_from_secs(secs); end

  sig { params(ms: Integer).returns(Jiff::SignedDuration) }
  def self.duration_from_millis(ms); end

  sig { params(s: String).returns(T.nilable(Jiff::SignedDuration)) }
  def self.duration_parse(s); end

  sig { params(d: Jiff::SignedDuration).returns(String) }
  def self.duration_to_string(d); end

  sig { params(d: Jiff::SignedDuration).returns(Integer) }
  def self.duration_as_secs(d); end

  sig { params(d: Jiff::SignedDuration).returns(Integer) }
  def self.duration_as_millis(d); end

  sig { params(a: Jiff::SignedDuration, b: Jiff::SignedDuration).returns(T.nilable(Jiff::SignedDuration)) }
  def self.duration_add(a, b); end

  sig { params(a: Jiff::SignedDuration, b: Jiff::SignedDuration).returns(T.nilable(Jiff::SignedDuration)) }
  def self.duration_sub(a, b); end

  sig { params(d: Jiff::SignedDuration).returns(Jiff::SignedDuration) }
  def self.duration_negate(d); end

  sig { params(d: Jiff::SignedDuration).returns(Jiff::SignedDuration) }
  def self.duration_abs(d); end

  sig { params(d: Jiff::SignedDuration).returns(T::Boolean) }
  def self.duration_is_zero?(d); end

  sig { params(a: Jiff::SignedDuration, b: Jiff::SignedDuration).returns(Integer) }
  def self.duration_cmp(a, b); end
end
