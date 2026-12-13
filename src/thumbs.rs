// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Scrub-preview thumbnails.
//!
//! A second, hidden libmpv instance (no window, no audio, paused) runs on its own thread.
//! The UI asks for a slot ("key") on the timeline; the worker seeks that instance to the
//! nearest keyframe, scales the frame to preview size in the filter chain, grabs it as BGRA
//! and hands the UI a pointer it can show with `overlay-add`. The newest request always
//! wins; when idle it fills the neighbouring slots so scanning along the bar is instant.
//! The main player never waits on any of this.

use std::collections::{HashMap, VecDeque};
use std::io::Read;
use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::mpv::{Ev, Mpv};

#[derive(Clone, Debug)]
pub struct Req {
    pub path: String,
    pub key: i64,
    pub step: f64,
    pub w: u32,
    pub h: u32,
}

impl Req {
    /// `doga-thumb <path> <key> <step> <w> <h>` from the UI script.
    pub fn parse(args: &[String]) -> Option<Req> {
        Some(Req {
            path: args.get(1)?.clone(),
            key: args.get(2)?.parse().ok()?,
            step: args.get(3)?.parse().ok()?,
            w: args.get(4)?.parse().ok()?,
            h: args.get(5)?.parse().ok()?,
        })
    }
    fn time(&self) -> f64 {
        (self.key as f64 + 0.5) * self.step
    }
}

/// How many slots either side of the last request to fill while idle.
const PREFETCH: i64 = 16;
/// After this long without a request the engine goes: it keeps the file open, and then a USB drive
/// can't be ejected. The thumbnails stay.
const IDLE: Duration = Duration::from_secs(30);
/// Upper bound on one file's thumbnails, in bytes (a 1.5× preview is ~190 KB, a 3× one ~750 KB).
/// Past it, the ones furthest from the pointer go.
const KEEP: usize = if cfg!(windows) { 96 << 20 } else { 32 << 20 };

pub fn spawn(main: Arc<Mpv>, dll: PathBuf) -> Sender<Req> {
    let (tx, rx) = channel();
    let _ = std::thread::Builder::new().name("doga-thumbs".into()).spawn(move || run(main, dll, rx));
    tx
}

struct Engine {
    mpv: Mpv,
    path: String,
    ok: bool,
    dur: f64,
    size: (u32, u32),
}

/// A hidden engine. None, and a line in the problem log, if it doesn't start.
pub(crate) fn start_engine(dll: &PathBuf) -> Option<Mpv> {
    let m = hidden_engine(dll);
    if m.is_none() {
        crate::trouble::note(crate::problem_list::Problem::Previews, crate::problems::Detail::None);
    }
    m
}

fn hidden_engine(dll: &PathBuf) -> Option<Mpv> {
    let m = Mpv::load(dll).ok()?;
    for (k, v) in [
        ("config", "no"),
        ("load-scripts", "no"),
        ("osc", "no"),
        ("ytdl", "no"),
        ("terminal", "no"),
        ("idle", "yes"),
        ("force-window", "no"),
        ("vo", "null"),
        ("ao", "null"),
        ("aid", "no"),
        ("sid", "no"),
        ("pause", "yes"),
        ("keep-open", "always"),
        ("hr-seek", "no"),
        ("hwdec", "auto-copy-safe"),
        ("vd-lavc-skiploopfilter", "all"),
        ("vd-lavc-threads", "2"),
        ("cache", "no"),
        ("demuxer-readahead-secs", "0"),
        ("demuxer-max-bytes", "16MiB"),
        ("demuxer-max-back-bytes", "0"),
        ("load-stats-overlay", "no"),
        ("load-console", "no"),
        ("load-auto-profiles", "no"),
        ("load-select", "no"),
        ("load-positioning", "no"),
        ("load-commands", "no"),
        ("load-context-menu", "no"),
        ("save-position-on-quit", "no"),
        ("resume-playback", "no"),
        ("audio-display", "no"),
        ("sub-auto", "no"),
        ("audio-file-auto", "no"),
        // Nobody clicked these files, so whatever they are, they lead nowhere: no lists, no other files.
        ("access-references", "no"),
        ("cover-art-auto", "no"),
    ] {
        m.opt(k, v);
    }
    m.initialize().ok()?;
    Some(m)
}

/// What a hidden engine may open for `path`. These open files nobody clicked, so one that is really
/// a list of other files (text, by its first bytes) isn't followed: it gets an address that fails.
pub(crate) fn video(path: &str) -> &str {
    let mut head = Vec::new();
    if let Ok(f) = std::fs::File::open(path) {
        let _ = f.take(64).read_to_end(&mut head);
    }
    if is_text(&head) || path.starts_with("http") { "not-a-video://" } else { path }
}

fn is_text(head: &[u8]) -> bool {
    if head.starts_with(&[0xff, 0xfe]) || head.starts_with(&[0xfe, 0xff]) {
        return true;
    }
    let head = head.strip_prefix(b"\xef\xbb\xbf").unwrap_or(head);
    let space = |b: &u8| matches!(b, 9..=13 | 32);
    let first = head.iter().find(|b| !space(b));
    matches!(first, Some(b'#' | b'[')) || (first.is_some() && head.iter().all(|b| space(b) || (*b > 32 && *b != 127)))
}

/// Wait for one of `want` events, up to `timeout`.
pub(crate) fn wait_for(m: &Mpv, timeout: Duration, mut want: impl FnMut(&Ev) -> Option<bool>) -> bool {
    let t0 = Instant::now();
    while t0.elapsed() < timeout {
        let ev = m.wait(0.1);
        if let Some(ok) = want(&ev) {
            return ok;
        }
    }
    false
}

fn run(main: Arc<Mpv>, dll: PathBuf, rx: Receiver<Req>) {
    let mut eng: Option<Engine> = None;
    let mut cache: HashMap<i64, Box<[u8]>> = HashMap::new();
    // Buffers of earlier files/sizes stay alive one generation, in case the UI still shows one.
    let mut graveyard: VecDeque<HashMap<i64, Box<[u8]>>> = VecDeque::new();
    // …and so do the last few dropped for space, until the UI has surely read that they are gone.
    let mut dropped: VecDeque<Box<[u8]>> = VecDeque::new();
    let mut prefetch: VecDeque<i64> = VecDeque::new();
    let mut base: Option<Req> = None;
    let mut cached: (String, (u32, u32)) = Default::default(); // the file and size `cache` is for

    loop {
        // Newest explicit request wins; otherwise keep prefetching; otherwise sleep.
        let mut latest: Option<Req> = None;
        if prefetch.is_empty() {
            match rx.recv_timeout(if eng.is_some() { IDLE } else { Duration::from_secs(3600) }) {
                Ok(r) => latest = Some(r),
                Err(RecvTimeoutError::Timeout) => {
                    eng = None;
                    continue;
                }
                Err(RecvTimeoutError::Disconnected) => return,
            }
        }
        while let Ok(r) = rx.try_recv() {
            latest = Some(r);
        }
        let job = if let Some(r) = latest {
            prefetch = (1..=PREFETCH).flat_map(|d| [r.key + d, r.key - d]).collect();
            base = Some(r.clone());
            r
        } else {
            match (prefetch.pop_front(), base.as_ref()) {
                (Some(k), Some(b)) => Req { key: k, ..b.clone() },
                _ => continue,
            }
        };
        if job.key < 0 || job.w == 0 || job.h == 0 || job.w > 1024 || job.h > 1024 {
            continue;
        }

        if cached.0 != job.path || cached.1 != (job.w, job.h) {
            cached = (job.path.clone(), (job.w, job.h));
            graveyard.push_back(std::mem::take(&mut cache));
            if graveyard.len() > 1 {
                graveyard.pop_front();
            }
        }
        if let Some(buf) = cache.get(&job.key) {
            notify(&main, &job, buf.as_ptr() as usize, job.w, job.h);
            continue;
        }

        // Engine up (lazily, so startup never pays for it) and on the right file.
        if eng.is_none() {
            match start_engine(&dll) {
                Some(mpv) => eng = Some(Engine { mpv, path: String::new(), ok: false, dur: 0.0, size: (0, 0) }),
                None => return,
            }
        }
        let e = eng.as_mut().unwrap();
        if e.path != job.path {
            if !e.ok && !e.path.is_empty() {
                // it may still be trying the last file, which would then seem to be this one failing
                match start_engine(&dll) {
                    Some(mpv) => *e = Engine { mpv, path: String::new(), ok: false, dur: 0.0, size: (0, 0) },
                    None => return,
                }
            } else if e.ok {
                // Close the previous file and take its end-of-file event here; otherwise the wait
                // below reads it as the new file failing, and the next episode had no previews.
                let _ = e.mpv.command(&["stop"]);
                wait_for(&e.mpv, Duration::from_secs(2), |ev| matches!(ev, Ev::EndFile).then_some(true));
            }
            e.path = job.path.clone();
            let _ = e.mpv.command(&["loadfile", video(&job.path), "replace"]);
            e.ok = wait_for(&e.mpv, Duration::from_secs(8), |ev| match ev {
                Ev::FileLoaded => Some(true),
                Ev::EndFile => Some(false),
                _ => None,
            });
            if e.ok {
                // the first frame after loading also raises a restart; consume it
                wait_for(&e.mpv, Duration::from_secs(3), |ev| matches!(ev, Ev::PlaybackRestart).then_some(true));
                e.dur = e.mpv.get_prop("duration").and_then(|d| d.parse().ok()).unwrap_or(0.0);
            }
            e.size = (0, 0);
        }
        if !e.ok || (e.dur > 0.0 && job.time() > e.dur) {
            continue;
        }
        if e.size != (job.w, job.h) {
            e.mpv.set_prop("vf", &format!("lavfi=[scale={}:{}:flags=bilinear,setsar=1]", job.w, job.h));
            e.size = (job.w, job.h);
        }
        let _ = e.mpv.command(&["seek", &format!("{:.3}", job.time()), "absolute+keyframes"]);
        if !wait_for(&e.mpv, Duration::from_secs(3), |ev| matches!(ev, Ev::PlaybackRestart).then_some(true)) {
            continue;
        }
        let Some(f) = e.mpv.screenshot_bgra() else { continue };
        let buf = f.data.into_boxed_slice();
        let addr = buf.as_ptr() as usize;
        let room = (KEEP / buf.len().max(1)).max(2 * PREFETCH as usize + 2);
        cache.insert(job.key, buf);
        while cache.len() > room {
            let at = base.as_ref().map_or(job.key, |b| b.key);
            let Some(far) = cache.keys().copied().filter(|&k| k != job.key).max_by_key(|k| (k - at).abs()) else { break };
            let _ = main.command(&["script-message-to", "doga", "doga-thumb-gone", &job.path, &far.to_string()]);
            dropped.extend(cache.remove(&far));
            if dropped.len() > 16 {
                dropped.pop_front();
            }
        }
        notify(&main, &job, addr, f.w, f.h);
    }
}

fn notify(main: &Mpv, job: &Req, addr: usize, w: u32, h: u32) {
    let _ = main.command(&[
        "script-message-to",
        "doga",
        "doga-thumb-ready",
        &job.path,
        &job.key.to_string(),
        &addr.to_string(),
        &w.to_string(),
        &h.to_string(),
    ]);
}

#[cfg(test)]
mod tests {
    use super::is_text;

    #[test]
    fn lists_are_not_videos() {
        for t in [&b"#EXTM3U\nhttp://x"[..], b"\xef\xbb\xbf  #EXTM3U\n\0\0", b"[playlist]\nFile1=x", b"\xff\xfe#\0", b"http://example.com/a"] {
            assert!(is_text(t));
        }
        for v in [&b"\x1a\x45\xdf\xa3\x01"[..], b"\0\0\0\x23ftypisom\0\0", b"RIFF1234AVI LIST8888hdrlavih8\0\0\0", b"OggS\0\x02", b"FLV\x01\x05", b"G@\0\x10\0", b"\0\0\x01\xba", b""] {
            assert!(!is_text(v));
        }
    }
}
