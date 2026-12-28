//! What a limit's readings show: today's use and the history chart.
use crate::channel::Account;
use crate::db::{Db, OnConflict, Sample};
use crate::zone::{self, END_OF_TIME};
use chrono_tz::Tz;
use rusqlite::Result;
use serde::Serialize;
use serde_json::Value;

/// Windows of six days or more count as weekly.
pub const LONG_WINDOW: i64 = 518_400;
/// A reading older than this at midnight says too little about where the day started.
const BEFORE_MIDNIGHT: i64 = 12 * 3600;
/// Reset times of one window differ by a few seconds from reading to reading.
const SAME_RESET: i64 = 300;

impl Sample {
    pub fn percent(&self) -> f64 {
        // In this order whole percentages stay whole.
        self.used * 100.0 / self.limit
    }
}

/// The fewest points that use falls by when a provider resets a limit ahead of time.
const EARLY_RESET: f64 = 5.0;

/// Whether the window started over between two readings in a row. A provider can also reset a limit ahead of
/// time and keep its reset time: use then falls by half or more. A smaller fall is a correction, and with
/// another plan the same use is another percentage.
pub fn was_reset(before: &Sample, after: &Sample) -> bool {
    match (before.resets_at, after.resets_at) {
        (Some(resets_before), Some(resets_after)) => {
            let (from, to) = (before.percent(), after.percent());
            let same_plan =
                before.plan.is_none() || after.plan.is_none() || before.plan == after.plan;
            resets_after - resets_before > SAME_RESET
                || (same_plan && from - to >= EARLY_RESET && to <= from / 2.0)
        }
        _ => after.percent() < before.percent(),
    }
}

/// The length of a resource's window as the app sent it.
pub fn window_seconds(resource: &Value) -> Option<i64> {
    let seconds = resource.get("windowSeconds")?.as_f64()?;
    (1.0..END_OF_TIME as f64)
        .contains(&seconds)
        .then_some(seconds as i64)
}

/// Stores a reading of every limit with a percentage.
pub fn record(db: &mut Db, mac: &str, accounts: &[Account]) -> Result<()> {
    let transaction = db.connection.transaction()?;
    for account in accounts {
        let Some(fetched_at) = account
            .fetched_at
            .filter(|time| (0..END_OF_TIME).contains(time))
        else {
            continue;
        };
        for (name, resource) in &account.resources {
            let number = |field: &str| resource.get(field).and_then(Value::as_f64);
            let (Some("consumption"), Some(used), Some(limit)) = (
                resource.get("kind").and_then(Value::as_str),
                number("used"),
                number("limit"),
            ) else {
                continue;
            };
            if limit <= 0.0 {
                continue;
            }
            let sample = Sample {
                fetched_at,
                used,
                limit,
                resets_at: resource
                    .get("resetsAt")
                    .and_then(Value::as_str)
                    .and_then(zone::parse),
                window_seconds: window_seconds(resource),
                plan: account.plan.clone(),
            };
            // The app can correct the plan of a reading later.
            Db::store(
                &transaction,
                &account.key,
                name,
                mac,
                &sample,
                OnConflict::Update,
            )?;
        }
    }
    transaction.commit()
}

/// The points used since local midnight, or nothing when the readings don't tell.
pub fn today_delta(
    db: &Db,
    account: &str,
    resource: &str,
    now: i64,
    zone: Tz,
) -> Result<Option<i64>> {
    let midnight = zone::midnight(now, zone);
    Ok(delta(
        &db.samples(account, resource, midnight - BEFORE_MIDNIGHT, now)?,
        midnight,
    ))
}

fn delta(samples: &[Sample], midnight: i64) -> Option<i64> {
    let start = samples
        .iter()
        .rposition(|sample| sample.fetched_at <= midnight)
        .unwrap_or(0);
    let today = samples.get(start..).filter(|today| today.len() > 1)?;
    let mut base = today[0].percent();
    for pair in today.windows(2) {
        if was_reset(&pair[0], &pair[1]) {
            base = 0.0;
        }
    }
    Some((today[today.len() - 1].percent() - base).max(0.0).round() as i64)
}

#[derive(Debug, Serialize)]
pub struct History {
    window_seconds: i64,
    /// Tokens and cost beside the percentages are not there yet.
    usage: &'static str,
    slots: Vec<Slot>,
    windows: Vec<Window>,
}

#[derive(Debug, Serialize)]
struct Slot {
    start: String,
    end: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    percent: Option<f64>,
}

#[derive(Debug, Serialize)]
struct Window {
    #[serde(skip_serializing_if = "Option::is_none")]
    start: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    resets_at: Option<String>,
    read_at: String,
    percent: f64,
    current: bool,
}

pub fn history(db: &Db, account: &str, resource: &str, now: i64, zone: Tz) -> Result<History> {
    let Some(window_seconds) = db.window_seconds(account, resource, now)? else {
        return Ok(History {
            window_seconds: 0,
            usage: "unsupported",
            slots: vec![],
            windows: vec![],
        });
    };
    let bounds = slot_bounds(window_seconds, now, zone);
    let first = bounds[0].0;
    // Far enough back to see where the first window shown started.
    let samples = db.samples(account, resource, first - window_seconds - 86_400, now)?;
    let text = |time| zone::local_text(time, zone);
    let slots = bounds
        .into_iter()
        .map(|(start, end)| {
            let before = &samples[..samples.partition_point(|sample| sample.fetched_at < end)];
            let last = before.last().filter(|sample| sample.fetched_at >= start);
            Slot {
                start: text(start),
                end: text(end),
                percent: last.map(Sample::percent),
            }
        })
        .collect();

    // An idle window's reset time slides, so a split needs use before it.
    let groups: Vec<&[Sample]> = samples
        .chunk_by(|before, after| before.percent() == 0.0 || !was_reset(before, after))
        .collect();
    let mut windows = Vec::new();
    for (index, group) in groups.iter().enumerate() {
        let last = &group[group.len() - 1];
        if last.fetched_at < first {
            continue;
        }
        let scheduled = last
            .resets_at
            .filter(|_| window_seconds > 0)
            .map(|resets_at| resets_at - window_seconds);
        // It started after the last reading of the window before, also when its reset time is unknown.
        let before = index
            .checked_sub(1)
            .and_then(|before| groups[before].last())
            .map(|before| before.fetched_at);
        let start = scheduled.max(before);
        windows.push(Window {
            start: start.map(text),
            resets_at: last.resets_at.map(text),
            read_at: text(last.fetched_at),
            percent: last.percent(),
            current: index == groups.len() - 1
                && last.resets_at.is_none_or(|resets_at| now < resets_at),
        });
    }
    Ok(History {
        window_seconds,
        usage: "unsupported",
        slots,
        windows,
    })
}

/// Half days for a weekly limit, hours for the others, in order and never empty.
fn slot_bounds(window_seconds: i64, now: i64, zone: Tz) -> Vec<(i64, i64)> {
    if window_seconds < LONG_WINDOW {
        let last = zone::hour(now, zone);
        return (0..48)
            .rev()
            .map(|back| last - back * 3600)
            .map(|start| (start, start + 3600))
            .collect();
    }
    let today = zone::date(now, zone);
    let bounds: Vec<i64> = (-27..=1)
        .flat_map(|day| [0, 12].map(|hour| zone::local(today, day, hour, zone)))
        .collect();
    bounds
        .windows(2)
        .map(|pair| (pair[0], pair[1]))
        .filter(|(start, _)| *start <= now)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channel::Incoming;
    use crate::channel::tests::{LIMITS, read};
    use crate::zone::tests::t;

    const WEEK: i64 = 604_800;

    fn sample(time: i64, used: f64, resets_at: Option<i64>, window: i64) -> Sample {
        Sample {
            fetched_at: time,
            used,
            limit: 100.0,
            resets_at,
            window_seconds: Some(window),
            plan: None,
        }
    }

    fn filled(samples: &[Sample]) -> Db {
        let db = Db::in_memory();
        for sample in samples {
            Db::store(
                &db.connection,
                "codex:a",
                "weekly",
                "m",
                sample,
                OnConflict::Update,
            )
            .unwrap();
        }
        db
    }

    #[test]
    fn todays_use() {
        const SEOUL: Tz = Tz::Asia__Seoul;
        let midnight = t("2026-12-21T15:00Z");
        let r1 = Some(midnight + 3 * 86_400);
        let r2 = r1.map(|time| time + WEEK);
        let near = r1.map(|time| time + 2);
        type Reading = (f64, f64, Option<i64>);
        let cases: &[(&[Reading], Option<i64>)] = &[
            (
                &[
                    (-5.0, 10.0, r1),
                    (-1.0, 20.0, r1),
                    (9.0, 25.0, r1),
                    (18.0, 31.0, r1),
                ],
                Some(11),
            ),
            (&[(0.0, 20.0, r1), (12.0, 24.0, r1)], Some(4)),
            (
                &[(8.0, 40.0, r1), (12.0, 43.0, r1), (20.0, 50.0, r1)],
                Some(10),
            ),
            (&[(8.0, 40.0, r1)], None),
            (&[(-3.0, 40.0, r1), (-1.0, 41.0, r1)], None),
            (
                &[
                    (-1.0, 80.0, r1),
                    (6.0, 90.0, r1),
                    (10.0, 100.0, r1),
                    (14.0, 4.0, r2),
                    (20.0, 9.0, r2),
                ],
                Some(9),
            ),
            (
                &[
                    (-1.0, 98.0, r1),
                    (1.0, 99.0, r1),
                    (3.0, 0.0, r2),
                    (19.0, 7.0, r2),
                ],
                Some(7),
            ),
            (
                &[
                    (-1.0, 0.0, r1),
                    (8.0, 7.0, r1),
                    (9.0, 6.0, r1),
                    (10.0, 7.0, r1),
                ],
                Some(7),
            ),
            (
                &[(-1.0, 60.0, None), (8.0, 70.0, None), (16.0, 2.0, None)],
                Some(2),
            ),
            (&[(-1.0, 50.0, r1), (8.0, 53.0, near)], Some(3)),
            (
                &[
                    (8.0, 47.21, r1),
                    (12.0, 62.35, r1),
                    (12.0 + 5.0 / 60.0, 61.74, r1),
                ],
                Some(15),
            ),
            (
                &[(-30.0, 10.0, r1), (9.0, 25.0, r1), (18.0, 31.0, r1)],
                Some(6),
            ),
            (&[(-30.0, 10.0, r1), (9.0, 25.0, r1)], None),
            (&[(-12.0, 10.0, r1), (9.0, 25.0, r1)], Some(15)),
            (&[], None),
        ];
        for (index, (readings, expected)) in cases.iter().enumerate() {
            let samples: Vec<Sample> = readings
                .iter()
                .map(|(hours, used, resets_at)| {
                    sample(
                        midnight + (hours * 3600.0).round() as i64,
                        *used,
                        *resets_at,
                        WEEK,
                    )
                })
                .collect();
            let found = today_delta(
                &filled(&samples),
                "codex:a",
                "weekly",
                midnight + 23 * 3600,
                SEOUL,
            )
            .unwrap();
            assert_eq!(found, *expected, "case {index}");
        }
        let of_200 = [-1, 8].map(|hour| Sample {
            limit: 200.0,
            ..sample(
                midnight + hour * 3600,
                if hour < 0 { 20.0 } else { 40.0 },
                r1,
                WEEK,
            )
        });
        assert_eq!(delta(&of_200, midnight), Some(10));
    }

    /// Readings as (time, percent, reset time or "").
    fn chart(readings: &[(&str, f64, &str)], window: i64, now: &str, zone: Tz) -> History {
        let samples: Vec<Sample> = readings
            .iter()
            .map(|(at, used, resets_at)| {
                sample(
                    t(at),
                    *used,
                    (!resets_at.is_empty()).then(|| t(resets_at)),
                    window,
                )
            })
            .collect();
        history(&filled(&samples), "codex:a", "weekly", t(now), zone).unwrap()
    }

    fn read_slots(history: &History) -> Vec<(&str, f64)> {
        history
            .slots
            .iter()
            .filter_map(|slot| Some((slot.start.as_str(), slot.percent?)))
            .collect()
    }

    /// Start, percent and whether it is the current one.
    fn windows(history: &History) -> Vec<(Option<&str>, f64, bool)> {
        history
            .windows
            .iter()
            .map(|window| (window.start.as_deref(), window.percent, window.current))
            .collect()
    }

    #[test]
    fn a_weekly_limit_shows_half_days() {
        let resets = "2026-12-25T00:00Z";
        let seoul = chart(
            &[
                ("2026-12-20T16:00Z", 10.0, resets),
                ("2026-12-21T02:59Z", 14.0, resets),
                ("2026-12-21T03:00Z", 15.0, resets),
            ],
            WEEK,
            "2026-12-22T01:00Z",
            Tz::Asia__Seoul,
        );
        assert_eq!(seoul.window_seconds, WEEK);
        assert_eq!(seoul.slots.len(), 55);
        assert_eq!(seoul.slots[0].start, "2026-11-25T00:00:00+09:00");
        assert_eq!(seoul.slots[54].percent, None);
        assert_eq!(
            read_slots(&seoul),
            [
                ("2026-12-21T00:00:00+09:00", 14.0),
                ("2026-12-21T12:00:00+09:00", 15.0)
            ]
        );
        assert_eq!(
            windows(&seoul),
            [(Some("2026-12-18T09:00:00+09:00"), 15.0, true)]
        );
        assert_eq!(seoul.windows[0].read_at, "2026-12-21T12:00:00+09:00");
        assert_eq!(
            seoul.windows[0].resets_at.as_deref(),
            Some("2026-12-25T09:00:00+09:00")
        );

        let new_york = chart(
            &[("2026-11-02T00:00Z", 1.0, "")],
            WEEK,
            "2026-11-02T17:00Z",
            Tz::America__New_York,
        );
        assert_eq!(new_york.slots.len(), 56);
        assert_eq!(new_york.slots[0].start, "2026-10-06T00:00:00-04:00");
        assert!(new_york.slots.iter().any(|slot| {
            slot.start == "2026-11-01T00:00:00-04:00" && slot.end == "2026-11-01T12:00:00-05:00"
        }));
    }

    #[test]
    fn a_short_limit_shows_hours() {
        let utc = chart(
            &[
                ("2026-12-22T08:10Z", 30.0, "2026-12-22T09:00Z"),
                ("2026-12-22T09:20Z", 5.0, "2026-12-22T14:00Z"),
            ],
            18_000,
            "2026-12-22T09:30Z",
            Tz::UTC,
        );
        assert_eq!(utc.slots.len(), 48);
        assert_eq!(
            read_slots(&utc),
            [
                ("2026-12-22T08:00:00+00:00", 30.0),
                ("2026-12-22T09:00:00+00:00", 5.0)
            ]
        );
        assert_eq!(
            windows(&utc),
            [
                (Some("2026-12-22T04:00:00+00:00"), 30.0, false),
                (Some("2026-12-22T09:00:00+00:00"), 5.0, true)
            ]
        );

        let new_york = chart(
            &[("2026-11-01T06:00Z", 1.0, "")],
            18_000,
            "2026-11-01T06:30Z",
            Tz::America__New_York,
        );
        assert_eq!(new_york.slots[0].start, "2026-10-30T03:00:00-04:00");
        assert_eq!(new_york.slots[46].start, "2026-11-01T01:00:00-04:00");
        assert_eq!(new_york.slots[47].start, "2026-11-01T01:00:00-05:00");

        let kolkata = chart(
            &[("2026-12-22T09:00Z", 1.0, "")],
            18_000,
            "2026-12-22T09:50Z",
            Tz::Asia__Kolkata,
        );
        assert_eq!(kolkata.slots[47].start, "2026-12-22T15:00:00+05:30");
    }

    #[test]
    fn windows_split_where_the_limit_started_over() {
        let at = |readings: &[(&str, f64, &str)]| {
            let day = |time: &str| {
                if time.is_empty() {
                    String::new()
                } else {
                    format!("2026-12-22T{time}Z")
                }
            };
            let readings: Vec<(String, f64, String)> = readings
                .iter()
                .map(|(at, used, resets)| (day(at), *used, day(resets)))
                .collect();
            let readings: Vec<(&str, f64, &str)> = readings
                .iter()
                .map(|(at, used, resets)| (at.as_str(), *used, resets.as_str()))
                .collect();
            chart(&readings, 18_000, "2026-12-22T08:00Z", Tz::UTC)
        };
        let starts = |history: &History| -> Vec<(Option<String>, f64)> {
            windows(history)
                .into_iter()
                .map(|(start, percent, _)| (start.map(|text| text[11..16].into()), percent))
                .collect()
        };
        let some = |text: &str| Some(text.to_string());
        let idle = at(&[
            ("05:00", 0.0, "10:00"),
            ("06:00", 0.0, "11:00"),
            ("07:00", 3.0, "11:30"),
        ]);
        assert_eq!(starts(&idle), [(some("06:30"), 3.0)]);
        let reset = at(&[("05:00", 90.0, "08:00"), ("06:10", 2.0, "11:00")]);
        assert_eq!(
            starts(&reset),
            [(some("03:00"), 90.0), (some("06:00"), 2.0)]
        );
        let early = at(&[("05:00", 90.0, "05:01"), ("05:10", 2.0, "09:58")]);
        assert_eq!(
            starts(&early),
            [(some("00:01"), 90.0), (some("05:00"), 2.0)]
        );
        let unknown = at(&[("05:00", 60.0, ""), ("06:00", 4.0, "")]);
        assert_eq!(starts(&unknown), [(None, 60.0), (some("05:00"), 4.0)]);
        let unscheduled = at(&[
            ("05:00", 90.0, "08:00"),
            ("05:10", 1.0, "08:00"),
            ("06:00", 9.0, "08:00"),
        ]);
        assert_eq!(
            starts(&unscheduled),
            [(some("03:00"), 90.0), (some("05:00"), 9.0)]
        );
        let corrected = at(&[
            ("05:00", 62.35, "08:00"),
            ("05:10", 55.0, "08:00"),
            ("06:20", 3.0, "11:00"),
            ("06:30", 1.0, "11:00"),
        ]);
        assert_eq!(
            starts(&corrected),
            [(some("03:00"), 55.0), (some("06:00"), 1.0)]
        );
        assert!(
            windows(&unknown)[1].2,
            "without a reset time the last one is current"
        );
    }

    #[test]
    fn a_change_of_plan_is_no_reset() {
        let on = |plan: &str, used| Sample {
            plan: Some(plan.into()),
            ..sample(0, used, Some(WEEK), WEEK)
        };
        assert!(was_reset(&on("Pro", 50.0), &on("Pro", 10.0)));
        assert!(!was_reset(&on("Pro", 50.0), &on("Max 5x", 10.0)));
    }

    #[test]
    fn a_limit_without_readings_has_no_history() {
        let empty = history(
            &Db::in_memory(),
            "codex:a",
            "weekly",
            t("2026-12-22T01:00Z"),
            Tz::UTC,
        )
        .unwrap();
        assert_eq!(
            serde_json::to_value(empty).unwrap(),
            serde_json::json!({"window_seconds":0,"usage":"unsupported","slots":[],"windows":[]})
        );
        let later = chart(
            &[("2026-12-23T00:00Z", 1.0, "")],
            WEEK,
            "2026-12-22T01:00Z",
            Tz::UTC,
        );
        assert!(later.slots.is_empty(), "readings after now are ignored");
    }

    #[test]
    fn readings_of_a_message_are_stored() {
        let Incoming::Limits { mut accounts } = read(LIMITS) else {
            panic!()
        };
        let mut db = Db::in_memory();
        let stored = |db: &Db, resource| {
            db.samples("claude:0123456789abcdef", resource, 0, i64::MAX)
                .unwrap()
        };
        record(&mut db, "m", &accounts).unwrap();
        assert_eq!(
            stored(&db, "weekly"),
            [Sample {
                fetched_at: 1798340400,
                used: 31.0,
                limit: 100.0,
                resets_at: Some(t("2026-12-30T00:00Z")),
                window_seconds: Some(WEEK),
                plan: Some("Max".into())
            }]
        );
        let series: i64 = db
            .connection
            .query_row("SELECT count(*) FROM series", [], |row| row.get(0))
            .unwrap();
        assert_eq!(series, 2, "a balance is not stored");

        accounts[0].plan = Some("Ultra".into());
        record(&mut db, "m", &accounts).unwrap();
        assert_eq!(stored(&db, "weekly").len(), 1);
        assert_eq!(stored(&db, "weekly")[0].plan.as_deref(), Some("Ultra"));
    }

    #[test]
    fn odd_resources_are_skipped() {
        let message = r#"{"type":"limits","accounts":[{"key":"claude:a","provider":"claude","provider_name":"Claude","name":"A","fetched_at":1798340400,
            "resources":{
              "a":{"kind":"consumption","used":1},
              "b":{"kind":"consumption","used":1,"limit":0},
              "c":{"kind":"consumption","used":"1","limit":100},
              "d":"text",
              "e":{"kind":"consumption","used":1,"limit":50,"resetsAt":"soon","windowSeconds":-1},
              "f":{"kind":"balance","used":1,"limit":100}}}]}"#;
        let Incoming::Limits { accounts } = read(message) else {
            panic!()
        };
        let mut db = Db::in_memory();
        record(&mut db, "m", &accounts).unwrap();
        for name in ["a", "b", "c", "d", "f"] {
            assert!(
                db.samples("claude:a", name, 0, i64::MAX)
                    .unwrap()
                    .is_empty(),
                "{name}"
            );
        }
        let kept = &db.samples("claude:a", "e", 0, i64::MAX).unwrap()[0];
        assert_eq!(
            (kept.percent(), kept.resets_at, kept.window_seconds),
            (2.0, None, None)
        );
    }
}
