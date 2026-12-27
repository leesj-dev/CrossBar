//! The page, built into the program.
use crate::pair::{hash, hex};

pub struct Asset {
    pub path: &'static str,
    pub kind: &'static str,
    pub content: &'static [u8],
}

impl Asset {
    pub fn etag(&self) -> String {
        format!("\"{}\"", &hex(&hash(self.content))[..16])
    }
}

macro_rules! asset {
    ($path:literal, $file:literal, $kind:literal) => {
        Asset {
            path: $path,
            kind: $kind,
            content: include_bytes!(concat!(env!("WEB_DIST"), $file)),
        }
    };
}

pub static ASSETS: [Asset; 8] = [
    asset!("/", "/index.html", "text/html; charset=utf-8"),
    asset!("/app.js", "/app.js", "text/javascript; charset=utf-8"),
    asset!("/app.css", "/app.css", "text/css; charset=utf-8"),
    asset!("/manifest.json", "/manifest.json", "application/json"),
    asset!(
        "/licenses.txt",
        "/licenses.txt",
        "text/plain; charset=utf-8"
    ),
    asset!(
        "/icons/agentsmeter-180.png",
        "/icons/agentsmeter-180.png",
        "image/png"
    ),
    asset!(
        "/icons/agentsmeter-192.png",
        "/icons/agentsmeter-192.png",
        "image/png"
    ),
    asset!(
        "/icons/agentsmeter-512.png",
        "/icons/agentsmeter-512.png",
        "image/png"
    ),
];
