//! The messages between CrossBar and this program: one JSON object per line on stdin and stdout.
use crate::changes::Wish;
use crate::db::Device;
use crate::hub::{Archive, Moved};
use crate::usage::{News, Usage};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::io::{self, BufRead, Write};
use tokio::sync::mpsc::{UnboundedReceiver, unbounded_channel};

pub const PROTOCOL: u32 = 1;
const LONGEST_LINE: usize = 4 * 1024 * 1024;

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Incoming {
    Hello(Hello),
    Limits {
        accounts: Vec<Account>,
    },
    Seats(Seats),
    Costs {
        costs: Costs,
    },
    Usage(Usage),
    Publish {
        origin: Option<String>,
    },
    PairStart {
        #[serde(default)]
        can_change: bool,
        /// Whether the code is for another Mac.
        #[serde(default)]
        mac: bool,
    },
    PairCancel,
    /// This Mac's user changes an app's account on another Mac.
    Change {
        id: String,
        #[serde(flatten)]
        wish: Wish,
    },
    DeviceRole {
        id: String,
        can_change: bool,
    },
    DeviceRemove {
        id: String,
    },
    /// A name the user gave this Mac, with the time, or another one.
    Rename {
        mac: String,
        name: String,
        named_at: Option<i64>,
    },
    /// Makes another Mac the hub.
    MoveHub {
        mac: String,
    },
    /// This Mac is connected to the new hub.
    Followed,
    /// This Mac becomes the hub in place of `hub`, whose history comes page by page.
    TakeOver {
        hub: Moved,
    },
    TakePage(Page),
    StopTakingOver,
    Started {
        id: String,
    },
    Result(Outcome),
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Deserialize)]
pub struct Page {
    /// As the hub so far sent it.
    pub archive: Archive,
}

/// Per provider, the start of a ten-minute step and what it cost in US dollars.
pub type Costs = std::collections::HashMap<String, Vec<(i64, f64)>>;

#[derive(Debug, Deserialize)]
pub struct Hello {
    pub protocol: u32,
    pub app_version: String,
    pub mac: Mac,
    /// Whether phones can connect, and whether other Macs can.
    pub phone: bool,
    #[serde(default)]
    pub macs: bool,
    /// When the user chose this Mac's name, or 0.
    #[serde(default)]
    pub named_at: i64,
    /// Whether Macs only come here to learn where the hub went.
    #[serde(default)]
    pub forwards: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Mac {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Account {
    pub key: String,
    pub provider: String,
    pub provider_name: String,
    pub name: String,
    pub plan: Option<String>,
    pub fetched_at: Option<i64>,
    pub expires_at: Option<i64>,
    pub problem: Option<String>,
    #[serde(default)]
    pub resources: Map<String, Value>,
}

#[derive(Debug, Deserialize)]
pub struct Seats {
    pub busy: Option<Busy>,
    pub apps: Vec<Seat>,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct Busy {
    pub app: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
}

/// One app on the Mac: who is signed in and who it can change to.
#[derive(Debug, Deserialize, Serialize)]
pub struct Seat {
    pub app: String,
    pub presence: String,
    pub current: Vec<String>,
    pub ready: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ended: Vec<String>,
    pub effect: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
}

/// How a request ended.
#[derive(Debug, Deserialize)]
pub struct Outcome {
    pub id: String,
    pub status: Status,
    pub sessions: Option<u64>,
    pub title: Option<String>,
    pub message: Option<String>,
    pub confirm: Option<String>,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Done,
    Failed,
    NeedsConfirmation,
}

#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Outgoing {
    Ready {
        protocol: u32,
        version: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        port: Option<u16>,
        #[serde(skip_serializing_if = "Option::is_none")]
        history_since: Option<i64>,
    },
    Devices {
        devices: Vec<Device>,
    },
    Pairing(Pairing),
    Request {
        id: String,
        #[serde(flatten)]
        kind: Kind,
        expires_at: i64,
    },
    /// The other Macs, and the changes this Mac asked them for.
    Macs(serde_json::Value),
    /// What they used.
    Usage(News),
    /// Another Mac gave this one a name.
    Renamed {
        name: String,
        named_at: i64,
    },
    /// Another Mac is the hub now, and this is how to connect to it.
    Moved(Moved),
    /// How far this Mac is with taking over.
    Hub(HubStep),
}

#[derive(Debug, Serialize)]
#[serde(tag = "step", rename_all = "snake_case")]
pub enum HubStep {
    /// `token` is what the hub so far connects with.
    Begun {
        token: String,
    },
    Taken,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub enum Pairing {
    Code {
        code: String,
        can_change: bool,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        mac: bool,
        expires_at: i64,
    },
    Ended {
        ended: End,
    },
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum End {
    Used,
    Expired,
    Locked,
    Cancelled,
}

#[derive(Debug, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Kind {
    Refresh,
    Change {
        app: String,
        account: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        confirmed_sessions: Option<u64>,
    },
}

pub enum Line {
    Text(Vec<u8>),
    TooLong,
}

/// Reads stdin on a thread of its own, so that its end also ends a busy server.
pub fn read_stdin() -> UnboundedReceiver<Line> {
    let (sender, receiver) = unbounded_channel();
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(Some(line)) = read_line(&mut input, LONGEST_LINE) {
            // Nobody receives any more only while the process ends.
            let _ = sender.send(line);
        }
        crate::log(format_args!("CrossBar closed the connection"));
        std::process::exit(0);
    });
    receiver
}

/// The next line without its end, or nothing at the end of the input. Doesn't keep a line that is too long.
fn read_line(input: &mut impl BufRead, longest: usize) -> io::Result<Option<Line>> {
    let mut line = Vec::new();
    let mut too_long = false;
    loop {
        let buffer = match input.fill_buf() {
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            other => other?,
        };
        if buffer.is_empty() {
            return Ok(None);
        }
        let end = buffer.iter().position(|byte| *byte == b'\n');
        let part = &buffer[..end.unwrap_or(buffer.len())];
        too_long = too_long || line.len() + part.len() > longest;
        if too_long {
            line = Vec::new();
        } else {
            line.extend_from_slice(part);
        }
        let used = part.len() + usize::from(end.is_some());
        input.consume(used);
        if end.is_some() {
            return Ok(Some(if too_long {
                Line::TooLong
            } else {
                Line::Text(line)
            }));
        }
    }
}

pub fn write(messages: &[Outgoing]) -> io::Result<()> {
    let mut output = io::stdout().lock();
    for message in messages {
        let mut line = serde_json::to_vec(message)?;
        line.push(b'\n');
        output.write_all(&line)?;
    }
    output.flush()
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use serde_json::json;

    pub fn read(text: &str) -> Incoming {
        serde_json::from_str(text).unwrap()
    }

    pub const LIMITS: &str = r#"{"type":"limits","accounts":[
  {"key":"claude:0123456789abcdef","provider":"claude","provider_name":"Claude","name":"Work","plan":"Max",
   "fetched_at":1798340400,"expires_at":1798341000,
   "resources":{
     "session":{"kind":"consumption","unit":"percent","used":42,"limit":100,"remaining":58,"utilization":0.42,"resetsAt":"2026-12-27T07:00:00.000Z","windowSeconds":18000},
     "weekly":{"kind":"consumption","unit":"percent","used":31,"limit":100,"remaining":69,"utilization":0.31,"resetsAt":"2026-12-30T00:00:00.000Z","windowSeconds":604800}}},
  {"key":"claude:fedcba9876543210","provider":"claude","provider_name":"Claude","name":"Personal","problem":"Sign in again to read usage.","resources":{}},
  {"key":"openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001","provider":"openrouter","provider_name":"OpenRouter","name":"OpenRouter",
   "fetched_at":1798340400,"expires_at":1798341000,
   "resources":{"balance":{"kind":"balance","unit":"usd","available":12.5}}}]}"#;

    pub const SEATS: &str = r#"{"type":"seats","busy":{"app":"codex","account":"codex:00112233445566aa"},"apps":[
  {"app":"claudeApp","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef","claude:fedcba9876543210"],"effect":"restartsApp"},
  {"app":"claudeCode","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef"],"ended":["claude:fedcba9876543210"],"effect":"immediate"},
  {"app":"codex","presence":"inUse","current":["codex:00112233445566aa"],"ready":["codex:00112233445566aa","codex:99aabbccddeeff00"],"effect":"restartsApp","problem":"The last account change didn't finish."},
  {"app":"antigravity","presence":"notInstalled","current":[],"ready":[],"effect":"immediate"}]}"#;

    #[test]
    fn every_message_of_the_app_is_read() {
        let hello = r#"{"type":"hello","protocol":1,"app_version":"0.2.3","mac":{"id":"5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10","name":"Test Mac"},"phone":true}"#;
        assert!(
            matches!(read(hello), Incoming::Hello(hello) if hello.phone && hello.mac.name == "Test Mac")
        );
        assert!(matches!(read(LIMITS), Incoming::Limits { accounts }
            if accounts.len() == 3 && accounts[0].resources["session"]["utilization"] == json!(0.42)));
        assert!(matches!(read(SEATS), Incoming::Seats(seats)
            if seats.apps.len() == 4 && seats.apps[1].ended == ["claude:fedcba9876543210"]));
        let costs = r#"{"type":"costs","costs":{"claude":[[1798339800,0.4125],[1798340400,1.02]],"codex":[]}}"#;
        assert!(
            matches!(read(costs), Incoming::Costs { costs } if costs["claude"][1] == (1798340400, 1.02))
        );
        assert!(matches!(
            read(r#"{"type":"publish","origin":"https://test-mac.example.ts.net:8443"}"#),
            Incoming::Publish { origin: Some(_) }
        ));
        assert!(matches!(
            read(r#"{"type":"publish","origin":null}"#),
            Incoming::Publish { origin: None }
        ));
        assert!(matches!(
            read(r#"{"type":"pair_start","can_change":false}"#),
            Incoming::PairStart {
                can_change: false,
                mac: false
            }
        ));
        assert!(matches!(
            read(r#"{"type":"pair_start","mac":true}"#),
            Incoming::PairStart { mac: true, .. }
        ));
        assert!(matches!(
            read(r#"{"type":"change","id":"a","mac":"m","app":"codex","account_id":"codex:a"}"#),
            Incoming::Change { id, wish } if id == "a" && wish.mac == "m"
        ));
        assert!(matches!(
            read(r#"{"type":"pair_cancel"}"#),
            Incoming::PairCancel
        ));
        assert!(matches!(
            read(r#"{"type":"device_role","id":"a","can_change":true}"#),
            Incoming::DeviceRole {
                can_change: true,
                ..
            }
        ));
        assert!(matches!(
            read(r#"{"type":"device_remove","id":"a"}"#),
            Incoming::DeviceRemove { .. }
        ));
        assert!(matches!(
            read(r#"{"type":"started","id":"a"}"#),
            Incoming::Started { .. }
        ));
        assert!(matches!(
            read(r#"{"type":"result","id":"a","status":"done"}"#),
            Incoming::Result(_)
        ));
        let question = r#"{"type":"result","id":"a","status":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"}"#;
        assert!(matches!(read(question), Incoming::Result(outcome)
            if outcome.status == Status::NeedsConfirmation && outcome.sessions == Some(2)));
    }

    #[test]
    fn unknown_types_and_fields_are_ignored() {
        assert!(matches!(
            read(r#"{"type":"later","a":[1]}"#),
            Incoming::Unknown
        ));
        assert!(matches!(
            read(r#"{"type":"pair_cancel","a":[1]}"#),
            Incoming::PairCancel
        ));
        assert!(serde_json::from_str::<Incoming>("{}").is_err());
    }

    #[test]
    fn messages_to_the_app_look_as_agreed() {
        let text = |message: Outgoing| serde_json::to_value(message).unwrap();
        assert_eq!(
            text(Outgoing::Ready {
                protocol: 1,
                version: "0.1.0",
                port: Some(49210),
                history_since: Some(1797033600)
            }),
            json!({"type":"ready","protocol":1,"version":"0.1.0","port":49210,"history_since":1797033600})
        );
        assert_eq!(
            text(Outgoing::Ready {
                protocol: 1,
                version: "0.1.0",
                port: None,
                history_since: None
            }),
            json!({"type":"ready","protocol":1,"version":"0.1.0"})
        );
        let device = Device {
            id: "0b6f8a3e-5a0e-4a53-8f0b-0f6f2c0f7f11".into(),
            name: "iPhone".into(),
            named_at: 0,
            can_change: true,
            mac: None,
            created_at: 1798340000,
            last_seen_at: 1798340400,
        };
        assert_eq!(
            text(Outgoing::Devices {
                devices: vec![device]
            }),
            json!({"type":"devices","devices":[{"id":"0b6f8a3e-5a0e-4a53-8f0b-0f6f2c0f7f11","name":"iPhone","can_change":true,"created_at":1798340000,"last_seen_at":1798340400}]})
        );
        let code = Pairing::Code {
            code: "7K3M-Q9TD".into(),
            can_change: false,
            mac: false,
            expires_at: 1798341000,
        };
        assert_eq!(
            text(Outgoing::Pairing(code)),
            json!({"type":"pairing","code":"7K3M-Q9TD","can_change":false,"expires_at":1798341000})
        );
        assert_eq!(
            text(Outgoing::Pairing(Pairing::Ended { ended: End::Used })),
            json!({"type":"pairing","ended":"used"})
        );
        assert_eq!(
            text(Outgoing::Request {
                id: "a".into(),
                kind: Kind::Refresh,
                expires_at: 1798340430
            }),
            json!({"type":"request","id":"a","kind":"refresh","expires_at":1798340430})
        );
        let change = |confirmed_sessions| Outgoing::Request {
            id: "a".into(),
            kind: Kind::Change {
                app: "claudeApp".into(),
                account: "claude:b".into(),
                confirmed_sessions,
            },
            expires_at: 1798340430,
        };
        assert_eq!(
            text(change(Some(2))),
            json!({"type":"request","id":"a","kind":"change","expires_at":1798340430,"app":"claudeApp","account":"claude:b","confirmed_sessions":2})
        );
        assert!(text(change(None)).get("confirmed_sessions").is_none());
    }

    #[test]
    fn long_lines_are_skipped_whole() {
        // A small buffer, so that lines arrive in parts.
        let mut input =
            io::BufReader::with_capacity(3, &b"12345\n123456\n\n1234567890\nab\nrest"[..]);
        let mut lines = Vec::new();
        while let Some(line) = read_line(&mut input, 5).unwrap() {
            lines.push(match line {
                Line::Text(text) => String::from_utf8(text).unwrap(),
                Line::TooLong => "too long".into(),
            });
        }
        assert_eq!(
            lines,
            ["12345", "too long", "", "too long", "ab"],
            "an unfinished line isn't a message"
        );
    }
}
