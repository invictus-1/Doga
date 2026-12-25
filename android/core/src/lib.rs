// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Dōga for Android, native half: the same engine, series detection, scrub previews and
//! posters as the Windows app (the files under `src/` are shared, not copied), driven from
//! a small Kotlin activity through a handful of JNI calls.
//!
//! Kotlin → here: `start`, `attach` / `resize` / `detach` (the Surface), `command`, `quit`.
//! Here → Kotlin: `nextEvent` blocks until the UI script asks for something only Android can
//! do (open the file picker, open a link), so no JNI call ever goes the other way.

#![allow(dead_code)]

#[path = "../../../src/host.rs"]
mod host;
#[path = "../../../src/library.rs"]
mod library;
#[path = "../../../src/mpv.rs"]
mod mpv;
#[path = "../../../src/posters.rs"]
mod posters;
#[path = "../../../src/preview.rs"]
mod preview;
#[path = "../../../src/problem_list.rs"]
mod problem_list;
#[path = "../../../src/problems.rs"]
mod problems;
#[path = "../../../src/folder.rs"]
mod series;
#[path = "../../../src/thumbs.rs"]
mod thumbs;
#[path = "../../../src/trouble.rs"]
mod trouble;
#[path = "../../../src/words.rs"]
mod words;
mod jni;
mod win;

use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, OnceLock};

use host::{opt_quote, read_settings};
use mpv::{Ev, Mpv};
use problem_list::Problem;
use problems::Detail;
use words::Lang;

/// Dōga's version: the Windows app's (one version for both), read from its Cargo.toml.
pub fn version() -> &'static str {
    include_str!("../../../Cargo.toml")
        .lines()
        .find_map(|l| l.strip_prefix("version = \""))
        .and_then(|v| v.split('"').next())
        .unwrap_or("")
}

pub(crate) struct App {
    pub mpv: Arc<Mpv>,
    /// messages for the Kotlin side, read by `nextEvent`
    pub to_java: Mutex<Option<Sender<String>>>,
    pub from_core: Mutex<Receiver<String>>,
    /// global reference to the Surface mpv draws on (0 = none)
    pub surface: Mutex<usize>,
    /// files (and the titles to show) that came without a Surface, opened once there is one
    /// (opened before it, mpv finds no video output and turns the picture off for that file)
    pub pending: Mutex<Vec<(String, String)>>,
}

pub(crate) static APP: OnceLock<App> = OnceLock::new();

/// Android's log (logcat tag "doga").
pub(crate) fn log(msg: &str) {
    #[link(name = "log")]
    extern "C" {
        fn __android_log_write(prio: i32, tag: *const std::ffi::c_char, text: *const std::ffi::c_char) -> i32;
    }
    let t = std::ffi::CString::new("doga").unwrap();
    let m = std::ffi::CString::new(msg.replace('\0', "")).unwrap();
    unsafe { __android_log_write(4, t.as_ptr(), m.as_ptr()) };
}

/// Create, configure and start the engine. `has_file`: a video from the intent follows (`open`).
/// `system`: the language the phone is in.
pub(crate) fn start(ui: &Path, data: &Path, scale: f32, has_file: bool, system: &str) -> Result<(), String> {
    if APP.get().is_some() {
        return Ok(());
    }
    let system = Lang::from_tag(system).unwrap_or(Lang::En);
    words::set(words::chosen(&read_settings(data), system));
    // 0.12.1 and older let the engine write a log of its own here, with the names of videos in it.
    // Not there is the usual answer; anything else is noted (the number only) and tried again next start.
    let old_log = std::fs::remove_file(data.join("mpv.log"));
    let _ = std::fs::create_dir_all(data);
    trouble::start(data);
    match old_log {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => trouble::note(Problem::OldLog, &e),
        _ => {}
    }
    let lib = PathBuf::from("libmpv.so");
    let mpv = Mpv::load(&lib).inspect_err(|_| trouble::note(Problem::Engine, Detail::None))?;
    configure(&mpv, ui, data, scale, has_file, system);
    mpv.tell_errors();
    mpv.initialize().inspect_err(|_| trouble::note(Problem::Engine, Detail::None))?;
    let mpv = Arc::new(mpv);
    let (tx, rx) = channel();
    let _ = APP.set(App {
        mpv: mpv.clone(),
        to_java: Mutex::new(Some(tx)),
        from_core: Mutex::new(rx),
        surface: Mutex::new(0),
        pending: Mutex::new(Vec::new()),
    });

    let thumbs = thumbs::spawn(mpv.clone(), lib.clone());
    let posters = posters::Posters::spawn(mpv.clone(), lib.clone());
    let preview = preview::spawn(mpv.clone(), lib);
    let data = data.to_path_buf();
    std::thread::Builder::new()
        .name("doga-events".into())
        .spawn(move || event_loop(mpv, data, thumbs, posters, preview))
        .map_err(|e| e.to_string())?;
    Ok(())
}

/// Play these files: the first at once, the rest queued behind it.
pub(crate) fn play(m: &Mpv, files: &[(String, String)]) {
    for (i, (f, title)) in files.iter().enumerate() {
        let mode = if i == 0 { "replace" } else { "append" };
        let _ = match title.as_str() {
            "" => m.command(&["loadfile", f, mode]),
            // another app wrote this text, so it goes in with its length, never as more options
            t => m.command(&["loadfile", f, mode, "-1", &format!("force-media-title={}", opt_quote(t))]),
        };
    }
}

fn to_java(msg: &str) {
    if let Some(app) = APP.get() {
        if let Some(tx) = app.to_java.lock().unwrap().as_ref() {
            let _ = tx.send(msg.to_string());
        }
    }
}

fn event_loop(mpv: Arc<Mpv>, data: PathBuf, thumbs: Sender<thumbs::Req>, posters: posters::Posters, preview: Sender<preview::Cmd>) {
    loop {
        match mpv.wait(-1.0) {
            Ev::Shutdown => break,
            Ev::FileLoaded => host::on_file_loaded(&mpv, &data),
            Ev::Error(part, text) => trouble::from_engine(&part, &text),
            Ev::ClientMessage(args) => match args.first().map(String::as_str) {
                Some("doga-open") => to_java("open"),
                Some("doga-lang") => words::set(args.get(1).and_then(|t| Lang::from_tag(t)).unwrap_or(Lang::En)),
                // Android has the clipboard
                Some("doga-problem" | "doga-problems") => trouble::message(&mpv, &args, |report| {
                    to_java(&format!("copy {report}"));
                    true
                }),
                Some("doga-next") => {
                    if let Some(p) = args.get(1).cloned() {
                        let m = mpv.clone();
                        std::thread::spawn(move || host::publish_next(&m, &p));
                    }
                }
                // only Dōga's own pages, never an arbitrary URL from a message
                Some("doga-open-url") if args.get(1).is_some_and(|u| host::own_page(u)) => {
                    to_java(&format!("url {}", args[1]))
                }
                Some("doga-thumb") => {
                    if let Some(r) = thumbs::Req::parse(&args) {
                        let _ = thumbs.send(r);
                    }
                }
                Some("doga-preview" | "doga-preview-next" | "doga-preview-stop") => {
                    if let Some(c) = preview::Cmd::parse(&args) {
                        let _ = preview.send(c);
                    }
                }
                Some("doga-sheet" | "doga-sheet-free") => posters.message(&args),
                Some("doga-scan") => library::spawn_scan(mpv.clone(), data.clone(), args[1..].to_vec()),
                Some("doga-dirs") => {
                    if let Some(d) = args.get(1) {
                        library::spawn_dirs(mpv.clone(), d.clone());
                    }
                }
                // may Dōga see the phone's videos, and where its storage is; "ask" asks the user
                Some("doga-lib-query") => to_java("lib-query"),
                Some("doga-lib-ask") => to_java("lib-ask"),
                // a flicked list reached its end
                Some("doga-scroll-end") => to_java("scroll-end"),
                // updates: Android does the network and the installer (Updater.kt)
                Some("doga-update-check") => to_java("update-check"),
                Some("doga-update-install") => to_java("update-install"),
                // subtitle files other apps saved: is file access allowed, open the page to allow it
                Some("doga-files-query") => to_java("files-query"),
                Some("doga-files-access") => to_java("files-access"),
                // playing or not, and the title: audio focus, headphones, media buttons (Media.kt)
                Some("doga-playing") => to_java(&format!(
                    "playing {} {}",
                    args.get(1).map(String::as_str).unwrap_or("no"),
                    args.get(2).map(String::as_str).unwrap_or("")
                )),
                Some("doga-bye") => to_java("bye"),
                // Back with nothing left to close: Android's own back (the app goes to the background)
                Some("doga-leave") => to_java("back"),
                _ => {}
            },
            _ => {}
        }
    }
    // the UI script says goodbye once settings and recents are written (see the Windows host)
    let t0 = std::time::Instant::now();
    while t0.elapsed().as_millis() < 2000 {
        match mpv.wait(0.05) {
            Ev::ClientMessage(args) => match args.first().map(String::as_str) {
                Some("doga-bye") => break,
                // that write may be the one that fails
                Some("doga-problem") => trouble::message(&mpv, &args, |_| false),
                _ => {}
            },
            Ev::Error(part, text) => trouble::from_engine(&part, &text),
            _ => {}
        }
    }
    problems::finish();
    to_java("quit");
    if let Some(app) = APP.get() {
        app.to_java.lock().unwrap().take();
    }
}

fn configure(m: &Mpv, ui: &Path, data: &Path, scale: f32, has_file: bool, system: Lang) {
    let p = |x: &Path| x.to_string_lossy().into_owned();
    let settings = read_settings(data);
    m.opt("config", "no");
    m.opt("load-scripts", "no");
    m.opt("osc", "no");
    m.opt("ytdl", "no");
    m.opt("terminal", "no");

    // the Surface arrives later: the window appears once it does (see `attach`)
    m.opt("force-window", "no");
    m.opt("idle", "yes");
    m.opt("keep-open", "yes");
    // (paused too: the app pauses whenever it leaves the screen, and a video opened after that still plays)
    m.opt("reset-on-next-file", host::PER_FILE);
    m.opt("background-color", "#000000");
    // a held finger is a seek or volume drag in the UI, never a window drag (that swallows the moves)
    m.opt("window-dragging", "no");

    // video: GPU renderer on OpenGL ES, MediaCodec decoding; the picture is not altered.
    // It starts on "null" and becomes gpu-next once there is a Surface to draw on (attach):
    // a video that arrives first is then kept, not dropped for having nowhere to go.
    m.opt("vo", "null");
    m.opt("gpu-context", "android");
    m.opt("opengl-es", "yes");
    let hwdec = !settings.contains("\"hwdec\":false");
    m.opt("hwdec", if hwdec { "mediacodec,mediacodec-copy" } else { "no" });
    m.opt("deband", "no");
    m.opt("target-colorspace-hint", "auto");
    m.opt("tone-mapping", "bt.2390");
    m.opt("hdr-compute-peak", "no");
    m.opt("dither-depth", "auto");
    m.opt("gpu-shader-cache", "yes");
    m.opt("gpu-shader-cache-dir", &p(&data.join("cache")));

    // audio exactly as it is: no gain, no normalising
    m.opt("ao", "audiotrack,opensles");
    m.opt("audio-set-media-role", "yes");
    m.opt("volume", "100");
    m.opt("volume-max", "150");
    m.opt("audio-normalize-downmix", "no");
    m.opt("audio-channels", "auto-safe");
    m.opt("replaygain", "no");

    m.opt("cache", "yes");
    // (a phone's storage is quick, and an app that takes less memory is kept longer in the background)
    m.opt("demuxer-max-bytes", "64MiB");
    m.opt("demuxer-max-back-bytes", "32MiB");
    m.opt("demuxer-readahead-secs", "30");

    // subtitles and on-screen text: the bundled fonts, as on Windows
    let fonts: Vec<String> = std::fs::read_dir(ui.join("fonts"))
        .map(|rd| rd.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect())
        .unwrap_or_default();
    let has_font = |prefix: &str| fonts.iter().any(|f| f.starts_with(prefix));
    let ui_font = if has_font("ChakraPetch") { "Chakra Petch" } else { "sans-serif" };
    let mono_font = if has_font("JetBrainsMono") { "JetBrains Mono" } else { "monospace" };
    let sub_font = if has_font("NotoSans") { "Noto Sans" } else { "sans-serif" };
    m.opt("sub-auto", "fuzzy");
    m.opt("sub-ass-override", "scale");
    m.opt("sub-font", sub_font);
    m.opt("sub-font-size", "30");
    m.opt("sub-border-size", "2");
    m.opt("sub-shadow-offset", "0");
    m.opt("sub-color", "#FFFFFFFF");
    m.opt("sub-border-color", "#FF000000");
    m.opt("sub-fonts-dir", &p(&ui.join("fonts")));
    m.opt("osd-fonts-dir", &p(&ui.join("fonts")));
    m.opt("osd-font", ui_font);
    m.opt("osd-bar", "no");
    m.opt("osd-level", "1");

    let resume = !settings.contains("\"resume\":false");
    m.opt("save-position-on-quit", if resume { "yes" } else { "no" });
    if !resume {
        m.opt("resume-playback", "no");
    }
    m.opt("watch-later-dir", &p(&data.join("watch_later")));
    m.opt("watch-later-options", host::KEPT_WITH_FILE);

    m.opt("input-default-bindings", "yes");
    m.opt("input-builtin-bindings", "no");
    m.opt("input-conf", &p(&ui.join("input.conf")));
    m.opt("input-vo-keyboard", "no");
    m.opt("input-doubleclick-time", "300");
    m.opt("scripts", &p(&ui.join("doga.lua")));
    m.opt(
        "script-opts",
        &format!(
            "doga-datadir={},doga-uidir={},doga-uifont={ui_font},doga-monofont={mono_font},doga-hasfile={},doga-version={},doga-portable=no,doga-platform=android,doga-scale={scale},doga-syslang={}",
            opt_quote(&p(data)),
            opt_quote(&p(ui)),
            if has_file { "yes" } else { "no" },
            version(),
            system.tag(),
        ),
    );
}
