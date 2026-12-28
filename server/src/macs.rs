//! The other Macs: what they report, what they learn about each other, and changes from one to another. Their
//! CrossBar connects to this server; nothing here ever connects to them.
use crate::changes::{Change, Wish};
use crate::channel::{Account, Busy, Costs, Kind, Mac, Outcome, Outgoing, PROTOCOL, Seat, Seats};
use crate::db::{Device, describe};
use crate::http::{Answer, BAD_REQUEST, Failure, NOT_FOUND, NOT_READY, OTHER_VERSION, SAME_MAC};
use crate::http::{
    BUSY, ID_REUSED, MACS_OFF, OFFLINE, STARTING, TOO_LATE, json, nothing_new, parameter,
};
use crate::hub::Move;
use crate::limits;
use crate::pair::{self, Guest};
use crate::state::State;
use crate::usage::Usage;
use hyper::{Method, StatusCode};
use serde::{Deserialize, Serialize};
use serde_json::{Value, to_value};
use std::collections::BTreeMap;

/// A Mac asks for news again after 25 seconds at most. After this long without that it is gone.
const ONLINE_FOR: i64 = 40;
/// Clocks further apart than this are set right.
const CLOCK_DIFFERENCE: i64 = 120;
const LONGEST_MAC_NAME: usize = 100;

/// Another Mac, as far as it has reported.
#[derive(Default)]
pub struct Other {
    /// Its entry among the devices.
    pub device: String,
    pub name: String,
    /// When a user chose the name, or 0.
    pub named_at: i64,
    /// Whether its CrossBar can follow the hub to another Mac.
    pub can_move: bool,
    pub accounts: Vec<Account>,
    pub seats: Option<Seats>,
    pub costs: Costs,
    last_seen_at: i64,
    /// When it last asked for news since this server started.
    asked_at: Option<i64>,
    /// Whether it has told everything since this server started, and not only a part that changed.
    is_known: bool,
}

impl Other {
    pub fn is_online(&self, now: i64) -> bool {
        self.asked_at.is_some_and(|time| now < time + ONLINE_FOR)
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn last_seen_at(&self) -> i64 {
        self.asked_at.unwrap_or(self.last_seen_at)
    }
}

/// A Mac as the others see it.
#[derive(Serialize)]
struct MacView<'a> {
    id: &'a str,
    name: &'a str,
    online: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_seen_at: Option<i64>,
    apps: &'a [Seat],
    #[serde(skip_serializing_if = "Option::is_none")]
    busy: Option<&'a Busy>,
    /// What it calls the accounts of its apps.
    names: BTreeMap<&'a str, &'a str>,
}

impl<'a> MacView<'a> {
    fn new(
        id: &'a str,
        name: &'a str,
        last_seen_at: Option<i64>,
        seats: Option<&'a Seats>,
        accounts: &'a [Account],
    ) -> Self {
        let apps = seats.map_or(&[][..], |seats| &seats.apps);
        let uses = |key: &str| {
            apps.iter().any(|app| {
                let mut keys = app.current.iter().chain(&app.ready).chain(&app.ended);
                keys.any(|other| other == key)
            })
        };
        let names = accounts.iter().filter(|account| uses(&account.key));
        Self {
            id,
            name,
            online: last_seen_at.is_none(),
            last_seen_at,
            apps,
            busy: seats.and_then(|seats| seats.busy.as_ref()),
            names: names
                .map(|account| (account.key.as_str(), account.name.as_str()))
                .collect(),
        }
    }
}

#[derive(Debug, PartialEq)]
pub enum MacRoute {
    Pair,
    State,
    Usage,
    Updates,
    Request(String),
    Change(String),
    Leave,
    /// Names a Mac.
    Name,
    /// Makes a code for one more Mac.
    Invite,
    /// Makes another Mac the hub.
    Hub,
    /// What the next hub copies.
    Archive,
    HandOver,
    GiveUp,
}

impl State {
    /// Takes the Macs from the database, and keeps what the known ones have reported.
    pub fn know_macs(&mut self) -> rusqlite::Result<()> {
        let mut before = std::mem::take(&mut self.others);
        for device in self.db.devices()? {
            let Some(mac) = device.mac else { continue };
            let mut other = before.remove(&mac).unwrap_or_default();
            if other.device != device.id {
                // It was connected again, perhaps after its CrossBar was installed anew.
                other = Other::default();
            }
            (other.device, other.name) = (device.id, device.name);
            other.named_at = device.named_at;
            other.last_seen_at = device.last_seen_at;
            self.others.insert(mac, other);
        }
        let macs = self.others.keys().chain([&self.mac.id]);
        self.db
            .keep_usage(&macs.map(String::as_str).collect::<Vec<_>>())
    }

    /// Tells the app about the other Macs if anything about them changed.
    pub fn tell_macs(&mut self, now: i64) {
        self.settle_move(now);
        if !self.serves_macs || (self.others.is_empty() && self.told.is_null()) {
            return;
        }
        let view = serde_json::json!({
            "macs": self.others_of(&self.mac.id, now),
            "changes": self.requests.asked_by(&self.mac.id),
            "move": self.hub_move,
        });
        if view != self.told {
            self.told = view.clone();
            self.out.push(Outgoing::Macs(view));
        }
        if let Err(error) = self.tell_usage() {
            crate::log(format_args!("database error: {}", describe(&error)));
        }
    }

    fn tell_usage(&mut self) -> rusqlite::Result<()> {
        let last = self.db.usage_revision(&self.mac.id)?;
        while self.told_usage.as_ref() != Some(&last) {
            let known = self.told_usage.take().unwrap_or_default();
            let news = self.db.usage_news(&self.mac.id, &known)?;
            self.told_usage = Some(news.revision.clone());
            self.out.push(Outgoing::Usage(news));
        }
        Ok(())
    }

    /// Every Mac but this one.
    fn others_of(&self, mac: &str, now: i64) -> Vec<MacView<'_>> {
        let own = (self.mac.id != mac).then(|| {
            let seats = self.seats.as_ref();
            MacView::new(&self.mac.id, &self.mac.name, None, seats, &self.accounts)
        });
        let others = self.others.iter().filter(|(id, _)| *id != mac);
        let others = others.map(|(id, other)| {
            let last_seen = (!other.is_online(now)).then(|| other.last_seen_at());
            let seats = other.seats.as_ref();
            MacView::new(id, &other.name, last_seen, seats, &other.accounts)
        });
        own.into_iter().chain(others).collect()
    }

    // MARK: All Macs together

    /// The accounts of this Mac in its order, then those only another Mac has. Of several readings of an account
    /// the last one counts, as a whole.
    pub fn all_accounts(&self) -> Vec<Account> {
        let mut all = self.accounts.clone();
        for account in self.others.values().flat_map(|other| &other.accounts) {
            match all.iter_mut().find(|known| known.key == account.key) {
                Some(known) if account.fetched_at > known.fetched_at => {
                    let name = std::mem::take(&mut known.name);
                    *known = Account {
                        name,
                        ..account.clone()
                    };
                }
                Some(_) => {}
                None => all.push(account.clone()),
            }
        }
        all
    }

    /// What all Macs spent. The very same cost at the same time on two Macs comes from a copied log.
    pub fn all_costs(&self) -> Costs {
        let mut steps: BTreeMap<(&str, i64), Vec<f64>> = BTreeMap::new();
        let others = self.others.values().map(|other| &other.costs);
        for costs in std::iter::once(&self.costs).chain(others) {
            for (provider, spent) in costs {
                for (start, dollars) in spent {
                    let known = steps.entry((provider, *start)).or_default();
                    if !known.iter().any(|other| (other - dollars).abs() < 1e-9) {
                        known.push(*dollars);
                    }
                }
            }
        }
        let mut all = Costs::new();
        for ((provider, start), dollars) in steps {
            all.entry(provider.into())
                .or_default()
                .push((start, dollars.iter().sum()));
        }
        all
    }

    /// The Macs to ask for new readings: this one, and those that have an account it doesn't.
    pub fn readers(&self, now: i64) -> Vec<String> {
        let has = |key: &str| self.accounts.iter().any(|account| account.key == key);
        let others = self.others.iter().filter(|(_, other)| {
            other.is_online(now) && other.accounts.iter().any(|account| !has(&account.key))
        });
        std::iter::once(&self.mac.id)
            .chain(others.map(|(id, _)| id))
            .cloned()
            .collect()
    }

    // MARK: Changes

    /// Starts a change on any Mac. `by` is the Mac that asks, or nothing for a phone. Says whether it is new.
    pub fn ask(
        &mut self,
        id: &str,
        wish: Wish,
        by: Option<String>,
        now: i64,
    ) -> Result<(bool, &Change), Failure> {
        if let Some(change) = self.requests.change(id) {
            if change.wish != wish || change.by != by {
                return Err(ID_REUSED);
            }
            return Ok((false, self.requests.change(id).ok_or(NOT_FOUND)?));
        }
        let is_own = wish.mac == self.mac.id;
        let seats = if is_own {
            self.seats.as_ref().ok_or(STARTING)?
        } else {
            let other = self.others.get(&wish.mac).ok_or(NOT_FOUND)?;
            if !other.is_online(now) {
                return Err(OFFLINE);
            }
            other.seats.as_ref().ok_or(STARTING)?
        };
        let seat = seats.apps.iter().find(|seat| seat.app == wish.app);
        if !seat.ok_or(NOT_FOUND)?.ready.contains(&wish.account_id) {
            return Err(NOT_READY);
        }
        if self.requests.is_changing(&wish.mac, &wish.app) {
            return Err(BUSY);
        }
        crate::log(format_args!("change {}: sent", &id[..8]));
        if is_own {
            self.request(id.into(), wish.kind(), now);
        }
        Ok((true, self.requests.add(id.into(), wish, by, now)))
    }

    /// This Mac's user asks for a change on another one. The app learns how it goes from `macs`.
    pub fn change_elsewhere(&mut self, id: String, wish: Wish, now: i64) {
        if !pair::is_uuid(&id) {
            return;
        }
        let by = Some(self.mac.id.clone());
        if let Err(failure) = self.ask(&id, wish.clone(), by.clone(), now)
            && self.requests.change(&id).is_none()
        {
            self.requests.refuse(id, wish, by, failure.text, now);
        }
    }

    // MARK: Requests of the other Macs

    pub fn connect_mac(&mut self, body: &[u8], now: i64) -> Answer {
        #[derive(Deserialize)]
        struct Typed {
            protocol: u32,
            code: String,
            mac: Mac,
            #[serde(default)]
            named_at: i64,
        }
        #[derive(Serialize)]
        struct Paired<'a> {
            token: &'a str,
            mac: &'a Mac,
        }
        let typed: Typed = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        let id = typed.mac.id.to_lowercase();
        if typed.protocol != PROTOCOL {
            return Err(OTHER_VERSION);
        }
        let name = mac_name(&typed.mac.name)
            .filter(|_| pair::is_uuid(&id))
            .ok_or(BAD_REQUEST)?;
        if id == self.mac.id {
            return Err(SAME_MAC);
        }
        if self.moved.is_some() {
            return Err(MACS_OFF);
        }
        let Guest::Mac = self.enter_code(&typed.code, true, now)? else {
            unreachable!("asked for a Mac's code")
        };
        let token = pair::token();
        let device = Device {
            id: pair::uuid(),
            name,
            named_at: typed.named_at,
            can_change: false,
            mac: Some(id),
            created_at: now,
            last_seen_at: now,
        };
        self.db.add_device(&device, &pair::hash(&token), None)?;
        crate::log(format_args!("connected Mac {}", &device.id[..8]));
        self.know_macs()?;
        self.send_devices()?;
        let paired = Paired {
            token: &token,
            mac: &self.mac,
        };
        Ok(json(StatusCode::OK, &paired))
    }

    /// Answers a connected Mac.
    pub fn answer_mac(
        &mut self,
        route: MacRoute,
        device: Device,
        method: &Method,
        query: &str,
        body: &[u8],
        now: i64,
    ) -> Answer {
        #[derive(Serialize)]
        struct Done {}
        let mac = device.mac.clone().unwrap_or_default();
        self.settle_move(now);
        let goes_on = matches!(
            route,
            MacRoute::Leave | MacRoute::Archive | MacRoute::HandOver
        );
        if !goes_on && let Some(answer) = self.moved_answer() {
            return answer;
        }
        match route {
            MacRoute::Pair => unreachable!("goes without a token"),
            MacRoute::State => self.report(&mac, &device, body, now)?,
            MacRoute::Usage if method == Method::GET => {
                let after = parameter(query, "after").unwrap_or_default();
                return Ok(json(StatusCode::OK, &self.db.usage_news(&mac, &after)?));
            }
            MacRoute::Usage => {
                let usage: Usage = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
                self.db.store_usage(&mac, &usage)?;
            }
            MacRoute::Updates => return self.updates(&mac, query, now),
            MacRoute::Request(id) => self.progress(&mac, id, body, now)?,
            MacRoute::Change(id) => {
                let wish = serde_json::from_slice(body).ok();
                let wish = wish.filter(|_| pair::is_uuid(&id)).ok_or(BAD_REQUEST)?;
                let (is_new, change) = self.ask(&id, wish, Some(mac), now)?;
                let status = if is_new {
                    StatusCode::ACCEPTED
                } else {
                    StatusCode::OK
                };
                return Ok(json(status, change));
            }
            MacRoute::Leave => self.remove(&device.id)?,
            MacRoute::Name => {
                #[derive(Deserialize)]
                struct Named {
                    mac: String,
                    name: String,
                }
                let named: Named = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
                self.rename(&named.mac, &named.name, None, now)?;
            }
            MacRoute::Invite if method == Method::DELETE => {
                self.out.extend(self.codes.cancel().map(Outgoing::Pairing))
            }
            MacRoute::Invite => return self.invite(now),
            MacRoute::Hub => {
                #[derive(Deserialize)]
                struct Next {
                    mac: String,
                }
                let next: Next = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
                self.move_hub(&next.mac, now)?;
            }
            MacRoute::Archive => return self.archive(&mac, query, now),
            MacRoute::HandOver => self.hand_over(&device, body, now)?,
            MacRoute::GiveUp => self.give_up_move(&mac, body)?,
        }
        Ok(json(StatusCode::OK, &Done {}))
    }

    /// Takes what a Mac says about itself. A part that is missing is unchanged.
    fn report(&mut self, mac: &str, device: &Device, body: &[u8], now: i64) -> Result<(), Failure> {
        #[derive(Deserialize)]
        struct Report {
            protocol: u32,
            now: i64,
            name: String,
            #[serde(default)]
            named_at: i64,
            #[serde(default)]
            can_move: bool,
            /// Whether this is all there is to tell, as asked for with `wants_state`.
            #[serde(default)]
            is_all: bool,
            accounts: Option<Vec<Account>>,
            seats: Option<Seats>,
            costs: Option<Costs>,
        }
        let report: Report = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        if report.protocol != PROTOCOL {
            return Err(OTHER_VERSION);
        }
        let name = mac_name(&report.name).ok_or(BAD_REQUEST)?;
        // The name that was chosen last counts, wherever that was.
        let is_newer = report.named_at >= device.named_at;
        if is_newer && (&name, report.named_at) != (&device.name, device.named_at) {
            self.db.rename_device(&device.id, &name, report.named_at)?;
            self.send_devices()?;
        }
        let other = self.others.get_mut(mac).ok_or(NOT_FOUND)?;
        if is_newer {
            (other.name, other.named_at) = (name, report.named_at);
        }
        other.can_move = report.can_move;
        if let Some(mut accounts) = report.accounts {
            let ahead = report.now.saturating_sub(now);
            if ahead.saturating_abs() > CLOCK_DIFFERENCE {
                for account in &mut accounts {
                    for time in [&mut account.fetched_at, &mut account.expires_at] {
                        *time = time.map(|time| time.saturating_sub(ahead));
                    }
                }
            }
            limits::record(&mut self.db, mac, &accounts)?;
            other.accounts = accounts;
        }
        other.is_known |= report.is_all;
        if let Some(seats) = report.seats {
            other.seats = Some(seats);
        }
        if let Some(costs) = report.costs {
            other.costs = costs;
        }
        Ok(())
    }

    /// Notes that a Mac waits for news, which is what makes it online.
    pub fn is_waiting(&mut self, mac: &str, now: i64) {
        if let Some(other) = self.others.get_mut(mac) {
            other.asked_at = Some(now);
        }
    }

    /// What a Mac has to know, unless it knows it already.
    fn updates(&self, mac: &str, query: &str, now: i64) -> Answer {
        #[derive(Serialize)]
        struct Updates<'a> {
            wants_state: bool,
            macs: Vec<MacView<'a>>,
            changes: Vec<&'a Change>,
            requests: Vec<Waiting<'a>>,
            /// The revision of what the others used.
            usage: String,
            /// What this Mac is called.
            own: Own<'a>,
            #[serde(rename = "move")]
            hub_move: Option<&'a Move>,
            /// Whether this Mac is to become the hub.
            take_over: bool,
        }
        #[derive(Serialize)]
        struct Own<'a> {
            name: &'a str,
            named_at: i64,
        }
        #[derive(Serialize)]
        struct Waiting<'a> {
            id: &'a str,
            #[serde(flatten)]
            kind: Kind,
        }
        let other = self.others.get(mac).ok_or(NOT_FOUND)?;
        let waiting = self.requests.waiting_for(mac, now).into_iter();
        let updates = Updates {
            wants_state: !other.is_known,
            macs: self.others_of(mac, now),
            changes: self.requests.asked_by(mac),
            requests: waiting.map(|(id, kind)| Waiting { id, kind }).collect(),
            usage: self.db.usage_revision(mac)?,
            own: Own {
                name: &other.name,
                named_at: other.named_at,
            },
            hub_move: self.hub_move.as_ref(),
            take_over: self.is_next_hub(mac),
        };
        let mut content = to_value(&updates).expect("answers have only text as keys");
        let version = pair::hex(&pair::hash(content.to_string())[..8]);
        if parameter(query, "after").as_deref() == Some(&version) {
            return Ok(nothing_new());
        }
        content["version"] = Value::String(version);
        Ok(json(StatusCode::OK, &content))
    }

    fn progress(&mut self, mac: &str, id: String, body: &[u8], now: i64) -> Result<(), Failure> {
        let mut content: Value = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        if content["status"] == "started" {
            return if self.requests.approve(&id, mac, now) {
                Ok(())
            } else {
                Err(TOO_LATE)
            };
        }
        if !content.is_object() {
            return Err(BAD_REQUEST);
        }
        content["id"] = id.into();
        let outcome: Outcome = serde_json::from_value(content).map_err(|_| BAD_REQUEST)?;
        self.requests.ended(outcome, mac, now);
        Ok(())
    }
}

pub fn mac_name(name: &str) -> Option<String> {
    let name: String = name
        .trim()
        .chars()
        .filter(|character| !character.is_control())
        .take(LONGEST_MAC_NAME)
        .collect();
    (!name.is_empty()).then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channel::tests::{LIMITS, SEATS};
    use crate::http::tests::{Got, ID, LOCAL, MAC, NOW, REMOTE, SEOUL, Server, fails};
    use serde_json::json;

    const MINI: &str = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11";
    const BOOK: &str = "9c2f6f0e-2222-4c55-8a7b-0d5c1c1f2a12";
    const TEAM: &str = "codex:99aabbccddeeff00";

    /// A connected Mac.
    struct Guest {
        id: &'static str,
        token: String,
    }

    impl Guest {
        fn connect(server: &mut Server, id: &'static str, name: &str) -> Self {
            let code = code(server);
            let got = pair(server, &code, id, name);
            assert_eq!(got.status, 200);
            assert_eq!(got.json()["mac"], json!({"id": MAC, "name": "Test Mac"}));
            let token = got.json()["token"].as_str().unwrap().into();
            Self { id, token }
        }

        fn send(&self, server: &mut Server, method: &str, path: &str, body: &str) -> Got {
            let token = format!("Bearer {}", self.token);
            let headers = [("host", REMOTE), ("authorization", token.as_str())];
            server.send(method, &format!("/api/v1/mac{path}"), &headers, body)
        }

        fn report(&self, server: &mut Server, mut parts: Value) -> Got {
            parts["protocol"] = json!(1);
            if parts.get("now").is_none() {
                parts["now"] = json!(server.now);
            }
            if parts.get("name").is_none() {
                parts["name"] = json!("Mac mini");
            }
            self.send(server, "PUT", "/state", &parts.to_string())
        }

        /// Asks for news, as `http::news` does.
        fn updates(&self, server: &mut Server, after: &str) -> Got {
            server.state.is_waiting(self.id, server.now);
            self.send(server, "GET", &format!("/updates?after={after}"), "")
        }

        fn wish(&self, server: &mut Server, id: &str, mac: &str, app: &str, to: &str) -> Got {
            let body = json!({"mac": mac, "app": app, "account_id": to}).to_string();
            self.send(server, "PUT", &format!("/changes/{id}"), &body)
        }

        fn progress(&self, server: &mut Server, id: &str, body: Value) -> Got {
            self.send(
                server,
                "POST",
                &format!("/requests/{id}"),
                &body.to_string(),
            )
        }
    }

    fn code(server: &mut Server) -> String {
        server.sent();
        server.tell(r#"{"type":"pair_start","mac":true}"#);
        let sent = server.sent();
        assert_eq!(
            (&sent[0]["mac"], &sent[0]["can_change"]),
            (&json!(true), &json!(false))
        );
        sent[0]["code"].as_str().unwrap().into()
    }

    fn pair(server: &mut Server, code: &str, id: &str, name: &str) -> Got {
        let body = json!({"protocol": 1, "code": code, "mac": {"id": id, "name": name}});
        let headers = [("host", REMOTE)];
        server.send("POST", "/api/v1/mac/pair", &headers, &body.to_string())
    }

    fn account(key: &str, name: &str, used: i64, at: i64) -> Value {
        json!({"key": key, "provider": key.split(':').next(), "provider_name": "P", "name": name,
            "fetched_at": at, "expires_at": at + 600, "resources": {"weekly": {"kind": "consumption", "unit": "percent",
            "used": used, "limit": 100, "remaining": 100 - used, "utilization": used as f64 / 100.0, "windowSeconds": 604800}}})
    }

    fn seats() -> Value {
        json!({"apps": [{"app": "codex", "presence": "inUse", "current": ["codex:00112233445566aa"],
            "ready": ["codex:00112233445566aa", TEAM], "effect": "restartsApp"}]})
    }

    /// A Mac that has reported and is online.
    fn mini(server: &mut Server) -> Guest {
        let mini = Guest::connect(server, MINI, "Mac mini");
        let accounts = json!([account(TEAM, "Team", 20, NOW)]);
        let got = mini.report(
            server,
            json!({"is_all": true, "accounts": accounts, "seats": seats()}),
        );
        assert_eq!(got.status, 200);
        mini.updates(server, "");
        server.sent();
        mini
    }

    fn last_macs(server: &mut Server) -> Value {
        let mut sent = server.sent();
        sent.retain(|message| message["type"] == "macs");
        sent.pop().unwrap()
    }

    #[test]
    fn a_code_for_a_mac_connects_only_a_mac() {
        let mut server = Server::new();
        let for_mac = code(&mut server);
        assert_eq!(
            server.enter(&for_mac, "").code(),
            fails(403, "wrong_code"),
            "a phone"
        );
        let mini = Guest::connect(&mut server, MINI, "Mac mini");
        let sent = server.sent();
        assert_eq!(sent[0], json!({"type":"pairing","ended":"used"}));
        assert_eq!(sent[1]["devices"][0]["mac"], MINI);
        assert!(!format!("{sent:?}").contains(&mini.token));

        let for_phone = server.code(true);
        let got = pair(&mut server, &for_phone, BOOK, "MacBook");
        assert_eq!(got.code(), fails(403, "wrong_code"));

        let own = code(&mut server);
        let got = pair(&mut server, &own, &MAC.to_uppercase(), "Same");
        assert_eq!(got.code(), fails(409, "same_mac"));
        let other =
            json!({"protocol": 2, "code": own, "mac": {"id": BOOK, "name": "B"}}).to_string();
        let headers = [("host", REMOTE)];
        let got = server.send("POST", "/api/v1/mac/pair", &headers, &other);
        assert_eq!(got.code(), fails(409, "other_version"));
        for (id, name) in [("x", "B"), (BOOK, " \n")] {
            assert_eq!(
                pair(&mut server, &own, id, name).code(),
                fails(400, "bad_request")
            );
        }
        assert_eq!(
            pair(&mut server, &own, BOOK, "MacBook").status,
            200,
            "none of these used the code up"
        );
    }

    #[test]
    fn a_phone_and_a_mac_cannot_use_each_others_token() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let cookie = server.pair(true);
        let as_cookie = cookie.replace(cookie.split('=').nth(1).unwrap(), &mini.token);
        assert_eq!(
            server.get("/api/v1/apps", &as_cookie).code(),
            fails(401, "not_paired")
        );
        let phone = Guest {
            id: MINI,
            token: cookie.split('=').nth(1).unwrap().into(),
        };
        for (method, path) in [
            ("GET", "/updates"),
            ("PUT", "/state"),
            ("GET", "/usage"),
            ("PUT", "/usage"),
            ("DELETE", ""),
        ] {
            assert_eq!(
                phone.send(&mut server, method, path, "{}").code(),
                fails(401, "not_paired"),
                "{path}"
            );
        }
        let bare = [("host", REMOTE)];
        let got = server.send("GET", "/api/v1/mac/updates", &bare, "");
        assert_eq!(got.code(), fails(401, "not_paired"));
    }

    #[test]
    fn browsers_and_unknown_hosts_get_nothing() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let token = format!("Bearer {}", mini.token);
        for extra in [
            ("origin", "https://test-mac.example.ts.net:8443"),
            ("sec-fetch-site", "same-origin"),
        ] {
            let headers = [("host", REMOTE), ("authorization", token.as_str()), extra];
            for path in ["/api/v1/mac/updates", "/api/v1/mac/pair"] {
                let method = if path.ends_with("pair") {
                    "POST"
                } else {
                    "GET"
                };
                let got = server.send(method, path, &headers, "{}");
                assert_eq!(got.code(), fails(403, "forbidden_origin"));
            }
        }
        let headers = [("host", "evil.example"), ("authorization", token.as_str())];
        let got = server.send("GET", "/api/v1/mac/updates", &headers, "");
        assert_eq!(got.code(), fails(403, "forbidden_host"));
        for (method, path) in [
            ("GET", "/state"),
            ("POST", "/updates"),
            ("GET", "/requests/a"),
        ] {
            assert_eq!(
                mini.send(&mut server, method, path, "").code(),
                fails(405, "method_not_allowed")
            );
        }
        for path in ["/", "/requests/", "/requests/a/b", "/changes/", "/x"] {
            assert_eq!(
                mini.send(&mut server, "GET", path, "").code(),
                fails(404, "unknown_path"),
                "{path}"
            );
        }
    }

    #[test]
    fn usage_goes_to_every_other_mac() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let book = Guest::connect(&mut server, BOOK, "MacBook");
        let used = |parts: Value| json!({"days": [[20450, parts]], "all_days": [20450]});
        let news = |sent: Vec<Value>| -> Vec<Value> {
            sent.into_iter().filter(|m| m["type"] == "usage").collect()
        };

        let before = book.updates(&mut server, "").json();
        server.sent();
        let got = mini.send(
            &mut server,
            "PUT",
            "/usage",
            &used(json!([["m"]])).to_string(),
        );
        assert_eq!(got.status, 200);
        let told = news(server.sent());
        assert_eq!(told.len(), 1);
        assert_eq!(
            told[0]["days"],
            json!([{"mac": MINI, "day": 20450, "parts": [["m"]]}])
        );

        let after = book
            .updates(&mut server, before["version"].as_str().unwrap())
            .json();
        assert_ne!(after["usage"], before["usage"], "it hears about it");
        let mut own = used(json!([["own"]]));
        own["type"] = json!("usage");
        server.tell(&own.to_string());
        assert_eq!(
            news(server.sent()),
            Vec::<Value>::new(),
            "the app knows its own"
        );
        let path = format!("/usage?after={}", after["usage"].as_str().unwrap());
        let got = book.send(&mut server, "GET", &path, "").json();
        assert_eq!(
            (&got["is_all"], &got["is_last"]),
            (&json!(false), &json!(true))
        );
        assert_eq!(
            got["days"],
            json!([{"mac": MAC, "day": 20450, "parts": [["own"]]}])
        );
        let all = book.send(&mut server, "GET", "/usage", "").json();
        assert_eq!(
            (&all["is_all"], all["days"].as_array().unwrap().len()),
            (&json!(true), 2)
        );

        for bad in ["", "{}", r#"{"days":[[1,2]],"all_days":[]}"#] {
            let got = mini.send(&mut server, "PUT", "/usage", bad);
            assert_eq!(got.code(), fails(400, "bad_request"));
        }
        mini.send(&mut server, "DELETE", "", "");
        let told = news(server.sent());
        assert_eq!(
            told[0]["days"],
            json!([{"mac": MINI, "day": 20450, "parts": []}])
        );
    }

    #[test]
    fn each_side_can_be_off() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let cookie = server.pair(true);
        server.state.serves_macs = false;
        assert_eq!(mini.updates(&mut server, "").code(), fails(403, "macs_off"));
        assert_eq!(server.get("/api/v1/apps", &cookie).status, 200);
        (server.state.serves_macs, server.state.serves_phones) = (true, false);
        assert_eq!(mini.updates(&mut server, "").status, 200);
        for path in ["/", "/api/v1/apps"] {
            assert_eq!(server.get(path, &cookie).status, 404);
        }
        assert_eq!(server.enter("x", "").status, 404);
    }

    #[test]
    fn everyone_sees_the_other_macs() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let book = Guest::connect(&mut server, BOOK, "MacBook");
        let seen = book.updates(&mut server, "").json();
        assert_eq!(seen["wants_state"], true, "it hasn't reported");
        book.report(&mut server, json!({"accounts": []}));
        let seen = book.updates(&mut server, "").json();
        assert_eq!(seen["wants_state"], true, "that was only a part");
        assert_eq!(seen["macs"][0]["id"], MAC);
        assert_eq!(seen["macs"][0]["busy"]["app"], "codex");
        assert_eq!(
            seen["macs"][0]["names"],
            json!({"claude:0123456789abcdef": "Work", "claude:fedcba9876543210": "Personal"})
        );
        assert_eq!(
            seen["macs"][1],
            json!({"id": MINI, "name": "Mac mini", "online": true, "apps": seats()["apps"], "names": {TEAM: "Team"}})
        );
        assert_eq!(seen["macs"].as_array().unwrap().len(), 2, "not itself");
        let own = mini.updates(&mut server, "").json();
        assert_eq!(own["wants_state"], false);

        let told = last_macs(&mut server);
        let ids: Vec<_> = told["macs"].as_array().unwrap().iter().collect();
        assert_eq!((ids.len(), &ids[0]["id"]), (2, &json!(MINI)));
        let cookie = server.pair(false);
        let phone = server.get("/api/v1/apps", &cookie).json();
        assert_eq!(phone["macs"][0]["id"], MAC);
        assert_eq!(phone["macs"][1]["name"], "Mac mini");
        assert_eq!(phone["macs"][1]["apps"][0]["accounts"][0]["name"], "Team");
        assert_eq!(phone["macs"][2]["apps"], json!([]));
    }

    #[test]
    fn news_is_sent_once() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let first = mini.updates(&mut server, "").json();
        let version = first["version"].as_str().unwrap();
        let got = mini.updates(&mut server, version);
        assert_eq!((got.status, got.body.len()), (204, 0));
        server.tell(&SEATS.replace("inUse", "unused"));
        let second = mini.updates(&mut server, version);
        assert_eq!(second.status, 200);
        assert_ne!(second.json()["version"], first["version"]);
        server.sent();
        server.tell(&SEATS.replace("inUse", "unused"));
        assert!(server.sent().is_empty(), "nor is the app told twice");
    }

    #[test]
    fn a_mac_that_stops_asking_is_off() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let cookie = server.pair(true);
        server.now += 39;
        assert_eq!(
            server.wish(ID, &cookie, "codex", TEAM).status,
            202,
            "this Mac"
        );
        let id = ID.replace("4a", "5a");
        let wish = |server: &mut Server| {
            let body = json!({"mac": MINI, "app": "codex", "account_id": TEAM}).to_string();
            server.write("PUT", &format!("/api/v1/changes/{id}"), &cookie, &body)
        };
        server.now += 1;
        assert_eq!(wish(&mut server).code(), fails(409, "offline"));
        let phone = server.get("/api/v1/apps", &cookie).json();
        assert_eq!(phone["macs"][1]["online"], false);
        assert!(phone["macs"][1]["last_seen_at"].is_string());
        assert_eq!(phone["macs"][1]["apps"][0]["app"], "codex", "as it was");
        let told = last_macs(&mut server);
        assert_eq!(told["macs"][0]["last_seen_at"], NOW);
        mini.updates(&mut server, "");
        assert_eq!(last_macs(&mut server)["macs"][0]["online"], true);
        assert_eq!(wish(&mut server).status, 202);
    }

    #[test]
    fn a_change_from_a_phone_runs_on_the_other_mac() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let book = Guest::connect(&mut server, BOOK, "MacBook");
        let cookie = server.pair(true);
        server.sent();
        let body =
            json!({"mac": MINI, "app": "codex", "account_id": TEAM, "confirmed_sessions": 2})
                .to_string();
        let path = format!("/api/v1/changes/{ID}");
        assert_eq!(server.write("PUT", &path, &cookie, &body).status, 202);
        let sent = server.sent();
        assert!(
            sent.iter().all(|message| message["type"] != "request"),
            "this Mac has nothing to do: {sent:?}"
        );
        assert_eq!(
            mini.updates(&mut server, "").json()["requests"],
            json!([{"id": ID, "kind": "change", "app": "codex", "account": TEAM, "confirmed_sessions": 2}])
        );
        assert_eq!(book.updates(&mut server, "").json()["requests"], json!([]));
        let start = json!({"status": "started"});
        let got = book.progress(&mut server, ID, start.clone());
        assert_eq!(got.code(), fails(409, "too_late"), "it isn't its own");
        assert_eq!(mini.progress(&mut server, ID, start.clone()).status, 200);
        let got = mini.progress(&mut server, ID, start);
        assert_eq!(got.code(), fails(409, "too_late"), "once");
        let state = |server: &mut Server| server.get(&path, &cookie).json()["state"].clone();
        assert_eq!(state(&mut server), "running");
        let done = json!({"status": "done"});
        book.progress(&mut server, ID, done.clone());
        assert_eq!(state(&mut server), "running");
        assert_eq!(mini.progress(&mut server, ID, done).status, 200);
        assert_eq!(state(&mut server), "done");
        for body in [json!([]), json!({}), json!({"status": "x"})] {
            let got = mini.progress(&mut server, ID, body);
            assert_eq!(got.code(), fails(400, "bad_request"));
        }
    }

    #[test]
    fn a_change_that_waited_too_long_never_starts() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let book = Guest::connect(&mut server, BOOK, "MacBook");
        assert_eq!(book.wish(&mut server, ID, MINI, "codex", TEAM).status, 202);
        server.now += 32;
        let got = mini.progress(&mut server, ID, json!({"status": "started"}));
        assert_eq!(got.code(), fails(409, "too_late"));
        let seen = book.updates(&mut server, "").json();
        assert_eq!(seen["changes"][0]["state"], "expired");
        assert_eq!(mini.updates(&mut server, "").json()["requests"], json!([]));
    }

    #[test]
    fn macs_change_each_other() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        // To this Mac.
        let personal = "claude:fedcba9876543210";
        let wish = |server: &mut Server, id: &str, app: &str, to: &str| {
            mini.wish(server, id, MAC, app, to)
        };
        let other = ID.replace("4a", "5a");
        assert_eq!(wish(&mut server, ID, "claudeApp", personal).status, 202);
        let sent = server.sent();
        assert_eq!(sent[0]["type"], "request");
        assert_eq!(sent[0]["account"], personal);
        assert_eq!(wish(&mut server, ID, "claudeApp", personal).status, 200);
        assert!(server.sent().is_empty(), "sent once");
        for (id, app, to, expected) in [
            (ID, "codex", TEAM, fails(409, "id_reused")),
            (&other, "claudeApp", personal, fails(409, "busy")),
            (&other, "claudeCode", personal, fails(422, "not_ready")),
            (&other, "cursor", personal, fails(404, "not_found")),
            ("x", "codex", TEAM, fails(400, "bad_request")),
        ] {
            assert_eq!(wish(&mut server, id, app, to).code(), expected, "{app}");
        }
        server.tell(&format!(r#"{{"type":"started","id":"{ID}"}}"#));
        server.tell(&format!(
            r#"{{"type":"result","id":"{ID}","status":"failed","message":"No."}}"#
        ));
        let seen = mini.updates(&mut server, "").json();
        assert_eq!(seen["changes"][0]["message"], "No.");
        let cookie = server.pair(true);
        let got = server.wish(ID, &cookie, "claudeApp", personal);
        assert_eq!(got.code(), fails(409, "id_reused"), "a phone's is another");

        // From this Mac's own panel.
        let ask = |server: &mut Server, id: &str, app: &str| {
            server.sent();
            server.tell(&format!(
                r#"{{"type":"change","id":"{id}","mac":"{MINI}","app":"{app}","account_id":"{TEAM}"}}"#
            ));
            last_macs(server)["changes"].clone()
        };
        assert_eq!(ask(&mut server, &other, "codex")[0]["state"], "waiting");
        assert_eq!(
            mini.updates(&mut server, "").json()["requests"][0]["id"],
            other.as_str()
        );
        let third = ID.replace("4a", "6a");
        let changes = ask(&mut server, &third, "cursor");
        assert_eq!(changes[1]["state"], "failed");
        assert!(changes[1]["message"].is_string());
    }

    #[test]
    fn the_last_reading_of_an_account_counts() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let cookie = server.pair(true);
        let work = "claude:0123456789abcdef";
        let limits = |server: &mut Server| {
            let got = server.get("/api/v1/limits?timezone=UTC", &cookie).json();
            let accounts = got["accounts"].as_array().unwrap().clone();
            let used = |account: &Value| account["resources"]["weekly"]["used"].clone();
            let read: Vec<_> = accounts
                .iter()
                .map(|account| (account["account_label"].clone(), used(account)))
                .collect();
            read
        };
        let first = limits(&mut server);
        assert_eq!(first.len(), 4, "with the account only the other Mac has");
        assert_eq!(first[0].1, 31);
        assert_eq!(first[3], (first[3].0.clone(), json!(20)));
        for (at, used) in [(-100, 31), (100, 90)] {
            let accounts = json!([account(work, "Elsewhere", 90, NOW - 1 + at)]);
            mini.report(&mut server, json!({"accounts": accounts}));
            let read = limits(&mut server);
            assert_eq!(read[0], (first[0].0.clone(), json!(used)));
        }
    }

    #[test]
    fn a_wrong_clock_is_set_right() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        for (ahead, stored) in [(100, NOW + 100), (3600, NOW), (-3600, NOW)] {
            let accounts = json!([account(TEAM, "Team", 20, NOW + ahead)]);
            let parts = json!({"now": NOW + ahead, "accounts": accounts});
            assert_eq!(mini.report(&mut server, parts).status, 200);
            let known = server.state.others[MINI].accounts[0].fetched_at;
            assert_eq!(known, Some(stored));
        }
        let parts = json!({"now": i64::MIN, "accounts": [account(TEAM, "Team", 20, NOW)]});
        mini.report(&mut server, parts);
    }

    #[test]
    fn a_part_that_is_missing_is_unchanged_and_a_name_can_change() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        let costs = json!({"claude": [[NOW, 1.5]]});
        mini.report(&mut server, json!({"name": "Mini", "costs": costs}));
        assert_eq!(server.state.db.devices().unwrap()[0].name, "Mini");
        let other = &server.state.others[MINI];
        assert_eq!((other.accounts.len(), other.name()), (1, "Mini"));
        assert!(other.seats.is_some());
        let got = mini.send(&mut server, "PUT", "/state", "{}");
        assert_eq!(got.code(), fails(400, "bad_request"));
        let newer = json!({"protocol": 2, "now": NOW, "name": "Mini"}).to_string();
        let got = mini.send(&mut server, "PUT", "/state", &newer);
        assert_eq!(got.code(), fails(409, "other_version"));
    }

    #[test]
    fn the_same_cost_on_two_macs_counts_once() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        server.tell(r#"{"type":"costs","costs":{"claude":[[600,1.0],[1200,2.0]]}}"#);
        let costs = json!({"claude": [[600, 1.0], [1200, 3.0]], "codex": [[600, 1.0]]});
        mini.report(&mut server, json!({"costs": costs}));
        let all = server.state.all_costs();
        assert_eq!(all["claude"], [(600, 1.0), (1200, 5.0)]);
        assert_eq!(all["codex"], [(600, 1.0)]);
    }

    #[test]
    fn a_refresh_asks_the_macs_that_know_more() {
        let mut server = Server::new();
        let mini = mini(&mut server);
        assert_eq!(server.state.readers(NOW), [MAC, MINI]);
        let known = json!([account("claude:0123456789abcdef", "Work", 1, NOW)]);
        mini.report(&mut server, json!({"accounts": known}));
        assert_eq!(server.state.readers(NOW), [MAC]);
        mini.report(
            &mut server,
            json!({"accounts": [account(TEAM, "Team", 2, NOW)]}),
        );
        assert_eq!(server.state.readers(NOW + 40), [MAC], "it is off");

        let cookie = server.pair(true);
        let path = format!("/api/v1/limits/refresh?{SEOUL}");
        assert_eq!(server.write("POST", &path, &cookie, "").status, 202);
        let requests = mini.updates(&mut server, "").json()["requests"].clone();
        assert_eq!(requests[0]["kind"], "refresh");
        let id = requests[0]["id"].as_str().unwrap();
        let progress = |server: &mut Server, status: &str| {
            mini.progress(server, id, json!({"status": status}))
        };
        assert_eq!(progress(&mut server, "started").status, 200);
        server.tell(&format!(
            r#"{{"type":"result","id":"{id}","status":"done"}}"#
        ));
        let running = |server: &Server| {
            let refresh = server.state.requests.refresh.as_ref().unwrap();
            refresh.is_running(server.now)
        };
        assert!(running(&server));
        assert_eq!(progress(&mut server, "done").status, 200);
        assert!(!running(&server));
    }

    #[test]
    fn a_removed_mac_is_gone_at_once() {
        let mut server = Server::new();
        let first = mini(&mut server);
        let id = server.state.db.devices().unwrap()[0].id.clone();
        server.sent();
        server.tell(&format!(r#"{{"type":"device_remove","id":"{id}"}}"#));
        assert_eq!(last_macs(&mut server)["macs"], json!([]));
        assert_eq!(
            first.updates(&mut server, "").code(),
            fails(401, "not_paired")
        );

        // Connected again, and then a second time without leaving.
        let second = mini(&mut server);
        let third = Guest::connect(&mut server, MINI, "Mac mini");
        assert_eq!(server.state.db.devices().unwrap().len(), 1);
        assert_eq!(second.updates(&mut server, "").status, 401);
        assert_eq!(third.updates(&mut server, "").json()["wants_state"], true);
        assert_eq!(third.send(&mut server, "DELETE", "", "").status, 200);
        assert_eq!(third.updates(&mut server, "").status, 401);
        assert!(server.state.others.is_empty());
    }

    #[test]
    fn one_mac_alone_hears_nothing_of_others() {
        let mut server = Server::new();
        server.tell(LIMITS);
        assert!(
            server
                .sent()
                .iter()
                .all(|message| message["type"] != "macs")
        );
        let got = server.send("GET", "/api/v1/mac/updates", &[("host", LOCAL)], "");
        assert_eq!(got.status, 401);
    }
}
