//! Everything the program knows while it runs, and what CrossBar's messages do to it.
use crate::changes::{REQUEST_VALID_FOR, Requests};
use crate::channel::{Account, Costs, Incoming, Kind, Mac, Outgoing, PROTOCOL, Seats};
use crate::db::{Db, describe};
use crate::limits;
use crate::pair::Codes;

pub struct State {
    pub db: Db,
    pub mac: Mac,
    /// The port on 127.0.0.1, while the phone page is on.
    pub port: Option<u16>,
    /// The host of the address that Tailscale publishes, and its port unless that is 443.
    pub published: Option<String>,
    pub accounts: Vec<Account>,
    /// When the last `limits` arrived.
    pub updated_at: Option<i64>,
    pub seats: Option<Seats>,
    pub costs: Costs,
    pub codes: Codes,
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
            port,
            published: None,
            accounts: Vec::new(),
            updated_at: None,
            seats: None,
            costs: Costs::new(),
            codes: Codes::default(),
            requests: Requests::default(),
            out: Vec::new(),
        }
    }

    pub fn greet(&mut self) -> rusqlite::Result<()> {
        let history_since = self.db.history_since()?;
        self.out.push(Outgoing::Ready {
            protocol: PROTOCOL,
            version: env!("CARGO_PKG_VERSION"),
            port: self.port,
            history_since,
        });
        self.send_devices()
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
            Incoming::PairStart { can_change } => {
                let code = self.codes.start(can_change, now);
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
                if self.db.remove_device(&id)? {
                    crate::log(format_args!(
                        "removed phone {}",
                        id.get(..8).unwrap_or_default()
                    ));
                }
                self.send_devices()?;
            }
            Incoming::Started { id } => self.requests.started(&id, now),
            Incoming::Result(outcome) => self.requests.ended(outcome, now),
        }
        Ok(())
    }

    /// Writes the waiting messages. Without a reader the app is gone, and so is the reason to run.
    pub fn flush(&mut self) {
        if !self.out.is_empty() && crate::channel::write(&self.out).is_err() {
            std::process::exit(0);
        }
        self.out.clear();
    }
}
