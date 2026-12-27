//! What phones ask CrossBar to do: reading the limits again and changing an app's account.
use crate::channel::{Outcome, Status};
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
    started: bool,
    ended: bool,
}

impl Refresh {
    pub fn new(id: String, now: i64) -> Self {
        Self {
            id,
            sent_at: now,
            started: false,
            ended: false,
        }
    }

    pub fn is_running(&self, now: i64) -> bool {
        let within = if self.started {
            REFRESH_WITHIN
        } else {
            START_WITHIN
        };
        !self.ended && now < self.sent_at + within
    }

    pub fn is_recent(&self, now: i64) -> bool {
        now < self.sent_at + REFRESH_AGAIN_AFTER
    }
}

/// What a phone asks for.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct Wish {
    pub mac: String,
    pub app: String,
    pub account_id: String,
    #[serde(skip_serializing)]
    pub confirmed_sessions: Option<u64>,
}

/// A change as phones see it.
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

    pub fn is_changing(&self, app: &str) -> bool {
        self.changes
            .values()
            .any(|change| change.wish.app == app && change.is_open())
    }

    pub fn add(&mut self, id: String, wish: Wish, now: i64) -> &Change {
        let change = Change {
            id: id.clone(),
            wish,
            state: ChangeState::Waiting,
            sessions: None,
            title: None,
            message: None,
            confirm: None,
            since: now,
        };
        self.changes.entry(id).insert_entry(change).into_mut()
    }

    pub fn started(&mut self, id: &str, now: i64) {
        if let Some(refresh) = self.refresh.as_mut().filter(|refresh| refresh.id == id) {
            refresh.started = true;
        } else if let Some(change) = self.changes.get_mut(id)
            && matches!(change.state, ChangeState::Waiting | ChangeState::Expired)
        {
            change.enter(ChangeState::Running, now);
        }
    }

    /// A late result still wins over "expired" and "unknown".
    pub fn ended(&mut self, outcome: Outcome, now: i64) {
        if let Some(refresh) = self
            .refresh
            .as_mut()
            .filter(|refresh| refresh.id == outcome.id)
        {
            refresh.ended = true;
            crate::log(format_args!("refresh ended: {:?}", outcome.status));
            return;
        }
        let Some(change) = self.changes.get_mut(&outcome.id) else {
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
        requests.add(ID.into(), wish, 0);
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
        assert!(requests.is_changing("codex") && !requests.is_changing("claudeApp"));
        assert_eq!(state(&mut requests, 32), Some(ChangeState::Expired));
        assert!(!requests.is_changing("codex"));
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
        requests.started(ID, 20);
        assert_eq!(state(&mut requests, 199), Some(ChangeState::Running));
        assert_eq!(state(&mut requests, 200), Some(ChangeState::Unknown));
        requests.started(ID, 201);
        assert_eq!(state(&mut requests, 201), Some(ChangeState::Unknown));
        requests.ended(outcome(r#""status":"done""#), 300);
        assert_eq!(state(&mut requests, 899), Some(ChangeState::Done));
        assert!(requests.change(ID).unwrap().message.is_none());
        assert_eq!(state(&mut requests, 900), None);
    }

    #[test]
    fn a_late_start_or_result_wins() {
        let mut requests = sent();
        requests.settle(40);
        requests.started(ID, 41);
        assert_eq!(state(&mut requests, 41), Some(ChangeState::Running));
        assert!(requests.change(ID).unwrap().message.is_none());

        let mut requests = sent();
        requests.settle(40);
        requests.ended(outcome(r#""status":"failed","message":"No.""#), 41);
        assert_eq!(state(&mut requests, 41), Some(ChangeState::Failed));
        assert_eq!(requests.change(ID).unwrap().message.as_deref(), Some("No."));
        requests.ended(outcome(r#""status":"done""#), 42);
        assert_eq!(
            state(&mut requests, 42),
            Some(ChangeState::Failed),
            "only the first result counts"
        );
    }

    #[test]
    fn a_question_comes_with_its_texts() {
        let mut requests = sent();
        requests.started(ID, 1);
        let texts =
            r#""status":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C""#;
        requests.ended(outcome(texts), 2);
        assert_eq!(
            serde_json::to_value(requests.change(ID)).unwrap(),
            serde_json::json!({"id":ID,"mac":"m","app":"codex","account_id":"codex:a",
                "state":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"})
        );
    }

    #[test]
    fn a_refresh_ends_with_its_result_or_after_a_while() {
        let mut requests = Requests {
            refresh: Some(Refresh::new(ID.into(), 0)),
            ..Default::default()
        };
        let running = |requests: &Requests, now| requests.refresh.as_ref().unwrap().is_running(now);
        assert!(
            running(&requests, 31) && !running(&requests, 32),
            "nobody started it"
        );
        requests.started(ID, 5);
        assert!(running(&requests, 149) && !running(&requests, 150));
        requests.ended(outcome(r#""status":"done""#), 10);
        assert!(!running(&requests, 10));
        let refresh = requests.refresh.unwrap();
        assert!(refresh.is_recent(29) && !refresh.is_recent(30));
    }
}
