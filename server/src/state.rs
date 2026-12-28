//! Everything the program knows while it runs, and what CrossBar's messages do to it.
use crate::changes::{REQUEST_VALID_FOR, Requests};
use crate::channel::{Account, Costs, Incoming, Kind, Mac, Outgoing, PROTOCOL, Seats};
use crate::db::{Db, describe};
use crate::hub::{Move, Moved};
use crate::limits;
use crate::macs::Other;
use crate::pair::{Codes, Guest};
use serde_json::Value;
use std::collections::BTreeMap;
use std::rc::Rc;
use tokio::sync::Notify;

pub struct State {
    pub db: Db,
    pub mac: Mac,
    /// When its user chose its name, or 0.
    pub named_at: i64,
    /// The port on 127.0.0.1, while phones or other Macs can connect.
    pub port: Option<u16>,
    pub serves_phones: bool,
    pub serves_macs: bool,
    /// The host of the address that Tailscale publishes, and its port unless that is 443.
    pub published: Option<String>,
    pub accounts: Vec<Account>,
    /// When the last `limits` arrived.
    pub updated_at: Option<i64>,
    pub seats: Option<Seats>,
    pub costs: Costs,
    /// The Macs that were connected to this one, by id.
    pub others: BTreeMap<String, Other>,
    /// What the app was last told about them.
    pub told: Value,
    /// The revision of the other Macs' usage that the app knows.
    pub told_usage: Option<String>,
    /// Wakes the Macs that wait for news.
    pub news: Rc<Notify>,
    pub codes: Codes,
    pub hub_move: Option<Move>,
    /// Set once another Mac is the hub in place of this one.
    pub moved: Option<Moved>,
    pub requests: Requests,
    /// Messages to the app that wait to be written.
    pub out: Vec<Outgoing>,
}

impl State {
    pub fn new(db: Db, mac: Mac, port: Option<u16>) -> Self {
        Self {
            db,
            mac: Mac {
                id: mac.id.to_lowercase(),
                ..mac
            },
            named_at: 0,
            port,
            serves_phones: true,
            serves_macs: true,
            published: None,
            accounts: Vec::new(),
            updated_at: None,
            seats: None,
            costs: Costs::new(),
            others: BTreeMap::new(),
            told: Value::Null,
            told_usage: None,
            news: Rc::default(),
            codes: Codes::default(),
            hub_move: None,
            moved: None,
            requests: Requests::default(),
            out: Vec::new(),
        }
    }

    pub fn greet(&mut self, forwards: bool) -> rusqlite::Result<()> {
        let history_since = self.db.history_since()?;
        self.out.push(Outgoing::Ready {
            protocol: PROTOCOL,
            version: env!("CARGO_PKG_VERSION"),
            port: self.port,
            history_since,
        });
        let now = crate::zone::now();
        self.find_moved(forwards, now)?;
        self.send_devices()?;
        self.know_macs()?;
        self.tell_macs(now);
        Ok(())
    }

    pub fn send_devices(&mut self) -> rusqlite::Result<()> {
        self.out.push(Outgoing::Devices {
            devices: self.db.devices()?,
        });
        Ok(())
    }

    pub fn request(&mut self, id: String, kind: Kind, now: i64) {
        self.out.push(Outgoing::Request {
            id,
            kind,
            expires_at: now + REQUEST_VALID_FOR,
        });
    }

    /// Ends a code that is too old.
    pub fn expire_code(&mut self, now: i64) {
        self.out
            .extend(self.codes.expire(now).map(Outgoing::Pairing));
    }

    pub fn receive(&mut self, line: &[u8], now: i64) {
        let Ok(message) = serde_json::from_slice(line) else {
            // The reason could quote the line.
            return crate::log(format_args!("skipped a message that can't be read"));
        };
        if let Err(error) = self.apply(message, now) {
            crate::log(format_args!("database error: {}", describe(&error)));
        }
        self.tell_macs(now);
    }

    fn apply(&mut self, message: Incoming, now: i64) -> rusqlite::Result<()> {
        self.requests.settle(now);
        match message {
            Incoming::Hello(_) | Incoming::Unknown => {}
            Incoming::Limits { accounts } => {
                self.accounts = accounts;
                self.updated_at = Some(now);
                limits::record(&mut self.db, &self.mac.id, &self.accounts)?;
            }
            Incoming::Seats(seats) => self.seats = Some(seats),
            Incoming::Costs { costs } => self.costs = costs,
            Incoming::Usage(usage) => self.db.store_usage(&self.mac.id, &usage)?,
            Incoming::Publish { origin } => {
                self.published = origin.as_deref().and_then(crate::http::published_host);
                crate::log(format_args!(
                    "the phone page is {}",
                    if self.published.is_some() {
                        "published"
                    } else {
                        "not published"
                    }
                ));
            }
            Incoming::PairStart { can_change, mac } => {
                let guest = if mac {
                    Guest::Mac
                } else {
                    Guest::Phone { can_change }
                };
                let code = self.codes.start(guest, now);
                self.out.push(Outgoing::Pairing(code));
            }
            Incoming::PairCancel => {
                self.expire_code(now);
                self.out.extend(self.codes.cancel().map(Outgoing::Pairing));
            }
            Incoming::DeviceRole { id, can_change } => {
                self.db.set_role(&id, can_change)?;
                self.send_devices()?;
            }
            Incoming::DeviceRemove { id } => {
                self.remove(&id)?;
            }
            Incoming::Change { id, wish } => self.change_elsewhere(id, wish, now),
            Incoming::Rename {
                mac,
                name,
                named_at,
            } => {
                // Only a name without any letter is refused, and a database error is in the log of the next change.
                let _ = self.rename(&mac, &name, named_at, now);
            }
            Incoming::MoveHub { mac } => self.move_hub_from_here(&mac, now),
            Incoming::Followed => self.followed()?,
            Incoming::TakeOver { hub } => self.begin_taking_over(hub, now)?,
            Incoming::TakePage(page) => self.take_page(page)?,
            Incoming::StopTakingOver => self.stop_taking_over()?,
            Incoming::Started { id } => self.requests.started(&id, &self.mac.id, now),
            Incoming::Result(outcome) => self.requests.ended(outcome, &self.mac.id, now),
        }
        Ok(())
    }

    /// Disconnects a phone or a Mac for good.
    pub fn remove(&mut self, id: &str) -> rusqlite::Result<()> {
        if self.db.remove_device(id)? {
            crate::log(format_args!(
                "removed device {}",
                id.get(..8).unwrap_or_default()
            ));
        }
        self.know_macs()?;
        self.send_devices()
    }

    /// Writes the waiting messages. Without a reader the app is gone, and so is the reason to run.
    pub fn flush(&mut self) {
        if !self.out.is_empty() && crate::channel::write(&self.out).is_err() {
            std::process::exit(0);
        }
        self.out.clear();
    }
}
