# frozen_string_literal: true

module Jiff
  extend T::Sig
  extend R2rCore::BindingDsl

  crate "jiff", "0.2"

  rust "jiff::Timestamp::now().as_millisecond()"
  sig { returns(I64) }
  def self.now_ms = R2rCore::JiffRef.ui_now_ms

  rust "if fixed_ms >= 0 { fixed_ms } else { jiff::Timestamp::now().as_millisecond() }"
  sig { params(fixed_ms: I64).returns(I64) }
  def self.clock_ms(fixed_ms) = R2rCore::JiffRef.ui_clock_ms(fixed_ms)

  rust "s.parse::<jiff::Timestamp>().map(|ts| ts.as_millisecond()).unwrap_or(i64::MIN)"
  sig { params(s: String).returns(I64) }
  def self.parse_timestamp_ms(s) = R2rCore::JiffRef.ui_parse_timestamp_ms(s)

  rust "s.parse::<jiff::Timestamp>().is_ok()"
  sig { params(s: String).returns(T::Boolean) }
  def self.valid_timestamp(s) = R2rCore::JiffRef.ui_valid_timestamp(s)

  rust "jiff::tz::TimeZone::get(name).is_ok()"
  sig { params(name: String).returns(T::Boolean) }
  def self.valid_timezone(name) = R2rCore::JiffRef.ui_valid_timezone(name)

  rust "jiff::Timestamp::from_millisecond(ms).map(|ts| ts.to_string()).unwrap_or_default()"
  sig { params(ms: I64).returns(String) }
  def self.format_timestamp_rfc3339(ms) = R2rCore::JiffRef.ui_format_timestamp_rfc3339(ms)

  rust "jiff::Timestamp::from_millisecond(ms).ok().zip(jiff::tz::TimeZone::get(tz).ok()).and_then(|(ts, z)| jiff::fmt::strtime::format(fmt, &ts.to_zoned(z)).ok()).unwrap_or_default()"
  sig { params(ms: I64, tz: String, fmt: String).returns(String) }
  def self.format_timestamp_in_tz(ms, tz, fmt) = R2rCore::JiffRef.ui_format_timestamp_in_tz(ms, tz, fmt)

  rust "jiff::Timestamp::from_millisecond(ms).ok().zip(jiff::tz::TimeZone::get(tz).ok()).map(|(ts, z)| ts.to_zoned(z).to_string()).unwrap_or_default()"
  sig { params(ms: I64, tz: String).returns(String) }
  def self.zoned_iso(ms, tz) = R2rCore::JiffRef.ui_zoned_iso(ms, tz)

  rust "jiff::Timestamp::from_millisecond(ms).ok().and_then(|ts| jiff::fmt::rfc2822::DateTimePrinter::new().timestamp_to_rfc9110_string(&ts).ok()).unwrap_or_default()"
  sig { params(ms: I64).returns(String) }
  def self.format_httpdate(ms) = R2rCore::JiffRef.ui_format_httpdate(ms)

  rust "iso_date.parse::<jiff::civil::Date>().ok().zip(jiff::Span::new().try_days(days).ok()).and_then(|(d, sp)| d.checked_add(sp).ok()).map(|d| d.to_string()).unwrap_or_default()"
  sig { params(iso_date: String, days: I64).returns(String) }
  def self.date_add_days(iso_date, days) = R2rCore::JiffRef.ui_date_add_days(iso_date, days)

  rust "a_iso.parse::<jiff::civil::Date>().ok().zip(b_iso.parse::<jiff::civil::Date>().ok()).and_then(|(a, b)| a.until(b).ok()).map(|s| s.get_days() as i64).unwrap_or(0)"
  sig { params(a_iso: String, b_iso: String).returns(I64) }
  def self.date_days_between(a_iso, b_iso) = R2rCore::JiffRef.ui_date_days_between(a_iso, b_iso)

  rust "i16::try_from(year).ok().and_then(|y| jiff::civil::Date::new(y, 1, 1).ok()).map(|d| d.in_leap_year()).unwrap_or(false)"
  sig { params(year: I64).returns(T::Boolean) }
  def self.date_is_leap_year(year) = R2rCore::JiffRef.ui_date_is_leap_year(year)

  rust "iso_date.parse::<jiff::civil::Date>().map(|d| d.weekday().to_monday_one_offset() as i64).unwrap_or(0)"
  sig { params(iso_date: String).returns(I64) }
  def self.date_weekday(iso_date) = R2rCore::JiffRef.ui_date_weekday(iso_date)

  rust "jiff::SignedDuration::from_secs(secs).to_string()"
  sig { params(secs: I64).returns(String) }
  def self.format_duration_secs(secs) = R2rCore::JiffRef.ui_format_duration_secs(secs)

  rust "jiff::Timestamp::from_millisecond(ms).ok().zip(jiff::tz::TimeZone::get(tz).ok()).map(|(ts, z)| z.to_offset(ts).seconds() as i64).unwrap_or(0)"
  sig { params(ms: I64, tz: String).returns(I64) }
  def self.tz_offset_secs(ms, tz) = R2rCore::JiffRef.ui_tz_offset_secs(ms, tz)

  example :clock_ms, 1_700_000_000_000, expect: 1_700_000_000_000
  example :parse_timestamp_ms, "1970-01-01T00:00:00Z", expect: 0
  example :parse_timestamp_ms, "2024-07-04T12:30:45.123Z", expect: 1720096245123
  example :valid_timestamp, "2024-07-04T12:00:00Z", expect: true
  example :valid_timestamp, "not-a-timestamp", expect: false
  example :valid_timezone, "UTC", expect: true
  example :valid_timezone, "No/Such_Zone", expect: false
  example :format_timestamp_rfc3339, 0, expect: "1970-01-01T00:00:00Z"
  example :format_timestamp_rfc3339, 1720096245123, expect: "2024-07-04T12:30:45.123Z"
  example :format_timestamp_in_tz, 0, "UTC", "%Y-%m-%d %H:%M:%S", expect: "1970-01-01 00:00:00"
  example :zoned_iso, 0, "UTC", expect: "1970-01-01T00:00:00+00:00[UTC]"
  example :format_httpdate, 0, expect: "Thu, 01 Jan 1970 00:00:00 GMT"
  example :date_add_days, "2024-02-28", 1, expect: "2024-02-29"
  example :date_add_days, "2023-02-28", 1, expect: "2023-03-01"
  example :date_days_between, "2024-01-01", "2024-01-31", expect: 30
  example :date_is_leap_year, 2024, expect: true
  example :date_is_leap_year, 2023, expect: false
  example :date_weekday, "2024-01-01", expect: 1
  example :format_duration_secs, 3661, expect: "PT1H1M1S"
  example :format_duration_secs, 0, expect: "PT0S"
  example :tz_offset_secs, 0, "UTC", expect: 0
end
