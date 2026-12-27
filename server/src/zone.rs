//! Times as epoch seconds, and what the clock shows for them in the zone a phone asks for.
use chrono::{
    DateTime, Datelike, Days, NaiveDate, NaiveDateTime, SecondsFormat, TimeDelta, TimeZone,
    Timelike, Utc,
};
use chrono_tz::Tz;
use std::time::{SystemTime, UNIX_EPOCH};

/// The first second after year 9999. Times beyond it are never real.
pub const END_OF_TIME: i64 = 253_402_300_800;

pub fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_secs() as i64)
}

pub fn utc_text(time: i64) -> String {
    text(time, &Utc, true)
}

pub fn local_text(time: i64, zone: Tz) -> String {
    text(time, &zone, false)
}

fn text<Z: TimeZone>(time: i64, zone: &Z, z: bool) -> String
where
    Z::Offset: std::fmt::Display,
{
    at(time)
        .with_timezone(zone)
        .to_rfc3339_opts(SecondsFormat::Secs, z)
}

/// Every stored time is within the range of `DateTime`, so the default is never used.
fn at(time: i64) -> DateTime<Utc> {
    DateTime::from_timestamp(time, 0).unwrap_or_default()
}

/// Reads an RFC 3339 time and cuts it to seconds.
pub fn parse(text: &str) -> Option<i64> {
    let time = DateTime::parse_from_rfc3339(text).ok()?.timestamp();
    (0..END_OF_TIME).contains(&time).then_some(time)
}

pub fn date(time: i64, zone: Tz) -> NaiveDate {
    at(time).with_timezone(&zone).date_naive()
}

/// When the clock shows `hour` o'clock on the day `days` after `date`. A time that is skipped becomes the
/// first instant after the gap, and one that comes twice the earlier.
pub fn local(date: NaiveDate, days: i64, hour: u32, zone: Tz) -> i64 {
    let step = Days::new(days.unsigned_abs());
    let day = if days < 0 { date - step } else { date + step };
    let mut clock: NaiveDateTime = day.and_hms_opt(hour, 0, 0).expect("a whole hour");
    loop {
        if let Some(time) = zone.from_local_datetime(&clock).earliest() {
            return time.timestamp();
        }
        clock += TimeDelta::minutes(1);
    }
}

pub fn midnight(time: i64, zone: Tz) -> i64 {
    local(date(time, zone), 0, 0, zone)
}

/// The start of the clock hour that `time` is in.
pub fn hour(time: i64, zone: Tz) -> i64 {
    let local = at(time).with_timezone(&zone);
    time - i64::from(local.minute() * 60 + local.second())
}

/// The number of the UTC day that `time` is in.
pub fn utc_day(time: i64) -> i64 {
    i64::from(at(time).num_days_from_ce())
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// Reads `2026-12-22T09:30Z` or a full RFC 3339 time.
    pub fn t(text: &str) -> i64 {
        let full = if text.len() == 17 {
            text.replace('Z', ":00Z")
        } else {
            text.into()
        };
        parse(&full).expect(text)
    }

    #[test]
    fn midnight_follows_the_zone() {
        assert_eq!(
            midnight(t("2026-12-10T16:30Z"), Tz::Asia__Seoul),
            t("2026-12-10T15:00Z")
        );
        // Midnight is skipped in Santiago on this day.
        assert_eq!(
            midnight(t("2026-09-06T12:00Z"), Tz::America__Santiago),
            t("2026-09-06T04:00Z")
        );
        // It comes twice in Havana on this day.
        assert_eq!(
            midnight(t("2026-11-01T12:00Z"), Tz::America__Havana),
            t("2026-11-01T04:00Z")
        );
    }

    #[test]
    fn times_are_written_with_a_numeric_offset_or_z() {
        assert_eq!(
            local_text(t("2026-12-22T10:00Z"), Tz::Asia__Seoul),
            "2026-12-22T19:00:00+09:00"
        );
        assert_eq!(
            local_text(t("2026-12-22T10:00Z"), Tz::UTC),
            "2026-12-22T10:00:00+00:00"
        );
        assert_eq!(utc_text(t("2026-12-22T10:00Z")), "2026-12-22T10:00:00Z");
    }

    #[test]
    fn times_are_cut_to_seconds() {
        assert_eq!(
            parse("2026-12-27T07:00:00.999Z"),
            Some(t("2026-12-27T07:00Z"))
        );
        assert_eq!(parse("tomorrow"), None);
        assert_eq!(parse("-0001-01-01T00:00:00Z"), None);
    }

    #[test]
    fn hours_start_where_the_clock_does() {
        assert_eq!(
            hour(t("2026-12-22T09:50Z"), Tz::Asia__Kolkata),
            t("2026-12-22T09:30Z")
        );
    }
}
