//! What every Mac used, day by day. The apps add it up; here it is only kept and passed on.
use crate::db::Db;
use crate::pair;
use rusqlite::{Connection, OptionalExtension, Result, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A message to the app may have 1 MiB. Its last day goes a little over this.
const LONGEST_NEWS: usize = 700 * 1024;

/// Days since 1970 in UTC, each with what was used on it.
#[derive(Debug, Deserialize)]
pub struct Usage {
    /// Only the days that changed.
    days: Vec<(i64, Vec<Value>)>,
    /// All days there are. The others are gone.
    all_days: Vec<i64>,
}

/// What one Mac doesn't know yet about the others.
#[derive(Debug, Serialize)]
pub struct News {
    pub revision: String,
    /// Whether this starts from nothing.
    is_all: bool,
    pub is_last: bool,
    days: Vec<Day>,
}

#[derive(Debug, Serialize)]
struct Day {
    mac: String,
    day: i64,
    /// Nothing when the day is gone.
    parts: Vec<Value>,
}

impl Db {
    pub fn store_usage(&mut self, mac: &str, usage: &Usage) -> Result<()> {
        let transaction = self.connection.transaction()?;
        for (day, parts) in &usage.days {
            let parts = serde_json::to_string(parts).expect("they were read from JSON");
            write(&transaction, mac, *day, &parts)?;
        }
        let known: Vec<i64> = transaction
            .prepare_cached("SELECT day FROM usage WHERE mac = ?1 AND parts <> '[]'")?
            .query_map([mac], |row| row.get(0))?
            .collect::<Result<_>>()?;
        for day in known {
            if !usage.all_days.contains(&day) {
                write(&transaction, mac, day, "[]")?;
            }
        }
        transaction.commit()
    }

    /// Forgets the usage of all but these Macs.
    pub fn keep_usage(&mut self, macs: &[&str]) -> Result<()> {
        let transaction = self.connection.transaction()?;
        let days: Vec<(String, i64)> = transaction
            .prepare_cached("SELECT mac, day FROM usage WHERE parts <> '[]'")?
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
            .collect::<Result<_>>()?;
        for (mac, day) in days {
            if !macs.contains(&mac.as_str()) {
                write(&transaction, &mac, day, "[]")?;
            }
        }
        transaction.commit()
    }

    fn store_id(&self) -> Result<String> {
        let sql = "SELECT id FROM store";
        self.connection
            .prepare_cached(sql)?
            .query_row([], |row| row.get(0))
    }

    /// Changes with anything that another Mac than this one used.
    pub fn usage_revision(&self, mac: &str) -> Result<String> {
        Ok(format!("{}.{}", self.store_id()?, self.last_usage(mac)?))
    }

    fn last_usage(&self, mac: &str) -> Result<i64> {
        let sql = "SELECT revision FROM usage WHERE mac <> ?1 ORDER BY revision DESC LIMIT 1";
        let last = self
            .connection
            .prepare_cached(sql)?
            .query_row([mac], |row| row.get(0))
            .optional()?;
        Ok(last.unwrap_or(0))
    }

    /// What the other Macs used, as far as it changed since the revision `after`.
    pub fn usage_news(&self, mac: &str, after: &str) -> Result<News> {
        let (store, last) = (self.store_id()?, self.last_usage(mac)?);
        let known = after
            .split_once('.')
            .filter(|(id, _)| *id == store)
            .and_then(|(_, number)| number.parse::<i64>().ok())
            .filter(|number| (1..=last).contains(number));
        let mut statement = self.connection.prepare_cached(
            "SELECT mac, day, parts, revision FROM usage WHERE mac <> ?1 AND revision > ?2 ORDER BY revision",
        )?;
        let mut rows = statement.query(params![mac, known.unwrap_or(0)])?;
        let (mut days, mut length, mut revision) = (Vec::new(), 0, known.unwrap_or(0));
        while length < LONGEST_NEWS
            && let Some(row) = rows.next()?
        {
            let parts = row.get_ref(2)?.as_str()?;
            length += parts.len();
            days.push(Day {
                mac: row.get(0)?,
                day: row.get(1)?,
                parts: serde_json::from_str(parts).unwrap_or_default(),
            });
            revision = row.get(3)?;
        }
        Ok(News {
            revision: format!("{store}.{revision}"),
            is_all: known.is_none(),
            is_last: revision == last,
            days,
        })
    }
}

/// Stores a day under the next revision, unless it is known like this.
pub fn write(connection: &Connection, mac: &str, day: i64, parts: &str) -> Result<()> {
    connection
        .prepare_cached(
            "INSERT INTO usage(mac, day, parts, revision)
             VALUES (?1, ?2, ?3, (SELECT coalesce(max(revision), 0) + 1 FROM usage))
             ON CONFLICT DO UPDATE SET parts = excluded.parts, revision = excluded.revision
             WHERE parts <> excluded.parts",
        )?
        .execute(params![mac, day, parts])?;
    Ok(())
}

/// Names a database, so that a Mac notices when there is a new one.
pub fn new_store(connection: &Connection) -> Result<()> {
    connection.execute(
        "INSERT INTO store(id) SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM store)",
        [pair::hex(&pair::hash(pair::uuid())[..8])],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const BOOK: &str = "book";
    const MINI: &str = "mini";

    fn usage(days: Value, all_days: Value) -> Usage {
        serde_json::from_value(json!({"days": days, "all_days": all_days})).unwrap()
    }

    fn news(db: &Db, mac: &str, after: &str) -> (String, Value) {
        let news = serde_json::to_value(db.usage_news(mac, after).unwrap()).unwrap();
        let days = news["days"].as_array().unwrap().iter();
        let days = days.map(|day| json!([day["mac"], day["day"], day["parts"]]));
        (
            news["revision"].as_str().unwrap().into(),
            json!([news["is_all"], news["is_last"], days.collect::<Vec<_>>()]),
        )
    }

    #[test]
    fn a_mac_learns_only_what_changed_on_the_others() {
        let mut db = Db::in_memory();
        assert_eq!(news(&db, BOOK, "").1, json!([true, true, []]));
        let first = usage(json!([[1, [["a", 0.1]]], [2, [["b", 2]]]]), json!([1, 2]));
        db.store_usage(MINI, &first).unwrap();
        db.store_usage(BOOK, &usage(json!([[1, [["c"]]]]), json!([1])))
            .unwrap();

        let (revision, all) = news(&db, BOOK, "");
        assert_eq!(
            all,
            json!([
                true,
                true,
                [["mini", 1, [["a", 0.1]]], ["mini", 2, [["b", 2]]]]
            ])
        );
        assert_eq!(db.usage_revision(BOOK).unwrap(), revision);
        assert_eq!(news(&db, BOOK, &revision).1, json!([false, true, []]));
        assert_eq!(
            news(&db, MINI, "").1,
            json!([true, true, [["book", 1, [["c"]]]]])
        );

        db.store_usage(MINI, &first).unwrap();
        assert_eq!(db.usage_revision(BOOK).unwrap(), revision, "nothing is new");
        db.store_usage(MINI, &usage(json!([[3, [["d"]]]]), json!([2, 3])))
            .unwrap();
        let (_, changed) = news(&db, BOOK, &revision);
        assert_eq!(
            changed,
            json!([false, true, [["mini", 3, [["d"]]], ["mini", 1, []]]])
        );
    }

    #[test]
    fn a_new_database_starts_from_nothing() {
        let (mut old, mut new) = (Db::in_memory(), Db::in_memory());
        let one = usage(json!([[1, [["a"]]]]), json!([1]));
        old.store_usage(MINI, &one).unwrap();
        new.store_usage(MINI, &one).unwrap();
        let (revision, _) = news(&old, BOOK, "");
        for unknown in [&revision, "x.1", ".", "1"] {
            assert_eq!(
                news(&new, BOOK, unknown).1,
                json!([true, true, [["mini", 1, [["a"]]]]])
            );
        }
        new_store(&old.connection).unwrap();
        assert_eq!(news(&old, BOOK, "").0, revision, "it keeps its name");
    }

    #[test]
    fn much_comes_in_pieces() {
        let mut db = Db::in_memory();
        let long = "x".repeat(LONGEST_NEWS / 2);
        let days: Vec<Value> = (1..=5).map(|day| json!([day, [long]])).collect();
        db.store_usage(MINI, &usage(json!(days), json!([1, 2, 3, 4, 5])))
            .unwrap();
        let (mut revision, mut got) = (String::new(), Vec::new());
        loop {
            let news = db.usage_news(BOOK, &revision).unwrap();
            assert_eq!(news.is_all, got.is_empty());
            got.extend(news.days.iter().map(|day| day.day));
            revision = news.revision;
            if news.is_last {
                break;
            }
            assert_eq!(got.len() % 2, 0);
        }
        assert_eq!(got, [1, 2, 3, 4, 5]);
    }

    #[test]
    fn a_mac_that_left_counts_no_more() {
        let mut db = Db::in_memory();
        let one = usage(json!([[1, [["a"]]]]), json!([1]));
        for mac in [MINI, BOOK, "old"] {
            db.store_usage(mac, &one).unwrap();
        }
        let (revision, _) = news(&db, BOOK, "");
        db.keep_usage(&[BOOK, MINI]).unwrap();
        assert_eq!(
            news(&db, BOOK, &revision).1,
            json!([false, true, [["old", 1, []]]])
        );
    }
}
