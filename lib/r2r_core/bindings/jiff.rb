# frozen_string_literal: true

module Jiff
  extend T::Sig
  extend R2rCore::BindingDsl

  crate "jiff", "0.2"

  rust_item <<~'RUST'
    #[allow(dead_code)]
    #[derive(Clone, Debug)]
    enum R2rJiffClock {
        System(jiff::SignedDuration),
        Fixed(jiff::Timestamp),
    }

    #[allow(dead_code)]
    impl R2rJiffClock {
        fn system() -> Self {
            Self::System(jiff::SignedDuration::ZERO)
        }
        fn fixed(ts: jiff::Timestamp) -> Self {
            Self::Fixed(ts)
        }
        fn now(&self) -> jiff::Timestamp {
            match *self {
                Self::System(offset) => jiff::Timestamp::now()
                    .checked_add(offset)
                    .unwrap_or_else(|_| jiff::Timestamp::now()),
                Self::Fixed(ts) => ts,
            }
        }
        fn advance(&self, by: jiff::SignedDuration) -> Self {
            match *self {
                Self::System(offset) => Self::System(offset.checked_add(by).unwrap_or(offset)),
                Self::Fixed(ts) => Self::Fixed(ts.checked_add(by).unwrap_or(ts)),
            }
        }
    }
  RUST

  class Timestamp < R2rCore::Opaque
    type_rust "jiff::Timestamp", wire: false
  end

  class Zoned < R2rCore::Opaque
    type_rust "jiff::Zoned", wire: false
  end

  class Date < R2rCore::Opaque
    type_rust "jiff::civil::Date", wire: false
  end

  class Time < R2rCore::Opaque
    type_rust "jiff::civil::Time", wire: false
  end

  class DateTime < R2rCore::Opaque
    type_rust "jiff::civil::DateTime", wire: false
  end

  class Span < R2rCore::Opaque
    type_rust "jiff::Span", wire: false
  end

  class SignedDuration < R2rCore::Opaque
    type_rust "jiff::SignedDuration", wire: false
  end

  class TimeZone < R2rCore::Opaque
    type_rust "jiff::tz::TimeZone", wire: false
  end

  class Clock < R2rCore::Opaque
    type_rust "R2rJiffClock", wire: false
  end

  # --- Clock ---

  rust "R2rJiffClock::system()"
  sig { returns(Clock) }
  def self.clock_system = R2rCore::JiffRef.clock_system

  rust "R2rJiffClock::fixed(*ts)"
  sig { params(ts: Timestamp).returns(Clock) }
  def self.clock_fixed(ts) = R2rCore::JiffRef.clock_fixed(ts)

  rust "clock.now()"
  sig { params(clock: Clock).returns(Timestamp) }
  def self.clock_now(clock) = R2rCore::JiffRef.clock_now(clock)

  rust "clock.now().to_zoned(tz.clone())"
  sig { params(clock: Clock, tz: TimeZone).returns(Zoned) }
  def self.clock_now_in(clock, tz) = R2rCore::JiffRef.clock_now_in(clock, tz)

  rust "clock.advance(*dur)"
  sig { params(clock: Clock, dur: SignedDuration).returns(Clock) }
  def self.clock_advance(clock, dur) = R2rCore::JiffRef.clock_advance(clock, dur)

  # --- TimeZone ---

  rust "jiff::tz::TimeZone::UTC"
  sig { returns(TimeZone) }
  def self.tz_utc = R2rCore::JiffRef.tz_utc

  rust "jiff::tz::Offset::from_seconds(offset_secs).ok().map(jiff::tz::TimeZone::fixed)"
  sig { params(offset_secs: I32).returns(T.nilable(TimeZone)) }
  def self.tz_fixed(offset_secs) = R2rCore::JiffRef.tz_fixed(offset_secs)

  rust "jiff::tz::TimeZone::get(name).ok()"
  sig { params(name: String).returns(T.nilable(TimeZone)) }
  def self.tz_get(name) = R2rCore::JiffRef.tz_get(name)

  rust "tz.iana_name().map(str::to_string)"
  sig { params(tz: TimeZone).returns(T.nilable(String)) }
  def self.tz_name(tz) = R2rCore::JiffRef.tz_name(tz)

  rust "tz.to_offset(*ts).seconds()"
  sig { params(tz: TimeZone, ts: Timestamp).returns(I32) }
  def self.tz_offset_secs(tz, ts) = R2rCore::JiffRef.tz_offset_secs(tz, ts)

  # --- Timestamp ---

  rust "jiff::Timestamp::from_second(secs).ok()"
  sig { params(secs: I64).returns(T.nilable(Timestamp)) }
  def self.timestamp_from_second(secs) = R2rCore::JiffRef.timestamp_from_second(secs)

  rust "jiff::Timestamp::from_millisecond(ms).ok()"
  sig { params(ms: I64).returns(T.nilable(Timestamp)) }
  def self.timestamp_from_millisecond(ms) = R2rCore::JiffRef.timestamp_from_millisecond(ms)

  rust "s.parse::<jiff::Timestamp>().ok()"
  sig { params(s: String).returns(T.nilable(Timestamp)) }
  def self.timestamp_parse(s) = R2rCore::JiffRef.timestamp_parse(s)

  rust "ts.to_string()"
  sig { params(ts: Timestamp).returns(String) }
  def self.timestamp_to_string(ts) = R2rCore::JiffRef.timestamp_to_string(ts)

  rust "ts.as_second()"
  sig { params(ts: Timestamp).returns(I64) }
  def self.timestamp_as_second(ts) = R2rCore::JiffRef.timestamp_as_second(ts)

  rust "ts.as_millisecond()"
  sig { params(ts: Timestamp).returns(I64) }
  def self.timestamp_as_millisecond(ts) = R2rCore::JiffRef.timestamp_as_millisecond(ts)

  rust "jiff::fmt::rfc2822::DateTimePrinter::new().timestamp_to_rfc9110_string(ts).unwrap_or_default()"
  sig { params(ts: Timestamp).returns(String) }
  def self.timestamp_httpdate(ts) = R2rCore::JiffRef.timestamp_httpdate(ts)

  rust "jiff::fmt::rfc2822::DateTimeParser::new().parse_timestamp(s.trim()).ok()"
  sig { params(s: String).returns(T.nilable(Timestamp)) }
  def self.timestamp_parse_httpdate(s) = R2rCore::JiffRef.timestamp_parse_httpdate(s)

  rust "ts.to_zoned(tz.clone())"
  sig { params(ts: Timestamp, tz: TimeZone).returns(Zoned) }
  def self.timestamp_in_tz(ts, tz) = R2rCore::JiffRef.timestamp_in_tz(ts, tz)

  rust "ts.checked_add(*dur).ok()"
  sig { params(ts: Timestamp, dur: SignedDuration).returns(T.nilable(Timestamp)) }
  def self.timestamp_add_duration(ts, dur) = R2rCore::JiffRef.timestamp_add_duration(ts, dur)

  rust "ts.checked_sub(*dur).ok()"
  sig { params(ts: Timestamp, dur: SignedDuration).returns(T.nilable(Timestamp)) }
  def self.timestamp_sub_duration(ts, dur) = R2rCore::JiffRef.timestamp_sub_duration(ts, dur)

  rust "b.duration_since(*a)"
  sig { params(a: Timestamp, b: Timestamp).returns(SignedDuration) }
  def self.timestamp_duration_until(a, b) = R2rCore::JiffRef.timestamp_duration_until(a, b)

  rust "match a.cmp(b) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: Timestamp, b: Timestamp).returns(I32) }
  def self.timestamp_cmp(a, b) = R2rCore::JiffRef.timestamp_cmp(a, b)

  # --- Zoned ---

  rust "s.parse::<jiff::Zoned>().ok()"
  sig { params(s: String).returns(T.nilable(Zoned)) }
  def self.zoned_parse(s) = R2rCore::JiffRef.zoned_parse(s)

  rust "z.to_string()"
  sig { params(z: Zoned).returns(String) }
  def self.zoned_to_string(z) = R2rCore::JiffRef.zoned_to_string(z)

  rust "z.timestamp()"
  sig { params(z: Zoned).returns(Timestamp) }
  def self.zoned_timestamp(z) = R2rCore::JiffRef.zoned_timestamp(z)

  rust "z.datetime()"
  sig { params(z: Zoned).returns(DateTime) }
  def self.zoned_datetime(z) = R2rCore::JiffRef.zoned_datetime(z)

  rust "z.date()"
  sig { params(z: Zoned).returns(Date) }
  def self.zoned_date(z) = R2rCore::JiffRef.zoned_date(z)

  rust "z.time()"
  sig { params(z: Zoned).returns(Time) }
  def self.zoned_time(z) = R2rCore::JiffRef.zoned_time(z)

  rust "z.time_zone().clone()"
  sig { params(z: Zoned).returns(TimeZone) }
  def self.zoned_timezone(z) = R2rCore::JiffRef.zoned_timezone(z)

  rust "z.offset().seconds()"
  sig { params(z: Zoned).returns(I32) }
  def self.zoned_offset_secs(z) = R2rCore::JiffRef.zoned_offset_secs(z)

  rust "z.with_time_zone(tz.clone())"
  sig { params(z: Zoned, tz: TimeZone).returns(Zoned) }
  def self.zoned_with_tz(z, tz) = R2rCore::JiffRef.zoned_with_tz(z, tz)

  rust "z.checked_add(*span).ok()"
  sig { params(z: Zoned, span: Span).returns(T.nilable(Zoned)) }
  def self.zoned_add_span(z, span) = R2rCore::JiffRef.zoned_add_span(z, span)

  rust "z.checked_sub(*span).ok()"
  sig { params(z: Zoned, span: Span).returns(T.nilable(Zoned)) }
  def self.zoned_sub_span(z, span) = R2rCore::JiffRef.zoned_sub_span(z, span)

  rust "z.checked_add(*dur).ok()"
  sig { params(z: Zoned, dur: SignedDuration).returns(T.nilable(Zoned)) }
  def self.zoned_add_duration(z, dur) = R2rCore::JiffRef.zoned_add_duration(z, dur)

  rust "z.start_of_day().ok()"
  sig { params(z: Zoned).returns(T.nilable(Zoned)) }
  def self.zoned_start_of_day(z) = R2rCore::JiffRef.zoned_start_of_day(z)

  rust "jiff::fmt::strtime::format(fmt, z).ok()"
  sig { params(z: Zoned, fmt: String).returns(T.nilable(String)) }
  def self.zoned_strftime(z, fmt) = R2rCore::JiffRef.zoned_strftime(z, fmt)

  rust "match a.timestamp().cmp(&b.timestamp()) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: Zoned, b: Zoned).returns(I32) }
  def self.zoned_cmp(a, b) = R2rCore::JiffRef.zoned_cmp(a, b)

  # --- Date ---

  rust "i16::try_from(year).ok().zip(i8::try_from(month).ok()).zip(i8::try_from(day).ok()).and_then(|((y, m), d)| jiff::civil::Date::new(y, m, d).ok())"
  sig { params(year: I32, month: I32, day: I32).returns(T.nilable(Date)) }
  def self.date(year, month, day) = R2rCore::JiffRef.date(year, month, day)

  rust "s.parse::<jiff::civil::Date>().ok()"
  sig { params(s: String).returns(T.nilable(Date)) }
  def self.date_parse(s) = R2rCore::JiffRef.date_parse(s)

  rust "d.to_string()"
  sig { params(d: Date).returns(String) }
  def self.date_to_string(d) = R2rCore::JiffRef.date_to_string(d)

  rust "d.year() as i32"
  sig { params(d: Date).returns(I32) }
  def self.date_year(d) = R2rCore::JiffRef.date_year(d)

  rust "d.month() as i32"
  sig { params(d: Date).returns(I32) }
  def self.date_month(d) = R2rCore::JiffRef.date_month(d)

  rust "d.day() as i32"
  sig { params(d: Date).returns(I32) }
  def self.date_day(d) = R2rCore::JiffRef.date_day(d)

  rust "d.weekday().to_monday_one_offset() as i32"
  sig { params(d: Date).returns(I32) }
  def self.date_weekday(d) = R2rCore::JiffRef.date_weekday(d)

  rust "d.in_leap_year()"
  sig { params(d: Date).returns(T::Boolean) }
  def self.date_in_leap_year?(d) = R2rCore::JiffRef.date_in_leap_year?(d)

  rust "d.days_in_month() as i32"
  sig { params(d: Date).returns(I32) }
  def self.date_days_in_month(d) = R2rCore::JiffRef.date_days_in_month(d)

  rust "d.checked_add(*span).ok()"
  sig { params(d: Date, span: Span).returns(T.nilable(Date)) }
  def self.date_add_span(d, span) = R2rCore::JiffRef.date_add_span(d, span)

  rust "d.checked_sub(*span).ok()"
  sig { params(d: Date, span: Span).returns(T.nilable(Date)) }
  def self.date_sub_span(d, span) = R2rCore::JiffRef.date_sub_span(d, span)

  rust "a.until(*b).map(|s| s.get_days() as i64).unwrap_or(0)"
  sig { params(a: Date, b: Date).returns(I64) }
  def self.date_days_until(a, b) = R2rCore::JiffRef.date_days_until(a, b)

  rust "d.to_datetime(*t)"
  sig { params(d: Date, t: Time).returns(DateTime) }
  def self.date_at(d, t) = R2rCore::JiffRef.date_at(d, t)

  rust "d.to_zoned(tz.clone()).ok()"
  sig { params(d: Date, tz: TimeZone).returns(T.nilable(Zoned)) }
  def self.date_in_tz(d, tz) = R2rCore::JiffRef.date_in_tz(d, tz)

  rust "match a.cmp(b) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: Date, b: Date).returns(I32) }
  def self.date_cmp(a, b) = R2rCore::JiffRef.date_cmp(a, b)

  # --- Time ---

  rust "i8::try_from(hour).ok().zip(i8::try_from(minute).ok()).zip(i8::try_from(second).ok()).and_then(|((h, m), s)| jiff::civil::Time::new(h, m, s, nanosecond).ok())"
  sig { params(hour: I32, minute: I32, second: I32, nanosecond: I32).returns(T.nilable(Time)) }
  def self.time(hour, minute, second, nanosecond) = R2rCore::JiffRef.time(hour, minute, second, nanosecond)

  rust "s.parse::<jiff::civil::Time>().ok()"
  sig { params(s: String).returns(T.nilable(Time)) }
  def self.time_parse(s) = R2rCore::JiffRef.time_parse(s)

  rust "t.to_string()"
  sig { params(t: Time).returns(String) }
  def self.time_to_string(t) = R2rCore::JiffRef.time_to_string(t)

  rust "t.hour() as i32"
  sig { params(t: Time).returns(I32) }
  def self.time_hour(t) = R2rCore::JiffRef.time_hour(t)

  rust "t.minute() as i32"
  sig { params(t: Time).returns(I32) }
  def self.time_minute(t) = R2rCore::JiffRef.time_minute(t)

  rust "t.second() as i32"
  sig { params(t: Time).returns(I32) }
  def self.time_second(t) = R2rCore::JiffRef.time_second(t)

  rust "t.subsec_nanosecond()"
  sig { params(t: Time).returns(I32) }
  def self.time_nanosecond(t) = R2rCore::JiffRef.time_nanosecond(t)

  rust "t.wrapping_add(*dur)"
  sig { params(t: Time, dur: SignedDuration).returns(Time) }
  def self.time_add_duration(t, dur) = R2rCore::JiffRef.time_add_duration(t, dur)

  rust "match a.cmp(b) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: Time, b: Time).returns(I32) }
  def self.time_cmp(a, b) = R2rCore::JiffRef.time_cmp(a, b)

  # --- DateTime ---

  rust "i16::try_from(year).ok().zip(i8::try_from(month).ok()).zip(i8::try_from(day).ok()).zip(i8::try_from(hour).ok()).zip(i8::try_from(minute).ok()).zip(i8::try_from(second).ok()).and_then(|(((((y, mo), d), h), mi), s)| jiff::civil::DateTime::new(y, mo, d, h, mi, s, 0).ok())"
  sig { params(year: I32, month: I32, day: I32, hour: I32, minute: I32, second: I32).returns(T.nilable(DateTime)) }
  def self.datetime(year, month, day, hour, minute, second) = R2rCore::JiffRef.datetime(year, month, day, hour, minute, second)

  rust "s.parse::<jiff::civil::DateTime>().ok()"
  sig { params(s: String).returns(T.nilable(DateTime)) }
  def self.datetime_parse(s) = R2rCore::JiffRef.datetime_parse(s)

  rust "dt.to_string()"
  sig { params(dt: DateTime).returns(String) }
  def self.datetime_to_string(dt) = R2rCore::JiffRef.datetime_to_string(dt)

  rust "dt.date()"
  sig { params(dt: DateTime).returns(Date) }
  def self.datetime_date(dt) = R2rCore::JiffRef.datetime_date(dt)

  rust "dt.time()"
  sig { params(dt: DateTime).returns(Time) }
  def self.datetime_time(dt) = R2rCore::JiffRef.datetime_time(dt)

  rust "dt.to_zoned(tz.clone()).ok()"
  sig { params(dt: DateTime, tz: TimeZone).returns(T.nilable(Zoned)) }
  def self.datetime_in_tz(dt, tz) = R2rCore::JiffRef.datetime_in_tz(dt, tz)

  rust "tz.to_ambiguous_zoned(*dt).unambiguous().ok()"
  sig { params(dt: DateTime, tz: TimeZone).returns(T.nilable(Zoned)) }
  def self.datetime_in_tz_reject(dt, tz) = R2rCore::JiffRef.datetime_in_tz_reject(dt, tz)

  rust "dt.checked_add(*span).ok()"
  sig { params(dt: DateTime, span: Span).returns(T.nilable(DateTime)) }
  def self.datetime_add_span(dt, span) = R2rCore::JiffRef.datetime_add_span(dt, span)

  rust "jiff::fmt::strtime::format(fmt, *dt).ok()"
  sig { params(dt: DateTime, fmt: String).returns(T.nilable(String)) }
  def self.datetime_strftime(dt, fmt) = R2rCore::JiffRef.datetime_strftime(dt, fmt)

  rust "match a.cmp(b) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: DateTime, b: DateTime).returns(I32) }
  def self.datetime_cmp(a, b) = R2rCore::JiffRef.datetime_cmp(a, b)

  # --- Span ---

  rust "s.parse::<jiff::Span>().ok()"
  sig { params(s: String).returns(T.nilable(Span)) }
  def self.span_parse(s) = R2rCore::JiffRef.span_parse(s)

  rust "sp.to_string()"
  sig { params(sp: Span).returns(String) }
  def self.span_to_string(sp) = R2rCore::JiffRef.span_to_string(sp)

  rust "jiff::Span::new().try_years(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_years(n) = R2rCore::JiffRef.span_years(n)

  rust "jiff::Span::new().try_months(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_months(n) = R2rCore::JiffRef.span_months(n)

  rust "jiff::Span::new().try_weeks(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_weeks(n) = R2rCore::JiffRef.span_weeks(n)

  rust "jiff::Span::new().try_days(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_days(n) = R2rCore::JiffRef.span_days(n)

  rust "jiff::Span::new().try_hours(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_hours(n) = R2rCore::JiffRef.span_hours(n)

  rust "jiff::Span::new().try_minutes(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_minutes(n) = R2rCore::JiffRef.span_minutes(n)

  rust "jiff::Span::new().try_seconds(n).ok()"
  sig { params(n: I64).returns(T.nilable(Span)) }
  def self.span_seconds(n) = R2rCore::JiffRef.span_seconds(n)

  rust "sp.negate()"
  sig { params(sp: Span).returns(Span) }
  def self.span_negate(sp) = R2rCore::JiffRef.span_negate(sp)

  rust "sp.is_zero()"
  sig { params(sp: Span).returns(T::Boolean) }
  def self.span_is_zero?(sp) = R2rCore::JiffRef.span_is_zero?(sp)

  rust "sp.get_years() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_years(sp) = R2rCore::JiffRef.span_get_years(sp)

  rust "sp.get_months() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_months(sp) = R2rCore::JiffRef.span_get_months(sp)

  rust "sp.get_weeks() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_weeks(sp) = R2rCore::JiffRef.span_get_weeks(sp)

  rust "sp.get_days() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_days(sp) = R2rCore::JiffRef.span_get_days(sp)

  rust "sp.get_hours() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_hours(sp) = R2rCore::JiffRef.span_get_hours(sp)

  rust "sp.get_minutes() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_minutes(sp) = R2rCore::JiffRef.span_get_minutes(sp)

  rust "sp.get_seconds() as i64"
  sig { params(sp: Span).returns(I64) }
  def self.span_get_seconds(sp) = R2rCore::JiffRef.span_get_seconds(sp)

  # --- SignedDuration ---

  rust "jiff::SignedDuration::from_secs(secs)"
  sig { params(secs: I64).returns(SignedDuration) }
  def self.duration_from_secs(secs) = R2rCore::JiffRef.duration_from_secs(secs)

  rust "jiff::SignedDuration::from_millis(ms)"
  sig { params(ms: I64).returns(SignedDuration) }
  def self.duration_from_millis(ms) = R2rCore::JiffRef.duration_from_millis(ms)

  rust "s.parse::<jiff::SignedDuration>().ok()"
  sig { params(s: String).returns(T.nilable(SignedDuration)) }
  def self.duration_parse(s) = R2rCore::JiffRef.duration_parse(s)

  rust "d.to_string()"
  sig { params(d: SignedDuration).returns(String) }
  def self.duration_to_string(d) = R2rCore::JiffRef.duration_to_string(d)

  rust "d.as_secs()"
  sig { params(d: SignedDuration).returns(I64) }
  def self.duration_as_secs(d) = R2rCore::JiffRef.duration_as_secs(d)

  rust "d.as_millis().clamp(i64::MIN as i128, i64::MAX as i128) as i64"
  sig { params(d: SignedDuration).returns(I64) }
  def self.duration_as_millis(d) = R2rCore::JiffRef.duration_as_millis(d)

  rust "a.checked_add(*b)"
  sig { params(a: SignedDuration, b: SignedDuration).returns(T.nilable(SignedDuration)) }
  def self.duration_add(a, b) = R2rCore::JiffRef.duration_add(a, b)

  rust "a.checked_sub(*b)"
  sig { params(a: SignedDuration, b: SignedDuration).returns(T.nilable(SignedDuration)) }
  def self.duration_sub(a, b) = R2rCore::JiffRef.duration_sub(a, b)

  rust "d.checked_neg().unwrap_or(*d)"
  sig { params(d: SignedDuration).returns(SignedDuration) }
  def self.duration_negate(d) = R2rCore::JiffRef.duration_negate(d)

  rust "if d.is_negative() { d.checked_neg().unwrap_or(*d) } else { *d }"
  sig { params(d: SignedDuration).returns(SignedDuration) }
  def self.duration_abs(d) = R2rCore::JiffRef.duration_abs(d)

  rust "d.is_zero()"
  sig { params(d: SignedDuration).returns(T::Boolean) }
  def self.duration_is_zero?(d) = R2rCore::JiffRef.duration_is_zero?(d)

  rust "match a.cmp(b) { std::cmp::Ordering::Less => -1, std::cmp::Ordering::Equal => 0, std::cmp::Ordering::Greater => 1 }"
  sig { params(a: SignedDuration, b: SignedDuration).returns(I32) }
  def self.duration_cmp(a, b) = R2rCore::JiffRef.duration_cmp(a, b)
end
