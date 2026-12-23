// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Moving previews for the Library page: the video under the pointer plays, silent, in its card.
//!
//! A hidden libmpv of its own (like `thumbs.rs` and `posters.rs`) plays the file at card size, and
//! each new frame is handed to the UI as a pointer. The UI copies it to the screen and asks for
//! the next one, so frames never pile up and a buffer is only replaced once the UI is done with
//! it. Every preview has a number; the UI ignores frames of any but its current one.
//! It ends by itself after a while: a pointer left on a card must not play a whole film.

use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::mpv::{Ev, Mpv};
use crate::posters::Req;
use crate::thumbs::{start_engine, wait_for};

/// How long one plays.
const LENGTH: Duration = Duration::from_secs(30);
/// How often it looks for a new picture. 24 a second come by.
const LOOK: Duration = Duration::from_millis(40);

pub enum Cmd {
    Start(u64, Req),
    Next(u64),
    Stop,
}

impl Cmd {
    /// `doga-preview <path> <seconds> <w> <h> <number>`, `doga-preview-next <number>`, `doga-preview-stop`
    pub fn parse(args: &[String]) -> Option<Cmd> {
        match args.first()?.as_str() {
            "doga-preview" => Some(Cmd::Start(args.get(5)?.parse().ok()?, Req::parse(args)?)),
            "doga-preview-next" => Some(Cmd::Next(args.get(1)?.parse().ok()?)),
            "doga-preview-stop" => Some(Cmd::Stop),
            _ => None,
        }
    }
}

pub fn spawn(main: Arc<Mpv>, dll: PathBuf) -> Sender<Cmd> {
    let (tx, rx) = channel();
    let _ = std::thread::Builder::new().name("doga-preview".into()).spawn(move || run(main, dll, rx, LENGTH));
    tx
}

fn run(main: Arc<Mpv>, dll: PathBuf, rx: Receiver<Cmd>, length: Duration) {
    let mut eng: Option<Mpv> = None;
    let mut playing: Option<(u64, Req)> = None;
    let mut since = Instant::now(); // when it began
    let mut shown: Vec<u8> = Vec::new(); // the frame the UI was last pointed at
    let mut taken = true; // …and whether it has copied it
    loop {
        // a look at the picture now and then, while the UI is ready for one
        let wait = match (&playing, taken) {
            (Some(_), true) => LOOK,
            (Some(_), false) => Duration::from_secs(1),
            (None, _) => Duration::from_secs(20),
        };
        let mut start = None;
        let mut stop = false;
        let mut cmd = rx.recv_timeout(wait);
        loop {
            match cmd {
                // only the last of several counts
                Ok(Cmd::Start(id, req)) => start = Some((id, req)),
                Ok(Cmd::Stop) => {
                    start = None;
                    stop = true;
                }
                Ok(Cmd::Next(id)) => taken |= playing.as_ref().is_some_and(|p| p.0 == id),
                Err(RecvTimeoutError::Timeout) => break,
                Err(RecvTimeoutError::Disconnected) => return,
            }
            cmd = rx.recv_timeout(Duration::ZERO);
        }
        let ended = playing.as_ref().filter(|_| since.elapsed() >= length).map(|p| p.0);
        if let Some(id) = ended {
            let _ = main.command(&["script-message-to", "doga", "doga-preview-end", &id.to_string()]);
        }
        if (stop || start.is_some() || ended.is_some()) && playing.take().is_some() {
            if let Some(m) = &eng {
                // take its end-of-file event here, or the next file would seem to fail
                let _ = m.command(&["stop"]);
                wait_for(m, Duration::from_secs(2), |ev| matches!(ev, Ev::EndFile).then_some(true));
            }
        }
        if let Some((id, req)) = start {
            if req.w == 0 || req.h == 0 || req.w > 1024 || req.h > 1024 {
                continue;
            }
            if eng.is_none() {
                eng = start_engine(&dll);
            }
            let Some(m) = &eng else { return };
            // unlike the still engines this one is watched: whole pictures, and it runs
            m.set_prop("vd-lavc-skiploopfilter", "default");
            m.set_prop("vd-lavc-threads", "4");
            m.set_prop("pause", "no");
            m.set_prop(
                "vf",
                &format!(
                    "lavfi=[fps=24,scale={w}:{h}:force_original_aspect_ratio=decrease:flags=bilinear,pad={w}:{h}:-1:-1:color=black,setsar=1]",
                    w = req.w,
                    h = req.h
                ),
            );
            m.set_prop("start", &req.start());
            let _ = m.command(&["loadfile", crate::thumbs::video(&req.path), "replace"]);
            let loaded = wait_for(m, Duration::from_secs(8), |ev| match ev {
                Ev::FileLoaded => Some(true),
                Ev::EndFile => Some(false),
                _ => None,
            });
            if loaded {
                playing = Some((id, req));
                since = Instant::now();
                taken = true;
                shown.clear();
            } else {
                eng = None; // whatever it was still doing with that file ends here
            }
            continue;
        }
        match (&playing, &eng) {
            (Some((id, req)), Some(m)) if taken => {
                let Some(f) = m.screenshot_bgra().filter(|f| f.w == req.w && f.h == req.h) else { continue };
                if f.data == shown {
                    continue;
                }
                shown = f.data;
                taken = false;
                let addr = (shown.as_ptr() as usize).to_string();
                let _ = main.command(&["script-message-to", "doga", "doga-preview-frame", &id.to_string(), &addr]);
            }
            (None, Some(_)) if !stop && ended.is_none() => eng = None, // idle: give the memory back
            _ => {}
        }
    }
}

#[cfg(test)]
#[test]
fn a_preview_ends_by_itself() {
    use crate::lua_test::{dll, engine, Scratch};
    let Some(dll) = dll() else { return };
    let dir = Scratch::new("preview");
    let video = dir.video("a.mkv", 60);
    // a page that takes every picture, and tells what it got
    let page = dir.0.join("doga.lua");
    std::fs::write(&page, "local n = 0
        mp.register_script_message('doga-preview-frame', function(id) n = n + 1; mp.commandv('script-message-to', 'main', 'next', id) end)
        mp.register_script_message('doga-preview-end', function(id) mp.commandv('script-message-to', 'main', 'end', id, tostring(n)) end)
        mp.commandv('script-message-to', 'main', 'ready')").unwrap();
    let main = Arc::new(engine(&[("scripts", &page.to_string_lossy())]).unwrap());
    let said = |what: &str| {
        let t0 = Instant::now();
        while t0.elapsed() < Duration::from_secs(10) {
            if let Ev::ClientMessage(a) = main.wait(0.05) {
                if a[0] == what {
                    return Some(a);
                }
                assert_ne!(a[0], "end");
            }
        }
        None
    };
    said("ready").unwrap();
    let (tx, rx) = channel();
    let worker = { let main = main.clone(); std::thread::spawn(move || run(main, dll, rx, Duration::from_millis(1500))) };
    let ask = ["doga-preview", &video, "0", "64", "36", "7"].map(String::from);
    let t0 = Instant::now();
    tx.send(Cmd::parse(&ask).unwrap()).unwrap();
    let mut pictures = 0;
    let end = loop {
        assert!(t0.elapsed() < Duration::from_secs(15), "it never ended ({pictures} pictures)");
        let Ev::ClientMessage(a) = main.wait(0.05) else { continue };
        match a[0].as_str() {
            "next" => {
                pictures += 1;
                tx.send(Cmd::Next(a[1].parse().unwrap())).unwrap();
            }
            "end" => break a,
            _ => {}
        }
    };
    assert_eq!(end[1], "7");
    assert!((3..=40).contains(&pictures), "{pictures} pictures in 1.5 s");
    // the next one still plays
    tx.send(Cmd::parse(&["doga-preview", &video, "0", "64", "36", "8"].map(String::from)).unwrap()).unwrap();
    assert_eq!(said("next").unwrap()[1], "8");
    drop(tx);
    worker.join().unwrap();
}
