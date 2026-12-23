// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Posters for the Library, Directories and the Continue watching tab: one small frame per file,
//! taken where it was left off (or a little way in).
//!
//! Like the scrub thumbnails (`thumbs.rs`) this runs a hidden libmpv instance on its own thread,
//! but one that hops from file to file: for each poster it opens the file at that moment (nearest
//! keyframe) and scales the first frame into the requested box (letterboxed in black).
//!
//! The UI never shows posters one by one. mpv repacks every bitmap on screen whenever one of them
//! changes, so a page of them would be repacked once per poster for every step of a scroll. It
//! asks for a sheet instead: one bitmap, somewhat taller than the screen, with each poster in its
//! place and nothing in between. Scrolling then shows another part of the same sheet. Posters that
//! aren't ready are put on it as they come, and the UI is told.
//!
//! Nothing is written to disk. A sheet's memory stays until the UI says it is done with it. The
//! engine is shut down after a minute without work.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use crate::mpv::{Ev, Mpv};
use crate::thumbs::{start_engine, wait_for};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Req {
    pub path: String,
    /// seconds; below zero it is a share of the length (-10 is 10% in)
    pub t: i64,
    pub w: u32,
    pub h: u32,
}

impl Req {
    /// `… <path> <seconds> <w> <h>` from the UI script.
    pub fn parse(args: &[String]) -> Option<Req> {
        Some(Req {
            path: args.get(1)?.clone(),
            t: args.get(2)?.parse::<f64>().ok()? as i64,
            w: args.get(3)?.parse().ok()?,
            h: args.get(4)?.parse().ok()?,
        })
    }

    /// The moment, as mpv's `start` option takes it.
    pub fn start(&self) -> String {
        if self.t < 0 { format!("{}%", -self.t) } else { self.t.to_string() }
    }
}

/// Finished posters kept for the next sheet, in bytes; the longest unused go first.
const KEEP: usize = 96 * 1024 * 1024;

struct Sheet {
    w: usize,
    h: usize,
    buf: Vec<u8>,
    items: Vec<(Req, usize, usize)>,
}

impl Sheet {
    /// `<w> <h> <poster w> <poster h> <list>`, the list one poster a line: seconds, x, y, path
    fn parse(a: &[String]) -> Option<Sheet> {
        let n = |i: usize| a.get(i).and_then(|v| v.parse::<usize>().ok());
        let (w, h, pw, ph) = (n(0)?, n(1)?, n(2)?, n(3)?);
        if w == 0 || h == 0 || w > 16384 || h > 32768 || pw == 0 || ph == 0 || pw > 1024 || ph > 1024 {
            return None;
        }
        let item = |l: &str| {
            let mut p = l.splitn(4, '\t');
            let (t, x, y) = (p.next()?.parse().ok()?, p.next()?.parse().ok()?, p.next()?.parse().ok()?);
            Some((Req { path: p.next()?.to_string(), t, w: pw as u32, h: ph as u32 }, x, y))
        };
        Some(Sheet { w, h, buf: vec![0; w * h * 4], items: a.get(4)?.split('\n').filter_map(item).collect() })
    }

    /// Copy a poster to its place; what sticks out past the sheet's edges is left off.
    fn paste(&mut self, img: &[u8], pw: usize, ph: usize, x: usize, y: usize) {
        if x >= self.w || img.len() < pw * ph * 4 {
            return;
        }
        let n = pw.min(self.w - x) * 4;
        for r in 0..ph.min(self.h.saturating_sub(y)) {
            let at = ((y + r) * self.w + x) * 4;
            self.buf[at..at + n].copy_from_slice(&img[r * pw * 4..r * pw * 4 + n]);
        }
    }
}

struct Kept {
    used: u64,
    img: Option<Arc<Vec<u8>>>, // None: this file gives no picture
}

#[derive(Default)]
struct State {
    sheets: HashMap<u64, Sheet>,
    kept: HashMap<Req, Kept>,
    wanted: VecDeque<Req>,
    /// Computers whose files couldn't be opened. Each try costs seconds, so theirs come last.
    away: HashSet<String>,
    clock: u64,
}

/// The computer in `\\computer\folder\video.mkv`.
fn server(path: &str) -> Option<String> {
    let name = path.strip_prefix(r"\\")?.split(['\\', '/']).next()?;
    (!matches!(name, "" | "?" | ".")).then(|| name.to_lowercase())
}

/// Whether the file is there at all. A drive may be off, or still waking up.
fn reachable(path: &str) -> bool {
    path.contains("://") || std::fs::File::open(path).is_ok()
}

impl State {
    fn add(&mut self, id: u64, mut s: Sheet) {
        // the newest sheet says what is worth making, in its order
        self.wanted.clear();
        for (req, x, y) in std::mem::take(&mut s.items) {
            self.clock += 1;
            match self.kept.get_mut(&req) {
                Some(k) => {
                    k.used = self.clock;
                    if let Some(img) = &k.img {
                        s.paste(img, req.w as usize, req.h as usize, x, y);
                    }
                }
                None => {
                    self.wanted.push_back(req.clone());
                    s.items.push((req, x, y)); // still to come
                }
            }
        }
        self.sheets.insert(id, s);
        self.away_last();
    }

    fn away_last(&mut self) {
        if !self.away.is_empty() {
            let (last, first): (Vec<_>, Vec<_>) = self.wanted.drain(..).partition(|r| server(&r.path).is_some_and(|s| self.away.contains(&s)));
            self.wanted.extend(first.into_iter().chain(last));
        }
    }

    /// Whether the file could be opened. If not it isn't kept as one without a picture: the next sheet
    /// asks for it again.
    fn found(&mut self, req: &Req, there: bool) {
        let Some(s) = server(&req.path) else { return };
        if there {
            self.away.remove(&s);
        } else if self.away.insert(s) {
            self.away_last();
        }
    }

    /// A poster is done: keep it, and put it on the sheets that wait for it (returned).
    fn done(&mut self, req: Req, img: Option<Arc<Vec<u8>>>) -> Vec<u64> {
        let mut on = Vec::new();
        if let Some(img) = &img {
            for (id, s) in &mut self.sheets {
                let places: Vec<_> = s.items.iter().filter(|i| i.0 == req).map(|i| (i.1, i.2)).collect();
                for &(x, y) in &places {
                    s.paste(img, req.w as usize, req.h as usize, x, y);
                }
                if !places.is_empty() {
                    on.push(*id);
                }
            }
        }
        self.clock += 1;
        self.kept.insert(req, Kept { used: self.clock, img });
        let size = |k: &Kept| k.img.as_ref().map_or(0, |i| i.len());
        while self.kept.values().map(size).sum::<usize>() > KEEP {
            let Some(old) = self.kept.iter().filter(|(_, k)| k.img.is_some()).min_by_key(|(_, k)| k.used).map(|(r, _)| r.clone()) else { break };
            self.kept.remove(&old);
        }
        on
    }
}

pub struct Posters {
    main: Arc<Mpv>,
    shared: Arc<(Mutex<State>, Condvar)>,
}

impl Posters {
    pub fn spawn(main: Arc<Mpv>, dll: PathBuf) -> Posters {
        let shared = Arc::new((Mutex::new(State::default()), Condvar::new()));
        let (m, s) = (main.clone(), shared.clone());
        let _ = std::thread::Builder::new().name("doga-posters".into()).spawn(move || run(m, dll, s));
        Posters { main, shared }
    }

    /// `doga-sheet <number> <w> <h> <poster w> <poster h> <list>` → `doga-sheet-ready <number> <address>`,
    /// then `doga-sheet-more <number>` as posters are added; `doga-sheet-free <number>` ends it.
    pub fn message(&self, args: &[String]) {
        let Some(id) = args.get(1).and_then(|v| v.parse::<u64>().ok()) else { return };
        if args[0] == "doga-sheet-free" {
            self.shared.0.lock().unwrap().sheets.remove(&id);
            return;
        }
        let Some(s) = Sheet::parse(&args[2..]) else { return };
        let addr = (s.buf.as_ptr() as usize).to_string(); // moving the Vec doesn't move its memory
        self.shared.0.lock().unwrap().add(id, s);
        self.shared.1.notify_one();
        let _ = self.main.command(&["script-message-to", "doga", "doga-sheet-ready", &args[1], &addr]);
    }
}

fn run(main: Arc<Mpv>, dll: PathBuf, shared: Arc<(Mutex<State>, Condvar)>) {
    let mut eng: Option<Mpv> = None;
    let mut size = (0u32, 0u32);
    loop {
        let job = {
            let mut st = shared.0.lock().unwrap();
            loop {
                if let Some(j) = st.wanted.pop_front() {
                    if !st.kept.contains_key(&j) {
                        break j;
                    }
                    continue;
                }
                let (g, timeout) = shared.1.wait_timeout(st, Duration::from_secs(60)).unwrap();
                st = g;
                if timeout.timed_out() && st.wanted.is_empty() {
                    eng = None; // idle: give the memory back
                }
            }
        };
        let there = reachable(&job.path);
        shared.0.lock().unwrap().found(&job, there);
        if !there {
            continue;
        }
        if eng.is_none() {
            match start_engine(&dll) {
                Some(m) => {
                    eng = Some(m);
                    size = (0, 0);
                }
                None => return,
            }
        }
        let (img, clean) = take(eng.as_ref().unwrap(), &job, &mut size);
        let img = img.map(Arc::new);
        if !clean {
            eng = None; // it may still be busy with that file, and the next one would pay for it
        }
        let on = shared.0.lock().unwrap().done(job, img);
        for id in on {
            let _ = main.command(&["script-message-to", "doga", "doga-sheet-more", &id.to_string()]);
        }
    }
}

/// The picture, and whether the engine is done with the file.
fn take(m: &Mpv, job: &Req, size: &mut (u32, u32)) -> (Option<Vec<u8>>, bool) {
    if *size != (job.w, job.h) {
        m.set_prop(
            "vf",
            &format!(
                "lavfi=[scale={w}:{h}:force_original_aspect_ratio=decrease:flags=bilinear,pad={w}:{h}:-1:-1:color=black,setsar=1]",
                w = job.w,
                h = job.h
            ),
        );
        *size = (job.w, job.h);
    }
    // Open the file straight at the moment wanted (keyframe before it), so one decode does.
    m.set_prop("start", &job.start());
    let _ = m.command(&["loadfile", crate::thumbs::video(&job.path), "replace"]);
    // (long enough for a hard drive that has to wake up)
    let mut ended = false;
    let loaded = wait_for(m, Duration::from_secs(20), |ev| match ev {
        Ev::FileLoaded => Some(true),
        Ev::EndFile => {
            ended = true;
            Some(false)
        }
        _ => None,
    });
    if !loaded {
        return (None, ended);
    }
    let shown = wait_for(m, Duration::from_secs(4), |ev| matches!(ev, Ev::PlaybackRestart).then_some(true));
    let frame = if shown { m.screenshot_bgra().filter(|f| f.w == job.w && f.h == job.h) } else { None };
    // Close it and take its end-of-file event here, or the next request would read it as its own
    // file failing to open.
    let _ = m.command(&["stop"]);
    let closed = wait_for(m, Duration::from_secs(2), |ev| matches!(ev, Ev::EndFile).then_some(true));
    (frame.map(|f| f.data), closed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sheet(list: &str) -> Sheet {
        let a: Vec<String> = ["4", "4", "2", "2", list].iter().map(|s| s.to_string()).collect();
        Sheet::parse(&a).unwrap()
    }
    fn px(s: &Sheet) -> Vec<u8> {
        s.buf.chunks(4).map(|p| p[0]).collect()
    }

    #[test]
    fn posters_land_in_their_place_now_or_later() {
        let mut st = State::default();
        st.add(1, sheet("-10\t0\t0\ta\tb.mkv\n5\t2\t3\tc.mkv"));
        assert_eq!(st.wanted.iter().map(|r| r.path.as_str()).collect::<Vec<_>>(), ["a\tb.mkv", "c.mkv"]);
        let (a, c) = (st.wanted[0].clone(), st.wanted[1].clone());
        assert_eq!(st.done(a, Some(Arc::new(vec![7; 16]))), [1]);
        assert_eq!(st.done(c, Some(Arc::new(vec![9; 16]))), [1]); // half of it past the bottom edge
        let want = [7, 7, 0, 0, 7, 7, 0, 0, 0, 0, 0, 0, 0, 0, 9, 9];
        assert_eq!(px(&st.sheets[&1]), want);
        // the next sheet has them from the start
        st.add(2, sheet("-10\t0\t0\ta\tb.mkv\n5\t2\t3\tc.mkv"));
        assert!(st.wanted.is_empty());
        assert_eq!(px(&st.sheets[&2]), want);
    }

    #[test]
    fn a_computer_that_is_off_holds_nothing_up() {
        let mut st = State::default();
        let order = |st: &State| st.wanted.iter().map(|r| r.path.clone()).collect::<Vec<_>>();
        let list = "5\t0\t0\t\\\\Nas\\a.mkv\n5\t0\t0\t\\\\nas\\b.mkv\n5\t0\t0\tC:\\c.mkv\n5\t0\t0\t\\\\other\\d.mkv";
        let (a, b, c, d) = (r"\\Nas\a.mkv", r"\\nas\b.mkv", r"C:\c.mkv", r"\\other\d.mkv");
        st.add(1, sheet(list));
        assert_eq!(order(&st), [a, b, c, d]);
        let first = st.wanted.pop_front().unwrap();
        st.found(&first, false);
        assert_eq!(order(&st), [c, d, b]);
        // the next sheet asks for it again, last of all until it answers
        st.add(2, sheet(list));
        assert_eq!(order(&st), [c, d, a, b]);
        st.found(&first, true);
        st.add(3, sheet(list));
        assert_eq!(order(&st), [a, b, c, d]);
        assert_eq!((server(r"\\?\C:\a.mkv"), server(r"C:\a.mkv"), server("/storage/a.mkv")), (None, None, None));
    }

    #[test]
    fn a_drive_that_comes_back_gets_its_pictures() {
        use crate::lua_test::{dll, engine, Scratch};
        let Some(dll) = dll() else { return };
        let dir = Scratch::new("posters");
        let page = dir.0.join("doga.lua");
        std::fs::write(&page, "mp.register_script_message('doga-sheet-more', function(id) mp.commandv('script-message-to', 'main', 'more', id) end)
            mp.commandv('script-message-to', 'main', 'ready')").unwrap();
        let main = Arc::new(engine(&[("scripts", &page.to_string_lossy())]).unwrap());
        let said = |what: &str| {
            for _ in 0..100 {
                if let Ev::ClientMessage(a) = main.wait(0.1) {
                    if a[0] == what {
                        return a.last().cloned();
                    }
                }
            }
            None
        };
        assert!(said("ready").is_some());
        let posters = Posters::spawn(main.clone(), dll);
        let (away, here) = (dir.0.join("away.mkv"), dir.video("here.mkv", 2));
        let ask = |id: &str, files: &[&str]| {
            let list = files.iter().map(|f| format!("0\t0\t0\t{f}")).collect::<Vec<_>>().join("\n");
            posters.message(&["doga-sheet", id, "64", "36", "64", "36", &list].map(String::from));
        };
        ask("1", &[&away.to_string_lossy(), &here]);
        assert_eq!(said("more").as_deref(), Some("1"));
        assert_eq!(dir.video("away.mkv", 2), away.to_string_lossy());
        ask("2", &[&away.to_string_lossy()]);
        assert!(said("more").is_some()); // (for both sheets, the first one still waits for it too)
    }
}
