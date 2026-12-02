mod copilot;
#[allow(dead_code)]
mod events;
#[allow(dead_code)]
mod report;
mod rules;

/// `copilot.rs` is byte-identical in Chronicles, where this check lives in its collector.
mod collector {
    /// tokscale-core's switch for never downloading prices.
    pub(crate) fn cached_prices_only() -> bool {
        std::env::var("TOKSCALE_PRICING_CACHE_ONLY")
            .is_ok_and(|value| matches!(value.as_str(), "1" | "true" | "TRUE" | "yes" | "YES"))
    }
}

use clap::{CommandFactory, FromArgMatches, Parser};
use std::collections::HashMap;
use std::io::{self, BufWriter, Write};
use std::process::ExitCode;

/// What CrossBar shows. The tokscale ids `antigravity-*` count as `antigravity`.
const CLIENTS: &str =
    "claude,codex,antigravity,antigravity-cli,antigravity-extension,copilot,opencode,grok";

const SCHEMA: &[u8; 8] = b"CBUSAGE3";

#[derive(Parser)]
#[command(version, about)]
struct Cli {
    #[command(flatten)]
    options: report::Options,
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("crossbar-engine: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    // `home` and `exclude` are private fields of the shared report options, so read them from Clap.
    let matches = Cli::command().get_matches();
    let mut options = Cli::from_arg_matches(&matches)?.options;
    let home = matches.get_one::<String>("home").cloned();
    let exclude = matches.get_one::<String>("exclude").cloned();
    options.clients.get_or_insert_with(|| CLIENTS.into());
    let runtime = tokio::runtime::Runtime::new()?;
    // Copilot's VS Code chat requests that tokscale-core skips are added back, as in Chronicles.
    let scan = runtime.block_on(copilot::scan(&options, home, exclude.as_deref()))?;
    let scan = events::convert_local(scan, chrono_tz::UTC);
    let mut out = BufWriter::with_capacity(1 << 16, io::stdout().lock());
    write(&mut out, &scan)?;
    out.flush()?;
    Ok(())
}

/// The format `UsageEngine` in CrossBar reads, little-endian: [`SCHEMA`], the skipped count (u64), a table
/// of strings (u32 count, then u32 length and UTF-8 each), the event count (u32), and per event its id
/// (32 bytes), harness, model and session (u32 table indices), time (i64, epoch milliseconds), input, output,
/// cache read and cache write tokens (u64) and cost (f64, NaN when it could not be priced).
fn write(out: &mut impl Write, scan: &events::Scan) -> io::Result<()> {
    let mut table = Vec::new();
    let mut indices = HashMap::new();
    let mut index = |text| {
        *indices.entry(text).or_insert_with(|| {
            table.push(text);
            table.len() as u32 - 1
        })
    };
    let records: Vec<_> = scan
        .events
        .ordered
        .iter()
        .filter_map(|event| {
            let time = event.timestamp?.timestamp_millis();
            let strings = [&*event.provider, &*event.model, &*event.session].map(&mut index);
            Some((event, time, strings))
        })
        .collect();

    out.write_all(SCHEMA)?;
    out.write_all(&(scan.skipped as u64).to_le_bytes())?;
    out.write_all(&(table.len() as u32).to_le_bytes())?;
    for text in table {
        out.write_all(&(text.len() as u32).to_le_bytes())?;
        out.write_all(text.as_bytes())?;
    }
    out.write_all(&(records.len() as u32).to_le_bytes())?;
    for (event, time, strings) in records {
        for pair in event.id.as_bytes().chunks(2) {
            let digit = |c: u8| (c as char).to_digit(16).unwrap_or(0) as u8;
            out.write_all(&[digit(pair[0]) << 4 | digit(pair[1])])?;
        }
        for string in strings {
            out.write_all(&string.to_le_bytes())?;
        }
        out.write_all(&time.to_le_bytes())?;
        for field in ["input", "output", "cacheRead", "cacheWrite"] {
            let count = event.metrics.tokens.get(field).copied().unwrap_or(0);
            out.write_all(&count.to_le_bytes())?;
        }
        out.write_all(&event.metrics.cost.unwrap_or(f64::NAN).to_le_bytes())?;
    }
    Ok(())
}
