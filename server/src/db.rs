//! The data folder and the database in it: readings and paired phones, and no account name.
use crate::{usage, zone};
use rusqlite::{Connection, OpenFlags, OptionalExtension, Result, Row, params};
use serde::Serialize;
use std::collections::HashMap;
use std::fs::{self, DirBuilder, File, OpenOptions, Permissions};
use std::io;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// Number *n* takes `user_version` from *n−1* to *n*. Never edit one that was released.
const MIGRATIONS: &[&str] = &[
    "
CREATE TABLE series(
  id INTEGER PRIMARY KEY,
  account TEXT NOT NULL,        -- account key
  resource TEXT NOT NULL,       -- 'session', 'weekly', …
  mac TEXT NOT NULL,            -- the Mac that read it, lowercase UUID
  UNIQUE(account, resource, mac)) STRICT;
CREATE TABLE sample(
  series INTEGER NOT NULL REFERENCES series(id),
  fetched_at INTEGER NOT NULL,  -- epoch seconds
  used REAL NOT NULL,
  limit_value REAL NOT NULL,    -- > 0
  resets_at INTEGER,
  window_seconds INTEGER,
  plan TEXT,
  PRIMARY KEY(series, fetched_at)) STRICT, WITHOUT ROWID;
CREATE TABLE device(
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash BLOB NOT NULL UNIQUE,
  role TEXT NOT NULL,           -- 'view', 'change' or 'mac'
  mac TEXT UNIQUE,              -- the id of a Mac, lowercase UUID
  created_at INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL) STRICT;
",
    "
CREATE TABLE usage(
  mac TEXT NOT NULL,            -- the Mac that used it, lowercase UUID
  day INTEGER NOT NULL,         -- days since 1970 in UTC
  parts TEXT NOT NULL,          -- a JSON array as the app sent it, empty when the day is gone
  revision INTEGER NOT NULL UNIQUE,  -- grows with every change
  PRIMARY KEY(mac, day)) STRICT;
CREATE TABLE store(id TEXT NOT NULL) STRICT;  -- one row that names this database
",
    "
ALTER TABLE device ADD COLUMN named_at INTEGER NOT NULL DEFAULT 0;  -- when a user chose the name, or 0
CREATE TABLE moved(             -- at most one row: the Mac that is the hub in place of this one
  id TEXT NOT NULL,
  name TEXT NOT NULL,
  origin TEXT NOT NULL,
  token TEXT,                   -- what this Mac connects with, until the app has it
  at INTEGER NOT NULL) STRICT;
",
];

/// How far back `last_seen_at` may be before it is written again.
const SEEN_INTERVAL: i64 = 600;

#[derive(Debug)]
pub enum OpenError {
    Newer,
    Unreadable(String),
}

impl From<rusqlite::Error> for OpenError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Unreadable(describe(&error))
    }
}

impl From<io::Error> for OpenError {
    fn from(error: io::Error) -> Self {
        Self::Unreadable(error.kind().to_string())
    }
}

/// What went wrong, for the log. SQLite's own text can hold the path of the database.
pub fn describe(error: &rusqlite::Error) -> String {
    match error {
        rusqlite::Error::SqliteFailure(code, _) => code.to_string(),
        _ => "unexpected value in the database".into(),
    }
}

/// Makes the data folder private and returns its path. A symbolic link could lead anywhere.
pub fn prepare_folder(folder: &Path) -> io::Result<PathBuf> {
    // Without the slash at the end, which would look through a link.
    let folder: PathBuf = folder.components().collect();
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&folder)?;
    if !fs::symlink_metadata(&folder)?.is_dir() {
        return Err(io::ErrorKind::NotADirectory.into());
    }
    fs::set_permissions(&folder, Permissions::from_mode(0o700))?;
    Ok(folder)
}

pub fn lock_file(folder: &Path) -> io::Result<File> {
    private_file(&folder.join("lock"))
}

fn private_file(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)?;
    file.set_permissions(Permissions::from_mode(0o600))?;
    Ok(file)
}

#[derive(Clone, Debug, PartialEq)]
pub struct Sample {
    pub fetched_at: i64,
    pub used: f64,
    pub limit: f64,
    pub resets_at: Option<i64>,
    pub window_seconds: Option<i64>,
    pub plan: Option<String>,
}

#[derive(Clone, Copy, PartialEq)]
pub enum OnConflict {
    Update,
    Keep,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    /// When a user chose the name. 0 for the one a device has by itself.
    #[serde(skip)]
    pub named_at: i64,
    pub can_change: bool,
    /// The id of a Mac. Nothing for a phone.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mac: Option<String>,
    pub created_at: i64,
    pub last_seen_at: i64,
}

pub struct Db {
    pub connection: Connection,
}

impl Db {
    pub fn open(folder: &Path) -> std::result::Result<Self, OpenError> {
        let path = folder.join("crossbar.db");
        // SQLite gives the files beside it the same mode.
        private_file(&path)?;
        let flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        Self::with(Connection::open_with_flags(path, flags)?)
    }

    fn with(mut connection: Connection) -> std::result::Result<Self, OpenError> {
        connection.execute_batch(
            "PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;",
        )?;
        migrate(&mut connection)?;
        usage::new_store(&connection)?;
        Ok(Self { connection })
    }

    #[cfg(test)]
    pub fn in_memory() -> Self {
        Self::with(Connection::open_in_memory().unwrap()).unwrap()
    }

    /// Stores one reading and says whether it wasn't there before. Call it inside a transaction.
    pub fn store(
        connection: &Connection,
        account: &str,
        resource: &str,
        mac: &str,
        sample: &Sample,
        conflict: OnConflict,
    ) -> Result<bool> {
        connection
            .prepare_cached("INSERT INTO series(account, resource, mac) VALUES (?1, ?2, ?3) ON CONFLICT DO NOTHING")?
            .execute([account, resource, mac])?;
        let series: i64 = connection
            .prepare_cached(
                "SELECT id FROM series WHERE account = ?1 AND resource = ?2 AND mac = ?3",
            )?
            .query_row([account, resource, mac], |row| row.get(0))?;
        let values = params![
            series,
            sample.fetched_at,
            sample.used,
            sample.limit,
            sample.resets_at,
            sample.window_seconds,
            sample.plan
        ];
        let added = connection
            .prepare_cached(
                "INSERT INTO sample VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT DO NOTHING",
            )?
            .execute(values)?
            > 0;
        if !added && conflict == OnConflict::Update {
            // The app sends every account each time, so most readings are unchanged and need no write.
            connection
                .prepare_cached(
                    "UPDATE sample SET (used, limit_value, resets_at, window_seconds, plan) = (?3, ?4, ?5, ?6, ?7)
                     WHERE series = ?1 AND fetched_at = ?2
                       AND (used, limit_value, resets_at, window_seconds, plan) IS NOT (?3, ?4, ?5, ?6, ?7)",
                )?
                .execute(values)?;
        }
        Ok(added)
    }

    /// The readings of one limit from `from` through `to`, in order. When several Macs read it, each UTC day
    /// comes from the Mac with the most readings on it.
    pub fn samples(
        &self,
        account: &str,
        resource: &str,
        from: i64,
        to: i64,
    ) -> Result<Vec<Sample>> {
        let mut statement = self.connection.prepare_cached(
            "SELECT mac, fetched_at, used, limit_value, resets_at, window_seconds, plan
             FROM series JOIN sample ON series = id
             WHERE account = ?1 AND resource = ?2 AND fetched_at BETWEEN ?3 AND ?4
             ORDER BY fetched_at",
        )?;
        let rows: Vec<(String, Sample)> = statement
            .query_map(params![account, resource, from, to], |row| {
                let sample = Sample {
                    fetched_at: row.get(1)?,
                    used: row.get(2)?,
                    limit: row.get(3)?,
                    resets_at: row.get(4)?,
                    window_seconds: row.get(5)?,
                    plan: row.get(6)?,
                };
                Ok((row.get(0)?, sample))
            })?
            .collect::<Result<_>>()?;
        if rows.iter().all(|(mac, _)| *mac == rows[0].0) {
            return Ok(rows.into_iter().map(|(_, sample)| sample).collect());
        }
        let mut counts: HashMap<(i64, &str), usize> = HashMap::new();
        for (mac, sample) in &rows {
            *counts
                .entry((zone::utc_day(sample.fetched_at), mac))
                .or_default() += 1;
        }
        let mut best: HashMap<i64, (usize, &str)> = HashMap::new();
        for ((day, mac), count) in counts {
            let entry = best.entry(day).or_insert((count, mac));
            if count > entry.0 || (count == entry.0 && mac < entry.1) {
                *entry = (count, mac);
            }
        }
        Ok(rows
            .iter()
            .filter(|(mac, sample)| best[&zone::utc_day(sample.fetched_at)].1 == mac)
            .map(|(_, sample)| sample.clone())
            .collect())
    }

    /// The length of a limit's window as last read, 0 if that was never known, or nothing without readings.
    pub fn window_seconds(&self, account: &str, resource: &str, now: i64) -> Result<Option<i64>> {
        self.connection
            .prepare_cached(
                "SELECT coalesce(window_seconds, 0)
                 FROM series JOIN sample ON series = id
                 WHERE account = ?1 AND resource = ?2 AND fetched_at <= ?3
                 ORDER BY window_seconds IS NULL, fetched_at DESC LIMIT 1",
            )?
            .query_row(params![account, resource, now], |row| row.get(0))
            .optional()
    }

    /// Every account that has a series of the resource, also those removed from CrossBar.
    pub fn accounts(&self, resource: &str) -> Result<Vec<String>> {
        self.connection
            .prepare_cached(
                "SELECT DISTINCT account FROM series WHERE resource = ?1 ORDER BY account",
            )?
            .query_map([resource], |row| row.get(0))?
            .collect()
    }

    pub fn history_since(&self) -> Result<Option<i64>> {
        self.connection.query_row(
            "SELECT min((SELECT min(fetched_at) FROM sample WHERE series = id)) FROM series",
            [],
            |row| row.get(0),
        )
    }

    pub fn devices(&self) -> Result<Vec<Device>> {
        self.connection
            .prepare_cached("SELECT id, name, role, mac, created_at, last_seen_at, named_at FROM device ORDER BY created_at, id")?
            .query_map([], device)?
            .collect()
    }

    pub fn device_by_token(&self, hash: &[u8; 32]) -> Result<Option<Device>> {
        self.connection
            .prepare_cached(
                "SELECT id, name, role, mac, created_at, last_seen_at, named_at FROM device WHERE token_hash = ?1",
            )?
            .query_row([&hash[..]], device)
            .optional()
    }

    /// Stores a phone in place of `replaced`, or a Mac in place of its earlier entry.
    pub fn add_device(
        &mut self,
        device: &Device,
        hash: &[u8; 32],
        replaced: Option<&str>,
    ) -> Result<()> {
        let transaction = self.connection.transaction()?;
        if let Some(id) = replaced {
            transaction.execute("DELETE FROM device WHERE id = ?1", [id])?;
        }
        transaction.execute("DELETE FROM device WHERE mac = ?1", [&device.mac])?;
        let role = if device.mac.is_some() {
            "mac"
        } else {
            role(device.can_change)
        };
        transaction.execute(
            "INSERT INTO device(id, name, token_hash, role, mac, created_at, last_seen_at, named_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![device.id, device.name, &hash[..], role, device.mac, device.created_at, device.last_seen_at, device.named_at],
        )?;
        transaction.commit()
    }

    pub fn set_role(&self, id: &str, can_change: bool) -> Result<()> {
        self.connection.execute(
            "UPDATE device SET role = ?2 WHERE id = ?1 AND mac IS NULL",
            [id, role(can_change)],
        )?;
        Ok(())
    }

    pub fn rename_device(&self, id: &str, name: &str, named_at: i64) -> Result<()> {
        self.connection.execute(
            "UPDATE device SET name = ?2, named_at = ?3 WHERE id = ?1",
            params![id, name, named_at],
        )?;
        Ok(())
    }

    /// Says whether there was such a phone.
    pub fn remove_device(&self, id: &str) -> Result<bool> {
        Ok(self
            .connection
            .execute("DELETE FROM device WHERE id = ?1", [id])?
            > 0)
    }

    /// Notes that a phone was used, at most once in ten minutes, and says whether it wrote anything.
    pub fn saw(&self, device: &Device, now: i64) -> Result<bool> {
        if (0..SEEN_INTERVAL).contains(&(now - device.last_seen_at)) {
            return Ok(false);
        }
        self.connection.execute(
            "UPDATE device SET last_seen_at = ?2 WHERE id = ?1",
            params![device.id, now],
        )?;
        Ok(true)
    }
}

fn role(can_change: bool) -> &'static str {
    if can_change { "change" } else { "view" }
}

fn device(row: &Row) -> Result<Device> {
    Ok(Device {
        id: row.get(0)?,
        name: row.get(1)?,
        can_change: row.get_ref(2)?.as_str()? == "change",
        mac: row.get(3)?,
        created_at: row.get(4)?,
        last_seen_at: row.get(5)?,
        named_at: row.get(6)?,
    })
}

fn migrate(connection: &mut Connection) -> std::result::Result<(), OpenError> {
    let version: usize = connection.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    if version > MIGRATIONS.len() {
        return Err(OpenError::Newer);
    }
    for (index, sql) in MIGRATIONS.iter().enumerate().skip(version) {
        let transaction = connection.transaction()?;
        transaction.execute_batch(sql)?;
        transaction.pragma_update(None, "user_version", index + 1)?;
        transaction.commit()?;
        crate::log(format_args!("database is now at version {}", index + 1));
    }
    Ok(())
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use crate::zone::tests::t;
    use std::sync::atomic::{AtomicU32, Ordering};

    /// A folder that is deleted at the end of its test.
    pub struct TempFolder(pub PathBuf);

    impl TempFolder {
        pub fn new() -> Self {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            let name = format!(
                "crossbar-unit-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            );
            let path = std::env::temp_dir().join(name);
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempFolder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    pub fn sample(at: &str, used: f64) -> Sample {
        Sample {
            fetched_at: t(at),
            used,
            limit: 100.0,
            resets_at: None,
            window_seconds: None,
            plan: None,
        }
    }

    fn mode(path: &Path) -> u32 {
        fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn a_new_database_is_migrated_and_private() {
        let temp = TempFolder::new();
        let folder = prepare_folder(&temp.0.join("a/Server")).unwrap();
        let db = Db::open(&folder).unwrap();
        Db::store(
            &db.connection,
            "claude:a",
            "weekly",
            "m",
            &sample("2026-12-22T00:00Z", 1.0),
            OnConflict::Update,
        )
        .unwrap();
        assert_eq!(mode(&folder), 0o700);
        for file in ["crossbar.db", "crossbar.db-wal", "crossbar.db-shm"] {
            assert_eq!(mode(&folder.join(file)), 0o600, "{file}");
        }
        drop(db);
        let db = Db::open(&folder).unwrap();
        assert_eq!(db.history_since().unwrap(), Some(t("2026-12-22T00:00Z")));
        let version: i64 = db
            .connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .unwrap();
        assert_eq!(version, MIGRATIONS.len() as i64);
    }

    #[test]
    fn the_readings_of_the_first_version_are_kept() {
        let connection = Connection::open_in_memory().unwrap();
        connection.execute_batch(MIGRATIONS[0]).unwrap();
        connection.pragma_update(None, "user_version", 1).unwrap();
        let reading = sample("2026-12-22T00:00Z", 1.0);
        let keep = OnConflict::Keep;
        Db::store(&connection, "claude:a", "weekly", "m", &reading, keep).unwrap();
        let db = Db::with(connection).unwrap();
        assert_eq!(db.history_since().unwrap(), Some(t("2026-12-22T00:00Z")));
        assert!(!db.usage_revision("m").unwrap().is_empty());
    }

    #[test]
    fn an_existing_folder_is_made_private_and_a_link_is_refused() {
        let temp = TempFolder::new();
        let folder = temp.0.join("Server");
        fs::create_dir(&folder).unwrap();
        fs::set_permissions(&folder, Permissions::from_mode(0o755)).unwrap();
        prepare_folder(&folder).unwrap();
        assert_eq!(mode(&folder), 0o700);

        let link = temp.0.join("link");
        std::os::unix::fs::symlink(&folder, &link).unwrap();
        assert!(prepare_folder(&link).is_err());
        assert!(prepare_folder(&temp.0.join("link/")).is_err());
    }

    #[test]
    fn a_newer_or_damaged_database_is_refused() {
        let temp = TempFolder::new();
        Db::open(&temp.0)
            .unwrap()
            .connection
            .pragma_update(None, "user_version", MIGRATIONS.len() + 1)
            .unwrap();
        assert!(matches!(Db::open(&temp.0), Err(OpenError::Newer)));

        let temp = TempFolder::new();
        fs::write(
            temp.0.join("crossbar.db"),
            "not a database, but long enough to have a header",
        )
        .unwrap();
        assert!(matches!(Db::open(&temp.0), Err(OpenError::Unreadable(_))));
    }

    #[test]
    fn a_failed_migration_changes_nothing() {
        let temp = TempFolder::new();
        let other = Connection::open(temp.0.join("crossbar.db")).unwrap();
        other.execute_batch("CREATE TABLE sample(x)").unwrap();
        assert!(matches!(Db::open(&temp.0), Err(OpenError::Unreadable(_))));
        let tables: i64 = other
            .query_row(
                "SELECT count(*) FROM sqlite_schema WHERE name = 'series'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(tables, 0);
    }

    #[test]
    fn a_reading_is_corrected_or_kept() {
        let db = Db::in_memory();
        let mut reading = sample("2026-12-22T00:00Z", 1.0);
        let store = |reading: &Sample, conflict| {
            Db::store(&db.connection, "claude:a", "weekly", "m", reading, conflict).unwrap()
        };
        assert!(store(&reading, OnConflict::Update));
        let changes = db.connection.total_changes();
        assert!(!store(&reading, OnConflict::Update));
        assert_eq!(
            db.connection.total_changes(),
            changes,
            "the same reading is not written again"
        );
        reading.plan = Some("Max".into());
        assert!(!store(&reading, OnConflict::Keep));
        assert_eq!(
            db.samples("claude:a", "weekly", 0, i64::MAX).unwrap()[0].plan,
            None
        );
        assert!(!store(&reading, OnConflict::Update));
        assert_eq!(
            db.samples("claude:a", "weekly", 0, i64::MAX).unwrap(),
            [reading]
        );
    }

    #[test]
    fn each_day_comes_from_the_mac_with_most_readings() {
        let db = Db::in_memory();
        for (mac, at, used) in [
            ("b", "2026-12-20T10:00Z", 1.0),
            ("b", "2026-12-20T11:00Z", 2.0),
            ("a", "2026-12-20T12:00Z", 3.0),
            ("b", "2026-12-21T10:00Z", 4.0),
            ("a", "2026-12-21T09:00Z", 5.0),
            ("a", "2026-12-22T09:00Z", 6.0),
        ] {
            Db::store(
                &db.connection,
                "claude:a",
                "weekly",
                mac,
                &sample(at, used),
                OnConflict::Update,
            )
            .unwrap();
        }
        let used: Vec<f64> = db
            .samples("claude:a", "weekly", 0, i64::MAX)
            .unwrap()
            .iter()
            .map(|sample| sample.used)
            .collect();
        assert_eq!(used, [1.0, 2.0, 5.0, 6.0]);
    }

    #[test]
    fn the_window_is_the_latest_known_one() {
        let db = Db::in_memory();
        let window = |now: &str| db.window_seconds("claude:a", "weekly", t(now)).unwrap();
        for (at, seconds) in [
            ("2026-12-20T10:00Z", Some(18_000)),
            ("2026-12-21T10:00Z", Some(604_800)),
            ("2026-12-22T10:00Z", None),
        ] {
            let reading = Sample {
                window_seconds: seconds,
                ..sample(at, 1.0)
            };
            Db::store(
                &db.connection,
                "claude:a",
                "weekly",
                "m",
                &reading,
                OnConflict::Update,
            )
            .unwrap();
        }
        assert_eq!(window("2026-12-19T00:00Z"), None);
        assert_eq!(window("2026-12-20T12:00Z"), Some(18_000));
        assert_eq!(window("2026-12-23T00:00Z"), Some(604_800));
    }
}
