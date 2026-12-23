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

/// Opens a video and waits until it is there.
pub fn open(m: &Mpv, path: &str) {
    m.command(&["loadfile", path, "replace"]).unwrap();
    until(path, || m.get_prop("path").as_deref() == Some(path) && m.get_prop("time-pos").is_some());
}

#[test]
fn the_next_video_starts_plain() {
    let dir = Scratch::new("next");
    let (a, b) = (dir.video("a.mkv", 2), dir.video("b.mkv", 60));
    let kept = dir.0.join("watch_later").to_string_lossy().into_owned();
    let Some(m) = engine(&[("keep-open", "yes"), ("reset-on-next-file", crate::host::PER_FILE), ("watch-later-dir", &kept),
        ("watch-later-options", crate::host::KEPT_WITH_FILE)]) else { return };
    let is = |name: &str| m.get_prop(name).unwrap_or_default();
    // played to its end, with choices of its own
    open(&m, &a);
    for (k, v) in [("speed", "1.5"), ("video-rotate", "90"), ("video-aspect-override", "4:3"), ("deinterlace", "yes"), ("sub-delay", "2")] {
        m.set_prop(k, v);
    }
    until("the end", || is("eof-reached") == "yes" && is("pause") == "yes");
    m.command(&["write-watch-later-config"]).unwrap();
    m.set_prop("vid", "no");

    open(&m, &b);
    let now = ["pause", "video-rotate", "video-aspect-override", "deinterlace", "sub-delay", "vid", "speed"].map(is);
    assert_eq!(now[0], "no", "it plays");
    assert_eq!((now[1].as_str(), now[3].as_str(), now[5].as_str()), ("0", "no", "1"));
    assert!(now[2].parse::<f64>().is_ok_and(|v| v <= 0.0), "{}", now[2]);
    assert_eq!(now[4].parse(), Ok(0.0));
    assert_eq!(now[6].parse(), Ok(1.5), "the speed stays");

    open(&m, &a);
    assert_eq!(is("sub-delay").parse(), Ok(2.0), "the delay saved with it comes back");
}

/// The page finds a video again by its exact name. The engine gives the same one whether the video was
/// opened by itself, came from a folder, or from a playlist written with "/".
#[test]
fn a_video_has_one_name() {
    let dir = Scratch::new("names");
    std::fs::create_dir(dir.0.join("Show")).unwrap();
    let file = dir.video(r"Show\a.mkv", 2);
    let list = dir.0.join("list.m3u");
    std::fs::write(&list, format!("#EXTM3U\n{}\n", file.replace('\\', "/"))).unwrap();
    for (from, demuxer) in [(Path::new(&file), "auto"), (&dir.0.join("Show"), "directory"), (&list, "playlist")] {
        let Some(m) = engine(&[]) else { return };
        let how = if demuxer == "auto" { "speed=1".to_string() } else { format!("demuxer={demuxer}") };
        m.command(&["loadfile", &from.to_string_lossy(), "replace", "-1", &how]).unwrap();
        until("the file", || m.get_prop("time-pos").is_some());
        assert_eq!((m.get_prop("path"), m.get_prop("playlist/0/filename")), (Some(file.clone()), Some(file.clone())), "{demuxer}");
    }
}

/// Runs the page (`ui/<page>.lua`), then `tools/test-<test>.lua` as its last part.
fn page(page: &str, test: &str) {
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
    let data = dir.0.to_string_lossy();
    let opts = format!("doga-uidir={},doga-datadir={}", crate::opt_quote(&ui), crate::opt_quote(&data));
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
    page("doga", "clicks");
}
#[test]
fn many_chapters() {
    page("doga", "chapters");
}
#[test]
fn what_the_next_video_starts_with() {
    page("doga", "next");
}
#[test]
fn saving() {
    page("doga", "saving");
}
#[test]
fn library() {
    page("doga", "library");
}
#[test]
fn finished_videos() {
    page("doga", "watched");
}
#[test]
fn network() {
    page("doga", "network");
}
#[test]
fn notices() {
    page("doga", "osd");
}
#[test]
fn track_names() {
    page("doga", "tracks");
}
