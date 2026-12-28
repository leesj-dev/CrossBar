//! Pairing codes, the tokens of phones and Macs, and random ids.
use crate::channel::{End, Pairing};
use sha2::{Digest, Sha256};

/// Crockford's base 32: no letter that looks like a digit, and no U.
const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const VALID_FOR: i64 = 600;
const TRIES: u32 = 5;

/// The code that works now. It is kept in memory only.
#[derive(Default)]
pub struct Codes {
    active: Option<Code>,
}

/// What a code connects.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Guest {
    Phone { can_change: bool },
    Mac,
}

struct Code {
    hash: [u8; 32],
    guest: Guest,
    expires_at: i64,
    wrong_tries: u32,
}

#[derive(Debug, PartialEq)]
pub enum Try {
    Right(Guest),
    /// The number of wrong tries so far.
    Wrong(u32),
    /// This wrong try was the last one.
    Locked,
    NoCode,
}

impl Codes {
    /// Makes a code in place of the one before.
    pub fn start(&mut self, guest: Guest, now: i64) -> Pairing {
        let code: String = random::<8>()
            .iter()
            .map(|byte| char::from(ALPHABET[usize::from(byte & 31)]))
            .collect();
        let expires_at = now + VALID_FOR;
        self.active = Some(Code {
            hash: hash(&code),
            guest,
            expires_at,
            wrong_tries: 0,
        });
        Pairing::Code {
            code: format!("{}-{}", &code[..4], &code[4..]),
            can_change: guest == Guest::Phone { can_change: true },
            mac: guest == Guest::Mac,
            expires_at,
        }
    }

    pub fn is_active(&self) -> bool {
        self.active.is_some()
    }

    pub fn cancel(&mut self) -> Option<Pairing> {
        self.active.take().map(|_| Pairing::Ended {
            ended: End::Cancelled,
        })
    }

    pub fn expire(&mut self, now: i64) -> Option<Pairing> {
        self.active
            .take_if(|code| now >= code.expires_at)
            .map(|_| Pairing::Ended {
                ended: End::Expired,
            })
    }

    /// Checks what someone typed. A right code ends, so it works once. One for a Mac is wrong on a phone and the
    /// other way round. Call `expire` first.
    pub fn check(&mut self, typed: &str, is_mac: bool) -> Try {
        let Some(code) = &mut self.active else {
            return Try::NoCode;
        };
        if hash(normalized(typed)) == code.hash && is_mac == (code.guest == Guest::Mac) {
            let guest = code.guest;
            self.active = None;
            return Try::Right(guest);
        }
        code.wrong_tries += 1;
        if code.wrong_tries < TRIES {
            return Try::Wrong(code.wrong_tries);
        }
        self.active = None;
        Try::Locked
    }
}

fn normalized(typed: &str) -> String {
    typed
        .chars()
        .map(|character| match character.to_ascii_uppercase() {
            'I' | 'L' => '1',
            'O' => '0',
            other => other,
        })
        .filter(|character| u8::try_from(*character).is_ok_and(|byte| ALPHABET.contains(&byte)))
        .collect()
}

pub fn hash(content: impl AsRef<[u8]>) -> [u8; 32] {
    Sha256::digest(content).into()
}

/// The secret of a phone or a Mac. Only its hash is stored here.
pub fn token() -> String {
    hex(&random::<32>())
}

/// A random UUID, version 4.
pub fn uuid() -> String {
    let mut bytes = random::<16>();
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    let text = hex(&bytes);
    format!(
        "{}-{}-{}-{}-{}",
        &text[..8],
        &text[8..12],
        &text[12..16],
        &text[16..20],
        &text[20..]
    )
}

pub fn is_uuid(text: &str) -> bool {
    text.len() == 36
        && text.bytes().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => matches!(byte, b'0'..=b'9' | b'a'..=b'f'),
        })
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The 32 bytes of a hash as `hex` writes them.
pub fn unhex(text: &str) -> Option<[u8; 32]> {
    let mut bytes = [0; 32];
    if text.len() != 64 || !text.is_ascii() {
        return None;
    }
    for (index, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&text[2 * index..2 * index + 2], 16).ok()?;
    }
    Some(bytes)
}

fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).expect("macOS always has random numbers");
    bytes
}

/// What to call a phone, from its browser's description of itself.
pub fn device_name(user_agent: &str) -> &'static str {
    [
        ("iPhone", "iPhone"),
        ("iPad", "iPad"),
        ("Android", "Android"),
        ("Macintosh", "Mac"),
    ]
    .into_iter()
    .find(|(part, _)| user_agent.contains(part))
    .map_or("Browser", |(_, name)| name)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_798_340_400;

    const PHONE: Guest = Guest::Phone { can_change: true };

    fn start(codes: &mut Codes) -> String {
        match codes.start(PHONE, NOW) {
            Pairing::Code {
                code,
                can_change: true,
                mac: false,
                expires_at,
            } if expires_at == NOW + 600 => code,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_code_works_once() {
        let mut codes = Codes::default();
        let code = start(&mut codes);
        assert_eq!(code.len(), 9);
        assert_eq!(&code[4..5], "-");
        assert!(
            code.replace('-', "")
                .bytes()
                .all(|byte| ALPHABET.contains(&byte))
        );
        assert_eq!(codes.check(&code, false), Try::Right(PHONE));
        assert_eq!(codes.check(&code, false), Try::NoCode);
    }

    #[test]
    fn the_fifth_wrong_try_ends_a_code() {
        let mut codes = Codes::default();
        let code = start(&mut codes);
        for number in 1..=4 {
            assert_eq!(codes.check("wrong", false), Try::Wrong(number));
        }
        assert_eq!(codes.check("", false), Try::Locked);
        assert_eq!(codes.check(&code, false), Try::NoCode);
    }

    #[test]
    fn a_new_code_replaces_the_old_one_and_its_tries() {
        let mut codes = Codes::default();
        let old = start(&mut codes);
        assert_eq!(codes.check("wrong", false), Try::Wrong(1));
        let new = start(&mut codes);
        assert_eq!(codes.check(&old, false), Try::Wrong(1));
        assert_eq!(codes.check(&new, false), Try::Right(PHONE));
    }

    #[test]
    fn codes_expire_and_can_be_cancelled() {
        let mut codes = Codes::default();
        assert!(codes.cancel().is_none());
        start(&mut codes);
        assert!(codes.expire(NOW + 599).is_none());
        assert!(matches!(
            codes.expire(NOW + 600),
            Some(Pairing::Ended {
                ended: End::Expired
            })
        ));
        assert!(!codes.is_active());
        start(&mut codes);
        assert!(matches!(
            codes.cancel(),
            Some(Pairing::Ended {
                ended: End::Cancelled
            })
        ));
        assert!(!codes.is_active());
    }

    #[test]
    fn typing_is_forgiving() {
        assert_eq!(normalized(" 7k3m–q9td\n"), "7K3MQ9TD");
        assert_eq!(normalized("oOiIlL-uU"), "001111");
        assert_eq!(normalized("ｋ한"), "");
    }

    #[test]
    fn ids_and_tokens() {
        let id = uuid();
        assert!(is_uuid(&id) && &id[14..15] == "4", "{id}");
        assert_ne!(id, uuid());
        assert_eq!(token().len(), 64);
        assert!(is_uuid("4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01"));
        for bad in [
            "",
            "4A1D1F0E-7F8B-4B53-9A43-1C9A4C0E2B01",
            "4a1d1f0e7f8b-4b53-9a43-1c9a4c0e2b01-",
        ] {
            assert!(!is_uuid(bad), "{bad}");
        }
    }

    #[test]
    fn phones_are_named_after_their_browser() {
        let iphone = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_1 like Mac OS X) AppleWebKit/605.1.15";
        assert_eq!(device_name(iphone), "iPhone");
        assert_eq!(
            device_name("Mozilla/5.0 (iPad; CPU OS 26_1 like Mac OS X)"),
            "iPad"
        );
        assert_eq!(
            device_name("Mozilla/5.0 (Linux; Android 16; Pixel 10)"),
            "Android"
        );
        assert_eq!(
            device_name("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"),
            "Mac"
        );
        assert_eq!(device_name("curl/8"), "Browser");
    }

    #[test]
    fn a_code_connects_only_what_it_was_made_for() {
        let mut codes = Codes::default();
        let code = start(&mut codes);
        assert_eq!(codes.check(&code, true), Try::Wrong(1));
        assert_eq!(codes.check(&code, false), Try::Right(PHONE));
        let Pairing::Code {
            code,
            mac: true,
            can_change: false,
            ..
        } = codes.start(Guest::Mac, NOW)
        else {
            panic!()
        };
        assert_eq!(codes.check(&code, false), Try::Wrong(1));
        assert_eq!(codes.check(&code, true), Try::Right(Guest::Mac));
    }
}
