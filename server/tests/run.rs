//! Starts the real program with a temporary folder and speaks both sides: the app's and a phone's.
use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Output, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::sync::{Mutex, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

const PROGRAM: &str = env!("CARGO_BIN_EXE_crossbar-server");
const MAC: &str = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10";
const ID: &str = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01";
const SECOND: Duration = Duration::from_secs(1);

/// A folder that is deleted at the end of its test.
struct TempFolder(PathBuf);

impl TempFolder {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let name = format!(
            "crossbar-run-{}-{}",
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

fn hello(phone: bool) -> Value {
    json!({"type":"hello","protocol":1,"app_version":"0.2.3","mac":{"id":MAC,"name":"Test Mac"},"phone":phone})
}

fn command(folder: &Path) -> Command {
    let mut command = Command::new(PROGRAM);
    command.args(["run", "--data-dir"]).arg(folder).env_clear();
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

/// Starts one program at a time. macOS can't make a pipe that is closed in other programs from the start, so one
/// started at the same moment could keep this one's input open.
fn spawn(folder: &Path) -> Child {
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(PoisonError::into_inner);
    command(folder).spawn().unwrap()
}

fn connect(port: u16) -> TcpStream {
    let stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream.set_read_timeout(Some(20 * SECOND)).unwrap();
    stream
}

/// Sends a request as written, with `$HOST` filled in, and returns the whole answer.
fn send(port: u16, head: &str, body: &str) -> String {
    let mut stream = connect(port);
    write!(
        stream,
        "{}\r\nContent-Length: {}\r\n\r\n{body}",
        head.replace("$HOST", &format!("127.0.0.1:{port}")),
        body.len()
    )
    .unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    answer
}

/// The app's side of a running server.
struct Server {
    child: Child,
    input: Option<ChildStdin>,
    messages: Receiver<Value>,
    port: u16,
}

impl Server {
    fn start(folder: &Path, phone: bool) -> Self {
        Self::greet(folder, &hello(phone))
    }

    fn greet(folder: &Path, hello: &Value) -> Self {
        let mut child = spawn(folder);
        let output = BufReader::new(child.stdout.take().unwrap());
        let (sender, messages) = channel();
        thread::spawn(move || {
            for line in output.lines() {
                let _ = sender.send(serde_json::from_str(&line.unwrap()).unwrap());
            }
        });
        let input = child.stdin.take();
        let mut server = Self {
            child,
            input,
            messages,
            port: 0,
        };
        server.tell(hello);
        let ready = server.next("ready");
        assert_eq!(
            (&ready["protocol"], &ready["version"]),
            (&json!(1), &json!("0.1.0"))
        );
        let listens = hello["phone"] == true || hello["macs"] == true;
        assert_eq!(ready.get("port").is_some(), listens);
        server.port = ready["port"].as_u64().unwrap_or_default() as u16;
        server.next("devices");
        server
    }

    fn tell(&mut self, message: &Value) {
        writeln!(self.input.as_mut().unwrap(), "{message}").unwrap();
    }

    /// The next message, which has to be of this type.
    fn next(&self, kind: &str) -> Value {
        let message = self.messages.recv_timeout(10 * SECOND).unwrap();
        assert_eq!(message["type"], kind, "{message}");
        message
    }

    fn connect(&self) -> TcpStream {
        connect(self.port)
    }

    fn send(&self, head: &str, body: &str) -> String {
        send(self.port, head, body)
    }

    fn get(&self, path: &str, cookie: &str) -> String {
        self.send(
            &format!("GET {path} HTTP/1.1\r\nHost: $HOST\r\nCookie: {cookie}"),
            "",
        )
    }

    fn write(&self, line: &str, cookie: &str, body: &str) -> String {
        let head =
            format!("{line} HTTP/1.1\r\nHost: $HOST\r\nOrigin: http://$HOST\r\nCookie: {cookie}");
        self.send(&head, body)
    }

    /// Pairs a phone and returns its cookie.
    fn pair(&mut self, can_change: bool) -> String {
        self.tell(&json!({"type":"pair_start","can_change":can_change}));
        let code = self.next("pairing");
        let answer = self.write(
            "POST /api/v1/pair",
            "",
            &json!({"code": code["code"]}).to_string(),
        );
        assert_eq!(status(&answer), 200, "{answer}");
        assert_eq!(self.next("pairing")["ended"], "used");
        self.next("devices");
        let cookie = answer.split("set-cookie: ").nth(1).unwrap();
        cookie.split(';').next().unwrap().into()
    }

    /// Closes the pipe, checks that the program ends soon, and returns its log.
    fn finish(mut self) -> String {
        drop(self.input.take());
        let start = Instant::now();
        while self.child.try_wait().unwrap().is_none() {
            assert!(start.elapsed() < 5 * SECOND, "it still runs");
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(self.child.wait().unwrap().code(), Some(0));
        let mut log = String::new();
        self.child
            .stderr
            .take()
            .unwrap()
            .read_to_string(&mut log)
            .unwrap();
        log
    }
}

impl Drop for Server {
    /// A failed test leaves no process behind.
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn status(answer: &str) -> u16 {
    answer.split(' ').nth(1).expect(answer).parse().unwrap()
}

fn body(answer: &str) -> Value {
    serde_json::from_str(answer.split_once("\r\n\r\n").unwrap().1).unwrap()
}

fn code(answer: &str) -> (u16, String) {
    (
        status(answer),
        body(answer)["code"].as_str().unwrap_or_default().into(),
    )
}

fn fails(status: u16, code: &str) -> (u16, String) {
    (status, code.into())
}

/// Runs the program with this input until it ends by itself.
fn run_to_end(folder: &Path, input: &str) -> Output {
    let mut child = spawn(folder);
    // It may end before it has read everything.
    let _ = child.stdin.as_mut().unwrap().write_all(input.as_bytes());
    let input = child.stdin.take();
    let output = child.wait_with_output().unwrap();
    drop(input);
    output
}

#[test]
fn the_end_of_stdin_ends_it_also_with_an_open_connection() {
    let temp = TempFolder::new();
    let folder = temp.0.join("Server");
    let server = Server::start(&folder, true);
    let mut open = server.connect();
    open.write_all(b"POST /api/v1/pair HTTP/1.1\r\n").unwrap();
    server.finish();

    let server = Server::start(&folder, false);
    assert!(matches!(
        server.messages.recv_timeout(SECOND / 10),
        Err(RecvTimeoutError::Timeout)
    ));
    server.finish();
}

#[test]
fn it_ends_while_it_waits_for_the_lock() {
    let temp = TempFolder::new();
    let first = Server::start(&temp.0, false);
    let start = Instant::now();
    let mut second = spawn(&temp.0);
    writeln!(second.stdin.take().unwrap(), "{}", hello(false)).unwrap();
    assert_eq!(second.wait().unwrap().code(), Some(0));
    assert!(start.elapsed() < 2 * SECOND);

    let refused = run_to_end(&temp.0, &format!("{}\n", hello(false)));
    assert_eq!(refused.status.code(), Some(12));

    // An update starts the new one while the old one is ending.
    let folder = temp.0.clone();
    let next = thread::spawn(move || Server::start(&folder, false));
    thread::sleep(SECOND / 2);
    first.finish();
    next.join().unwrap().finish();
}

#[test]
fn it_says_why_it_cannot_start() {
    let temp = TempFolder::new();
    let folder = temp.0.join("Server");
    let hello = format!("{}\n", hello(false));
    for line in [
        "\n",
        "{}\n",
        "hello\n",
        &hello.replace("\"protocol\":1", "\"protocol\":2"),
        "{\"type\":\"pair_cancel\"}\n",
    ] {
        assert_eq!(run_to_end(&folder, line).status.code(), Some(13), "{line}");
    }
    assert!(!folder.exists());

    Server::start(&folder, false).finish();
    let database = rusqlite::Connection::open(folder.join("crossbar.db")).unwrap();
    database.pragma_update(None, "user_version", 99).unwrap();
    drop(database);
    assert_eq!(run_to_end(&folder, &hello).status.code(), Some(10));

    fs::remove_file(folder.join("crossbar.db")).unwrap();
    fs::write(
        folder.join("crossbar.db"),
        "this is not a database, only a text of some length",
    )
    .unwrap();
    assert_eq!(run_to_end(&folder, &hello).status.code(), Some(11));

    let link = temp.0.join("link");
    std::os::unix::fs::symlink(&folder, &link).unwrap();
    assert_eq!(run_to_end(&link, &hello).status.code(), Some(11));
}

#[test]
fn arguments() {
    let run = |arguments: &[&str]| {
        Command::new(PROGRAM)
            .args(arguments)
            .stdin(Stdio::null())
            .output()
            .unwrap()
    };
    let version = run(&["--version"]);
    assert_eq!(
        (version.status.code(), &version.stdout[..]),
        (Some(0), &b"crossbar-server 0.1.0\n"[..])
    );
    for bad in [
        &[][..],
        &["serve"],
        &["run"],
        &["run", "--data-dir"],
        &["run", "--data-dir", "/a", "--more", "b"],
        &["run", "--folder", "/a"],
        &["import", "--data-dir", "/a"],
        &["--version", "x"],
    ] {
        assert_eq!(run(bad).status.code(), Some(2), "{bad:?}");
    }
}

#[test]
fn an_import_from_the_command_line() {
    let temp = TempFolder::new();
    let path = |name: &str| temp.0.join(name);
    let source = rusqlite::Connection::open(path("sessions.db")).unwrap();
    source
        .execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE plan_limit_samples(account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds);
             INSERT INTO plan_limit_samples VALUES ('claude@1', 'weekly', '2026-12-20T10:00:00.000Z', 10, 100, NULL, 604800);",
        )
        .unwrap();
    let accounts = json!({"schema":"crossbar.accounts.v1","mac":MAC,"accounts":{"claude@1":{"key":"claude:a"}}});
    fs::write(path("accounts.json"), accounts.to_string()).unwrap();
    // The first one is a dry run, while agentsview has its file open.
    for (dry_run, added) in [(true, 1), (false, 1), (false, 0)] {
        let mut import = Command::new(PROGRAM);
        import
            .arg("import")
            .args(dry_run.then_some("--dry-run"))
            .arg("--from")
            .arg(path("sessions.db"));
        import
            .arg("--accounts")
            .arg(path("accounts.json"))
            .arg("--data-dir")
            .arg(path("Server"));
        let output = import.output().unwrap();
        assert_eq!(output.status.code(), Some(0));
        let expected = format!(
            "1 rows read, {added} added, {} already there, 0 skipped\n",
            1 - added
        );
        assert!(
            String::from_utf8(output.stdout)
                .unwrap()
                .starts_with(&expected)
        );
    }
    let server = Server::start(&path("Server"), false);
    let mut import = Command::new(PROGRAM);
    import
        .arg("import")
        .arg("--from")
        .arg(path("sessions.db"))
        .arg("--accounts")
        .arg(path("accounts.json"));
    let output = import
        .arg("--data-dir")
        .arg(path("Server"))
        .output()
        .unwrap();
    assert_eq!(
        (output.status.code(), &output.stderr[..]),
        (Some(12), &b"Quit CrossBar first.\n"[..])
    );
    server.finish();
}

#[test]
fn requests_over_the_wire() {
    let temp = TempFolder::new();
    let mut server = Server::start(&temp.0, true);
    for path in ["/", "/api/v1/limits"] {
        let answer = server.send(&format!("GET {path} HTTP/1.1\r\nHost: evil.example"), "");
        assert_eq!(code(&answer), fails(403, "forbidden_host"));
    }
    let other_port = server.port.wrapping_add(1);
    for origin in [
        "".into(),
        "\r\nOrigin: https://evil.example".into(),
        format!("\r\nOrigin: http://127.0.0.1:{other_port}"),
    ] {
        let answer = server.send(
            &format!("POST /api/v1/pair HTTP/1.1\r\nHost: $HOST{origin}"),
            "{}",
        );
        assert_eq!(code(&answer), fails(403, "forbidden_origin"), "{origin}");
    }
    let same_site = "POST /api/v1/pair HTTP/1.1\r\nHost: $HOST\r\nOrigin: http://$HOST\r\nSec-Fetch-Site: same-site";
    assert_eq!(
        code(&server.send(same_site, "{}")),
        fails(403, "forbidden_origin")
    );

    // The refusal arrives although nobody reads the body, also when that comes late.
    let mut late = server.connect();
    let host = format!("127.0.0.1:{}", server.port);
    write!(
        late,
        "POST /api/v1/pair HTTP/1.1\r\nHost: {host}\r\nContent-Length: 2\r\n\r\n"
    )
    .unwrap();
    thread::sleep(SECOND / 5);
    late.write_all(b"{}").unwrap();
    let mut answer = String::new();
    late.read_to_string(&mut answer).unwrap();
    assert_eq!(code(&answer), fails(403, "forbidden_origin"));

    let page = server.get("/", "");
    let head = server.send("HEAD / HTTP/1.1\r\nHost: $HOST", "");
    let without_date = |head: &str| -> Vec<String> {
        head.lines()
            .filter(|line| !line.starts_with("date"))
            .map(String::from)
            .collect()
    };
    let (page_head, page_body) = page.split_once("\r\n\r\n").unwrap();
    assert!(!page_body.is_empty());
    assert_eq!(
        without_date(&head),
        without_date(&format!("{page_head}\r\n\r\n"))
    );

    let big = |length: usize| format!("{{\"code\":\"{}\"}}", "x".repeat(length - 11));
    assert_eq!(
        code(&server.write("POST /api/v1/pair", "", &big(4096))),
        fails(410, "no_code")
    );
    assert_eq!(
        code(&server.write("POST /api/v1/pair", "", &big(4097))),
        fails(413, "too_large")
    );

    let cookie = server.pair(false);
    let refresh = "POST /api/v1/limits/refresh?timezone=UTC";
    assert_eq!(
        code(&server.write(refresh, "", "")),
        fails(401, "not_paired")
    );
    assert_eq!(status(&server.write(refresh, &cookie, "")), 202);
    assert_eq!(server.next("request")["kind"], "refresh");
    server.finish();
}

#[test]
fn a_change_from_the_phone_to_the_app_and_back() {
    let temp = TempFolder::new();
    let mut server = Server::start(&temp.0, true);
    let cookie = server.pair(true);
    server.tell(&json!({"type":"limits","accounts":[
        {"key":"claude:0123456789abcdef","provider":"claude","provider_name":"Claude","name":"Secret Name","fetched_at":1798340400,
         "problem":"Secret problem.","resources":{"weekly":{"kind":"consumption","used":31,"limit":100}}}]}));
    server.tell(&json!({"type":"seats","apps":[
        {"app":"claudeCode","presence":"inUse","current":[],"ready":["claude:0123456789abcdef"],"effect":"immediate"}]}));
    let path = format!("/api/v1/changes/{ID}");
    let wish =
        json!({"mac":MAC,"app":"claudeCode","account_id":"claude:0123456789abcdef"}).to_string();
    // The messages before are handled first, but on a busy Mac perhaps after this request.
    let sent = (0..100).find_map(|_| {
        let answer = server.write(&format!("PUT {path}"), &cookie, &wish);
        if status(&answer) == 503 {
            thread::sleep(SECOND / 50)
        }
        (status(&answer) != 503).then_some(answer)
    });
    assert_eq!(status(&sent.unwrap()), 202);
    let request = server.next("request");
    assert_eq!(
        (&request["id"], &request["account"]),
        (&json!(ID), &json!("claude:0123456789abcdef"))
    );
    server.tell(&json!({"type":"started","id":ID}));
    server.tell(&json!({"type":"result","id":ID,"status":"failed","message":"Secret message."}));
    let ended = (0..100).find_map(|_| {
        let change = body(&server.get(&path, &cookie));
        if change["state"] == "running" || change["state"] == "waiting" {
            thread::sleep(SECOND / 50)
        }
        (change["state"] == "failed").then_some(change)
    });
    assert_eq!(ended.unwrap()["message"], "Secret message.");

    server.tell(&json!({"type":"pair_start","can_change":false}));
    let pairing = server.next("pairing");
    assert_eq!(
        code(&server.write("POST /api/v1/pair", "", r#"{"code":"Secret code"}"#)),
        fails(403, "wrong_code")
    );
    let port = server.port.to_string();
    server.tell(&json!({"type":"unreadable","accounts":"Secret line"}));
    writeln!(
        server.input.as_mut().unwrap(),
        "{{\"type\":\"limits\",\"accounts\":\"Secret line\"}}"
    )
    .unwrap();
    server.tell(&json!({"type":"device_remove","id":"none"}));
    server.next("devices");

    let log = server.finish();
    for expected in [
        "version 0.1.0",
        "listening",
        "paired phone",
        "wrong code, try 1",
        "Failed",
        "can't be read",
        "closed",
    ] {
        assert!(log.contains(expected), "{expected} is missing in: {log}");
    }
    let code_text = pairing["code"].as_str().unwrap();
    let token = cookie.split_once('=').unwrap().1;
    for secret in [
        "Secret",
        "0123456789abcdef",
        "Test Mac",
        code_text,
        token,
        &port,
        "127.0.0.1",
        temp.0.to_str().unwrap(),
    ] {
        assert!(!log.contains(secret), "the log has {secret}: {log}");
    }
}

#[test]
fn phones_and_history_outlive_a_restart() {
    let temp = TempFolder::new();
    let mut server = Server::start(&temp.0, true);
    let cookie = server.pair(false);
    server.tell(&json!({"type":"limits","accounts":[
        {"key":"claude:a","provider":"claude","provider_name":"Claude","name":"Work","fetched_at":1797033600,
         "resources":{"weekly":{"kind":"consumption","used":31,"limit":100}}}]}));
    server.tell(&json!({"type":"pair_cancel"}));
    server.tell(&json!({"type":"device_role","id":"none","can_change":true}));
    server.next("devices");
    server.finish();
    for name in ["crossbar.db", "lock"] {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(temp.0.join(name))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }

    let mut child = spawn(&temp.0);
    writeln!(child.stdin.as_mut().unwrap(), "{}", hello(true)).unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap()).lines();
    let ready: Value = serde_json::from_str(&output.next().unwrap().unwrap()).unwrap();
    assert_eq!(ready["history_since"], 1797033600);
    drop(child.stdin.take());
    child.wait().unwrap();

    let server = Server::start(&temp.0, true);
    let limits = server.get("/api/v1/limits?timezone=UTC", &cookie);
    assert_eq!(
        (status(&limits), body(&limits)),
        (200, json!({"refreshing":false,"accounts":[]}))
    );
    server.finish();
}

#[test]
fn slow_and_many_connections_are_closed() {
    let temp = TempFolder::new();
    let server = Server::start(&temp.0, true);
    let start = Instant::now();
    let mut slow_body = server.connect();
    let host = format!("127.0.0.1:{}", server.port);
    write!(
        slow_body,
        "POST /api/v1/pair HTTP/1.1\r\nHost: {host}\r\nOrigin: http://{host}\r\nContent-Length: 9\r\n\r\n{{"
    )
    .unwrap();
    let mut slow_head: Vec<TcpStream> = (0..31).map(|_| server.connect()).collect();
    write!(slow_head[0], "GET / HTTP/1.1\r\n").unwrap();
    // All places are taken now.
    let mut answer = Vec::new();
    let mut late = server.connect();
    let _ = write!(late, "GET / HTTP/1.1\r\nHost: {host}\r\n\r\n");
    let _ = late.read_to_end(&mut answer);
    assert!(answer.is_empty() && start.elapsed() < 5 * SECOND);

    let mut answer = String::new();
    slow_body.read_to_string(&mut answer).unwrap();
    assert_eq!(code(&answer), fails(400, "bad_request"));
    for stream in &mut slow_head {
        answer.clear();
        stream.read_to_string(&mut answer).unwrap();
        assert!(!answer.contains("200"), "{answer}");
    }
    assert!((9 * SECOND..15 * SECOND).contains(&start.elapsed()));
    assert_eq!(
        status(&server.get("/", "")),
        200,
        "the places are free again"
    );
    server.finish();
}

fn as_mac(port: u16, line: &str, token: &str, body: &str) -> String {
    let head = format!("{line} HTTP/1.1\r\nHost: $HOST\r\nAuthorization: Bearer {token}");
    send(port, &head, body)
}

#[test]
fn another_mac_waits_for_news_and_gets_it_at_once() {
    let temp = TempFolder::new();
    let folder = temp.0.join("Server");
    let mut hello = hello(false);
    hello["macs"] = json!(true);
    let mut server = Server::greet(&folder, &hello);
    let port = server.port;
    server.tell(&json!({"type":"pair_start","mac":true}));
    let code = server.next("pairing")["code"].clone();
    let mini = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11";
    let pair = json!({"protocol":1,"code":code,"mac":{"id":mini,"name":"Mac mini"}}).to_string();
    let answer = as_mac(port, "POST /api/v1/mac/pair", "", &pair);
    assert_eq!(status(&answer), 200, "{answer}");
    let token = body(&answer)["token"].as_str().unwrap().to_string();
    assert_eq!(server.next("pairing")["ended"], "used");
    server.next("devices");
    assert_eq!(server.next("macs")["macs"][0]["online"], false);
    assert_eq!(server.next("usage")["days"], json!([]));

    // A month of costs is much larger than what a phone may send.
    let costs: Vec<Value> = (0..13_000).map(|n| json!([n * 600, 1.234567])).collect();
    let report = json!({"protocol":1,"now":1798340400,"name":"Mac mini","costs":{"claude":costs},"accounts":[],
        "seats":{"apps":[{"app":"codex","presence":"inUse","current":[],"ready":["codex:a"],"effect":"immediate"}]}})
    .to_string();
    assert!(report.len() > 200_000);
    let answer = as_mac(port, "PUT /api/v1/mac/state", &token, &report);
    assert_eq!(status(&answer), 200, "{answer}");
    server.next("macs");
    let part = json!([
        1798340400,
        "claude",
        "claude-opus-4-8",
        "claude:a",
        1,
        2,
        3,
        4,
        5,
        0.25,
        1,
        14
    ]);
    let used = json!({"days":[[20814, vec![part; 4000]]],"all_days":[20814]}).to_string();
    let answer = as_mac(port, "PUT /api/v1/mac/usage", &token, &used);
    assert_eq!(status(&answer), 200, "{answer}");
    let told = server.next("usage");
    assert_eq!(told["days"][0]["parts"].as_array().unwrap().len(), 4000);
    let too_long = " ".repeat(2 * 1024 * 1024 + 1);
    let answer = as_mac(port, "PUT /api/v1/mac/state", &token, &too_long);
    assert_eq!(status(&answer), 413, "{answer}");

    let answer = as_mac(port, "GET /api/v1/mac/updates", &token, "");
    let version = body(&answer)["version"].as_str().unwrap().to_string();
    assert_eq!(server.next("macs")["macs"][0]["online"], true);
    let line = format!("GET /api/v1/mac/updates?after={version}");
    thread::scope(|scope| {
        let waiting = scope.spawn(|| (as_mac(port, &line, &token, ""), Instant::now()));
        thread::sleep(SECOND);
        assert!(!waiting.is_finished(), "nothing is new");
        let change =
            json!({"type":"change","id":ID,"mac":mini,"app":"codex","account_id":"codex:a"});
        let start = Instant::now();
        server.tell(&change);
        let (answer, end) = waiting.join().unwrap();
        assert_eq!(body(&answer)["requests"][0]["id"], ID);
        assert!(end - start < 3 * SECOND);
    });
    assert_eq!(server.next("macs")["changes"][0]["state"], "waiting");
    let path = format!("POST /api/v1/mac/requests/{ID}");
    let answer = as_mac(port, &path, &token, r#"{"status":"started"}"#);
    assert_eq!(status(&answer), 200);
    assert_eq!(server.next("macs")["changes"][0]["state"], "running");
    let log = server.finish();
    assert!(!log.contains(&token), "{log}");
}
