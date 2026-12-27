//! What phones and Macs ask CrossBar to do: reading the limits again and changing an app's account.
use crate::channel::{Kind, Outcome, Status};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// CrossBar runs nothing at or after this many seconds.
pub const REQUEST_VALID_FOR: i64 = 30;
/// A little longer than the request is valid, so that "expired" is never said about one that still starts.
const START_WITHIN: i64 = REQUEST_VALID_FOR + 2;
const REFRESH_WITHIN: i64 = 150;
const REFRESH_AGAIN_AFTER: i64 = 30;
const CHANGE_WITHIN: i64 = 180;
const KEEP_FOR: i64 = 600;

/// The last request to read the limits again.
pub struct Refresh {
    pub id: String,
    sent_at: i64,
    /// How far each Mac is that was asked.
    macs: HashMap<String, Reading>,
}

#[derive(Clone, Copy, PartialEq)]
enum Reading {
    Waiting,
    Started,
    Ended,
}

impl Refresh {
    pub fn new(id: String, macs: impl IntoIterator<Item = String>, now: i64) -> Self {
        Self {
            id,
            sent_at: now,
            macs: macs
                .into_iter()
                .map(|mac| (mac, Reading::Waiting))
                .collect(),
        }
    }

    pub fn is_running(&self, now: i64) -> bool {
        self.macs.values().any(|reading| match reading {
            Reading::Waiting => now < self.sent_at + START_WITHIN,
            Reading::Started => now < self.sent_at + REFRESH_WITHIN,
            Reading::Ended => false,
        })
    }

    fn waits_for(&self, mac: &str, now: i64) -> bool {
        self.macs.get(mac) == Some(&Reading::Waiting) && now < self.sent_at + START_WITHIN
    }

    fn enter(&mut self, mac: &str, reading: Reading) {
        if let Some(known) = self.macs.get_mut(mac) {
            *known = reading;
        }
    }

    pub fn is_recent(&self, now: i64) -> bool {
        now < self.sent_at + REFRESH_AGAIN_AFTER
    }
}

/// What a phone or a Mac asks for.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct Wish {
    pub mac: String,
    pub app: String,
    pub account_id: String,
    #[serde(skip_serializing)]
    pub confirmed_sessions: Option<u64>,
}

/// A change as whoever asked for it sees it.
#[derive(Clone, Debug, Serialize)]
pub struct Change {
    pub id: String,
    #[serde(flatten)]
    pub wish: Wish,
    pub state: ChangeState,
    #[serde(skip_serializing_if = "Option::is_none")]
    sessions: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    confirm: Option<String>,
    /// The Mac that asked, or nothing for a phone.
    #[serde(skip)]
    pub by: Option<String>,
    /// When it was sent, started or ended, whichever came last.
    #[serde(skip)]
    since: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ChangeState {
    Waiting,
    Running,
    Done,
    NeedsConfirmation,
    Failed,
    Expired,
    Unknown,
}

impl Wish {
    pub fn kind(&self) -> Kind {
        Kind::Change {
            app: self.app.clone(),
            account: self.account_id.clone(),
            confirmed_sessions: self.confirmed_sessions,
        }
    }
}

impl Change {
    pub fn is_open(&self) -> bool {
        matches!(self.state, ChangeState::Waiting | ChangeState::Running)
    }

    fn enter(&mut self, state: ChangeState, since: i64) {
        crate::log(format_args!("change {}: {state:?}", &self.id[..8]));
        self.state = state;
        self.since = since;
        self.message = match state {
            ChangeState::Expired => Some("CrossBar didn't answer, so nothing was changed.".into()),
            ChangeState::Unknown => {
                Some("CrossBar didn't say how this ended. Check which account is in use.".into())
            }
            _ => None,
        };
    }

    fn settle(&mut self, now: i64) {
        match self.state {
            ChangeState::Waiting if now >= self.since + START_WITHIN => {
                self.enter(ChangeState::Expired, self.since + START_WITHIN);
            }
            ChangeState::Running if now >= self.since + CHANGE_WITHIN => {
                self.enter(ChangeState::Unknown, self.since + CHANGE_WITHIN);
            }
            _ => {}
        }
    }
}

#[derive(Default)]
pub struct Requests {
    pub refresh: Option<Refresh>,
    changes: HashMap<String, Change>,
}

impl Requests {
    /// Ends what took too long and forgets what ended long ago. Call it before anything else.
    pub fn settle(&mut self, now: i64) {
        for change in self.changes.values_mut() {
            change.settle(now);
        }
        self.changes
            .retain(|_, change| change.is_open() || now < change.since + KEEP_FOR);
    }

    pub fn change(&self, id: &str) -> Option<&Change> {
        self.changes.get(id)
    }

    pub fn is_changing(&self, mac: &str, app: &str) -> bool {
        self.changes
            .values()
            .any(|change| change.wish.mac == mac && change.wish.app == app && change.is_open())
    }

    /// The changes a Mac asked for, in a stable order.
    pub fn asked_by(&self, mac: &str) -> Vec<&Change> {
        let mut changes: Vec<&Change> = self
            .changes
            .values()
            .filter(|change| change.by.as_deref() == Some(mac))
            .collect();
        changes.sort_unstable_by(|a, b| a.id.cmp(&b.id));
        changes
    }

    /// What waits for a Mac to start it. Call `settle` first.
    pub fn waiting_for(&self, mac: &str, now: i64) -> Vec<(&str, Kind)> {
        let refresh = self.refresh.iter().filter(|it| it.waits_for(mac, now));
        let mut waiting: Vec<(&str, Kind)> = refresh
            .map(|refresh| (refresh.id.as_str(), Kind::Refresh))
            .collect();
        let changes = self
            .changes
            .values()
            .filter(|change| change.wish.mac == mac && change.state == ChangeState::Waiting);
        waiting.extend(changes.map(|change| (change.id.as_str(), change.wish.kind())));
        waiting.sort_unstable_by(|a, b| a.0.cmp(b.0));
        waiting
    }

    /// Lets another Mac start what waits for it. That works once, and not after the time for it. Call `settle`
    /// first.
    pub fn approve(&mut self, id: &str, mac: &str, now: i64) -> bool {
        if let Some(refresh) = self.refresh.as_mut().filter(|refresh| refresh.id == id) {
            let waits = refresh.waits_for(mac, now);
            if waits {
                refresh.enter(mac, Reading::Started);
            }
            return waits;
        }
        let change = self
            .changes
            .get_mut(id)
            .filter(|change| change.wish.mac == mac && change.state == ChangeState::Waiting);
        if let Some(change) = change {
            change.enter(ChangeState::Running, now);
            return true;
        }
        false
    }

    /// Notes a change that can't even be sent.
    pub fn refuse(&mut self, id: String, wish: Wish, by: Option<String>, reason: &str, now: i64) {
        self.add(id.clone(), wish, by, now);
        if let Some(change) = self.changes.get_mut(&id) {
            change.enter(ChangeState::Failed, now);
            change.message = Some(reason.into());
        }
    }

    pub fn add(&mut self, id: String, wish: Wish, by: Option<String>, now: i64) -> &Change {
        let change = Change {
            id: id.clone(),
            wish,
            state: ChangeState::Waiting,
            sessions: None,
            title: None,
            message: None,
            confirm: None,
            by,
            since: now,
        };
        self.changes.entry(id).insert_entry(change).into_mut()
    }

    /// This Mac's app shares the server's clock, so it decides itself whether it is too late.
    pub fn started(&mut self, id: &str, mac: &str, now: i64) {
        if let Some(refresh) = self.refresh.as_mut().filter(|refresh| refresh.id == id) {
            refresh.enter(mac, Reading::Started);
        } else if let Some(change) = self.changes.get_mut(id)
            && change.wish.mac == mac
            && matches!(change.state, ChangeState::Waiting | ChangeState::Expired)
        {
            change.enter(ChangeState::Running, now);
        }
    }

    /// A late result still wins over "expired" and "unknown".
    pub fn ended(&mut self, outcome: Outcome, mac: &str, now: i64) {
        if let Some(refresh) = self
            .refresh
            .as_mut()
            .filter(|refresh| refresh.id == outcome.id)
        {
            refresh.enter(mac, Reading::Ended);
            crate::log(format_args!("refresh ended: {:?}", outcome.status));
            return;
        }
        let Some(change) = self
            .changes
            .get_mut(&outcome.id)
            .filter(|change| change.wish.mac == mac)
        else {
            return;
        };
        if !change.is_open() && !matches!(change.state, ChangeState::Expired | ChangeState::Unknown)
        {
            return;
        }
        match outcome.status {
            Status::Done => change.enter(ChangeState::Done, now),
            Status::Failed => {
                change.enter(ChangeState::Failed, now);
                change.message = Some(
                    outcome
                        .message
                        .unwrap_or_else(|| "Something went wrong.".into()),
                );
            }
            Status::NeedsConfirmation => {
                change.enter(ChangeState::NeedsConfirmation, now);
                change.sessions = outcome.sessions;
                change.title = outcome.title;
                change.message = outcome.message;
                change.confirm = outcome.confirm;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channel::Incoming;
    use crate::channel::tests::read;

    const ID: &str = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01";

    fn outcome(rest: &str) -> Outcome {
        match read(&format!(r#"{{"type":"result","id":"{ID}",{rest}}}"#)) {
            Incoming::Result(outcome) => outcome,
            other => panic!("{other:?}"),
        }
    }

    fn sent() -> Requests {
        let wish = Wish {
            mac: "m".into(),
            app: "codex".into(),
            account_id: "codex:a".into(),
            confirmed_sessions: Some(2),
        };
        let mut requests = Requests::default();
        requests.add(ID.into(), wish, None, 0);
        requests
    }

    fn state(requests: &mut Requests, now: i64) -> Option<ChangeState> {
        requests.settle(now);
        requests.change(ID).map(|change| change.state)
    }

    #[test]
    fn a_change_nobody_starts_expires() {
        let mut requests = sent();
        assert_eq!(state(&mut requests, 31), Some(ChangeState::Waiting));
        assert!(requests.is_changing("m", "codex") && !requests.is_changing("m", "claudeApp"));
        assert_eq!(state(&mut requests, 32), Some(ChangeState::Expired));
        assert!(!requests.is_changing("m", "codex"));
        assert_eq!(
            serde_json::to_value(requests.change(ID)).unwrap(),
            serde_json::json!({"id":ID,"mac":"m","app":"codex","account_id":"codex:a","state":"expired",
                "message":"CrossBar didn't answer, so nothing was changed."})
        );
        assert_eq!(state(&mut requests, 631), Some(ChangeState::Expired));
        assert_eq!(state(&mut requests, 632), None);
    }

    #[test]
    fn a_change_without_a_result_ends_unknown() {
        let mut requests = sent();
        requests.started(ID, "m", 20);
        assert_eq!(state(&mut requests, 199), Some(ChangeState::Running));
        assert_eq!(state(&mut requests, 200), Some(ChangeState::Unknown));
        requests.started(ID, "m", 201);
        assert_eq!(state(&mut requests, 201), Some(ChangeState::Unknown));
        requests.ended(outcome(r#""status":"done""#), "m", 300);
        assert_eq!(state(&mut requests, 899), Some(ChangeState::Done));
        assert!(requests.change(ID).unwrap().message.is_none());
        assert_eq!(state(&mut requests, 900), None);
    }

    #[test]
    fn a_late_start_or_result_wins() {
        let mut requests = sent();
        requests.settle(40);
        requests.started(ID, "m", 41);
        assert_eq!(state(&mut requests, 41), Some(ChangeState::Running));
        assert!(requests.change(ID).unwrap().message.is_none());

        let mut requests = sent();
        requests.settle(40);
        requests.ended(outcome(r#""status":"failed","message":"No.""#), "m", 41);
        assert_eq!(state(&mut requests, 41), Some(ChangeState::Failed));
        assert_eq!(requests.change(ID).unwrap().message.as_deref(), Some("No."));
        requests.ended(outcome(r#""status":"done""#), "m", 42);
        assert_eq!(
            state(&mut requests, 42),
            Some(ChangeState::Failed),
            "only the first result counts"
        );
    }

    #[test]
    fn a_question_comes_with_its_texts() {
        let mut requests = sent();
        requests.started(ID, "m", 1);
        let texts =
            r#""status":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C""#;
        requests.ended(outcome(texts), "m", 2);
        assert_eq!(
            serde_json::to_value(requests.change(ID)).unwrap(),
            serde_json::json!({"id":ID,"mac":"m","app":"codex","account_id":"codex:a",
                "state":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"})
        );
    }

    #[test]
    fn a_refresh_ends_with_its_result_or_after_a_while() {
        let mut requests = Requests {
            refresh: Some(Refresh::new(ID.into(), ["m".into()], 0)),
            ..Default::default()
        };
        let running = |requests: &Requests, now| requests.refresh.as_ref().unwrap().is_running(now);
        assert!(
            running(&requests, 31) && !running(&requests, 32),
            "nobody started it"
        );
        requests.started(ID, "m", 5);
        assert!(running(&requests, 149) && !running(&requests, 150));
        requests.ended(outcome(r#""status":"done""#), "m", 10);
        assert!(!running(&requests, 10));
        let refresh = requests.refresh.unwrap();
        assert!(refresh.is_recent(29) && !refresh.is_recent(30));
    }

    #[test]
    fn another_mac_starts_only_its_own_requests_once_and_in_time() {
        let mut requests = sent();
        assert_eq!(requests.waiting_for("m", 31).len(), 1);
        assert!(requests.waiting_for("other", 0).is_empty());
        assert!(!requests.approve(ID, "other", 1));
        assert!(requests.approve(ID, "m", 1));
        assert!(!requests.approve(ID, "m", 1), "once");
        assert!(requests.waiting_for("m", 1).is_empty());
        requests.ended(outcome(r#""status":"done""#), "other", 2);
        assert_eq!(state(&mut requests, 2), Some(ChangeState::Running));
        requests.ended(outcome(r#""status":"done""#), "m", 2);
        assert_eq!(state(&mut requests, 2), Some(ChangeState::Done));

        let mut requests = sent();
        requests.settle(32);
        assert!(!requests.approve(ID, "m", 32), "too late");

        let mut requests = Requests {
            refresh: Some(Refresh::new(ID.into(), ["m".into(), "n".into()], 0)),
            ..Default::default()
        };
        assert!(requests.approve(ID, "m", 1) && !requests.approve(ID, "m", 1));
        assert!(!requests.approve(ID, "n", 32) && !requests.approve(ID, "o", 1));
        requests.ended(outcome(r#""status":"done""#), "m", 5);
        let refresh = requests.refresh.unwrap();
        assert!(refresh.is_running(31) && !refresh.is_running(32));
    }
}
