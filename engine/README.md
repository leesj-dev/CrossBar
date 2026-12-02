# crossbar-engine

Reads local AI history with [tokscale-core](https://github.com/junhoyeo/tokscale) (MIT, pinned at `b265e83`), prices each request, and prints the events in the binary format `write` in `src/main.rs` documents. CrossBar runs it as a helper process.

`src/copilot.rs`, `src/events.rs`, `src/report.rs` and `src/rules.rs` are byte-identical in Chronicles, so both apps count and price the same way. Neither app depends on the other: change the files in both repositories together, and run `script/compare_chronicles.py` to check them. Update the tokscale-core revision in `Cargo.toml` and the version string in `src/report.rs` together.

Requires Rust 1.98 through rustup (`rust-toolchain.toml`). `script/build_engine.sh` builds it.

    crossbar-engine [--offline] [--clients a,b] [--home DIR]

`TOKSCALE_CONFIG_DIR` holds the parse, pricing and fast-mode caches. `--offline` prices from the cached rates.
