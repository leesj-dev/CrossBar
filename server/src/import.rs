//! Copies the limit history of agentsview, which it keeps in `~/.agentsview/sessions.db`.
use crate::db::{Db, OnConflict, Sample, describe};
use crate::{Exit, LOCKED, UNREADABLE, USAGE, zone};
use rusqlite::{Connection, OpenFlags, Row, Transaction};
use serde::Deserialize;
use std::collections::{BTreeMap, HashMap};
use std::fmt::{Display, Formatter};
use std::path::Path;

/// What `crossbar accounts --json` prints.
#[derive(Deserialize)]
struct Accounts {
    schema: String,
    mac: Option<String>,
    accounts: HashMap<String, Entry>,
}

#[derive(Deserialize)]
struct Entry {
    key: Option<String>,
}

#[derive(Debug, Default, PartialEq)]
struct Summary {
    read: usize,
    added: usize,
    present: usize,
    skipped: usize,
    /// By card id, the name and the last time of accounts without a key.
    unmatched: BTreeMap<String, (String, i64)>,
}

impl Display for Summary {
    fn fmt(&self, out: &mut Formatter) -> std::fmt::Result {
        write!(
            out,
            "{} rows read, {} added, {} already there, {} skipped",
            self.read, self.added, self.present, self.skipped
        )?;
        for (card, (name, last)) in &self.unmatched {
            write!(
                out,
                "\nno account in CrossBar for {card} ({name}), last read {}",
                zone::utc_text(*last)
            )?;
        }
        Ok(())
    }
}

pub fn run(folder: &Path, from: &Path, accounts: &Path, dry_run: bool) -> Result<(), Exit> {
    let folder = crate::prepare_folder(folder)?;
    let _lock = crate::lock(&folder, 1).map_err(|Exit(code, reason)| {
        Exit(
            code,
            if code == LOCKED {
                "Quit CrossBar first.".into()
            } else {
                reason
            },
        )
    })?;
    let bad = |reason: &str| Exit(USAGE, reason.into());
    let accounts = std::fs::read(accounts).map_err(|_| bad("Can't read the accounts file."))?;
    let accounts: Accounts = serde_json::from_slice(&accounts)
        .ok()
        .filter(|accounts: &Accounts| accounts.schema == "crossbar.accounts.v1")
        .ok_or_else(|| bad("The accounts file isn't from crossbar accounts --json."))?;
    let mac = accounts
        .mac
        .as_deref()
        .map(str::to_lowercase)
        .filter(|mac| crate::pair::is_uuid(mac));
    let mac = mac.ok_or_else(|| {
        bad("The accounts file doesn't name its Mac. Update CrossBar and create it again.")
    })?;

    let mut source = Connection::open_with_flags(from, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .and_then(|source| {
            source
                .busy_timeout(std::time::Duration::from_secs(5))
                .map(|()| source)
        })
        .map_err(|error| {
            bad(&format!(
                "Can't open the agentsview file: {}.",
                describe(&error)
            ))
        })?;
    let source = source
        .transaction()
        .map_err(|error| bad(&describe(&error)))?;
    let exists = has_table(&source, "plan_limit_samples").map_err(|error| {
        bad(&format!(
            "Can't read the agentsview file: {}.",
            describe(&error)
        ))
    })?;
    if !exists {
        return Err(bad("This file has no limit history."));
    }

    let mut db = Db::open(&folder)?;
    let failed = |error: rusqlite::Error| {
        Exit(
            UNREADABLE,
            format!("The import failed: {}.", describe(&error)),
        )
    };
    let target = db.connection.transaction().map_err(failed)?;
    let summary = copy(&source, &target, &accounts.accounts, &mac).map_err(failed)?;
    if dry_run {
        target.rollback()
    } else {
        target.commit()
    }
    .map_err(failed)?;
    println!(
        "{summary}{}",
        if dry_run {
            "\nThis was a dry run. Nothing was changed."
        } else {
            ""
        }
    );
    Ok(())
}

fn has_table(source: &Connection, name: &str) -> rusqlite::Result<bool> {
    source.query_row(
        "SELECT count(*) > 0 FROM sqlite_schema WHERE type = 'table' AND name = ?1",
        [name],
        |row| row.get(0),
    )
}

fn copy(
    source: &Transaction,
    target: &Transaction,
    accounts: &HashMap<String, Entry>,
    mac: &str,
) -> rusqlite::Result<Summary> {
    // Before 824f78eff agentsview didn't store plans. Today's plan may not be the one of that time.
    let has_plan: bool = source.query_row(
        "SELECT count(*) > 0 FROM pragma_table_info('plan_limit_samples') WHERE name = 'plan'",
        [],
        |row| row.get(0),
    )?;
    let mut statement = source.prepare(&format!(
        "SELECT account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds, {}
         FROM plan_limit_samples ORDER BY account_id, resource_key, fetched_at",
        if has_plan { "plan" } else { "NULL" }
    ))?;
    let mut summary = Summary::default();
    let mut rows = statement.query([])?;
    while let Some(row) = rows.next()? {
        summary.read += 1;
        let Some((card, resource, sample)) = reading(row) else {
            summary.skipped += 1;
            continue;
        };
        let key = match accounts.get(&card).and_then(|entry| entry.key.clone()) {
            Some(key) => key,
            None => {
                let (_, last) = summary.unmatched.entry(card.clone()).or_default();
                *last = sample.fetched_at.max(*last);
                format!(
                    "{}:legacy-{card}",
                    card.split('@').next().unwrap_or_default()
                )
            }
        };
        if Db::store(target, &key, &resource, mac, &sample, OnConflict::Keep)? {
            summary.added += 1;
        } else {
            summary.present += 1;
        }
    }
    if has_table(source, "plan_limit_accounts")? {
        for (card, (name, _)) in &mut summary.unmatched {
            let mut names = source.prepare_cached(
                "SELECT display_name FROM plan_limit_accounts WHERE account_id = ?1",
            )?;
            if let Some(row) = names.query([card])?.next()? {
                *name = row.get(0)?;
            }
        }
    }
    Ok(summary)
}

/// One row as card id, resource and reading, or nothing if it has no percentage.
fn reading(row: &Row) -> Option<(String, String, Sample)> {
    let time = |index| {
        row.get::<_, String>(index)
            .ok()
            .and_then(|text| zone::parse(&text))
    };
    let sample = Sample {
        fetched_at: time(2)?,
        used: row.get(3).ok()?,
        limit: row.get(4).ok().filter(|limit| *limit > 0.0)?,
        resets_at: time(5),
        window_seconds: row
            .get(6)
            .ok()
            .filter(|seconds| (1..zone::END_OF_TIME).contains(seconds)),
        plan: row.get(7).ok().filter(|plan: &String| !plan.is_empty()),
    };
    Some((row.get(0).ok()?, row.get(1).ok()?, sample))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::tests::TempFolder;
    use crate::zone::tests::t;
    use std::fs;
    use std::path::PathBuf;

    const MAC: &str = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10";

    /// A data folder, a small agentsview file and an accounts file that knows one of its two accounts.
    fn files(temp: &TempFolder, plan: bool) -> [PathBuf; 3] {
        let from = temp.0.join("sessions.db");
        let source = Connection::open(&from).unwrap();
        source
            .execute_batch(&format!(
                "CREATE TABLE plan_limit_accounts(account_id TEXT PRIMARY KEY, display_name TEXT NOT NULL);
                 INSERT INTO plan_limit_accounts VALUES ('codex@old', 'Old');
                 CREATE TABLE plan_limit_samples(
                   account_id TEXT NOT NULL, resource_key TEXT NOT NULL, fetched_at TEXT NOT NULL, used REAL,
                   limit_value REAL, resets_at TEXT, window_seconds INTEGER {},
                   PRIMARY KEY (account_id, resource_key, fetched_at)) WITHOUT ROWID;
                 INSERT INTO plan_limit_samples(account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds) VALUES
                   ('claude@1', 'weekly', '2026-12-20T10:00:00.900Z', 10, 100, '2026-12-25T00:00:00.000Z', 604800),
                   ('claude@1', 'weekly', '2026-12-20T11:00:00.000Z', 11, 100, '', 0),
                   ('claude@1', 'spend', '2026-12-20T11:00:00.000Z', 11, NULL, NULL, NULL),
                   ('claude@1', 'none', '2026-12-20T11:00:00.000Z', NULL, 100, NULL, NULL),
                   ('codex@old', 'weekly', '2026-12-19T10:00:00.000Z', 1, 100, NULL, NULL),
                   ('codex@old', 'weekly', '2026-12-20T10:00:00.000Z', 2, 100, NULL, NULL);",
                if plan { ", plan TEXT DEFAULT 'Pro'" } else { "" }
            ))
            .unwrap();
        let accounts = temp.0.join("accounts.json");
        let json = r#"{"schema":"crossbar.accounts.v1","mac":"5F0C0B52-3C1E-4A0E-9D57-0D5C1C1F2A10","apps":[],
            "accounts":{"claude@1":{"provider":"claude","name":"Work","key":"claude:0123456789abcdef"},
                        "codex@old":{"provider":"codex","name":"Old"}}}"#;
        fs::write(&accounts, json).unwrap();
        [temp.0.join("Server"), from, accounts]
    }

    fn import(files: &[PathBuf; 3], dry_run: bool) -> Result<(), (u8, String)> {
        run(&files[0], &files[1], &files[2], dry_run).map_err(|Exit(code, reason)| (code, reason))
    }

    fn weekly(files: &[PathBuf; 3], account: &str) -> Vec<Sample> {
        Db::open(&files[0])
            .unwrap()
            .samples(account, "weekly", 0, i64::MAX)
            .unwrap()
    }

    #[test]
    fn readings_are_copied_once() {
        let temp = TempFolder::new();
        let files = files(&temp, true);
        import(&files, true).unwrap();
        assert!(
            weekly(&files, "claude:0123456789abcdef").is_empty(),
            "a dry run adds nothing"
        );
        import(&files, false).unwrap();
        import(&files, false).unwrap();
        let reading = |at: &str, used, resets_at, window_seconds| Sample {
            fetched_at: t(at),
            used,
            limit: 100.0,
            resets_at,
            window_seconds,
            plan: Some("Pro".into()),
        };
        assert_eq!(
            weekly(&files, "claude:0123456789abcdef"),
            [
                reading(
                    "2026-12-20T10:00Z",
                    10.0,
                    Some(t("2026-12-25T00:00Z")),
                    Some(604_800)
                ),
                reading("2026-12-20T11:00Z", 11.0, None, None)
            ]
        );
        assert_eq!(weekly(&files, "codex:legacy-codex@old").len(), 2);
        let macs: String = Db::open(&files[0])
            .unwrap()
            .connection
            .query_row("SELECT group_concat(DISTINCT mac) FROM series", [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(macs, MAC);
    }

    #[test]
    fn the_summary_counts_rows_and_names_unknown_accounts() {
        let temp = TempFolder::new();
        let files = files(&temp, true);
        let mut source = Connection::open(&files[1]).unwrap();
        let source = source.transaction().unwrap();
        let mut db = Db::in_memory();
        let accounts = HashMap::from([(
            "claude@1".to_string(),
            Entry {
                key: Some("claude:a".into()),
            },
        )]);
        let target = db.connection.transaction().unwrap();
        let first = copy(&source, &target, &accounts, MAC).unwrap();
        assert_eq!(
            first.to_string(),
            "6 rows read, 4 added, 0 already there, 2 skipped\n\
             no account in CrossBar for codex@old (Old), last read 2026-12-20T10:00:00Z"
        );
        let second = copy(&source, &target, &accounts, MAC).unwrap();
        assert_eq!((second.added, second.present, second.skipped), (0, 4, 2));
    }

    #[test]
    fn an_older_file_has_no_plans() {
        let temp = TempFolder::new();
        let files = files(&temp, false);
        import(&files, false).unwrap();
        assert!(
            weekly(&files, "claude:0123456789abcdef")
                .iter()
                .all(|sample| sample.plan.is_none())
        );
    }

    #[test]
    fn an_import_keeps_what_crossbar_recorded() {
        let temp = TempFolder::new();
        let files = files(&temp, true);
        let own = Sample {
            fetched_at: t("2026-12-20T10:00Z"),
            used: 9.0,
            limit: 100.0,
            resets_at: None,
            window_seconds: None,
            plan: None,
        };
        let db = Db::open(&crate::db::prepare_folder(&files[0]).unwrap()).unwrap();
        Db::store(
            &db.connection,
            "claude:0123456789abcdef",
            "weekly",
            MAC,
            &own,
            OnConflict::Update,
        )
        .unwrap();
        drop(db);
        import(&files, false).unwrap();
        assert_eq!(weekly(&files, "claude:0123456789abcdef")[0], own);
    }

    #[test]
    fn bad_input_is_refused() {
        let temp = TempFolder::new();
        let mut files = files(&temp, true);
        let lock = crate::lock(&crate::db::prepare_folder(&files[0]).unwrap(), 1);
        assert_eq!(
            import(&files, false),
            Err((12, "Quit CrossBar first.".into()))
        );
        drop(lock);

        let good = files.clone();
        files[1] = temp.0.join("other.db");
        assert_eq!(
            import(&files, false).unwrap_err().0,
            2,
            "a missing file is not created"
        );
        assert!(!files[1].exists());
        Connection::open(&files[1])
            .unwrap()
            .execute_batch("CREATE TABLE other(x)")
            .unwrap();
        assert_eq!(
            import(&files, false),
            Err((2, "This file has no limit history.".into()))
        );

        for json in [
            "{}",
            r#"{"schema":"other","mac":"","accounts":{}}"#,
            r#"{"schema":"crossbar.accounts.v1","accounts":{}}"#,
        ] {
            fs::write(&good[2], json).unwrap();
            assert_eq!(import(&good, false).unwrap_err().0, 2, "{json}");
        }
    }
}
