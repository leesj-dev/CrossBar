//! What 1% of a limit costs now, compared with what it usually costs. Ported from agentsview's
//! `internal/planlimits/burnrate.go` and `multipliers.go`.
use crate::channel::Costs;
use crate::db::{Db, Sample};
use crate::limits::was_reset;
use crate::zone;
use chrono::NaiveDate;
use chrono_tz::Tz;
use rusqlite::Result;
use serde::Serialize;
use std::collections::{BTreeMap, HashMap, HashSet};

/// How many local days the typical cost looks back, today included.
const DAYS: i64 = 30;
const CHART: i64 = 72 * 3600;
const HOUR: i64 = 3600;
/// The time between two points of the curve.
const STEP: i64 = 600;
/// The standard deviation of the weights that smooth the curve. It evens out whole percents and the minutes
/// between a message and the reading that shows it.
const SMOOTHING: i64 = 3600;
/// The same when a weekly limit is among the readings: one of its points can be hours of use.
const COARSE: i64 = 21_600;
/// The fewest points that make a day's rate. Below it, rounding moves the rate by more than a tenth.
const MIN_DAY: f64 = 10.0;
/// The fewest weighted points behind a point of the curve.
const MIN_CURVE: f64 = 5.0;
const MIN_DAYS: usize = 3;
/// The share of the points that recorded cost has to explain. Low, so that a real cut of a limit still shows.
const EXPLAINED: f64 = 0.2;
/// The longest time between two readings that still counts as continuous. In a longer one a window can fill
/// and start over unseen.
const GAP: i64 = 2700;

const PROVIDERS: [&str; 3] = ["claude", "codex", "antigravity"];

/// A period in which a provider announced that use counts less.
struct Promotion {
    provider: &'static str,
    start: i64,
    end: i64,
    /// How many times as far the limits go.
    factor: u32,
}

const PROMOTIONS: &[Promotion] = &[
    // https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion
    // 2026-12-21T19:00:00Z to 2027-01-04T00:00:00Z.
    Promotion {
        provider: "claude",
        start: 1_797_879_600,
        end: 1_799_020_800,
        factor: 2,
    },
];

fn promotion_at(promotions: &[&Promotion], time: i64) -> Option<usize> {
    promotions
        .iter()
        .position(|promotion| (promotion.start..promotion.end).contains(&time))
}

/// A plan's session and weekly limit as multiples of the provider's smallest plan. 0 means it has no such limit.
fn multiples(provider: &str, plan: &str) -> Option<(f64, f64)> {
    Some(match (provider, plan) {
        ("claude", "Pro") => (1.0, 1.0),
        ("claude", "Max" | "Max 5x") => (5.0, 5.0),
        ("claude", "Max 20x" | "Ultra") => (0.0, 10.0),
        ("claude", "Team") => (1.25, 1.0),
        ("claude", "Team 5x") => (6.25, 5.0),
        ("codex", "Plus" | "Team" | "Standard") => (1.0, 1.0),
        ("codex", "Premium" | "Business Premium" | "Pro 100") => (0.0, 10.0),
        ("codex", "Pro 200") => (0.0, 20.0),
        ("codex", "Pro 500") => (0.0, 50.0),
        _ => return None,
    })
}

/// One account's readings while on one plan.
#[derive(Default)]
struct Split {
    session: Vec<Sample>,
    weekly: Vec<Sample>,
}

/// Readings of one limit, and what one of its points counts when a provider's accounts are added up.
struct Group<'a> {
    samples: &'a [Sample],
    weight: f64,
}

#[derive(Debug, Serialize)]
pub struct Rate {
    provider_kind: &'static str,
    from: String,
    to: String,
    points: Vec<Point>,
    promotions: Vec<Shown>,
}

#[derive(Debug, Serialize)]
struct Point {
    time: String,
    percent: f64,
}

#[derive(Debug, Serialize)]
struct Shown {
    start: String,
    end: String,
    factor: u32,
}

/// The rate of every provider that has enough readings and cost to tell. `plans` are the accounts' current ones.
pub fn rates(
    db: &Db,
    costs: &Costs,
    plans: &HashMap<&str, &str>,
    now: i64,
    zone: Tz,
) -> Result<Vec<Rate>> {
    let since = zone::local(zone::date(now, zone), 1 - DAYS, 0, zone);
    let to = zone::hour(now, zone) + HOUR;
    let from = to - CHART;
    let text = |time| zone::local_text(time, zone);
    let mut rates = Vec::new();
    for provider in PROVIDERS {
        let Some(costs) = costs.get(provider).filter(|costs| !costs.is_empty()) else {
            continue;
        };
        let splits = splits(db, provider, plans, since, now)?;
        let Some((groups, coarse)) = groups(provider, &splits) else {
            continue;
        };
        let promotions: Vec<&Promotion> = PROMOTIONS
            .iter()
            .filter(|promotion| promotion.provider == provider)
            .collect();
        let hours = points(&groups, HOUR, |time| zone::hour(time, zone));
        let mut hourly: HashMap<i64, f64> = HashMap::new();
        for (time, dollars) in costs {
            *hourly.entry(zone::hour(*time, zone)).or_default() += dollars;
        }
        let Some(typical) = typical_cost(&hours, &hourly, &promotions, zone) else {
            continue;
        };

        let steps: HashMap<i64, f64> = costs.iter().copied().collect();
        let mut bins: Vec<Bin> = points(&groups, STEP, step)
            .range(step(from)..)
            .map(|(start, points)| Bin {
                start: *start,
                points: *points,
                dollars: steps.get(start).copied().unwrap_or(0.0),
                recorded: false,
            })
            .collect();
        let (near, smoothing) = if coarse {
            (COARSE, COARSE)
        } else {
            (STEP, SMOOTHING)
        };
        mark_recorded(&mut bins, typical, near);
        // Cost can still arrive for the latest use and would make its rate look low.
        bins.truncate(bins.iter().rposition(|bin| bin.dollars > 0.0).unwrap_or(0));
        let curve = curve(&bins, &promotions, typical, smoothing);
        if curve.is_empty() {
            continue;
        }
        rates.push(Rate {
            provider_kind: provider,
            from: text(from),
            to: text(to),
            points: curve
                .into_iter()
                .map(|(time, percent)| Point {
                    time: text(time),
                    percent,
                })
                .collect(),
            promotions: promotions
                .iter()
                .filter(|promotion| promotion.start < to && promotion.end > from)
                .map(|promotion| Shown {
                    start: text(promotion.start),
                    end: text(promotion.end),
                    factor: promotion.factor,
                })
                .collect(),
        });
    }
    Ok(rates)
}

fn step(time: i64) -> i64 {
    time.div_euclid(STEP) * STEP
}

/// A provider's readings by account and plan, with the plan's name.
fn splits(
    db: &Db,
    provider: &str,
    plans: &HashMap<&str, &str>,
    since: i64,
    now: i64,
) -> Result<Vec<(String, Split)>> {
    let mut splits: BTreeMap<(String, String), Split> = BTreeMap::new();
    for resource in ["session", "weekly"] {
        for account in db.accounts(resource)? {
            if account.split(':').next() != Some(provider) {
                continue;
            }
            for sample in db.samples(&account, resource, since, now)? {
                let plan = match sample.plan.as_deref() {
                    Some(plan) if !plan.is_empty() => plan,
                    _ => plans.get(account.as_str()).copied().unwrap_or(""),
                };
                let split = splits.entry((account.clone(), plan.into())).or_default();
                if resource == "session" {
                    &mut split.session
                } else {
                    &mut split.weekly
                }
                .push(sample);
            }
        }
    }
    Ok(splits
        .into_iter()
        .map(|((_, plan), split)| (plan, split))
        .collect())
}

/// The readings that can be added up, and whether a weekly limit is among them. The unit is one percent of the
/// smallest plan's session limit. An account without that limit is measured on its weekly one, converted with
/// how many session points one weekly point was on the other accounts. Nothing when they can't be added up.
fn groups<'a>(provider: &str, splits: &'a [(String, Split)]) -> Option<(Vec<Group<'a>>, bool)> {
    let same = splits.iter().all(|(plan, _)| *plan == splits[0].0);
    let mut groups = Vec::new();
    let mut weekly_only = Vec::new();
    let (mut session_points, mut weekly_points) = (0.0, 0.0);
    for (plan, split) in splits {
        // Accounts on one plan need no multiples.
        let (session, weekly) = multiples(provider, plan).or(same.then_some((1.0, 1.0)))?;
        if session > 0.0 && !split.session.is_empty() {
            groups.push(Group {
                samples: &split.session,
                weight: session,
            });
            if weekly > 0.0 && !split.weekly.is_empty() {
                session_points += session * points_moved(&split.session);
                weekly_points += weekly * points_moved(&split.weekly);
            }
        } else if !split.weekly.is_empty() {
            weekly_only.push((split, weekly));
        }
    }
    let coarse = !weekly_only.is_empty();
    if coarse {
        let per_weekly = if groups.is_empty() {
            1.0
        } else if weekly_points < MIN_DAY {
            return None;
        } else {
            session_points / weekly_points
        };
        for (split, weekly) in weekly_only {
            if weekly == 0.0 {
                return None;
            }
            groups.push(Group {
                samples: &split.weekly,
                weight: weekly * per_weekly,
            });
        }
    }
    (!groups.is_empty()).then_some((groups, coarse))
}

/// The points used between two readings in a row.
fn moved(before: &Sample, after: &Sample) -> f64 {
    if was_reset(before, after) {
        after.percent()
    } else {
        (after.percent() - before.percent()).max(0.0)
    }
}

fn points_moved(samples: &[Sample]) -> f64 {
    samples
        .windows(2)
        .filter(|pair| pair[1].fetched_at - pair[0].fetched_at <= GAP)
        .map(|pair| moved(&pair[0], &pair[1]))
        .sum()
}

/// The points used in each bin of time, by the bin's start. Points between two readings are spread evenly.
/// Bins that readings start or pause in show only part of the use and are left out.
fn points(groups: &[Group], length: i64, bin: impl Fn(i64) -> i64) -> BTreeMap<i64, f64> {
    let mut bins: BTreeMap<i64, f64> = BTreeMap::new();
    let mut partial = HashSet::new();
    for group in groups {
        let mut leave_out = |time| {
            if bin(time) != time {
                partial.insert(bin(time));
            }
        };
        if let Some(first) = group.samples.first() {
            leave_out(first.fetched_at);
        }
        for pair in group.samples.windows(2) {
            let (before, after) = (pair[0].fetched_at, pair[1].fetched_at);
            if after - before > GAP {
                leave_out(before);
                leave_out(after);
                continue;
            }
            let per_second = group.weight * moved(&pair[0], &pair[1]) / (after - before) as f64;
            let mut from = before;
            while from < after {
                let start = bin(from);
                let to = (start + length).min(after);
                *bins.entry(start).or_default() += per_second * (to - from) as f64;
                from = to;
            }
        }
    }
    bins.retain(|start, _| !partial.contains(start));
    bins
}

/// Added-up use. Points that recorded cost doesn't explain were used somewhere CrossBar doesn't see.
#[derive(Default)]
struct Tally {
    dollars: f64,
    points: f64,
    unrecorded: f64,
}

impl Tally {
    fn add(&mut self, points: f64, dollars: f64, recorded: bool) {
        if recorded {
            self.points += points;
            self.dollars += dollars;
        } else {
            self.unrecorded += points;
        }
    }

    /// Dollars per point. None when most points are unrecorded, since the others are likely mixed too.
    fn rate(&self, at_least: f64) -> Option<f64> {
        (self.points >= at_least && self.points >= self.unrecorded)
            .then(|| self.dollars / self.points)
    }
}

/// The median of the daily rates outside promotions.
fn typical_cost(
    hours: &BTreeMap<i64, f64>,
    costs: &HashMap<i64, f64>,
    promotions: &[&Promotion],
    zone: Tz,
) -> Option<f64> {
    let mut days: BTreeMap<NaiveDate, Tally> = BTreeMap::new();
    for (hour, points) in hours {
        if promotion_at(promotions, *hour).is_none() {
            let dollars = costs.get(hour).copied().unwrap_or(0.0);
            days.entry(zone::date(*hour, zone))
                .or_default()
                .add(*points, dollars, dollars > 0.0);
        }
    }
    let mut rates: Vec<f64> = days.values().filter_map(|day| day.rate(MIN_DAY)).collect();
    if rates.len() < MIN_DAYS {
        return None;
    }
    rates.sort_by(f64::total_cmp);
    Some((rates[(rates.len() - 1) / 2] + rates[rates.len() / 2]) / 2.0)
}

/// The use of one step.
#[derive(Clone, Debug)]
struct Bin {
    start: i64,
    points: f64,
    dollars: f64,
    /// Whether cost around it explains its points.
    recorded: bool,
}

/// The bins at most `reach` away from `at`. `bins` is in order.
fn around(bins: &[Bin], at: i64, reach: i64) -> &[Bin] {
    let first = bins.partition_point(|bin| bin.start < at - reach);
    let end = bins.partition_point(|bin| bin.start <= at + reach);
    &bins[first..end]
}

/// A reading can come just after the message it reflects, so the bins nearby count too.
fn mark_recorded(bins: &mut [Bin], typical: f64, near: i64) {
    let recorded: Vec<bool> = bins
        .iter()
        .map(|bin| {
            let nearby = around(bins, bin.start, near);
            let points: f64 = nearby.iter().map(|bin| bin.points).sum();
            let dollars: f64 = nearby.iter().map(|bin| bin.dollars).sum();
            dollars > 0.0 && dollars / typical >= EXPLAINED * points
        })
        .collect();
    for (bin, recorded) in bins.iter_mut().zip(recorded) {
        bin.recorded = recorded;
    }
}

/// The time and percentage around each bin that has recorded use nearby. Points and cost are added up before
/// they are divided, the nearer the heavier, and never across the edge of a promotion.
fn curve(bins: &[Bin], promotions: &[&Promotion], typical: f64, smoothing: i64) -> Vec<(i64, f64)> {
    let mut curve = Vec::new();
    for at in bins {
        let promotion = promotion_at(promotions, at.start);
        let mut tally = Tally::default();
        let mut used = false;
        for bin in around(bins, at.start, 3 * smoothing) {
            if promotion_at(promotions, bin.start) != promotion {
                continue;
            }
            let away = (bin.start - at.start).abs();
            let sigmas = away as f64 / smoothing as f64;
            let weight = (-sigmas * sigmas / 2.0).exp();
            tally.add(weight * bin.points, weight * bin.dollars, bin.recorded);
            used |= bin.recorded && bin.points > 0.0 && away <= smoothing;
        }
        if let Some(rate) = tally.rate(MIN_CURVE).filter(|_| used) {
            curve.push((at.start + STEP / 2, rate / typical * 100.0));
        }
    }
    curve
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::OnConflict;
    use crate::zone::tests::t;

    fn sample(time: i64, used: f64, resets_at: i64) -> Sample {
        Sample {
            fetched_at: time,
            used,
            limit: 100.0,
            resets_at: Some(resets_at),
            window_seconds: None,
            plan: None,
        }
    }

    /// A time on 2026-12-22, UTC.
    fn at(clock: &str) -> i64 {
        t(&format!("2026-12-22T{clock}Z"))
    }

    fn close(found: f64, expected: f64) {
        assert!((found - expected).abs() < 1e-6, "{found} is not {expected}");
    }

    /// An account's weight and its readings, each (clock, percent, reset hour).
    type Weighted<'a> = (f64, &'a [(&'a str, f64, &'a str)]);

    fn hourly(accounts: &[Weighted]) -> Vec<(i64, f64)> {
        let samples: Vec<Vec<Sample>> = accounts
            .iter()
            .map(|(_, readings)| {
                readings
                    .iter()
                    .map(|(clock, used, resets)| sample(at(clock), *used, at(resets)))
                    .collect()
            })
            .collect();
        let groups: Vec<Group> = samples
            .iter()
            .zip(accounts)
            .map(|(samples, (weight, _))| Group {
                samples,
                weight: *weight,
            })
            .collect();
        points(&groups, HOUR, |time| zone::hour(time, Tz::UTC))
            .into_iter()
            .collect()
    }

    #[test]
    fn points_per_hour() {
        const R: &str = "14:00";
        let expect = |accounts: &[Weighted], hour: &str, points: f64| {
            let found = hourly(accounts);
            assert_eq!(found.len(), 1, "{found:?}");
            assert_eq!(found[0].0, at(hour));
            assert!((found[0].1 - points).abs() < 1e-9, "{found:?}");
        };
        let a = [
            ("09:50", 10.0, R),
            ("10:10", 14.0, R),
            ("10:30", 20.0, R),
            ("10:50", 20.0, R),
            ("11:00", 20.0, R),
        ];
        let b = [
            ("09:50", 50.0, R),
            ("10:10", 53.0, R),
            ("10:35", 53.0, R),
            ("11:00", 53.0, R),
        ];
        expect(&[(1.0, &a), (1.0, &b)], "10:00", 9.5);
        let a = [("10:00", 10.0, R), ("10:30", 12.0, R), ("11:00", 12.0, R)];
        let b = [("10:00", 20.0, R), ("10:30", 23.0, R), ("11:00", 23.0, R)];
        expect(&[(1.0, &a), (5.0, &b)], "10:00", 17.0);
        expect(
            &[(
                1.0,
                &[("10:00", 10.0, R), ("10:30", 10.0, R), ("11:00", 17.0, R)],
            )],
            "10:00",
            7.0,
        );
        let reset = [
            ("13:50", 90.0, R),
            ("14:10", 4.0, "19:00"),
            ("14:35", 8.0, "19:00"),
            ("15:00", 8.0, "19:00"),
        ];
        expect(&[(1.0, &reset)], "14:00", 6.0);
        expect(
            &[(
                1.0,
                &[("10:00", 30.0, R), ("10:30", 29.0, R), ("11:00", 29.0, R)],
            )],
            "10:00",
            0.0,
        );
        let gap = [
            ("08:50", 1.0, R),
            ("09:10", 2.0, R),
            ("11:10", 60.0, R),
            ("11:40", 61.0, R),
            ("12:10", 64.0, R),
            ("12:35", 65.0, R),
            ("13:00", 65.0, R),
        ];
        expect(&[(1.0, &gap)], "12:00", 2.0);
    }

    #[test]
    fn weights() {
        let ramp = |step: f64| -> Vec<Sample> {
            (0..13)
                .map(|index| {
                    sample(
                        at("09:00") + index * 600,
                        index as f64 * step,
                        t("2026-12-30T00:00Z"),
                    )
                })
                .collect()
        };
        let both = |plan: &str| {
            (
                plan.to_string(),
                Split {
                    session: ramp(8.0),
                    weekly: ramp(1.0),
                },
            )
        };
        let weekly = |plan: &str| {
            (
                plan.to_string(),
                Split {
                    session: vec![],
                    weekly: ramp(1.0),
                },
            )
        };
        let check =
            |provider: &str, splits: &[(String, Split)], expected: Option<(&[f64], bool)>| {
                let found = groups(provider, splits).map(|(groups, coarse)| {
                    (
                        groups.iter().map(|group| group.weight).collect::<Vec<_>>(),
                        coarse,
                    )
                });
                assert_eq!(
                    found,
                    expected.map(|(weights, coarse)| (weights.to_vec(), coarse))
                );
            };
        check(
            "claude",
            &[both("Enterprise"), both("Enterprise")],
            Some((&[1.0, 1.0], false)),
        );
        check(
            "claude",
            &[both("Pro"), both("Max"), both("Team"), both("Team 5x")],
            Some((&[1.0, 5.0, 1.25, 6.25], false)),
        );
        check(
            "codex",
            &[both("Plus"), both("Team"), both("Standard")],
            Some((&[1.0, 1.0, 1.0], false)),
        );
        check(
            "claude",
            &[both("Pro"), weekly("Ultra")],
            Some((&[1.0, 80.0], true)),
        );
        check(
            "codex",
            &[weekly("Pro 100"), weekly("Pro 500")],
            Some((&[10.0, 50.0], true)),
        );
        check("codex", &[weekly("New Plan")], Some((&[1.0], true)));
        check("codex", &[both("Plus"), both("Enterprise")], None);
        check("codex", &[], None);
        let little = (
            "Pro".to_string(),
            Split {
                session: ramp(8.0),
                weekly: ramp(0.5),
            },
        );
        check("claude", &[little, weekly("Ultra")], None);
    }

    fn holiday() -> Promotion {
        Promotion {
            provider: "claude",
            start: at("19:00"),
            end: t("2026-12-30T00:00Z"),
            factor: 2,
        }
    }

    #[test]
    fn the_typical_cost_is_the_median_day() {
        let mut hours = BTreeMap::new();
        let mut costs = HashMap::new();
        let mut add = |entries: &[(&str, f64, Option<f64>)]| {
            for (hour, points, dollars) in entries {
                let hour = t(&format!("2026-12-{hour}:00Z"));
                hours.insert(hour, *points);
                if let Some(dollars) = dollars {
                    costs.insert(hour, *dollars);
                }
            }
            typical_cost(&hours, &costs, &[&holiday()], Tz::Asia__Seoul)
        };
        let two_days = add(&[
            ("17T09", 9.0, Some(90.0)),
            ("18T09", 20.0, Some(8.0)),
            ("18T10", 0.0, Some(2.0)),
            ("18T11", 15.0, None),
            ("19T09", 12.0, Some(1.0)),
            ("19T10", 40.0, None),
            ("20T14", 10.0, Some(6.0)),
        ]);
        assert_eq!(two_days, None);
        let more = add(&[
            ("20T15", 10.0, Some(9.0)),
            ("22T18", 10.0, Some(7.0)),
            ("22T19", 50.0, Some(100.0)),
            ("24T09", 50.0, Some(100.0)),
        ]);
        close(more.unwrap(), 0.65);
    }

    /// Runs of bins from a time on, each (count, points, dollars).
    fn bins(from: &str, runs: &[(usize, f64, f64)]) -> Vec<Bin> {
        runs.iter()
            .flat_map(|(count, points, dollars)| std::iter::repeat_n((*points, *dollars), *count))
            .enumerate()
            .map(|(index, (points, dollars))| Bin {
                start: at(from) + index as i64 * STEP,
                points,
                dollars,
                recorded: true,
            })
            .collect()
    }

    #[test]
    fn curves() {
        let draw = |bins: &[Bin]| curve(bins, &[&holiday()], 0.4, SMOOTHING);

        let steady = draw(&bins("09:00", &[(6, 2.0, 0.8), (6, 8.0, 3.2)]));
        assert_eq!((steady.len(), steady[0].0), (12, at("09:05")));
        steady.iter().for_each(|point| close(point.1, 100.0));

        let slope = draw(&bins("07:00", &[(24, 4.0, 1.6), (24, 4.0, 3.2)]));
        assert_eq!(slope.len(), 48);
        assert!((slope[0].1 - 100.0).abs() < 1.0 && (slope[47].1 - 200.0).abs() < 1.0);
        assert!(slope.windows(2).all(|pair| pair[1].1 >= pair[0].1 - 1e-9));
        close(slope[23].1, 146.668743);
        close(slope[24].1, 153.331257);

        let promotion = draw(&bins("18:00", &[(6, 4.0, 1.6), (6, 4.0, 3.2)]));
        assert_eq!(promotion.len(), 12);
        for (index, point) in promotion.iter().enumerate() {
            close(point.1, if index < 6 { 100.0 } else { 200.0 });
        }

        let ends = draw(&bins("09:00", &[(6, 10.0, 4.0), (12, 0.0, 0.0)]));
        assert_eq!((ends.len(), ends[11].0), (12, at("10:55")));

        assert!(draw(&bins("09:00", &[(6, 0.5, 0.2)])).is_empty());

        let mut elsewhere = bins("09:00", &[(14, 4.0, 0.01), (24, 4.0, 1.6)]);
        mark_recorded(&mut elsewhere, 0.4, STEP);
        assert!(
            !elsewhere[12].recorded && elsewhere[13].recorded,
            "its message may be in the next bin"
        );
        let elsewhere = draw(&elsewhere);
        assert_eq!((elsewhere.len(), elsewhere[0].0), (25, at("11:15")));
        close(elsewhere[0].1, 87.585381);
        assert!((elsewhere[24].1 - 100.0).abs() < 1.0);

        let mut quarter = bins("09:00", &[(12, 4.0, 0.4)]);
        mark_recorded(&mut quarter, 0.4, STEP);
        let quarter = draw(&quarter);
        assert_eq!(quarter.len(), 12);
        quarter.iter().for_each(|point| close(point.1, 25.0));
    }

    /// Two accounts with the same readings each day from the 18th on, and that day's cost.
    fn end_to_end(
        plans: [Option<&str>; 2],
        current: &HashMap<&str, &str>,
        dollars: &[f64],
    ) -> Vec<Rate> {
        let db = Db::in_memory();
        let mut costs = Vec::new();
        for (index, dollars) in dollars.iter().enumerate() {
            let time = |clock: &str| t(&format!("2026-12-{}T{clock}Z", 18 + index));
            for (account, plan) in ["claude:a", "claude:b"].iter().zip(plans) {
                for (clock, used) in [
                    ("09:50", 0.0),
                    ("10:10", 4.0),
                    ("10:35", 10.0),
                    ("11:00", 10.0),
                ] {
                    let reading = Sample {
                        plan: plan.map(Into::into),
                        ..sample(time(clock), used, time("15:00"))
                    };
                    Db::store(
                        &db.connection,
                        account,
                        "session",
                        "m",
                        &reading,
                        OnConflict::Update,
                    )
                    .unwrap();
                }
            }
            costs.push((time("10:20"), *dollars));
            costs.push((time("10:50"), 0.0001));
        }
        let costs = Costs::from([("claude".into(), costs.clone()), ("codex".into(), costs)]);
        rates(&db, &costs, current, at("12:00"), Tz::UTC).unwrap()
    }

    #[test]
    fn a_providers_accounts_are_added_up() {
        const DOLLARS: [f64; 5] = [8.0, 10.0, 6.0, 7.0, 16.0];
        let none = HashMap::new();
        let current = HashMap::from([("claude:a", "Pro"), ("claude:b", "Max")]);
        for (plans, current) in [
            ([Some("Pro"), Some("Pro")], &none),
            ([Some("Pro"), Some("Max")], &none),
            ([None, None], &current),
        ] {
            let rates = end_to_end(plans, current, &DOLLARS);
            assert_eq!(rates.len(), 1, "codex has cost but no readings");
            let rate = &rates[0];
            assert_eq!(rate.provider_kind, "claude");
            assert_eq!(rate.from, "2026-12-19T13:00:00+00:00");
            assert_eq!(rate.to, "2026-12-22T13:00:00+00:00");
            assert_eq!(rate.promotions.len(), 1);
            assert_eq!(rate.promotions[0].start, "2026-12-21T19:00:00+00:00");
            assert_eq!(rate.promotions[0].end, "2027-01-04T00:00:00+00:00");
            assert_eq!(rate.promotions[0].factor, 2);
            let expected: [(&str, &[f64]); 3] = [
                (
                    "20",
                    &[
                        105.585704, 106.283828, 106.941291, 107.556925, 108.129626, 108.658353,
                        109.142140,
                    ],
                ),
                (
                    "21",
                    &[
                        123.183120, 123.997579, 124.764598, 125.482816, 126.150942, 126.767764,
                        127.332153,
                    ],
                ),
                (
                    "22",
                    &[
                        281.558653, 283.420013, 285.172917, 286.814249, 288.341059, 289.750573,
                    ],
                ),
            ];
            let mut points = rate.points.iter();
            for (day, percents) in expected {
                let first = t(&format!("2026-12-{day}T09:55Z"));
                for (index, percent) in percents.iter().enumerate() {
                    let point = points.next().unwrap();
                    assert_eq!(
                        point.time,
                        zone::local_text(first + index as i64 * STEP, Tz::UTC)
                    );
                    close(point.percent, *percent);
                }
            }
            assert!(points.next().is_none());
        }
    }

    #[test]
    fn a_provider_is_left_out_without_enough_to_tell() {
        let none = HashMap::new();
        assert!(end_to_end([Some("Pro"), Some("Pro")], &none, &[8.0, 10.0]).is_empty());
        let unknown = [Some("Pro"), Some("Enterprise")];
        assert!(end_to_end(unknown, &none, &[8.0, 10.0, 6.0, 7.0, 16.0]).is_empty());
        assert!(
            rates(&Db::in_memory(), &Costs::new(), &none, at("12:00"), Tz::UTC)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn the_holiday_promotion() {
        assert_eq!(PROMOTIONS[0].start, t("2026-12-21T19:00Z"));
        assert_eq!(PROMOTIONS[0].end, t("2027-01-04T00:00Z"));
    }
}
