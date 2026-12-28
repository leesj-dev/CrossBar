//! Moving the hub, the Mac that the others connect to, from one Mac to another. The new hub takes over: it copies
//! the history while this one keeps working, and then says where it is. From then on this one only tells the Macs
//! that ask where the hub went. Their tokens stay the same, so nobody has to connect again.
use crate::channel::{HubStep, Outgoing, Page};
use crate::db::{Db, Device, OnConflict, Sample};
use crate::http::{Answer, BAD_REQUEST, Failure, NOT_FOUND, OFFLINE, failure, json, parameter};
use crate::pair::{self, Guest};
use crate::state::State;
use hyper::StatusCode;
use rusqlite::{OptionalExtension, Result, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// How long the new hub may be silent.
const MOVE_WITHIN: i64 = 300;
/// How long the way to the new hub is kept for Macs that were off.
const FORWARD_FOR: i64 = 30 * 86_400;
/// The last copy goes back this far before the first one, because a reading can arrive late.
const LATE_READING: i64 = 86_400;
/// About 600 KB. A message to this program may have 4 MiB.
const SAMPLES_AT_ONCE: usize = 4000;
const LONGEST_USAGE: usize = 700 * 1024;

const ALREADY_MOVING: Failure = failure(
    StatusCode::CONFLICT,
    "moving",
    "The hub is already being moved.",
);
const OLD_VERSION: Failure = failure(
    StatusCode::CONFLICT,
    "old_version",
    "Update CrossBar on all your Macs first.",
);
const NOT_MOVING: Failure = failure(
    StatusCode::CONFLICT,
    "not_moving",
    "The hub isn't being moved to this Mac any more.",
);

/// A move under way, or how the last one failed.
#[derive(Clone, Debug, Serialize)]
pub struct Move {
    /// Tells one try from the next.
    id: String,
    to: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    problem: Option<String>,
    #[serde(skip)]
    until: i64,
}

/// Where the hub is now.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct Moved {
    pub id: String,
    pub name: String,
    pub origin: String,
    /// What this Mac connects to it with, until the app has it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
}

/// A Mac as it is copied. Its token stays unknown here too: this is only its hash.
#[derive(Debug, Deserialize, Serialize)]
pub struct CopiedMac {
    id: String,
    name: String,
    named_at: i64,
    token_hash: String,
    created_at: i64,
    last_seen_at: i64,
}

type CopiedSample = (
    String,
    String,
    String,
    i64,
    f64,
    f64,
    Option<i64>,
    Option<i64>,
    Option<String>,
);

/// A Mac, a day and its parts.
type CopiedDay = (String, i64, Value);

/// Where a copy goes on: a series and a time.
type Place = (i64, i64);

/// A part of everything the new hub needs.
#[derive(Debug, Deserialize, Serialize)]
pub struct Archive {
    /// Whether phones can connect to this hub, so they can to the next.
    phone: bool,
    macs: Vec<CopiedMac>,
    samples: Vec<CopiedSample>,
    usage: Vec<CopiedDay>,
    /// What to ask for next. Nothing after the last part.
    next: Option<String>,
}

impl Db {
    fn moved(&self) -> Result<Option<(Moved, i64)>> {
        self.connection
            .prepare_cached("SELECT id, name, origin, token, at FROM moved")?
            .query_row([], |row| {
                let moved = Moved {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    origin: row.get(2)?,
                    token: row.get(3)?,
                };
                Ok((moved, row.get(4)?))
            })
            .optional()
    }

    /// Forgets the Macs, and that the hub went elsewhere.
    fn start_over(&mut self) -> Result<()> {
        let transaction = self.connection.transaction()?;
        transaction.execute("DELETE FROM moved", [])?;
        transaction.execute("DELETE FROM device WHERE mac IS NOT NULL", [])?;
        transaction.commit()
    }

    fn copied_macs(&self) -> Result<Vec<CopiedMac>> {
        self.connection
            .prepare_cached(
                "SELECT mac, name, named_at, token_hash, created_at, last_seen_at FROM device
                 WHERE mac IS NOT NULL ORDER BY created_at, id",
            )?
            .query_map([], |row| {
                Ok(CopiedMac {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    named_at: row.get(2)?,
                    token_hash: pair::hex(row.get_ref(3)?.as_blob()?),
                    created_at: row.get(4)?,
                    last_seen_at: row.get(5)?,
                })
            })?
            .collect()
    }

    /// The readings since `since` after a place in their order, and the place where they stop unless that is the end.
    fn copied_samples(
        &self,
        (series, time): Place,
        since: i64,
    ) -> Result<(Vec<CopiedSample>, Option<Place>)> {
        let mut statement = self.connection.prepare_cached(
            "SELECT account, resource, mac, fetched_at, used, limit_value, resets_at, window_seconds, plan, series
             FROM sample JOIN series ON series = id
             WHERE (series, fetched_at) > (?1, ?2) AND fetched_at >= ?3
             ORDER BY series, fetched_at LIMIT ?4",
        )?;
        let mut last = None;
        let samples: Vec<CopiedSample> = statement
            .query_map(
                params![series, time, since, SAMPLES_AT_ONCE as i64],
                |row| {
                    last = Some((row.get(9)?, row.get(3)?));
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                        row.get(7)?,
                        row.get(8)?,
                    ))
                },
            )?
            .collect::<Result<_>>()?;
        let is_full = samples.len() == SAMPLES_AT_ONCE;
        Ok((samples, last.filter(|_| is_full)))
    }

    fn copied_usage(&self, after: i64) -> Result<(Vec<CopiedDay>, Option<i64>)> {
        let mut statement = self.connection.prepare_cached(
            "SELECT mac, day, parts, revision FROM usage WHERE revision > ?1 AND parts <> '[]' ORDER BY revision",
        )?;
        let mut rows = statement.query([after])?;
        let (mut days, mut length) = (Vec::new(), 0);
        while let Some(row) = rows.next()? {
            let parts = row.get_ref(2)?.as_str()?;
            length += parts.len();
            days.push((
                row.get(0)?,
                row.get(1)?,
                serde_json::from_str(parts).unwrap_or_default(),
            ));
            if length >= LONGEST_USAGE {
                return Ok((days, Some(row.get(3)?)));
            }
        }
        Ok((days, None))
    }

    /// Adds what isn't here yet. Taking the same part again changes nothing.
    fn take_history(&mut self, own: &str, archive: &Archive) -> Result<()> {
        let transaction = self.connection.transaction()?;
        for (account, resource, mac, fetched_at, used, limit, resets_at, window, plan) in
            &archive.samples
        {
            let sample = Sample {
                fetched_at: *fetched_at,
                used: *used,
                limit: *limit,
                resets_at: *resets_at,
                window_seconds: *window,
                plan: plan.clone(),
            };
            Self::store(
                &transaction,
                account,
                resource,
                mac,
                &sample,
                OnConflict::Keep,
            )?;
        }
        // The app knows best what this Mac used.
        for (mac, day, parts) in archive.usage.iter().filter(|(mac, ..)| mac != own) {
            crate::usage::write(&transaction, mac, *day, &parts.to_string())?;
        }
        transaction.commit()
    }
}

impl State {
    /// Looks up where the hub went, once this server starts. `forwards` says that the app knows it.
    pub fn find_moved(&mut self, forwards: bool, now: i64) -> Result<()> {
        let Some((moved, at)) = self.db.moved()? else {
            return Ok(());
        };
        let is_told = moved.token.is_none();
        if self.serves_macs && !forwards && is_told {
            // The user made this Mac a hub of its own again.
            return self.db.start_over();
        }
        if now >= at + FORWARD_FOR && is_told {
            for device in self.db.devices()? {
                if device.mac.is_some() {
                    self.db.remove_device(&device.id)?;
                }
            }
        }
        self.moved = Some(moved);
        self.tell_moved();
        Ok(())
    }

    fn tell_moved(&mut self) {
        let moved = self.moved.iter().filter(|moved| moved.token.is_some());
        self.out.extend(moved.cloned().map(Outgoing::Moved));
    }

    /// The app has connected this Mac to the new hub.
    pub fn followed(&mut self) -> Result<()> {
        if let Some(moved) = &mut self.moved {
            moved.token = None;
        }
        self.db
            .connection
            .execute("UPDATE moved SET token = NULL", [])?;
        Ok(())
    }

    // MARK: On the hub so far

    pub fn move_hub(&mut self, to: &str, now: i64) -> std::result::Result<(), Failure> {
        self.settle_move(now);
        if self
            .hub_move
            .as_ref()
            .is_some_and(|known| known.problem.is_none())
        {
            return Err(ALREADY_MOVING);
        }
        let other = self.others.get(to).ok_or(NOT_FOUND)?;
        if !other.is_online(now) {
            return Err(OFFLINE);
        }
        let mut known = self.others.values();
        if !other.can_move || known.any(|other| other.is_online(now) && !other.can_move) {
            return Err(OLD_VERSION);
        }
        crate::log(format_args!("moving the hub"));
        self.hub_move = Some(Move {
            id: pair::uuid(),
            to: to.into(),
            problem: None,
            until: now + MOVE_WITHIN,
        });
        Ok(())
    }

    /// This Mac's user moves the hub. The app learns from `macs` how it goes.
    pub fn move_hub_from_here(&mut self, to: &str, now: i64) {
        if let Err(failure) = self.move_hub(to, now)
            && failure.code != ALREADY_MOVING.code
        {
            self.hub_move = Some(Move {
                id: pair::uuid(),
                to: to.into(),
                problem: Some(failure.text.into()),
                until: now,
            });
        }
    }

    pub fn settle_move(&mut self, now: i64) {
        if let Some(known) = &mut self.hub_move
            && known.problem.is_none()
            && now >= known.until
        {
            known.problem = Some("That Mac didn't finish. The hub is where it was.".into());
        }
    }

    /// Whether the hub is on its way to this Mac.
    pub fn is_next_hub(&self, mac: &str) -> bool {
        self.hub_move
            .as_ref()
            .is_some_and(|known| known.to == mac && known.problem.is_none())
    }

    /// Only the next hub gets a copy, also once more after it has taken over.
    fn check_next_hub(&mut self, mac: &str, now: i64) -> std::result::Result<(), Failure> {
        self.settle_move(now);
        if self.moved.as_ref().is_some_and(|moved| moved.id == mac) {
            return Ok(());
        }
        if !self.is_next_hub(mac) {
            return Err(NOT_MOVING);
        }
        if let Some(known) = &mut self.hub_move {
            known.until = now + MOVE_WITHIN;
        }
        Ok(())
    }

    /// `after` is the place where the part before stopped, `since` the time of the oldest reading wanted.
    pub fn archive(&mut self, mac: &str, query: &str, now: i64) -> Answer {
        self.check_next_hub(mac, now)?;
        let since = parameter(query, "since").and_then(|time| time.parse().ok());
        let since = since.map_or(i64::MIN, |time: i64| time.saturating_sub(LATE_READING));
        let after = parameter(query, "after").unwrap_or_default();
        let place: Vec<i64> = after
            .split('.')
            .skip(1)
            .filter_map(|n| n.parse().ok())
            .collect();
        let mut archive = Archive {
            phone: self.serves_phones,
            macs: Vec::new(),
            samples: Vec::new(),
            usage: Vec::new(),
            next: None,
        };
        match (after.get(..1).unwrap_or_default(), place[..].as_ref()) {
            ("u", [revision]) => {
                let (usage, next) = self.db.copied_usage(*revision)?;
                archive.usage = usage;
                archive.next = next.map(|revision| format!("u.{revision}"));
            }
            (start, place) => {
                let place = match (start, place) {
                    ("s", [series, time]) => (*series, *time),
                    ("", []) => {
                        archive.macs = self.db.copied_macs()?;
                        archive.macs.retain(|copied| copied.id != mac);
                        (0, 0)
                    }
                    _ => return Err(BAD_REQUEST),
                };
                let (samples, next) = self.db.copied_samples(place, since)?;
                archive.samples = samples;
                archive.next = Some(match next {
                    Some((series, time)) => format!("s.{series}.{time}"),
                    None => "u.0".into(),
                });
            }
        }
        Ok(json(StatusCode::OK, &archive))
    }

    /// The other Mac is the hub from here on.
    pub fn hand_over(
        &mut self,
        device: &Device,
        body: &[u8],
        now: i64,
    ) -> std::result::Result<(), Failure> {
        #[derive(Deserialize)]
        struct Offer {
            origin: String,
            token: String,
        }
        let mac = device.mac.clone().unwrap_or_default();
        self.check_next_hub(&mac, now)?;
        if self.moved.is_some() {
            // The answer to the first time was lost.
            return Ok(());
        }
        let offer: Offer = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        crate::http::published_host(&offer.origin).ok_or(BAD_REQUEST)?;
        let moved = Moved {
            id: mac,
            name: device.name.clone(),
            origin: offer.origin,
            token: Some(offer.token),
        };
        self.db.connection.execute(
            "INSERT INTO moved(id, name, origin, token, at) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![moved.id, moved.name, moved.origin, moved.token, now],
        )?;
        crate::log(format_args!("the hub has moved"));
        self.moved = Some(moved);
        self.hub_move = None;
        self.out.extend(self.codes.cancel().map(Outgoing::Pairing));
        self.tell_moved();
        Ok(())
    }

    /// The other Mac can't be the hub.
    pub fn give_up_move(&mut self, mac: &str, body: &[u8]) -> std::result::Result<(), Failure> {
        #[derive(Deserialize)]
        struct Reason {
            message: String,
        }
        let reason: Reason = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        if self.is_next_hub(mac)
            && let Some(known) = &mut self.hub_move
        {
            known.problem = Some(reason.message);
        }
        Ok(())
    }

    /// What every Mac gets once the hub is elsewhere.
    pub fn moved_answer(&self) -> Option<Answer> {
        #[derive(Serialize)]
        struct Elsewhere<'a> {
            code: &'a str,
            error: &'a str,
            hub: Moved,
        }
        let hub = Moved {
            token: None,
            ..self.moved.clone()?
        };
        let elsewhere = Elsewhere {
            code: "moved",
            error: "The hub is another Mac now.",
            hub,
        };
        Some(Ok(json(StatusCode::GONE, &elsewhere)))
    }

    // MARK: On the next hub

    pub fn begin_taking_over(&mut self, hub: Moved, now: i64) -> Result<()> {
        self.db.start_over()?;
        self.moved = None;
        self.hub_move = None;
        let token = pair::token();
        let device = Device {
            id: pair::uuid(),
            name: hub.name,
            named_at: 0,
            can_change: false,
            mac: Some(hub.id),
            created_at: now,
            last_seen_at: now,
        };
        self.db.add_device(&device, &pair::hash(&token), None)?;
        self.know_macs()?;
        self.out.push(Outgoing::Hub(HubStep::Begun { token }));
        Ok(())
    }

    pub fn take_page(&mut self, page: Page) -> Result<()> {
        let own = self.mac.id.clone();
        for mac in page.archive.macs.iter().filter(|mac| mac.id != own) {
            let Some(hash) = pair::unhex(&mac.token_hash) else {
                continue;
            };
            if self.db.device_by_token(&hash)?.is_some() {
                continue;
            }
            let device = Device {
                id: pair::uuid(),
                name: mac.name.clone(),
                named_at: mac.named_at,
                can_change: false,
                mac: Some(mac.id.clone()),
                created_at: mac.created_at,
                last_seen_at: mac.last_seen_at,
            };
            self.db.add_device(&device, &hash, None)?;
        }
        if !page.archive.macs.is_empty() {
            self.know_macs()?;
        }
        self.db.take_history(&own, &page.archive)?;
        self.out.push(Outgoing::Hub(HubStep::Taken));
        if page.archive.next.is_none() {
            self.send_devices()?;
        }
        Ok(())
    }

    pub fn stop_taking_over(&mut self) -> Result<()> {
        self.db.start_over()?;
        self.know_macs()?;
        self.send_devices()
    }

    // MARK: Adding Macs from any of them

    pub fn invite(&mut self, now: i64) -> Answer {
        #[derive(Serialize)]
        struct Invitation {
            code: String,
            expires_at: i64,
        }
        self.expire_code(now);
        // The app shows the code before, which ends now.
        self.out.extend(self.codes.cancel().map(Outgoing::Pairing));
        match self.codes.start(Guest::Mac, now) {
            crate::channel::Pairing::Code {
                code, expires_at, ..
            } => Ok(json(StatusCode::OK, &Invitation { code, expires_at })),
            crate::channel::Pairing::Ended { .. } => unreachable!("a new code works"),
        }
    }

    // MARK: Names

    /// Gives a Mac a name that its user chose, here or on another one. It learns it from the news.
    pub fn rename(
        &mut self,
        mac: &str,
        name: &str,
        named_at: Option<i64>,
        now: i64,
    ) -> std::result::Result<(), Failure> {
        let name = crate::macs::mac_name(name).ok_or(BAD_REQUEST)?;
        if mac == self.mac.id {
            self.named_at = named_at.unwrap_or(now.max(self.named_at + 1));
            self.mac.name = name;
            if named_at.is_none() {
                self.out.push(Outgoing::Renamed {
                    name: self.mac.name.clone(),
                    named_at: self.named_at,
                });
            }
            return Ok(());
        }
        let other = self.others.get_mut(mac).ok_or(NOT_FOUND)?;
        let named_at = now.max(other.named_at + 1);
        self.db.rename_device(&other.device, &name, named_at)?;
        (other.name, other.named_at) = (name, named_at);
        self.send_devices()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channel::Mac;
    use crate::db::tests::sample;
    use crate::http::tests::{Got, MAC, NOW, REMOTE, Server, fails};
    use serde_json::json;

    const MINI: &str = MAC;
    const BOOK: &str = "9c2f6f0e-2222-4c55-8a7b-0d5c1c1f2a12";
    const STUDIO: &str = "9c2f6f0e-3333-4c55-8a7b-0d5c1c1f2a13";
    const ORIGIN: &str = "https://book.example.ts.net:8443";

    fn send(server: &mut Server, token: &str, method: &str, path: &str, body: Value) -> Got {
        let host = server.state.published.clone().unwrap();
        let token = format!("Bearer {token}");
        let headers = [("host", host.as_str()), ("authorization", &token)];
        let body = if body.is_null() {
            String::new()
        } else {
            body.to_string()
        };
        server.send(method, &format!("/api/v1/mac{path}"), &headers, &body)
    }

    /// Connects a Mac to the server and returns its token.
    fn connect(server: &mut Server, id: &str, name: &str) -> String {
        server.sent();
        server.tell(r#"{"type":"pair_start","mac":true}"#);
        let code = server.sent()[0]["code"].clone();
        let body = json!({"protocol": 1, "code": code, "mac": {"id": id, "name": name}});
        let headers = [("host", REMOTE)];
        let got = server.send("POST", "/api/v1/mac/pair", &headers, &body.to_string());
        got.json()["token"].as_str().unwrap().into()
    }

    fn report(server: &mut Server, token: &str, name: &str, named_at: i64, can_move: bool) -> Got {
        let body = json!({"protocol": 1, "now": server.now, "name": name, "named_at": named_at,
            "can_move": can_move, "is_all": true});
        send(server, token, "PUT", "/state", body)
    }

    fn updates(server: &mut Server, id: &str, token: &str) -> Got {
        server.state.is_waiting(id, server.now);
        send(server, token, "GET", "/updates", Value::Null)
    }

    /// The program on another Mac, which isn't a hub yet.
    fn book() -> Server {
        let mac = Mac {
            id: BOOK.into(),
            name: "MacBook".into(),
        };
        let mut server = Server {
            state: State::new(Db::in_memory(), mac, Some(49300)),
            now: NOW,
        };
        server.tell(&json!({"type": "publish", "origin": ORIGIN}).to_string());
        server
    }

    fn store(server: &Server, account: &str, mac: &str, at: &str, used: f64) {
        let db = &server.state.db.connection;
        Db::store(
            db,
            account,
            "weekly",
            mac,
            &sample(at, used),
            OnConflict::Keep,
        )
        .unwrap();
    }

    fn count(server: &Server, table: &str) -> i64 {
        let sql = format!("SELECT count(*) FROM {table}");
        let db = &server.state.db.connection;
        db.query_row(&sql, [], |row| row.get(0)).unwrap()
    }

    /// Copies everything as the app does, and says in how many parts.
    fn copy(from: &mut Server, token: &str, to: &mut Server, since: &str) -> usize {
        let (mut after, mut parts) = (String::new(), 0);
        loop {
            let path = format!("/hub/archive?after={after}{since}");
            let got = send(from, token, "GET", &path, Value::Null);
            assert_eq!(got.status, 200);
            to.sent();
            to.tell(&json!({"type": "take_page", "archive": got.json()}).to_string());
            assert_eq!(to.sent()[0], json!({"type": "hub", "step": "taken"}));
            parts += 1;
            match got.json()["next"].as_str() {
                Some(next) => after = next.into(),
                None => return parts,
            }
        }
    }

    fn take_over(to: &mut Server) -> String {
        to.sent();
        let hub = json!({"id": MINI, "name": "Mac mini", "origin": format!("https://{REMOTE}")});
        to.tell(&json!({"type": "take_over", "hub": hub}).to_string());
        let begun = to.sent().into_iter().find(|sent| sent["type"] == "hub");
        begun.unwrap()["token"].as_str().unwrap().into()
    }

    /// A hub with two Macs, of which one is off.
    fn hub() -> (Server, String, String) {
        let mut mini = Server::new();
        let studio = connect(&mut mini, STUDIO, "Studio");
        assert_eq!(report(&mut mini, &studio, "Studio", 0, true).status, 200);
        let usage = json!({"days": [[20000, [["s"]]]], "all_days": [20000]});
        assert_eq!(send(&mut mini, &studio, "PUT", "/usage", usage).status, 200);
        let book = connect(&mut mini, BOOK, "MacBook");
        assert_eq!(report(&mut mini, &book, "MacBook", 0, true).status, 200);
        assert_eq!(updates(&mut mini, BOOK, &book).status, 200);
        (mini, book, studio)
    }

    #[test]
    fn the_hub_moves_with_its_history_and_its_macs() {
        let (mut mini, book_token, studio_token) = hub();
        let own = count(&mini, "sample");
        for day in 0..9000 {
            let series = if day % 2 == 0 { "claude:a" } else { "claude:b" };
            let db = &mini.state.db.connection;
            let mut one = sample("2026-01-01T00:00Z", 1.0);
            one.fetched_at += day * 60;
            Db::store(db, series, "weekly", STUDIO, &one, OnConflict::Keep).unwrap();
        }
        let mut next = book();
        store(&next, "claude:a", BOOK, "2026-12-01T00:00Z", 7.0);

        let asked = send(&mut mini, &book_token, "PUT", "/hub", json!({"mac": BOOK}));
        assert_eq!(asked.status, 200);
        let news = updates(&mut mini, BOOK, &book_token).json();
        assert_eq!(
            (&news["take_over"], &news["move"]["to"]),
            (&json!(true), &json!(BOOK))
        );
        assert_eq!(
            updates(&mut mini, STUDIO, &studio_token).json()["take_over"],
            false
        );

        let token = take_over(&mut next);
        assert_eq!(copy(&mut mini, &book_token, &mut next, ""), 4);
        assert_eq!(count(&next, "sample"), own + 9000 + 1);
        // Something new comes in before the end.
        store(&mini, "claude:c", MINI, "2026-12-27T00:00Z", 5.0);
        let offer = json!({"origin": ORIGIN, "token": token});
        for _ in 0..2 {
            let done = send(
                &mut mini,
                &book_token,
                "POST",
                "/hub/hand-over",
                offer.clone(),
            );
            assert_eq!(done.status, 200);
        }
        let told = mini
            .sent()
            .into_iter()
            .filter(|sent| sent["type"] == "moved");
        assert_eq!(
            told.collect::<Vec<_>>(),
            [
                json!({"type": "moved", "id": BOOK, "name": "MacBook", "origin": ORIGIN, "token": token})
            ]
        );
        copy(&mut mini, &book_token, &mut next, &format!("&since={NOW}"));
        assert_eq!(count(&next, "sample"), own + 9000 + 2, "nothing is lost");
        assert!(next.state.db.usage_news(BOOK, "").unwrap().is_last);
        assert_eq!(count(&next, "usage"), 1);

        // The Mac that was off learns the way and connects with the token it has.
        let elsewhere = updates(&mut mini, STUDIO, &studio_token);
        assert_eq!(elsewhere.code(), fails(410, "moved"));
        assert_eq!(
            elsewhere.json()["hub"],
            json!({"id": BOOK, "name": "MacBook", "origin": ORIGIN})
        );
        for (id, token) in [(STUDIO, &studio_token), (MINI, &token)] {
            assert_eq!(updates(&mut next, id, token).status, 200);
        }
        let left = send(&mut mini, &studio_token, "DELETE", "", Value::Null);
        assert_eq!(left.status, 200);
        assert_eq!(
            updates(&mut mini, STUDIO, &studio_token).code(),
            fails(401, "not_paired")
        );
    }

    #[test]
    fn nobody_else_gets_the_history() {
        let (mut mini, book_token, studio_token) = hub();
        let archive = |server: &mut Server, token: &str| {
            send(server, token, "GET", "/hub/archive", Value::Null).code()
        };
        assert_eq!(archive(&mut mini, &book_token), fails(409, "not_moving"));
        mini.tell(&json!({"type": "move_hub", "mac": BOOK}).to_string());
        assert_eq!(archive(&mut mini, &book_token).0, 200);
        assert_eq!(archive(&mut mini, &studio_token), fails(409, "not_moving"));
        let offer = json!({"origin": ORIGIN, "token": "x"});
        let taken = send(&mut mini, &studio_token, "POST", "/hub/hand-over", offer);
        assert_eq!(taken.code(), fails(409, "not_moving"));
        let plain = json!({"origin": "http://a", "token": "x"});
        let refused = send(&mut mini, &book_token, "POST", "/hub/hand-over", plain);
        assert_eq!(refused.status, 400);
        assert!(mini.state.moved.is_none());
    }

    #[test]
    fn a_move_that_fails_leaves_the_hub_where_it_is() {
        let (mut mini, book_token, studio_token) = hub();
        let ask = |server: &mut Server, mac: &str| {
            send(server, &book_token, "PUT", "/hub", json!({ "mac": mac })).code()
        };
        assert_eq!(ask(&mut mini, STUDIO), fails(409, "offline"));
        assert_eq!(ask(&mut mini, MINI), fails(404, "not_found"));
        updates(&mut mini, STUDIO, &studio_token);
        report(&mut mini, &studio_token, "Studio", 0, false);
        assert_eq!(ask(&mut mini, BOOK), fails(409, "old_version"));
        report(&mut mini, &studio_token, "Studio", 0, true);
        assert_eq!(ask(&mut mini, BOOK).0, 200);
        assert_eq!(ask(&mut mini, BOOK), fails(409, "moving"));

        let reason = json!({"message": "No address."});
        send(&mut mini, &book_token, "POST", "/hub/give-up", reason);
        let news = updates(&mut mini, STUDIO, &studio_token).json();
        assert_eq!(news["move"]["problem"], "No address.");
        assert_eq!(ask(&mut mini, BOOK).0, 200);
        mini.now += MOVE_WITHIN;
        let news = updates(&mut mini, BOOK, &book_token).json();
        assert_eq!(news["take_over"], false);
        assert!(news["move"]["problem"].is_string());

        // What was copied is dropped, but not the readings.
        let mut next = book();
        take_over(&mut next);
        assert_eq!(count(&next, "device"), 1);
        next.tell(r#"{"type":"stop_taking_over"}"#);
        assert_eq!(count(&next, "device"), 0);
    }

    #[test]
    fn the_way_to_the_new_hub_is_kept_until_it_is_not_needed() {
        let (mut mini, book_token, _) = hub();
        mini.tell(&json!({"type": "move_hub", "mac": BOOK}).to_string());
        let offer = json!({"origin": ORIGIN, "token": "secret"});
        send(&mut mini, &book_token, "POST", "/hub/hand-over", offer);
        let tells = |server: &mut Server, forwards| {
            server.state.moved = None;
            server.sent();
            server.state.find_moved(forwards, NOW).unwrap();
            server.sent().iter().any(|sent| sent["type"] == "moved")
        };
        // The app ended before it could connect.
        assert!(tells(&mut mini, false));
        assert!(tells(&mut mini, true));
        mini.tell(r#"{"type":"followed"}"#);
        assert!(!tells(&mut mini, true));
        assert!(mini.state.moved.is_some());
        assert_eq!(count(&mini, "device"), 2);
        mini.state.find_moved(true, NOW + FORWARD_FOR).unwrap();
        assert_eq!(count(&mini, "device"), 0);
        // It is a hub of its own again.
        mini.state.moved = None;
        mini.state.find_moved(false, NOW).unwrap();
        assert!(mini.state.moved.is_none());
        assert_eq!(count(&mini, "moved"), 0);
    }

    #[test]
    fn the_name_that_was_chosen_last_counts() {
        let (mut mini, book_token, studio_token) = hub();
        let name = |server: &mut Server, mac: &str, name: &str| {
            let body = json!({"mac": mac, "name": name});
            send(server, &book_token, "PUT", "/name", body).status
        };
        assert_eq!(name(&mut mini, STUDIO, "Desk"), 200);
        let own = updates(&mut mini, STUDIO, &studio_token).json()["own"].clone();
        assert_eq!(own, json!({"name": "Desk", "named_at": NOW}));
        // It hasn't heard of that yet.
        report(&mut mini, &studio_token, "Studio", 0, true);
        assert_eq!(mini.state.others[STUDIO].name, "Desk");
        report(&mut mini, &studio_token, "Office", NOW + 5, true);
        assert_eq!(mini.state.others[STUDIO].name, "Office");
        assert_eq!(name(&mut mini, STUDIO, "Desk"), 200);
        assert_eq!(mini.state.others[STUDIO].named_at, NOW + 6);

        mini.sent();
        assert_eq!(name(&mut mini, MINI, "Hub"), 200);
        assert!(
            mini.sent()
                .contains(&json!({"type": "renamed", "name": "Hub", "named_at": NOW}))
        );
        assert_eq!(
            updates(&mut mini, STUDIO, &studio_token).json()["macs"][0]["name"],
            "Hub"
        );
        assert_eq!(name(&mut mini, STUDIO, " \n"), 400);
        assert_eq!(name(&mut mini, "x", "X"), 404);
    }

    #[test]
    fn any_mac_can_invite_another() {
        let (mut mini, book_token, _) = hub();
        mini.tell(r#"{"type":"pair_start","can_change":true}"#);
        mini.sent();
        let got = send(&mut mini, &book_token, "POST", "/invite", Value::Null).json();
        assert_eq!(got["expires_at"], NOW + 600);
        assert!(
            mini.sent()
                .contains(&json!({"type": "pairing", "ended": "cancelled"}))
        );
        let pair = |server: &mut Server, code: &Value| {
            let mac = json!({"id": "9c2f6f0e-4444-4c55-8a7b-0d5c1c1f2a14", "name": "Air"});
            let body = json!({"protocol": 1, "code": code, "mac": mac}).to_string();
            let headers = [("host", REMOTE)];
            server
                .send("POST", "/api/v1/mac/pair", &headers, &body)
                .status
        };
        assert_eq!(pair(&mut mini, &got["code"]), 200);
        let got = send(&mut mini, &book_token, "POST", "/invite", Value::Null).json();
        send(&mut mini, &book_token, "DELETE", "/invite", Value::Null);
        assert_eq!(pair(&mut mini, &got["code"]), 410);
    }
}
