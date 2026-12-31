# crossbar-engine

Reads local AI history with [tokscale-core](https://github.com/junhoyeo/tokscale) (MIT), prices each request, and prints the events in the binary format `write` in `src/main.rs` documents. CrossBar runs it as a helper process.

Collection, pricing rules and event ids come from `usage-core`, a crate shared with Chronicles and Agents Rewind that pins the tokscale-core revision. `Cargo.toml` reads it from a `usage-core` folder next to this repository; to update tokscale-core, follow its README. `script/compare_chronicles.py` checks that both apps count and price the same way.

Requires Rust 1.98 through rustup (`rust-toolchain.toml`). `script/build_engine.sh` builds it.

    crossbar-engine [--offline] [--clients a,b] [--home DIR]

`TOKSCALE_CONFIG_DIR` holds the parse, pricing and fast-mode caches. `--offline` prices from the cached rates.
