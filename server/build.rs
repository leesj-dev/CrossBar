//! Finds the built page, or writes placeholders so that debug builds and tests need no Node.js.
use std::path::{Path, PathBuf};
use std::{env, fs};

const FILES: [&str; 8] = [
    "index.html",
    "app.js",
    "app.css",
    "manifest.json",
    "licenses.txt",
    "icons/agentsmeter-180.png",
    "icons/agentsmeter-192.png",
    "icons/agentsmeter-512.png",
];

fn main() {
    println!("cargo::rerun-if-changed=build.rs");
    let manifest = env::var("CARGO_MANIFEST_DIR").unwrap();
    let mut dist = Path::new(&manifest).join("../web/dist");
    // Cargo runs this script again as long as one of them is missing.
    for file in FILES {
        println!("cargo::rerun-if-changed={}", dist.join(file).display());
    }
    if !FILES.iter().all(|file| dist.join(file).exists()) {
        if env::var("PROFILE").unwrap() == "release" {
            println!("cargo::error=The page isn't built. Run script/build_server.sh");
            return;
        }
        dist = PathBuf::from(env::var("OUT_DIR").unwrap()).join("page");
        fs::create_dir_all(dist.join("icons")).unwrap();
        for file in FILES {
            fs::write(dist.join(file), format!("placeholder for {file}\n")).unwrap();
        }
    }
    println!("cargo::rustc-env=WEB_DIST={}", dist.display());
}
