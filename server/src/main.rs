//! Keeps CrossBar's limit history and serves its phone page. CrossBar starts it and talks to it through
//! stdin and stdout; it ends when stdin does.
mod assets;
mod burn;
mod changes;
mod channel;
mod db;
mod http;
mod hub;
mod import;
mod limits;
mod macs;
mod pair;
mod state;
mod usage;
mod zone;

use channel::{Hello, Incoming, Line, PROTOCOL};
use db::{Db, OpenError};
use state::State;
use std::cell::RefCell;
use std::ffi::OsString;
use std::fmt::Arguments;
use std::fs::{File, TryLockError};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::rc::Rc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::mpsc::UnboundedReceiver;
use tokio::task::{JoinHandle, LocalSet, spawn_local};

const FAILED: u8 = 1;
const USAGE: u8 = 2;
const NEWER_DATABASE: u8 = 10;
const UNREADABLE: u8 = 11;
const LOCKED: u8 = 12;
const BAD_HELLO: u8 = 13;

const HELP: &str = "usage: crossbar-server run --data-dir <folder>
       crossbar-server import --data-dir <folder> --from <sessions.db> --accounts <accounts.json> [--dry-run]
       crossbar-server --version";

/// How long the lock may stay with a program that is just ending, in tenths of a second.
const LOCK_TRIES: u32 = 50;

/// Why the program ends, for the log, and its exit code.
pub struct Exit(u8, String);

impl From<OpenError> for Exit {
    fn from(error: OpenError) -> Self {
        match error {
            OpenError::Newer => Self(
                NEWER_DATABASE,
                "the database is from a newer version".into(),
            ),
            OpenError::Unreadable(reason) => {
                Self(UNREADABLE, format!("can't open the database: {reason}"))
            }
        }
    }
}

/// One line for CrossBar's log. Never a name, key, code, token or address, nor a text for the user.
pub fn log(line: Arguments) {
    // When nobody reads the log, there is nobody to tell.
    let _ = writeln!(std::io::stderr(), "{line}");
}

fn main() -> ExitCode {
    let arguments: Vec<OsString> = std::env::args_os().skip(1).collect();
    let result = match arguments.first().and_then(|argument| argument.to_str()) {
        Some("--version") if arguments.len() == 1 => {
            println!("crossbar-server {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        Some("run") => options(&arguments[1..], ["--data-dir"]).and_then(|[folder]| run(&folder)),
        Some("import") => {
            let mut rest = arguments[1..].to_vec();
            rest.retain(|argument| argument != "--dry-run");
            let dry_run = rest.len() < arguments.len() - 1;
            options(&rest, ["--data-dir", "--from", "--accounts"]).and_then(
                |[folder, from, accounts]| import::run(&folder, &from, &accounts, dry_run),
            )
        }
        _ => Err(usage()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(Exit(code, reason)) => {
            log(format_args!("{reason}"));
            ExitCode::from(code)
        }
    }
}

fn usage() -> Exit {
    Exit(USAGE, HELP.into())
}

/// The values of exactly these options, in any order.
fn options<const N: usize>(arguments: &[OsString], names: [&str; N]) -> Result<[PathBuf; N], Exit> {
    let (pairs, []) = arguments.as_chunks::<2>() else {
        return Err(usage());
    };
    if pairs.len() != N {
        return Err(usage());
    }
    let mut values = names.map(|_| PathBuf::new());
    for (name, value) in names.iter().zip(&mut values) {
        let [_, given] = pairs
            .iter()
            .find(|[given, _]| given == name)
            .ok_or_else(usage)?;
        *value = given.into();
    }
    Ok(values)
}

/// Takes the data folder for this process, for as long as the file is open.
fn lock(folder: &Path, tries: u32) -> Result<File, Exit> {
    let unreadable = |error: std::io::Error| {
        Exit(
            UNREADABLE,
            format!("can't use the data folder: {}", error.kind()),
        )
    };
    let file = db::lock_file(folder).map_err(unreadable)?;
    for left in (0..tries).rev() {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(TryLockError::Error(error)) => return Err(unreadable(error)),
            Err(TryLockError::WouldBlock) if left > 0 => {
                std::thread::sleep(Duration::from_millis(100))
            }
            Err(TryLockError::WouldBlock) => {}
        }
    }
    Err(Exit(LOCKED, "another server uses the data folder".into()))
}

fn prepare_folder(folder: &Path) -> Result<PathBuf, Exit> {
    db::prepare_folder(folder).map_err(|error| {
        Exit(
            UNREADABLE,
            format!("can't use the data folder: {}", error.kind()),
        )
    })
}

fn run(folder: &Path) -> Result<(), Exit> {
    let mut lines = channel::read_stdin();
    let hello = match lines.blocking_recv() {
        Some(Line::Text(line)) => match serde_json::from_slice(&line) {
            Ok(Incoming::Hello(hello)) if hello.protocol == PROTOCOL => hello,
            _ => {
                return Err(Exit(
                    BAD_HELLO,
                    "the first message isn't a hello of protocol 1".into(),
                ));
            }
        },
        _ => return Err(Exit(BAD_HELLO, "the first message is too long".into())),
    };
    let Hello {
        app_version,
        mac,
        phone,
        macs,
        named_at,
        forwards,
        ..
    } = hello;
    log(format_args!(
        "version {}, protocol {PROTOCOL}, started by CrossBar {app_version}",
        env!("CARGO_PKG_VERSION")
    ));
    let folder = prepare_folder(folder)?;
    let _lock = lock(&folder, LOCK_TRIES)?;
    let db = Db::open(&folder)?;

    let failed =
        |what: &str, error: std::io::Error| Exit(FAILED, format!("can't {what}: {}", error.kind()));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| failed("start", error))?;
    LocalSet::new().block_on(&runtime, async {
        let listener = if phone || macs {
            Some(
                TcpListener::bind(("127.0.0.1", 0))
                    .await
                    .map_err(|error| failed("listen", error))?,
            )
        } else {
            None
        };
        let port = match &listener {
            Some(listener) => Some(
                listener
                    .local_addr()
                    .map_err(|error| failed("listen", error))?
                    .port(),
            ),
            None => None,
        };
        let mut state = State::new(db, mac, port);
        (state.serves_phones, state.serves_macs) = (phone, macs);
        state.named_at = named_at;
        let state = Rc::new(RefCell::new(state));
        state
            .borrow_mut()
            .greet(forwards)
            .map_err(OpenError::from)?;
        state.borrow_mut().flush();
        if let Some(listener) = listener {
            log(format_args!("listening on this Mac"));
            spawn_local(http::listen(listener, state.clone()));
        }
        if macs {
            spawn_local(watch_macs(state.clone()));
        }
        receive(&mut lines, &state).await;
        Ok(())
    })
}

/// Notices Macs that went away and requests that nobody started.
async fn watch_macs(state: Rc<RefCell<State>>) {
    loop {
        tokio::time::sleep(Duration::from_secs(5)).await;
        let mut state = state.borrow_mut();
        let now = zone::now();
        state.requests.settle(now);
        state.settle_move(now);
        state.tell_macs(now);
        state.flush();
        state.news.notify_waiters();
    }
}

/// Handles the app's messages. The thread that reads them ends the process when there are no more.
async fn receive(lines: &mut UnboundedReceiver<Line>, state: &Rc<RefCell<State>>) {
    let mut clock: Option<JoinHandle<()>> = None;
    while let Some(line) = lines.recv().await {
        let mut now = state.borrow_mut();
        match line {
            Line::Text(line) => now.receive(&line, zone::now()),
            Line::TooLong => log(format_args!("skipped a message that is too long")),
        }
        now.flush();
        now.news.notify_waiters();
        if now.codes.is_active() && clock.as_ref().is_none_or(JoinHandle::is_finished) {
            clock = Some(spawn_local(end_code(state.clone())));
        }
    }
}

/// Tells the app when a code expires. Looks at the clock every second, which also counts while the Mac sleeps.
async fn end_code(state: Rc<RefCell<State>>) {
    while state.borrow().codes.is_active() {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let mut state = state.borrow_mut();
        state.expire_code(zone::now());
        state.flush();
    }
}
