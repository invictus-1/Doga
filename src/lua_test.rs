// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Tests that need the engine: the page's own (`tools/test-*.lua`), and what mpv does with Dōga's
//! options. It runs without a window, sound, settings or files of anyone's, on videos made here.
//! Where `vendor/mpv/libmpv-2.dll` isn't there (GitHub), they say so and are left out.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::mpv::{Ev, Mpv};

const ROOT: &str = env!("CARGO_MANIFEST_DIR");
const LIMIT: Duration = Duration::from_secs(20);

pub fn dll() -> Option<PathBuf> {
    let dll = Path::new(ROOT).join(r"vendor\mpv\libmpv-2.dll");
    if !dll.is_file() {
        eprintln!("left out: no {}", dll.display());
    }
    dll.is_file().then_some(dll)
}

/// An engine nobody sees or hears, with `opts` on top.
pub fn engine(opts: &[(&str, &str)]) -> Option<Mpv> {
    let m = Mpv::load(&dll()?).unwrap();
    for o in ["config", "terminal", "load-scripts", "osc", "ytdl", "force-window", "input-default-bindings", "input-media-keys", "media-controls",
        "load-stats-overlay", "load-console", "load-auto-profiles", "load-select", "load-positioning", "load-commands", "load-context-menu"] {
        m.opt(o, "no");
    }
    for (k, v) in [("idle", "yes"), ("vo", "null"), ("ao", "null")].iter().chain(opts) {
        m.opt(k, v);
    }
    m.initialize().unwrap();
    Some(m)
}

/// A folder of its own in Temp, gone again at the end of the test.
pub struct Scratch(pub PathBuf);

impl Scratch {
    pub fn new(name: &str) -> Scratch {
        let dir = std::env::temp_dir().join(format!("doga-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        Scratch(dir)
    }

    /// A grey video of `seconds`, 25 pictures a second.
    pub fn video(&self, name: &str, seconds: usize) -> String {
        let mut v = b"YUV4MPEG2 W64 H36 F25:1 Ip A1:1 C420\n".to_vec();
        for n in 0..seconds * 25 {
            v.extend(b"FRAME\n");
            v.extend(vec![n as u8; 64 * 36 * 3 / 2]);
        }
        let path = self.0.join(name);
        std::fs::write(&path, v).unwrap();
        path.to_string_lossy().into_owned()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub fn until(what: &str, mut done: impl FnMut() -> bool) {
    let t0 = Instant::now();
    while !done() {
        assert!(t0.elapsed() < LIMIT, "waited too long: {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Runs the page (`ui/<page>.lua`), then `tools/test-<test>.lua` as its last part.
fn page(page: &str, test: &str, opts: &str) {
    let read = |p: String| std::fs::read_to_string(Path::new(ROOT).join(p)).unwrap();
    let dir = Scratch::new(&format!("lua-{test}"));
    let script = dir.0.join("run.lua");
    // the test is a function of its own: the page is close to the 200 locals Lua allows in one
    let whole = format!("{}\n;(function()\n{}\nend)()", read(format!("ui/{page}.lua")), read(format!("tools/test-{test}.lua")));
    std::fs::write(&script, format!(
        "local say = mp.commandv\n{}\nlocal ok, why = xpcall(function() assert((loadstring or load)([=====[\n{whole}]=====], '@{page}+{test}.lua'))() end, debug.traceback)\nsay('script-message-to', 'main', 'tested', ok and 'ok' or why)",
        read("tools/test-harness.lua".into())
    )).unwrap();
    let ui = Path::new(ROOT).join("ui").to_string_lossy().replace('\\', "/");
    let opts = format!("doga-uidir={}{opts}", crate::opt_quote(&ui));
    let Some(m) = engine(&[("scripts", &script.to_string_lossy()), ("script-opts", &opts)]) else { return };
    let t0 = Instant::now();
    loop {
        assert!(t0.elapsed() < LIMIT, "{test}: no answer");
        if let Ev::ClientMessage(a) = m.wait(0.1) {
            if a[0] == "tested" {
                return assert_eq!(a[1], "ok");
            }
        }
    }
}

#[test]
fn clicks() {
    page("doga", "clicks", "");
}
#[test]
fn network() {
    page("doga", "network", "");
}
#[test]
fn notices() {
    page("doga", "osd", "");
}
#[test]
fn track_names() {
    page("doga", "tracks", "");
}
