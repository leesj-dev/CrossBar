//! The phone page, its API and the API of other Macs. Requests come from anyone in the tailnet and from any
//! program on this Mac, and those from Tailscale arrive from 127.0.0.1 like all others: an address proves
//! nothing here.
use crate::assets::{ASSETS, Asset};
use crate::burn;
use crate::changes::Refresh;
use crate::channel::{Account, End, Kind, Outgoing, Pairing, Seat, Seats};
use crate::db::{Device, describe};
use crate::limits::{self, LONG_WINDOW};
use crate::macs::MacRoute;
use crate::pair::{self, Guest, Try};
use crate::state::State;
use crate::zone;
use chrono_tz::Tz;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Bytes, Incoming};
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::http::request::Parts;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::cell::RefCell;
use std::collections::HashMap;
use std::convert::Infallible;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;
use tokio::time::{Instant, sleep, timeout, timeout_at};

const CONNECTIONS: usize = 32;
const LONGEST_BODY: usize = 4096;
/// What a Mac says about itself holds a month of costs.
const LONGEST_REPORT: usize = 2 * 1024 * 1024;
/// How long a Mac's request for news waits for some.
const NEWS_WITHIN: Duration = Duration::from_secs(25);
const LONGEST_REFUSED_BODY: usize = 64 * 1024;
const DISCARD_WITHIN: Duration = Duration::from_secs(1);
/// For the headers, and again for the body.
const ARRIVE_WITHIN: Duration = Duration::from_secs(10);
/// For what a Mac says about itself, which can take a while on a slow connection.
const REPORT_WITHIN: Duration = Duration::from_secs(60);
/// For a whole connection, so that one that never reads its answer doesn't keep its place.
const CONNECTION_ENDS_AFTER: Duration = Duration::from_secs(120);
/// 400 days, the longest that browsers keep a cookie.
const COOKIE_AGE: u32 = 34_560_000;
const LONGEST_NAME: usize = 200;

const POLICY: &str = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; \
    img-src 'self' data:; font-src data:; connect-src 'self'; manifest-src 'self'; form-action 'self'; \
    base-uri 'none'; frame-ancestors 'none'";

pub type Reply = Response<Full<Bytes>>;
pub type Answer = Result<Reply, Failure>;

// MARK: Connections

pub async fn listen(listener: TcpListener, state: Rc<RefCell<State>>) {
    let places = Arc::new(Semaphore::new(CONNECTIONS));
    loop {
        let Ok((stream, _)) = listener.accept().await else {
            // Too many open files, for example. Trying again at once would only keep the processor busy.
            sleep(Duration::from_millis(100)).await;
            continue;
        };
        let Ok(place) = places.clone().try_acquire_owned() else {
            continue;
        };
        let state = state.clone();
        tokio::task::spawn_local(async move {
            let _ = timeout(CONNECTION_ENDS_AFTER, serve(stream, state)).await;
            drop(place);
        });
    }
}

async fn serve(stream: TcpStream, state: Rc<RefCell<State>>) {
    let service = service_fn(|request| handle(request, &state));
    // One request per connection: an idle one would keep a place, and closing it could lose a request.
    let _ = hyper::server::conn::http1::Builder::new()
        .keep_alive(false)
        .timer(TokioTimer::new())
        .header_read_timeout(ARRIVE_WITHIN)
        .serve_connection(TokioIo::new(stream), service)
        .await;
}

async fn handle(request: Request<Incoming>, state: &RefCell<State>) -> Result<Reply, Infallible> {
    let (head, mut body) = request.into_parts();
    let mut content = Bytes::new();
    if is_for_news(&head) {
        return Ok(news(&head, state).await);
    }
    if matches!(head.method, Method::POST | Method::PUT) {
        // Nobody unknown gets a body looked at.
        let checked = state.borrow().check(&head);
        let read = match checked {
            Ok(access) => read(&mut body, &access.route).await,
            Err(failure) => Err(failure),
        };
        match read {
            Ok(read) => content = read,
            Err(failure) => {
                discard(&mut body).await;
                return Ok(secured(failure.into()));
            }
        }
    }
    let mut state = state.borrow_mut();
    let reply = state.respond(&head, &content, zone::now());
    state.flush();
    state.news.notify_waiters();
    Ok(reply)
}

fn is_for_news(head: &Parts) -> bool {
    matches!(
        route(&head.method, head.uri.path()),
        Ok(Route::Mac(MacRoute::Updates))
    )
}

/// Answers a Mac as soon as there is something it doesn't know.
async fn news(head: &Parts, state: &RefCell<State>) -> Reply {
    let until = Instant::now() + NEWS_WITHIN;
    let news = state.borrow().news.clone();
    let mut is_first = true;
    loop {
        // Listens before it looks, or it could miss what happens in between.
        let mut next = std::pin::pin!(news.notified());
        next.as_mut().enable();
        let reply = {
            let mut state = state.borrow_mut();
            let now = zone::now();
            if is_first && let Ok(access) = state.check(head) {
                let mac = access.from.and_then(|(device, _)| device.mac);
                state.is_waiting(&mac.unwrap_or_default(), now);
            }
            let reply = state.respond(head, &[], now);
            state.flush();
            reply
        };
        if is_first {
            // The others learn that it is there. This wakes itself too, and it looks once more.
            is_first = false;
            news.notify_waiters();
        }
        if reply.status() != StatusCode::NO_CONTENT || timeout_at(until, next).await.is_err() {
            return reply;
        }
    }
}

async fn read(body: &mut Incoming, route: &Route) -> Result<Bytes, Failure> {
    let (longest, within) = match route {
        Route::Mac(MacRoute::State | MacRoute::Usage) => (LONGEST_REPORT, REPORT_WITHIN),
        _ => (LONGEST_BODY, ARRIVE_WITHIN),
    };
    match timeout(within, Limited::new(body, longest).collect()).await {
        Ok(Ok(body)) => Ok(body.to_bytes()),
        Ok(Err(error)) if error.is::<http_body_util::LengthLimitError>() => Err(TOO_LARGE),
        _ => Err(BAD_REQUEST),
    }
}

/// Takes what is left of a refused body, within bounds. Closing a connection with unread data resets it, and the
/// answer could be lost.
async fn discard(body: &mut Incoming) {
    let rest = async {
        let mut left = LONGEST_REFUSED_BODY;
        while let Some(Ok(frame)) = body.frame().await {
            let length = frame.data_ref().map_or(0, Bytes::len);
            if length >= left {
                break;
            }
            left -= length;
        }
    };
    let _ = timeout(DISCARD_WITHIN, rest).await;
}

// MARK: Answers

/// Why a request gets nothing. The page decides by `code`; `text` is for the user.
#[derive(Debug)]
pub struct Failure {
    status: StatusCode,
    pub code: &'static str,
    pub text: &'static str,
}

pub const fn failure(status: StatusCode, code: &'static str, text: &'static str) -> Failure {
    Failure { status, code, text }
}

const FORBIDDEN_HOST: Failure = failure(
    StatusCode::FORBIDDEN,
    "forbidden_host",
    "This address can't be used for this page.",
);
const UNKNOWN_PATH: Failure = failure(
    StatusCode::NOT_FOUND,
    "unknown_path",
    "There is nothing at this address.",
);
const METHOD_NOT_ALLOWED: Failure = failure(
    StatusCode::METHOD_NOT_ALLOWED,
    "method_not_allowed",
    "This can't be done at this address.",
);
const FORBIDDEN_ORIGIN: Failure = failure(
    StatusCode::FORBIDDEN,
    "forbidden_origin",
    "This request came from another page.",
);
const NOT_PAIRED: Failure = failure(
    StatusCode::UNAUTHORIZED,
    "not_paired",
    "This device isn't connected.",
);
const NOT_CONNECTED: Failure = failure(
    StatusCode::UNAUTHORIZED,
    "not_paired",
    "This Mac isn't connected.",
);
const VIEW_ONLY: Failure = failure(
    StatusCode::FORBIDDEN,
    "view_only",
    "This device can only view.",
);
const TOO_LARGE: Failure = failure(
    StatusCode::PAYLOAD_TOO_LARGE,
    "too_large",
    "This request is too large.",
);
pub const BAD_REQUEST: Failure = failure(
    StatusCode::BAD_REQUEST,
    "bad_request",
    "This request can't be read.",
);
const INTERNAL: Failure = failure(
    StatusCode::INTERNAL_SERVER_ERROR,
    "internal",
    "Something went wrong.",
);
const WRONG_CODE: Failure = failure(
    StatusCode::FORBIDDEN,
    "wrong_code",
    "That code isn't right. Check it on your Mac.",
);
const NO_CODE: Failure = failure(
    StatusCode::GONE,
    "no_code",
    "This code no longer works. Create a new one on your Mac.",
);
pub const ID_REUSED: Failure = failure(
    StatusCode::CONFLICT,
    "id_reused",
    "This change was already sent.",
);
pub const STARTING: Failure = failure(
    StatusCode::SERVICE_UNAVAILABLE,
    "starting",
    "CrossBar is still starting. Try again in a moment.",
);
pub const NOT_FOUND: Failure = failure(
    StatusCode::NOT_FOUND,
    "not_found",
    "This isn't there any more.",
);
pub const NOT_READY: Failure = failure(
    StatusCode::UNPROCESSABLE_ENTITY,
    "not_ready",
    "Sign in to this account on your Mac first.",
);
pub const BUSY: Failure = failure(
    StatusCode::CONFLICT,
    "busy",
    "This app's account is already being changed.",
);

pub const OFFLINE: Failure = failure(
    StatusCode::CONFLICT,
    "offline",
    "That Mac isn't connected now.",
);
pub const TOO_LATE: Failure = failure(
    StatusCode::CONFLICT,
    "too_late",
    "This request is no longer waiting.",
);
pub const SAME_MAC: Failure = failure(
    StatusCode::CONFLICT,
    "same_mac",
    "This is the code of this Mac. Enter it on the other one.",
);
pub const OTHER_VERSION: Failure = failure(
    StatusCode::CONFLICT,
    "other_version",
    "The Macs have different versions of CrossBar. Update it on both.",
);
pub const MACS_OFF: Failure = failure(
    StatusCode::FORBIDDEN,
    "macs_off",
    "Other Macs can't connect to this one.",
);

impl From<rusqlite::Error> for Failure {
    fn from(error: rusqlite::Error) -> Self {
        crate::log(format_args!("database error: {}", describe(&error)));
        INTERNAL
    }
}

impl From<Failure> for Reply {
    fn from(failure: Failure) -> Self {
        #[derive(Serialize)]
        struct Error {
            error: &'static str,
            code: &'static str,
        }
        json(
            failure.status,
            &Error {
                error: failure.text,
                code: failure.code,
            },
        )
    }
}

pub fn json(status: StatusCode, value: &impl Serialize) -> Reply {
    let body = serde_json::to_vec(value).expect("answers have only text as keys");
    let mut reply = Response::new(Full::from(body));
    *reply.status_mut() = status;
    let headers = reply.headers_mut();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json; charset=utf-8"),
    );
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    reply
}

pub fn nothing_new() -> Reply {
    let mut reply = Response::new(Full::default());
    *reply.status_mut() = StatusCode::NO_CONTENT;
    reply
}

/// Adds the headers that every answer carries.
fn secured(mut reply: Reply) -> Reply {
    for (name, value) in [
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        (header::REFERRER_POLICY, "no-referrer"),
        (header::X_FRAME_OPTIONS, "DENY"),
        (header::CONTENT_SECURITY_POLICY, POLICY),
    ] {
        reply
            .headers_mut()
            .insert(name, HeaderValue::from_static(value));
    }
    reply
}

fn file(asset: &Asset, headers: &HeaderMap) -> Reply {
    let etag = asset.etag();
    let known = headers
        .get_all(header::IF_NONE_MATCH)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .any(|value| {
            value
                .split(',')
                .map(str::trim)
                .any(|tag| tag == "*" || tag.strip_prefix("W/").unwrap_or(tag) == etag)
        });
    let mut reply = Response::new(Full::from(if known { &[] } else { asset.content }));
    if known {
        *reply.status_mut() = StatusCode::NOT_MODIFIED;
    }
    let headers = reply.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(asset.kind));
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
    headers.insert(
        header::ETAG,
        HeaderValue::from_str(&etag).expect("hex digits in quotes"),
    );
    reply
}

// MARK: Checks

#[derive(Debug, PartialEq)]
enum Route {
    File(usize),
    Pair,
    Limits,
    Refresh,
    History,
    BurnRate,
    Apps,
    Change(String),
    Mac(MacRoute),
}

fn mac_route(path: &str) -> Option<MacRoute> {
    let id = |id: &str| (!id.is_empty() && !id.contains('/')).then(|| id.to_string());
    Some(match path {
        "" => MacRoute::Leave,
        "/pair" => MacRoute::Pair,
        "/state" => MacRoute::State,
        "/usage" => MacRoute::Usage,
        "/updates" => MacRoute::Updates,
        "/name" => MacRoute::Name,
        "/invite" => MacRoute::Invite,
        "/hub" => MacRoute::Hub,
        "/hub/archive" => MacRoute::Archive,
        "/hub/hand-over" => MacRoute::HandOver,
        "/hub/give-up" => MacRoute::GiveUp,
        _ => match path.strip_prefix("/requests/") {
            Some(rest) => MacRoute::Request(id(rest)?),
            None => MacRoute::Change(id(path.strip_prefix("/changes/")?)?),
        },
    })
}

fn route(method: &Method, path: &str) -> Result<Route, Failure> {
    let asset = ASSETS.iter().position(|asset| asset.path == path);
    let route = match (asset, path.strip_prefix("/api/v1/")) {
        (Some(index), _) => Route::File(index),
        (None, Some("pair")) => Route::Pair,
        (None, Some("limits")) => Route::Limits,
        (None, Some("limits/refresh")) => Route::Refresh,
        (None, Some("limits/history")) => Route::History,
        (None, Some("limits/burn-rate")) => Route::BurnRate,
        (None, Some("apps")) => Route::Apps,
        (None, Some(path)) => match path.strip_prefix("changes/") {
            Some(id) if !id.is_empty() && !id.contains('/') => Route::Change(id.into()),
            _ => match path.strip_prefix("mac").and_then(mac_route) {
                Some(route) => Route::Mac(route),
                None => return Err(UNKNOWN_PATH),
            },
        },
        (None, None) => return Err(UNKNOWN_PATH),
    };
    let reads = matches!(*method, Method::GET | Method::HEAD);
    let allowed = match &route {
        Route::Pair | Route::Refresh => method == Method::POST,
        Route::Mac(route) => match route {
            MacRoute::Pair | MacRoute::Request(_) | MacRoute::HandOver | MacRoute::GiveUp => {
                method == Method::POST
            }
            MacRoute::State | MacRoute::Change(_) | MacRoute::Name | MacRoute::Hub => {
                method == Method::PUT
            }
            MacRoute::Invite => matches!(*method, Method::POST | Method::DELETE),
            MacRoute::Usage => matches!(*method, Method::GET | Method::PUT),
            MacRoute::Updates | MacRoute::Archive => method == Method::GET,
            MacRoute::Leave => method == Method::DELETE,
        },
        Route::Change(_) => reads || method == Method::PUT,
        _ => reads,
    };
    if allowed {
        Ok(route)
    } else {
        Err(METHOD_NOT_ALLOWED)
    }
}

/// The address a request was sent to. The cookie and the page's origin follow from it.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Address {
    Loopback,
    Published,
}

impl Address {
    fn scheme(self) -> &'static str {
        match self {
            Self::Loopback => "http://",
            Self::Published => "https://",
        }
    }

    /// The name of a cookie says which rules the browser holds it to, so the other one is never accepted.
    fn cookie(self) -> &'static str {
        match self {
            Self::Loopback => "crossbar",
            Self::Published => "__Host-crossbar",
        }
    }
}

/// A request that passed the checks.
struct Access {
    route: Route,
    address: Address,
    /// The phone or the Mac, and its token. Only pairing goes without.
    from: Option<(Device, String)>,
}

/// The one value of a header. Two could be read differently by whoever passed the request on.
fn single(headers: &HeaderMap, name: HeaderName) -> Option<&str> {
    let mut values = headers.get_all(name).iter();
    let value = values.next()?.to_str().ok()?;
    values.next().is_none().then_some(value)
}

/// A host in lowercase, without the port that `https` has anyway.
fn host(text: &str) -> String {
    let text = text.to_ascii_lowercase();
    text.strip_suffix(":443").map(Into::into).unwrap_or(text)
}

pub fn published_host(origin: &str) -> Option<String> {
    origin
        .strip_prefix("https://")
        .filter(|rest| !rest.is_empty() && !rest.contains('/'))
        .map(host)
}

impl State {
    /// The rules of every request, in the order in which they apply.
    fn check(&self, head: &Parts) -> Result<Access, Failure> {
        // The address in the first line of a request to a proxy would count more than `Host`.
        let given = single(&head.headers, header::HOST).filter(|_| head.uri.authority().is_none());
        let given = given.map(host).ok_or(FORBIDDEN_HOST)?;
        let address = if self.published.as_ref() == Some(&given) {
            Address::Published
        } else if self.port.is_some_and(|port| {
            ["127.0.0.1", "localhost"]
                .iter()
                .any(|name| given == format!("{name}:{port}"))
        }) {
            Address::Loopback
        } else {
            return Err(FORBIDDEN_HOST);
        };

        let route = route(&head.method, head.uri.path())?;
        if let Route::Mac(_) = route {
            return Ok(Access {
                from: self.check_mac(&route, &head.headers)?,
                route,
                address,
            });
        }
        if !self.serves_phones {
            return Err(UNKNOWN_PATH);
        }
        if let Route::File(_) = route {
            return Ok(Access {
                route,
                address,
                from: None,
            });
        }

        if head
            .headers
            .get_all("sec-fetch-site")
            .iter()
            .any(|site| site != "same-origin")
        {
            return Err(FORBIDDEN_ORIGIN);
        }
        if matches!(head.method, Method::POST | Method::PUT) {
            // Another service on this Mac's Tailscale name is the same site, but never the same origin.
            single(&head.headers, header::ORIGIN)
                .and_then(|origin| origin.strip_prefix(address.scheme()))
                .filter(|origin| host(origin) == given)
                .ok_or(FORBIDDEN_ORIGIN)?;
        }

        let phone = match token(&head.headers, address.cookie()) {
            Some(token) => self
                .db
                .device_by_token(&pair::hash(token))?
                .filter(|device| device.mac.is_none())
                .map(|device| (device, token.to_string())),
            None => None,
        };
        match &phone {
            None if route != Route::Pair => Err(NOT_PAIRED),
            Some((device, _)) if head.method == Method::PUT && !device.can_change => Err(VIEW_ONLY),
            _ => Ok(Access {
                route,
                address,
                from: phone,
            }),
        }
    }

    /// The Mac a request comes from. It has a token and never comes from a browser.
    fn check_mac(
        &self,
        route: &Route,
        headers: &HeaderMap,
    ) -> Result<Option<(Device, String)>, Failure> {
        if headers.contains_key("sec-fetch-site") || headers.contains_key(header::ORIGIN) {
            return Err(FORBIDDEN_ORIGIN);
        }
        if !self.serves_macs {
            return Err(MACS_OFF);
        }
        if let Route::Mac(MacRoute::Pair) = route {
            return Ok(None);
        }
        let token = single(headers, header::AUTHORIZATION)
            .and_then(|value| value.strip_prefix("Bearer "))
            .ok_or(NOT_CONNECTED)?;
        let device = self.db.device_by_token(&pair::hash(token))?;
        let device = device
            .filter(|device| device.mac.is_some())
            .ok_or(NOT_CONNECTED)?;
        Ok(Some((device, token.into())))
    }

    /// Answers a request whose body has arrived. Checks it again: the phone may have been removed since.
    pub fn respond(&mut self, head: &Parts, body: &[u8], now: i64) -> Reply {
        let reply = self
            .check(head)
            .and_then(|access| self.answer(access, head, body, now))
            .unwrap_or_else(Into::into);
        self.tell_macs(now);
        secured(reply)
    }

    fn answer(&mut self, access: Access, head: &Parts, body: &[u8], now: i64) -> Answer {
        if let Route::File(index) = access.route {
            return Ok(file(&ASSETS[index], &head.headers));
        }
        if let Some((device, _)) = &access.from
            && self.db.saw(device, now)?
        {
            self.send_devices()?;
        }
        self.requests.settle(now);
        let query = head.uri.query().unwrap_or_default();
        match access.route {
            Route::Mac(MacRoute::Pair) => self.connect_mac(body, now),
            Route::Mac(route) => {
                let (device, _) = access.from.ok_or(NOT_CONNECTED)?;
                self.answer_mac(route, device, &head.method, query, body, now)
            }
            Route::Pair => self.pair(&access, &head.headers, body, now),
            Route::Limits => {
                let accounts = self.all_accounts();
                let limits = self.limits(&accounts, zone_of(query)?, now)?;
                Ok(json(StatusCode::OK, &limits))
            }
            Route::Refresh => {
                let zone = zone_of(query)?;
                let refreshing = self.refresh(now);
                let status = if refreshing {
                    StatusCode::ACCEPTED
                } else {
                    StatusCode::OK
                };
                let accounts = self.all_accounts();
                let mut reply = json(status, &self.limits(&accounts, zone, now)?);
                // The same cookie again, so that a phone in use stays connected.
                if let Some((_, token)) = &access.from {
                    set_cookie(&mut reply, access.address, token);
                }
                Ok(reply)
            }
            Route::History => {
                let zone = zone_of(query)?;
                let name = |field| {
                    let value = parameter(query, field)?;
                    (1..=LONGEST_NAME)
                        .contains(&value.chars().count())
                        .then_some(value)
                };
                let (account, resource) = name("account_id")
                    .zip(name("resource"))
                    .ok_or(BAD_REQUEST)?;
                Ok(json(
                    StatusCode::OK,
                    &limits::history(&self.db, &account, &resource, now, zone)?,
                ))
            }
            Route::BurnRate => {
                #[derive(Serialize)]
                struct Rates {
                    providers: Vec<burn::Rate>,
                }
                let accounts = self.all_accounts();
                let plans: HashMap<&str, &str> = accounts
                    .iter()
                    .filter_map(|account| Some((account.key.as_str(), account.plan.as_deref()?)))
                    .collect();
                let providers =
                    burn::rates(&self.db, &self.all_costs(), &plans, now, zone_of(query)?)?;
                Ok(json(StatusCode::OK, &Rates { providers }))
            }
            Route::Apps => {
                let can_change = access.from.is_some_and(|(device, _)| device.can_change);
                Ok(json(StatusCode::OK, &self.apps(can_change, now)))
            }
            Route::Change(id) if head.method == Method::PUT => {
                let wish = serde_json::from_slice(body)
                    .ok()
                    .filter(|_| pair::is_uuid(&id))
                    .ok_or(BAD_REQUEST)?;
                let (is_new, change) = self.ask(&id, wish, None, now)?;
                let status = if is_new {
                    StatusCode::ACCEPTED
                } else {
                    StatusCode::OK
                };
                Ok(json(status, change))
            }
            Route::Change(id) => {
                let change = self.requests.change(&id).ok_or(NOT_FOUND)?;
                Ok(json(StatusCode::OK, change))
            }
            Route::File(_) => unreachable!("answered above"),
        }
    }
}

/// The value of the cookie with exactly this name.
fn token<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(';'))
        .find_map(|cookie| cookie.trim().strip_prefix(name)?.strip_prefix('='))
}

fn set_cookie(reply: &mut Reply, address: Address, token: &str) {
    let secure = if address == Address::Published {
        " Secure;"
    } else {
        ""
    };
    let cookie = format!(
        "{}={token}; Path=/; Max-Age={COOKIE_AGE}; HttpOnly;{secure} SameSite=Strict",
        address.cookie()
    );
    reply.headers_mut().insert(
        header::SET_COOKIE,
        HeaderValue::from_str(&cookie).expect("hex digits"),
    );
}

fn zone_of(query: &str) -> Result<Tz, Failure> {
    parameter(query, "timezone")
        .and_then(|name| name.parse().ok())
        .ok_or(BAD_REQUEST)
}

/// A field of the query as `URLSearchParams` writes it, or nothing if it is missing or not text.
pub fn parameter(query: &str, name: &str) -> Option<String> {
    let value = query
        .split('&')
        .find_map(|field| field.strip_prefix(name)?.strip_prefix('='))?;
    let mut bytes = Vec::with_capacity(value.len());
    let mut rest = value.bytes();
    while let Some(byte) = rest.next() {
        bytes.push(match byte {
            b'+' => b' ',
            b'%' => {
                let mut digit = || char::from(rest.next()?).to_digit(16);
                (digit()? * 16 + digit()?) as u8
            }
            other => other,
        });
    }
    String::from_utf8(bytes).ok()
}

// MARK: Pairing

impl State {
    /// Uses up the code if it is right and made for this kind of device.
    pub fn enter_code(&mut self, typed: &str, is_mac: bool, now: i64) -> Result<Guest, Failure> {
        self.expire_code(now);
        let (result, ended) = match self.codes.check(typed, is_mac) {
            Try::Right(guest) => (Ok(guest), End::Used),
            Try::Wrong(tries) => {
                crate::log(format_args!("wrong code, try {tries}"));
                return Err(WRONG_CODE);
            }
            Try::Locked => {
                crate::log(format_args!("too many wrong codes"));
                (Err(NO_CODE), End::Locked)
            }
            Try::NoCode => return Err(NO_CODE),
        };
        self.out.push(Outgoing::Pairing(Pairing::Ended { ended }));
        result
    }

    fn pair(&mut self, access: &Access, headers: &HeaderMap, body: &[u8], now: i64) -> Answer {
        #[derive(Deserialize)]
        struct Typed {
            code: String,
        }
        #[derive(Serialize)]
        struct Paired {
            can_change: bool,
        }
        let typed: Typed = serde_json::from_slice(body).map_err(|_| BAD_REQUEST)?;
        let guest = self.enter_code(&typed.code, false, now)?;
        let can_change = guest == Guest::Phone { can_change: true };
        let token = pair::token();
        let agent = headers
            .get(header::USER_AGENT)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default();
        let device = Device {
            id: pair::uuid(),
            name: pair::device_name(agent).into(),
            named_at: 0,
            can_change,
            mac: None,
            created_at: now,
            last_seen_at: now,
        };
        // Pairing a phone again leaves no second entry.
        let replaced = access.from.as_ref().map(|(device, _)| device.id.as_str());
        self.db.add_device(&device, &pair::hash(&token), replaced)?;
        crate::log(format_args!("paired phone {}", &device.id[..8]));
        self.send_devices()?;
        let mut reply = json(StatusCode::OK, &Paired { can_change });
        set_cookie(&mut reply, access.address, &token);
        Ok(reply)
    }
}

// MARK: Limits

#[derive(Serialize)]
struct Limits<'a> {
    refreshing: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    updated_at: Option<String>,
    accounts: Vec<AccountLimits<'a>>,
}

#[derive(Serialize)]
struct AccountLimits<'a> {
    account_id: &'a str,
    provider_kind: &'a str,
    provider_name: &'a str,
    display_name: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    plan: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fetched_at: Option<String>,
    stale: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    problem: Option<&'a str>,
    resources: Map<String, Value>,
}

impl State {
    fn limits<'a>(
        &self,
        accounts: &'a [Account],
        zone: Tz,
        now: i64,
    ) -> rusqlite::Result<Limits<'a>> {
        let accounts = accounts
            .iter()
            .map(|account| self.account_limits(account, zone, now));
        Ok(Limits {
            refreshing: self
                .requests
                .refresh
                .as_ref()
                .is_some_and(|refresh| refresh.is_running(now)),
            updated_at: self.updated_at.map(zone::utc_text),
            accounts: accounts.collect::<rusqlite::Result<_>>()?,
        })
    }

    fn account_limits<'a>(
        &self,
        account: &'a Account,
        zone: Tz,
        now: i64,
    ) -> rusqlite::Result<AccountLimits<'a>> {
        let mut resources = account.resources.clone();
        for (name, resource) in &mut resources {
            if limits::window_seconds(resource).is_some_and(|seconds| seconds >= LONG_WINDOW)
                && let Some(delta) = limits::today_delta(&self.db, &account.key, name, now, zone)?
            {
                resource["today_delta"] = delta.into();
            }
        }
        Ok(AccountLimits {
            account_id: &account.key,
            provider_kind: &account.provider,
            provider_name: &account.provider_name,
            display_name: &account.name,
            plan: account.plan.as_deref(),
            fetched_at: account.fetched_at.map(zone::utc_text),
            stale: account.expires_at.is_some_and(|time| now > time),
            problem: account.problem.as_deref(),
            resources,
        })
    }

    /// Asks the app to read the limits again unless it just did, and says whether that is running.
    fn refresh(&mut self, now: i64) -> bool {
        if let Some(refresh) = &self.requests.refresh {
            if refresh.is_running(now) {
                return true;
            }
            if refresh.is_recent(now) {
                return false;
            }
        }
        let id = pair::uuid();
        self.requests.refresh = Some(Refresh::new(id.clone(), self.readers(now), now));
        self.request(id, Kind::Refresh, now);
        true
    }
}

// MARK: Apps

#[derive(Serialize)]
struct Apps<'a> {
    can_change: bool,
    macs: Vec<MacApps<'a>>,
}

#[derive(Serialize)]
struct MacApps<'a> {
    id: &'a str,
    name: &'a str,
    /// Another Mac shows as it was when it isn't online, and can't be changed.
    online: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    last_seen_at: Option<String>,
    apps: Vec<App<'a>>,
}

#[derive(Serialize)]
struct App<'a> {
    app: &'a str,
    name: &'static str,
    presence: &'a str,
    effect: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    changing_to: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    problem: Option<&'a str>,
    accounts: Vec<Choice<'a>>,
}

#[derive(Serialize)]
struct Choice<'a> {
    account_id: &'a str,
    name: String,
    in_use: bool,
    state: &'static str,
}

/// The name of an app and the provider its accounts are from.
fn app_name(app: &str) -> Option<(&'static str, &'static str)> {
    Some(match app {
        "claudeApp" => ("Claude Desktop", "claude"),
        "claudeCode" => ("Claude CLI", "claude"),
        "codex" => ("Codex", "codex"),
        "antigravity" => ("Antigravity", "antigravity"),
        _ => return None,
    })
}

/// What names an account within its provider.
fn short_key(key: &str) -> &str {
    key.split_once(':').map_or("", |(_, rest)| rest)
}

impl State {
    fn apps(&self, can_change: bool, now: i64) -> Apps<'_> {
        let own = self.seats.iter().map(|seats| MacApps {
            id: &self.mac.id,
            name: &self.mac.name,
            online: true,
            last_seen_at: None,
            apps: self.apps_of(seats, &self.accounts),
        });
        let others = self.others.iter().map(|(id, other)| {
            let online = other.is_online(now);
            let seats = other.seats.as_ref();
            MacApps {
                id,
                name: other.name(),
                online,
                last_seen_at: (!online).then(|| zone::utc_text(other.last_seen_at())),
                apps: seats.map_or(vec![], |seats| self.apps_of(seats, &other.accounts)),
            }
        });
        Apps {
            can_change,
            macs: own.chain(others).collect(),
        }
    }

    /// The apps of a Mac that has these accounts.
    fn apps_of<'a>(&self, seats: &'a Seats, accounts: &'a [Account]) -> Vec<App<'a>> {
        let changing = |app: &str| {
            let busy = seats.busy.as_ref().filter(|busy| busy.app == app)?;
            busy.account.as_deref()
        };
        seats
            .apps
            .iter()
            .filter(|seat| seat.presence != "notInstalled")
            .filter_map(|seat| {
                let (name, provider) = app_name(&seat.app)?;
                Some(App {
                    app: &seat.app,
                    name,
                    presence: &seat.presence,
                    effect: &seat.effect,
                    changing_to: changing(&seat.app),
                    problem: seat.problem.as_deref(),
                    accounts: self.choices(seat, provider, accounts),
                })
            })
            .collect()
    }

    /// The accounts of an app in the order of CrossBar's own list: those it can use, then those that need a
    /// sign-in.
    fn choices<'a>(
        &self,
        seat: &'a Seat,
        provider: &str,
        accounts: &'a [Account],
    ) -> Vec<Choice<'a>> {
        let mut registered: Vec<&str> = Vec::new();
        for account in accounts
            .iter()
            .filter(|account| account.provider == provider)
        {
            // No sign-in names a local account, so it can't be told from the one an app uses.
            if !short_key(&account.key).starts_with("local-")
                && !registered.contains(&account.key.as_str())
            {
                registered.push(&account.key);
            }
        }
        let known: Vec<&str> = seat
            .ready
            .iter()
            .chain(&seat.current)
            .map(String::as_str)
            .collect();
        let mut others: Vec<&str> = known
            .iter()
            .copied()
            .filter(|key| !registered.contains(key))
            .collect();
        others.sort_unstable();
        others.dedup();
        let (usable, unknown): (Vec<&str>, Vec<&str>) =
            registered.iter().partition(|key| known.contains(*key));
        let has = |keys: &[String], key: &str| keys.iter().any(|other| other == key);
        [usable, others, unknown]
            .concat()
            .into_iter()
            .map(|key| Choice {
                account_id: key,
                name: self.account_name(key),
                in_use: has(&seat.current, key),
                state: if has(&seat.ready, key) {
                    "ready"
                } else if has(&seat.ended, key) {
                    "ended"
                } else {
                    "not_signed_in"
                },
            })
            .collect()
    }

    fn account_name(&self, key: &str) -> String {
        let others = self.others.values().flat_map(|other| &other.accounts);
        let mut accounts = self.accounts.iter().chain(others);
        match accounts.find(|account| account.key == key) {
            Some(account) => account.name.clone(),
            None => format!(
                "Account {}",
                short_key(key).chars().take(8).collect::<String>()
            ),
        }
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use crate::channel::Mac;
    use crate::channel::tests::{LIMITS, SEATS};
    use crate::db::Db;
    use crate::zone::tests::t;
    use serde_json::json;

    const PORT: u16 = 49210;
    pub const LOCAL: &str = "127.0.0.1:49210";
    pub const REMOTE: &str = "test-mac.example.ts.net:8443";
    pub const MAC: &str = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10";
    pub const ID: &str = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01";
    pub const NOW: i64 = 1_798_340_401;
    pub const SEOUL: &str = "timezone=Asia%2FSeoul";

    /// A server with its clock, and what it sent to the app.
    pub struct Server {
        pub state: State,
        pub now: i64,
    }

    pub struct Got {
        pub status: u16,
        headers: HeaderMap,
        pub body: Vec<u8>,
    }

    impl Got {
        pub fn json(&self) -> Value {
            serde_json::from_slice(&self.body).unwrap()
        }

        pub fn code(&self) -> (u16, String) {
            (
                self.status,
                self.json()["code"].as_str().unwrap_or_default().into(),
            )
        }

        fn header(&self, name: &str) -> &str {
            self.headers
                .get(name)
                .map_or("", |value| value.to_str().unwrap())
        }
    }

    pub fn fails(status: u16, code: &str) -> (u16, String) {
        (status, code.into())
    }

    impl Server {
        fn empty() -> Self {
            let mac = Mac {
                id: MAC.to_uppercase(),
                name: "Test Mac".into(),
            };
            Self {
                state: State::new(Db::in_memory(), mac, Some(PORT)),
                now: NOW,
            }
        }

        pub fn new() -> Self {
            let mut server = Self::empty();
            server.tell(LIMITS);
            server.tell(SEATS);
            server.tell(&format!(
                r#"{{"type":"publish","origin":"https://{REMOTE}"}}"#
            ));
            server
        }

        pub fn tell(&mut self, message: &str) {
            self.state.receive(message.as_bytes(), self.now);
        }

        /// The messages to the app since the last call.
        pub fn sent(&mut self) -> Vec<Value> {
            self.state
                .out
                .drain(..)
                .map(|message| serde_json::to_value(message).unwrap())
                .collect()
        }

        pub fn send(
            &mut self,
            method: &str,
            path: &str,
            headers: &[(&str, &str)],
            body: &str,
        ) -> Got {
            let mut request = Request::builder().method(method).uri(path);
            for (name, value) in headers {
                request = request.header(*name, *value);
            }
            let (head, ()) = request.body(()).unwrap().into_parts();
            let (head, body) = self
                .state
                .respond(&head, body.as_bytes(), self.now)
                .into_parts();
            let body = std::pin::pin!(body.collect());
            let mut context = std::task::Context::from_waker(std::task::Waker::noop());
            let std::task::Poll::Ready(Ok(body)) = body.poll(&mut context) else {
                panic!()
            };
            Got {
                status: head.status.as_u16(),
                headers: head.headers,
                body: body.to_bytes().to_vec(),
            }
        }

        pub fn get(&mut self, path: &str, cookie: &str) -> Got {
            self.send("GET", path, &[("host", LOCAL), ("cookie", cookie)], "")
        }

        pub fn write(&mut self, method: &str, path: &str, cookie: &str, body: &str) -> Got {
            let headers = [
                ("host", LOCAL),
                ("origin", "http://127.0.0.1:49210"),
                ("cookie", cookie),
            ];
            self.send(method, path, &headers, body)
        }

        pub fn code(&mut self, can_change: bool) -> String {
            self.sent();
            self.tell(&format!(
                r#"{{"type":"pair_start","can_change":{can_change}}}"#
            ));
            self.sent()[0]["code"].as_str().unwrap().into()
        }

        pub fn enter(&mut self, code: &str, cookie: &str) -> Got {
            self.write(
                "POST",
                "/api/v1/pair",
                cookie,
                &json!({"code": code}).to_string(),
            )
        }

        /// Pairs a phone and returns its cookie.
        pub fn pair(&mut self, can_change: bool) -> String {
            let code = self.code(can_change);
            let got = self.enter(&code, "");
            assert_eq!(
                (got.status, got.json()),
                (200, json!({"can_change": can_change}))
            );
            got.header("set-cookie").split(';').next().unwrap().into()
        }

        fn device(&self) -> Device {
            self.state.db.devices().unwrap().pop().unwrap()
        }

        pub fn wish(&mut self, id: &str, cookie: &str, app: &str, account: &str) -> Got {
            let body = json!({"mac": MAC, "app": app, "account_id": account}).to_string();
            self.write("PUT", &format!("/api/v1/changes/{id}"), cookie, &body)
        }
    }

    #[test]
    fn only_known_hosts_are_answered() {
        let mut server = Server::new();
        for path in ["/", "/nothing", "/api/v1/limits"] {
            for host in [
                "evil.example",
                "127.0.0.1",
                "127.0.0.1:1",
                "test-mac.example.ts.net",
                "[::1]:49210",
                "",
            ] {
                let got = server.send("GET", path, &[("host", host)], "");
                assert_eq!(got.code(), fails(403, "forbidden_host"), "{host}{path}");
            }
            assert_eq!(
                server.send("GET", path, &[], "").code(),
                fails(403, "forbidden_host")
            );
            let two = [("host", LOCAL), ("host", "evil.example")];
            assert_eq!(
                server.send("GET", path, &two, "").code(),
                fails(403, "forbidden_host")
            );
        }
        let proxied = server.send("GET", "http://evil.example/", &[("host", LOCAL)], "");
        assert_eq!(proxied.code(), fails(403, "forbidden_host"));
        for host in [
            LOCAL,
            "localhost:49210",
            "LOCALHOST:49210",
            REMOTE,
            "Test-Mac.Example.ts.net:8443",
        ] {
            assert_eq!(
                server.send("GET", "/", &[("host", host)], "").status,
                200,
                "{host}"
            );
        }
        server.tell(r#"{"type":"publish","origin":null}"#);
        assert_eq!(server.send("GET", "/", &[("host", REMOTE)], "").status, 403);
    }

    #[test]
    fn the_port_of_https_can_be_left_out() {
        for origin in ["https://a.ts.net", "https://a.ts.net:443"] {
            let mut server = Server::new();
            server.tell(&format!(r#"{{"type":"publish","origin":"{origin}"}}"#));
            for host in ["a.ts.net", "a.ts.net:443"] {
                assert_eq!(server.send("GET", "/", &[("host", host)], "").status, 200);
                for from in ["https://a.ts.net", "https://a.ts.net:443"] {
                    let got = server.send(
                        "POST",
                        "/api/v1/pair",
                        &[("host", host), ("origin", from)],
                        "{}",
                    );
                    assert_eq!(got.code(), fails(400, "bad_request"));
                }
            }
            assert_eq!(
                server
                    .send("GET", "/", &[("host", "a.ts.net:8443")], "")
                    .status,
                403
            );
        }
        for origin in [
            "http://a.ts.net",
            "https://",
            "https://a.ts.net/x",
            "a.ts.net",
        ] {
            assert_eq!(published_host(origin), None, "{origin}");
        }
    }

    #[test]
    fn paths_and_methods() {
        let mut server = Server::new();
        let mut code =
            |method: &str, path: &str| server.send(method, path, &[("host", LOCAL)], "").code();
        for path in [
            "/index.html",
            "/app.js/",
            "/api",
            "/api/v1/",
            "/api/v2/limits",
            "/api/v1/changes/",
            "/api/v1/changes/a/b",
            "//",
        ] {
            assert_eq!(code("GET", path), fails(404, "unknown_path"), "{path}");
        }
        for (method, path) in [
            ("POST", "/"),
            ("OPTIONS", "/"),
            ("OPTIONS", "/api/v1/limits"),
            ("GET", "/api/v1/pair"),
            ("HEAD", "/api/v1/limits/refresh"),
            ("POST", "/api/v1/changes/a"),
            ("DELETE", "/api/v1/apps"),
        ] {
            assert_eq!(
                code(method, path),
                fails(405, "method_not_allowed"),
                "{method} {path}"
            );
        }
    }

    #[test]
    fn only_the_page_itself_can_write() {
        let mut server = Server::new();
        let pair = |server: &mut Server, headers: &[(&str, &str)]| {
            server
                .send("POST", "/api/v1/pair", headers, r#"{"code":"x"}"#)
                .code()
        };
        let forbidden = fails(403, "forbidden_origin");
        for origin in [
            "https://evil.example",
            "null",
            "",
            "http://127.0.0.1:1",
            "https://127.0.0.1:49210",
            "http://localhost:49210",
            "http://127.0.0.1:49210/",
            "https://test-mac.example.ts.net:8443",
        ] {
            assert_eq!(
                pair(&mut server, &[("host", LOCAL), ("origin", origin)]),
                forbidden,
                "{origin}"
            );
        }
        for origin in [
            "https://test-mac.example.ts.net",
            "https://test-mac.example.ts.net:10443",
            "http://test-mac.example.ts.net:8443",
            "http://127.0.0.1:49210",
        ] {
            assert_eq!(
                pair(&mut server, &[("host", REMOTE), ("origin", origin)]),
                forbidden,
                "{origin}"
            );
        }
        assert_eq!(pair(&mut server, &[("host", LOCAL)]), forbidden);
        let two = [
            ("host", LOCAL),
            ("origin", "http://127.0.0.1:49210"),
            ("origin", "https://evil.example"),
        ];
        assert_eq!(pair(&mut server, &two), forbidden);
        for (host, origin) in [
            (LOCAL, "http://127.0.0.1:49210"),
            ("localhost:49210", "http://localhost:49210"),
            (REMOTE, "https://test-mac.example.ts.net:8443"),
        ] {
            assert_eq!(
                pair(&mut server, &[("host", host), ("origin", origin)]),
                fails(410, "no_code")
            );
        }
    }

    #[test]
    fn other_sites_cannot_read_the_api() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        for (site, status) in [
            ("same-origin", 200),
            ("same-site", 403),
            ("cross-site", 403),
            ("none", 403),
        ] {
            let headers = [
                ("host", LOCAL),
                ("cookie", cookie.as_str()),
                ("sec-fetch-site", site),
            ];
            assert_eq!(
                server.send("GET", "/api/v1/apps", &headers, "").status,
                status,
                "{site}"
            );
            assert_eq!(
                server.send("GET", "/", &headers, "").status,
                200,
                "a link to the page works"
            );
        }
    }

    #[test]
    fn the_api_needs_a_paired_phone() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        let paths = [
            "/api/v1/limits",
            "/api/v1/limits/history",
            "/api/v1/limits/burn-rate",
            "/api/v1/apps",
            "/api/v1/changes/x",
        ];
        let token = cookie.strip_prefix("crossbar=").unwrap().to_string();
        assert_eq!(token.len(), 64);
        for path in paths {
            for cookie in [
                "",
                "crossbar=",
                "crossbar=0000",
                &format!("__Host-crossbar={token}"),
                &format!("xcrossbar={token}"),
                &format!("crossbar={}", token.to_uppercase()),
            ] {
                assert_eq!(
                    server.get(path, cookie).code(),
                    fails(401, "not_paired"),
                    "{path} {cookie}"
                );
            }
        }
        assert_eq!(
            server
                .write("POST", "/api/v1/limits/refresh", "", "")
                .status,
            401
        );
        assert_eq!(server.write("PUT", "/api/v1/changes/x", "", "").status, 401);
        assert_eq!(
            server
                .get("/api/v1/apps", &format!("a=b; {cookie}; c"))
                .status,
            200
        );
        // The cookie of a loopback address is not one that the browser would only send over HTTPS.
        for (name, status) in [("crossbar", 401), ("__Host-crossbar", 200)] {
            let headers = [("host", REMOTE), ("cookie", &format!("{name}={token}"))];
            assert_eq!(
                server.send("GET", "/api/v1/apps", &headers, "").status,
                status,
                "{name}"
            );
        }
    }

    #[test]
    fn pairing_sets_the_cookie_of_the_address() {
        let mut server = Server::new();
        for (host, origin, start, end) in [
            (
                LOCAL,
                "http://127.0.0.1:49210",
                "crossbar=",
                "; Path=/; Max-Age=34560000; HttpOnly; SameSite=Strict",
            ),
            (
                REMOTE,
                "https://test-mac.example.ts.net:8443",
                "__Host-crossbar=",
                "; Path=/; Max-Age=34560000; HttpOnly; Secure; SameSite=Strict",
            ),
        ] {
            let code = server.code(false);
            let headers = [
                ("host", host),
                ("origin", origin),
                ("user-agent", "Mozilla/5.0 (iPhone; CPU)"),
            ];
            let got = server.send(
                "POST",
                "/api/v1/pair",
                &headers,
                &json!({"code": code}).to_string(),
            );
            let cookie = got.header("set-cookie");
            let token = cookie
                .strip_prefix(start)
                .and_then(|rest| rest.strip_suffix(end))
                .expect(cookie);
            assert!(
                token.len() == 64
                    && token
                        .bytes()
                        .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
            );
        }
        let device = server.device();
        assert_eq!(
            (device.name.as_str(), device.can_change, device.created_at),
            ("iPhone", false, NOW)
        );
        let sent = server.sent();
        assert_eq!(sent[0], json!({"type":"pairing","ended":"used"}));
        assert_eq!(sent[1]["devices"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn a_code_ends_when_it_was_used_expired_or_guessed() {
        let mut server = Server::new();
        assert_eq!(server.enter("7K3M-Q9TD", "").code(), fails(410, "no_code"));
        let code = server.code(false);
        assert_eq!(
            server
                .enter(&code.to_lowercase().replace('-', " "), "")
                .status,
            200
        );
        assert_eq!(server.enter(&code, "").code(), fails(410, "no_code"));

        let code = server.code(false);
        for _ in 0..4 {
            let got = server.enter("7K3M-Q9TD-1", "");
            assert_eq!(got.code(), fails(403, "wrong_code"));
            assert_eq!(
                got.json()["error"],
                "That code isn't right. Check it on your Mac."
            );
        }
        let got = server.enter("wrong", "");
        assert_eq!(got.code(), fails(410, "no_code"));
        assert_eq!(
            got.json()["error"],
            "This code no longer works. Create a new one on your Mac."
        );
        assert_eq!(server.sent(), [json!({"type":"pairing","ended":"locked"})]);
        assert_eq!(server.enter(&code, "").code(), fails(410, "no_code"));

        let code = server.code(false);
        server.now += 600;
        assert_eq!(server.enter(&code, "").code(), fails(410, "no_code"));
        assert_eq!(server.sent(), [json!({"type":"pairing","ended":"expired"})]);

        let code = server.code(false);
        server.tell(r#"{"type":"pair_cancel"}"#);
        assert_eq!(
            server.sent(),
            [json!({"type":"pairing","ended":"cancelled"})]
        );
        assert_eq!(server.enter(&code, "").code(), fails(410, "no_code"));

        server.code(false);
        for body in ["", "{}", "[]", r#"{"code":1}"#] {
            assert_eq!(
                server.write("POST", "/api/v1/pair", "", body).code(),
                fails(400, "bad_request"),
                "{body}"
            );
        }
        assert!(
            server.state.codes.is_active(),
            "a body without a code is no try"
        );
    }

    #[test]
    fn pairing_again_replaces_the_phone() {
        let mut server = Server::new();
        let first = server.pair(false);
        let code = server.code(true);
        let got = server.enter(&code, &first);
        assert_eq!(got.json(), json!({"can_change": true}));
        assert_eq!(server.state.db.devices().unwrap().len(), 1);
        assert_eq!(server.get("/api/v1/apps", &first).status, 401);
        let code = server.code(true);
        server.enter(&code, "");
        assert_eq!(server.state.db.devices().unwrap().len(), 2);
    }

    #[test]
    fn roles_and_removal_work_at_once() {
        let mut server = Server::new();
        let cookie = server.pair(false);
        let id = server.device().id;
        server.sent();
        let wish =
            |server: &mut Server| server.wish(ID, &cookie, "codex", "codex:99aabbccddeeff00");
        assert_eq!(wish(&mut server).code(), fails(403, "view_only"));
        assert_eq!(
            server.write("PUT", "/api/v1/changes/x", &cookie, "").code(),
            fails(403, "view_only")
        );
        assert_eq!(
            server.get("/api/v1/changes/x", &cookie).code(),
            fails(404, "not_found")
        );
        assert_eq!(
            server
                .write(
                    "POST",
                    &format!("/api/v1/limits/refresh?{SEOUL}"),
                    &cookie,
                    ""
                )
                .status,
            202
        );
        assert_eq!(
            server.get("/api/v1/apps", &cookie).json()["can_change"],
            false
        );
        server.sent();

        server.tell(&format!(
            r#"{{"type":"device_role","id":"{id}","can_change":true}}"#
        ));
        assert_eq!(server.sent()[0]["devices"][0]["can_change"], true);
        assert_eq!(
            server.get("/api/v1/apps", &cookie).json()["can_change"],
            true
        );
        assert_eq!(wish(&mut server).status, 202);
        server.sent();

        server.tell(&format!(r#"{{"type":"device_remove","id":"{id}"}}"#));
        assert_eq!(server.sent(), [json!({"type":"devices","devices":[]})]);
        assert_eq!(
            server.get("/api/v1/apps", &cookie).code(),
            fails(401, "not_paired")
        );
    }

    #[test]
    fn a_phone_in_use_is_noted_every_ten_minutes() {
        let mut server = Server::new();
        let cookie = server.pair(false);
        server.sent();
        server.now += 599;
        server.get("/api/v1/apps", &cookie);
        assert!(server.sent().is_empty());
        server.now += 1;
        server.get("/api/v1/apps", &cookie);
        assert_eq!(server.sent()[0]["devices"][0]["last_seen_at"], NOW + 600);
    }

    #[test]
    fn every_answer_has_the_security_headers() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        let answers = [
            server.get("/", ""),
            server.get("/nothing", ""),
            server.send("GET", "/", &[("host", "evil.example")], ""),
            server.get("/api/v1/apps", ""),
            server.get("/api/v1/apps", &cookie),
        ];
        for got in &answers {
            assert_eq!(got.header("x-content-type-options"), "nosniff");
            assert_eq!(got.header("referrer-policy"), "no-referrer");
            assert_eq!(got.header("x-frame-options"), "DENY");
            assert_eq!(
                got.header("content-security-policy"),
                "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src data:; connect-src 'self'; manifest-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
            );
            assert!(
                got.headers
                    .keys()
                    .all(|name| !name.as_str().starts_with("access-control"))
            );
        }
        assert_eq!(
            answers[4].header("content-type"),
            "application/json; charset=utf-8"
        );
        assert_eq!(answers[4].header("cache-control"), "no-store");
    }

    #[test]
    fn files_are_sent_once() {
        let mut server = Server::new();
        for asset in &ASSETS {
            let got = server.get(&format!("{}?tab=accounts", asset.path), "");
            assert_eq!((got.status, got.header("content-type")), (200, asset.kind));
            assert_eq!(got.header("cache-control"), "no-cache");
            assert_eq!(got.body, asset.content);
            let etag = got.header("etag");
            assert!(
                etag.len() == 18 && etag.starts_with('"') && etag.ends_with('"'),
                "{etag}"
            );
            for known in [etag.to_string(), format!("\"other\", W/{etag}"), "*".into()] {
                let again = server.send(
                    "GET",
                    asset.path,
                    &[("host", LOCAL), ("if-none-match", &known)],
                    "",
                );
                assert_eq!(
                    (again.status, again.body.len(), again.header("etag")),
                    (304, 0, etag)
                );
            }
            let changed = server.send(
                "GET",
                asset.path,
                &[("host", LOCAL), ("if-none-match", "\"other\"")],
                "",
            );
            assert_eq!(changed.status, 200);
        }
    }

    #[test]
    fn limits_look_as_agreed() {
        let mut server = Server::empty();
        let cookie = server.pair(false);
        let path = format!("/api/v1/limits?{SEOUL}");
        assert_eq!(
            server.get(&path, &cookie).json(),
            json!({"refreshing":false,"accounts":[]})
        );

        let start = t("2026-12-27T00:00:00+09:00");
        for (time, used) in [(start, 25), (NOW - 1, 31)] {
            let message = LIMITS
                .replace("1798340400", &time.to_string())
                .replace(r#""used":31"#, &format!(r#""used":{used}"#));
            server.tell(&message);
        }
        let got = server.get(&path, &cookie).json();
        let resource = |used: i32, rest: i32, utilization: f64, resets: &str, window: i32| json!({"kind":"consumption","unit":"percent","used":used,"limit":100,"remaining":rest,"utilization":utilization,"resetsAt":resets,"windowSeconds":window});
        let mut weekly = resource(31, 69, 0.31, "2026-12-30T00:00:00.000Z", 604800);
        weekly["today_delta"] = json!(6);
        assert_eq!(
            got,
            json!({"refreshing":false,"updated_at":"2026-12-27T03:00:01Z","accounts":[
              {"account_id":"claude:0123456789abcdef","provider_kind":"claude","provider_name":"Claude","display_name":"Work","plan":"Max",
               "fetched_at":"2026-12-27T03:00:00Z","stale":false,
               "resources":{"session":resource(42, 58, 0.42, "2026-12-27T07:00:00.000Z", 18000),"weekly":weekly}},
              {"account_id":"claude:fedcba9876543210","provider_kind":"claude","provider_name":"Claude","display_name":"Personal","stale":false,"problem":"Sign in again to read usage.","resources":{}},
              {"account_id":"openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001","provider_kind":"openrouter","provider_name":"OpenRouter","display_name":"OpenRouter",
               "fetched_at":"2026-12-27T03:00:00Z","stale":false,
               "resources":{"balance":{"kind":"balance","unit":"usd","available":12.5}}}]})
        );
        server.now = 1798341000;
        assert_eq!(
            server.get(&path, &cookie).json()["accounts"][0]["stale"],
            false
        );
        server.now += 1;
        assert_eq!(
            server.get(&path, &cookie).json()["accounts"][0]["stale"],
            true
        );
    }

    #[test]
    fn queries_need_a_known_zone_and_names_of_some_length() {
        let mut server = Server::new();
        let cookie = server.pair(false);
        let long = "a".repeat(201);
        for path in [
            "/api/v1/limits".to_string(),
            "/api/v1/limits?timezone=".into(),
            "/api/v1/limits?timezone=Asia/Nowhere".into(),
            "/api/v1/limits?timezone=%".into(),
            "/api/v1/limits?timezone=%FF".into(),
            "/api/v1/limits?xtimezone=UTC".into(),
            "/api/v1/limits/burn-rate".into(),
            "/api/v1/limits/history?account_id=a&resource=weekly".into(),
            "/api/v1/limits/history?timezone=UTC&resource=weekly".into(),
            "/api/v1/limits/history?timezone=UTC&account_id=a&resource=".into(),
            format!("/api/v1/limits/history?timezone=UTC&account_id={long}&resource=weekly"),
        ] {
            assert_eq!(
                server.get(&path, &cookie).code(),
                fails(400, "bad_request"),
                "{path}"
            );
        }
        assert_eq!(
            server
                .write("POST", "/api/v1/limits/refresh", &cookie, "")
                .code(),
            fails(400, "bad_request")
        );
        assert!(
            !server
                .sent()
                .iter()
                .any(|message| message["type"] == "request")
        );
        for zone in ["UTC", "Etc%2FGMT%2B9", "America/Argentina/Buenos_Aires"] {
            assert_eq!(
                server
                    .get(&format!("/api/v1/limits?a=b&timezone={zone}"), &cookie)
                    .status,
                200,
                "{zone}"
            );
        }
        assert_eq!(parameter("a=1+2%2b%C3%A9", "a").as_deref(), Some("1 2+é"));
    }

    #[test]
    fn history_and_burn_rate_answer() {
        let mut server = Server::new();
        let cookie = server.pair(false);
        let path = |account| {
            format!("/api/v1/limits/history?account_id={account}&resource=weekly&{SEOUL}&since=1")
        };
        let got = server
            .get(&path("claude%3A0123456789abcdef"), &cookie)
            .json();
        assert_eq!(
            (&got["window_seconds"], &got["usage"]),
            (&json!(604800), &json!("unsupported"))
        );
        assert_eq!(got["slots"].as_array().unwrap().len(), 56);
        assert_eq!(
            got["windows"],
            json!([{"start":"2026-12-23T09:00:00+09:00","resets_at":"2026-12-30T09:00:00+09:00","read_at":"2026-12-27T12:00:00+09:00","percent":31.0,"current":true}])
        );
        assert_eq!(
            server.get(&path("nobody"), &cookie).json(),
            json!({"window_seconds":0,"usage":"unsupported","slots":[],"windows":[]})
        );
        let rates = server.get(&format!("/api/v1/limits/burn-rate?{SEOUL}"), &cookie);
        assert_eq!((rates.status, rates.json()), (200, json!({"providers":[]})));
    }

    #[test]
    fn a_refresh_is_asked_for_once() {
        let mut server = Server::new();
        let cookie = server.pair(false);
        server.sent();
        let refresh = |server: &mut Server| {
            let got = server.write(
                "POST",
                &format!("/api/v1/limits/refresh?{SEOUL}"),
                &cookie,
                "",
            );
            assert_eq!(
                got.header("set-cookie").split(';').next(),
                Some(cookie.as_str())
            );
            assert_eq!(got.json()["accounts"].as_array().unwrap().len(), 3);
            (got.status, got.json()["refreshing"].as_bool().unwrap())
        };
        assert_eq!(refresh(&mut server), (202, true));
        let request = server.sent().remove(0);
        assert_eq!(
            request,
            json!({"type":"request","id":request["id"],"kind":"refresh","expires_at":NOW + 30})
        );
        assert_eq!(refresh(&mut server), (202, true));
        server.tell(&format!(r#"{{"type":"started","id":{}}}"#, request["id"]));
        server.now += 10;
        server.tell(&format!(
            r#"{{"type":"result","id":{},"status":"done"}}"#,
            request["id"]
        ));
        assert_eq!(refresh(&mut server), (200, false));
        assert!(server.sent().is_empty(), "nothing is asked");
        assert_eq!(
            server
                .get(&format!("/api/v1/limits?{SEOUL}"), &cookie)
                .json()["refreshing"],
            false
        );
        server.now += 20;
        assert_eq!(refresh(&mut server), (202, true));
        assert_eq!(server.sent().len(), 1);
    }

    #[test]
    fn apps_look_as_agreed() {
        let mut server = Server::empty();
        let cookie = server.pair(true);
        assert_eq!(
            server.get("/api/v1/apps", &cookie).json(),
            json!({"can_change":true,"macs":[]})
        );
        server.tell(LIMITS);
        server.tell(SEATS);
        assert_eq!(
            server.get("/api/v1/apps", &cookie).json(),
            json!({"can_change":true,"macs":[{"id":MAC,"name":"Test Mac","online":true,"apps":[
              {"app":"claudeApp","name":"Claude Desktop","presence":"inUse","effect":"restartsApp","accounts":[
                 {"account_id":"claude:0123456789abcdef","name":"Work","in_use":true,"state":"ready"},
                 {"account_id":"claude:fedcba9876543210","name":"Personal","in_use":false,"state":"ready"}]},
              {"app":"claudeCode","name":"Claude CLI","presence":"inUse","effect":"immediate","accounts":[
                 {"account_id":"claude:0123456789abcdef","name":"Work","in_use":true,"state":"ready"},
                 {"account_id":"claude:fedcba9876543210","name":"Personal","in_use":false,"state":"ended"}]},
              {"app":"codex","name":"Codex","presence":"inUse","effect":"restartsApp","changing_to":"codex:00112233445566aa","problem":"The last account change didn't finish.","accounts":[
                 {"account_id":"codex:00112233445566aa","name":"Account 00112233","in_use":true,"state":"ready"},
                 {"account_id":"codex:99aabbccddeeff00","name":"Account 99aabbcc","in_use":false,"state":"ready"}]}]}]})
        );
    }

    #[test]
    fn accounts_of_an_app_follow_crossbars_order() {
        let mut server = Server::empty();
        let account = |key: &str, name: &str| json!({"key":key,"provider":"claude","provider_name":"Claude","name":name,"resources":{}});
        let accounts = [
            account("claude:c", "C"),
            account("claude:local-1", "Local"),
            account("claude:a", "A"),
            account("claude:c", "C again"),
            account("claude:b", "B"),
        ];
        server.tell(&json!({"type":"limits","accounts":accounts}).to_string());
        server.tell(
            r#"{"type":"seats","apps":[{"app":"claudeApp","presence":"unused","current":["claude:z"],"ready":["claude:y","claude:b","claude:z"],"effect":"restartsApp"}]}"#,
        );
        let cookie = server.pair(false);
        let got = server.get("/api/v1/apps", &cookie).json();
        let accounts: Vec<(&str, &str)> = got["macs"][0]["apps"][0]["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .map(|account| {
                (
                    account["name"].as_str().unwrap(),
                    account["state"].as_str().unwrap(),
                )
            })
            .collect();
        assert_eq!(
            accounts,
            [
                ("B", "ready"),
                ("Account y", "ready"),
                ("Account z", "ready"),
                ("C", "not_signed_in"),
                ("A", "not_signed_in")
            ]
        );
    }

    #[test]
    fn a_change_is_sent_once_and_followed() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        server.sent();
        let path = format!("/api/v1/changes/{ID}");
        let body = json!({"mac":MAC,"app":"claudeApp","account_id":"claude:fedcba9876543210","confirmed_sessions":2})
            .to_string();
        let got = server.write("PUT", &path, &cookie, &body);
        let waiting = json!({"id":ID,"mac":MAC,"app":"claudeApp","account_id":"claude:fedcba9876543210","state":"waiting"});
        assert_eq!((got.status, got.json()), (202, waiting));
        assert_eq!(
            server.sent(),
            [
                json!({"type":"request","id":ID,"kind":"change","expires_at":NOW + 30,"app":"claudeApp","account":"claude:fedcba9876543210","confirmed_sessions":2})
            ]
        );
        server.tell(&format!(r#"{{"type":"started","id":"{ID}"}}"#));
        let again = server.write("PUT", &path, &cookie, &body);
        assert_eq!(
            (again.status, &again.json()["state"]),
            (200, &json!("running"))
        );
        let other = server.wish(ID, &cookie, "claudeApp", "claude:fedcba9876543210");
        assert_eq!(other.code(), fails(409, "id_reused"));
        let second = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b02";
        assert_eq!(
            server
                .wish(second, &cookie, "claudeApp", "claude:0123456789abcdef")
                .code(),
            fails(409, "busy")
        );
        assert_eq!(
            server
                .wish(second, &cookie, "codex", "codex:99aabbccddeeff00")
                .status,
            202
        );
        assert_eq!(
            server.sent().len(),
            1,
            "only the other app's change is sent"
        );

        server.tell(&format!(r#"{{"type":"result","id":"{ID}","status":"needs_confirmation","sessions":2,"title":"Change Claude to Personal?","message":"Claude will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"}}"#));
        assert_eq!(
            server.get(&path, &cookie).json(),
            json!({"id":ID,"mac":MAC,"app":"claudeApp","account_id":"claude:fedcba9876543210","state":"needs_confirmation","sessions":2,"title":"Change Claude to Personal?","message":"Claude will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"})
        );
    }

    #[test]
    fn a_change_can_expire_end_unknown_or_be_answered_late() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        let state = |server: &mut Server| {
            server.get(&format!("/api/v1/changes/{ID}"), &cookie).json()["state"]
                .as_str()
                .map(String::from)
        };
        let wish =
            |server: &mut Server| server.wish(ID, &cookie, "codex", "codex:99aabbccddeeff00");
        assert_eq!(wish(&mut server).status, 202);
        server.now += 32;
        assert_eq!(state(&mut server).as_deref(), Some("expired"));
        server.tell(&format!(r#"{{"type":"started","id":"{ID}"}}"#));
        server.now += 180;
        assert_eq!(state(&mut server).as_deref(), Some("unknown"));
        server.sent();
        assert_eq!(
            (wish(&mut server).status, server.sent().len()),
            (200, 0),
            "the same id never runs twice"
        );
        server.tell(&format!(
            r#"{{"type":"result","id":"{ID}","status":"done"}}"#
        ));
        assert_eq!(state(&mut server).as_deref(), Some("done"));
        server.now += 600;
        assert_eq!(state(&mut server), None);
    }

    #[test]
    fn changes_that_cannot_start() {
        let mut server = Server::empty();
        let cookie = server.pair(true);
        assert_eq!(
            server
                .wish(ID, &cookie, "codex", "codex:99aabbccddeeff00")
                .code(),
            fails(503, "starting")
        );
        server.tell(SEATS);
        let good =
            json!({"mac":MAC,"app":"codex","account_id":"codex:99aabbccddeeff00"}).to_string();
        for (id, body) in [
            ("x", good.as_str()),
            ("4A1D1F0E-7F8B-4B53-9A43-1C9A4C0E2B01", &good),
            (ID, ""),
            (ID, "{}"),
            (
                ID,
                r#"{"mac":"m","app":"codex","account_id":"a","confirmed_sessions":-1}"#,
            ),
            (
                ID,
                r#"{"mac":"m","app":"codex","account_id":"a","confirmed_sessions":1.5}"#,
            ),
        ] {
            let got = server.write("PUT", &format!("/api/v1/changes/{id}"), &cookie, body);
            assert_eq!(got.code(), fails(400, "bad_request"), "{id} {body}");
        }
        assert_eq!(
            server
                .wish(ID, &cookie, "word", "codex:99aabbccddeeff00")
                .code(),
            fails(404, "not_found")
        );
        let elsewhere = good.replace(MAC, "other");
        let got = server.write("PUT", &format!("/api/v1/changes/{ID}"), &cookie, &elsewhere);
        assert_eq!(got.code(), fails(404, "not_found"));
        let got = server.wish(ID, &cookie, "claudeCode", "claude:fedcba9876543210");
        assert_eq!(got.code(), fails(422, "not_ready"));
        assert_eq!(
            got.json()["error"],
            "Sign in to this account on your Mac first."
        );
    }

    #[test]
    fn database_errors_give_nothing_away() {
        let mut server = Server::new();
        let cookie = server.pair(true);
        server
            .state
            .db
            .connection
            .execute_batch("DROP TABLE sample")
            .unwrap();
        let got = server.get(&format!("/api/v1/limits?{SEOUL}"), &cookie);
        assert_eq!(
            (got.status, got.json()),
            (
                500,
                json!({"error":"Something went wrong.","code":"internal"})
            )
        );
    }
}
