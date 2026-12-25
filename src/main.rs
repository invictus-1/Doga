// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

// Dōga — a small native host around libmpv.
// It owns startup, the engine settings that keep picture and sound untouched,
// folder/series detection and the Open dialog. The on-screen chrome lives in ui/doga.lua.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod access;
mod explorer;
mod host;
mod ipc;
mod library;
#[cfg(test)]
mod lua_test;
mod mpv;
mod pack;
mod posters;
mod preview;
mod problem_list;
mod problems;
// not called "series": a file's name can stand in the problem log
#[path = "folder.rs"]
mod series;
mod setup;
mod splash;
mod sys;
mod thumbs;
mod title_bar;
mod trouble;
mod update;
mod win;
mod words;
#[cfg(test)]
mod words_test;

use std::path::{Path, PathBuf};
use std::sync::Arc;

use host::{json_str_field, on_file_loaded, publish_next};
pub use host::{opt_quote, read_settings};
use mpv::{Ev, Mpv};
use problem_list::Problem;
use problems::Detail;
use words::{fill, tr, Lang};

/// Debug builds only: DOGA_DEV_SCRIPT="1.5|cmd;3|cmd2" runs input.conf-style commands at
/// given seconds after start (used to drive the UI for screenshots during development).
pub struct DevScript {
    steps: Vec<(f64, String)>,
    started: std::time::Instant,
}

impl DevScript {
    pub fn from_env() -> DevScript {
        let steps = if cfg!(debug_assertions) {
            std::env::var("DOGA_DEV_SCRIPT")
                .unwrap_or_default()
                .split(';')
                .filter_map(|s| s.split_once('|'))
                .filter_map(|(t, c)| Some((t.trim().parse().ok()?, c.trim().to_string())))
                .collect()
        } else {
            Vec::new()
        };
        DevScript { steps, started: std::time::Instant::now() }
    }
    /// Event-wait timeout: block forever unless steps are pending.
    pub fn timeout(&self) -> f64 {
        if self.steps.is_empty() { -1.0 } else { 0.05 }
    }
    pub fn run(&mut self, m: &Mpv) {
        while let Some((t, _)) = self.steps.first() {
            if self.started.elapsed().as_secs_f64() < *t {
                break;
            }
            let (_, cmd) = self.steps.remove(0);
            if let Err(e) = m.command_str(&cmd) {
                eprintln!("[doga] dev command '{cmd}': {e}");
            }
        }
    }
}

/// The language Windows is shown in. Debug builds: DOGA_LANG=de stands in for it.
fn system_language() -> Lang {
    let test = if cfg!(debug_assertions) { std::env::var("DOGA_LANG").ok() } else { None };
    test.and_then(|t| Lang::from_tag(&t)).unwrap_or_else(Lang::of_windows)
}

fn main() {
    win::dpi_aware();
    // Windows' language, until the settings say otherwise (the setup and the uninstaller keep it)
    words::set(system_language());
    // (args_os: a stray unpaired surrogate in a file name must not panic the launch)
    let argv: Vec<String> = std::env::args_os().map(|a| a.to_string_lossy().into_owned()).collect();

    // doga.exe --pack <out.exe>   (build step: this exe + libmpv + ui → one installer)
    if argv.get(1).map(String::as_str) == Some("--pack") {
        let out = PathBuf::from(argv.get(2).map(String::as_str).unwrap_or("Doga-Setup.exe"));
        let exe_dir = std::env::current_exe().ok().and_then(|e| e.parent().map(Path::to_path_buf)).unwrap_or_default();
        let root = find_up(&exe_dir, 5, &["vendor/mpv/libmpv-2.dll"]).and_then(|p| p.ancestors().nth(3).map(Path::to_path_buf));
        match root.ok_or("vendor/mpv/libmpv-2.dll not found".to_string()).and_then(|r| pack::build(&out, &r)) {
            Ok(()) => {}
            Err(e) => {
                eprintln!("pack failed: {e}");
                std::process::exit(1);
            }
        }
        return;
    }
    // release tooling: doga.exe --gen-update-key   |   doga.exe --sign <file>
    if argv.get(1).map(String::as_str) == Some("--gen-update-key") {
        let exe_dir = std::env::current_exe().ok().and_then(|e| e.parent().map(Path::to_path_buf)).unwrap_or_default();
        let root = find_up(&exe_dir, 5, &["Cargo.toml"]).and_then(|p| p.parent().map(Path::to_path_buf));
        if let Err(e) = root.ok_or("project root not found".to_string()).and_then(|r| update::gen_key(&r)) {
            eprintln!("{e}");
            std::process::exit(1);
        }
        return;
    }
    if argv.get(1).map(String::as_str) == Some("--sign") {
        if let Err(e) = argv.get(2).ok_or("usage: --sign <file>".to_string()).and_then(|f| update::sign(Path::new(f))) {
            eprintln!("{e}");
            std::process::exit(1);
        }
        return;
    }
    // Everything Dōga works with is this user's own: files, settings, registrations, all where any of their
    // programs can write. An administrator's rights would let such a program reach further.
    if let Some((told, code)) = refusal(trouble::raised(), &argv) {
        if told {
            win::system_libraries_only();
            sys::info("Dōga", tr("Close this window and open Dōga normally, without Run as administrator. This also applies to setup and removal."));
        }
        std::process::exit(code);
    }
    if argv.get(1).map(String::as_str) == Some("--uninstall") {
        win::system_libraries_only();
        setup::run_uninstaller(&argv);
        return;
    }
    // An installer is this same exe with a payload appended.
    match pack::Payload::open_self() {
        Ok(Some(payload)) => {
            win::system_libraries_only();
            setup::run_installer(payload);
        }
        Ok(None) => run_player(),
        Err(()) => win::message_box("Dōga", tr("Could not read the program. Please get a fresh copy.")),
    }
}

/// Chosen "Run as administrator": whether to say so, and the exit code. A setup nobody watches (Seikatsu's
/// updates) only gets the code.
fn refusal(raised: bool, args: &[String]) -> Option<(bool, i32)> {
    let watched = !args.iter().skip(1).any(|a| a == "--no-open");
    raised.then_some((watched, i32::from(!watched)))
}

#[test]
fn run_as_administrator_is_refused() {
    let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    for a in [&["doga.exe"][..], &["doga.exe", "a.mkv"], &["doga.exe", "--uninstall"], &["Doga-Setup.exe", "--update"]] {
        assert_eq!((refusal(true, &args(a)), refusal(false, &args(a))), (Some((true, 0)), None));
    }
    let quiet = args(&["Doga-Setup.exe", "--update", "--no-open"]);
    assert_eq!((refusal(true, &quiet), refusal(false, &quiet)), (Some((false, 1)), None));
}

/// Opens the Settings page. Also what a second launch hands over in place of a file.
const SETTINGS: &str = "--settings";

fn run_player() {
    sys::leave_video_folder();
    // Debug builds with DOGA_MSG_LEVEL set also print how long each startup step took.
    let t0 = std::time::Instant::now();
    let timing = cfg!(debug_assertions) && std::env::var_os("DOGA_MSG_LEVEL").is_some();
    let step = |what: &str| {
        if timing {
            eprintln!("[doga] startup: {what} at {:.1} ms", t0.elapsed().as_secs_f64() * 1000.0);
        }
    };
    let exe = std::env::current_exe().unwrap_or_default();
    let exe_dir = exe.parent().map(Path::to_path_buf).unwrap_or_default();

    // Portable: a portable.txt beside doga.exe keeps settings, resume positions and recent
    // files in a data folder there instead of %APPDATA%, so the folder can be carried around
    // and leaves nothing behind on the PC.
    let portable = exe_dir.join("portable.txt").is_file();
    let data = if portable {
        exe_dir.join("data")
    } else {
        std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| exe_dir.clone()).join("Doga")
    };
    words::set(words::chosen(&read_settings(&data), system_language()));
    // Files from the command line / "Open with" / a drop onto the exe.
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| {
            let p = PathBuf::from(&a);
            if p.exists() { std::path::absolute(&p).unwrap_or(p).to_string_lossy().into_owned() } else { a.to_string_lossy().into_owned() }
        })
        .collect();

    // `doga.exe --settings` (Seikatsu's link) opens the Settings page, here or in the open window.
    let settings_page = args.first().map(String::as_str) == Some(SETTINGS);

    // One window: if Dōga is already open, hand it the files (or bring it forward) and leave.
    // (Debug UI test runs opt out so they never touch a Dōga you have open.)
    let dev_run = cfg!(debug_assertions) && std::env::var_os("DOGA_DEV_SCRIPT").is_some();
    let first = dev_run || match ipc::launch(&args) {
        ipc::Launch::First => true,
        ipc::Launch::Handed => return,
        ipc::Launch::Alone => false,
    };
    // The first Dōga keeps the problem log. (Of the test runs only one with a folder of its own.)
    if first && (!dev_run || portable) {
        trouble::start(&data);
    }
    let _ = std::fs::create_dir_all(data.join("watch_later")).inspect_err(|e| trouble::note(Problem::Save, e));

    let Some(dll) = find_up(&exe_dir, LEVELS, &["libmpv-2.dll", "vendor/mpv/libmpv-2.dll"]) else {
        trouble::note(Problem::Missing, Detail::None);
        return cannot_start(tr("libmpv-2.dll was not found.\n\nPut it next to doga.exe (or in vendor\\mpv\\ while developing)."));
    };
    let Some(ui) = find_up(&exe_dir, LEVELS, &["ui/doga.lua"]).and_then(|p| p.parent().map(Path::to_path_buf)) else {
        trouble::note(Problem::Missing, Detail::None);
        return cannot_start(tr("The ui folder (ui\\doga.lua) was not found next to doga.exe."));
    };

    // Listen for further launches before the engine loads, so a second file opened while this
    // one is still starting is handed over instead of timing out and opening a second window.
    // (Test runs only get the drop handling.)
    let (tx, rx) = std::sync::mpsc::channel();
    if dev_run {
        let _ = ipc::serve_drops_only(tx);
    } else {
        ipc::serve(tx);
    }

    step("single-instance check done");
    let mpv = match Mpv::load(&dll) {
        Ok(m) => m,
        Err(e) => {
            trouble::note(Problem::Engine, &std::io::Error::last_os_error());
            return cannot_start(&fill("Could not start the playback engine:\n{why}", &[("why", &e)]));
        }
    };
    step("engine library loaded");
    configure(&mpv, &ui, &data, portable, settings_page, explorer::state(&exe_dir, portable));
    step("options set");
    mpv.tell_errors();
    if let Err(e) = mpv.initialize() {
        trouble::note(Problem::Engine, Detail::None);
        return cannot_start(&fill("Could not start the playback engine:\n{why}", &[("why", &e)]));
    }
    step("engine initialized");
    let mpv = Arc::new(mpv);
    let thumbs = thumbs::spawn(mpv.clone(), dll.clone());
    let posters = posters::Posters::spawn(mpv.clone(), dll.clone());
    let preview = preview::spawn(mpv.clone(), dll.clone());

    for (i, f) in args.iter().enumerate().filter(|_| !settings_page) {
        let _ = mpv.command(&["loadfile", f, if i == 0 { "replace" } else { "append" }]);
    }
    // quiet daily update check (debug test runs only with DOGA_UPDATE_TEST set)
    if !cfg!(debug_assertions) || std::env::var_os("DOGA_UPDATE_TEST").is_some() {
        update::spawn_daily_check(mpv.clone(), data.clone());
    }
    let opened: Opened = Default::default();
    {
        let m = mpv.clone();
        let had_args = !args.is_empty() && !settings_page;
        if had_args {
            *opened.lock().unwrap() = Some(std::time::Instant::now());
        }
        let opened = opened.clone();
        std::thread::spawn(move || ipc_loop(m, rx, opened));
    }

    step("event loop running");
    let mut dev = DevScript::from_env();
    loop {
        let ev = mpv.wait(dev.timeout());
        dev.run(&mpv);
        match ev {
            Ev::Shutdown => break,
            Ev::FileLoaded => fill_when_all_are_here(&mpv, &data, &opened),
            Ev::Error(part, text) => trouble::from_engine(&part, &text),
            Ev::ClientMessage(args) => match args.first().map(String::as_str) {
                Some("doga-access" | "doga-access-at") => access::told(&args),
                Some("doga-open") => open_dialog(&mpv, &data),
                Some("doga-scan") => library::spawn_scan(mpv.clone(), data.clone(), args[1..].to_vec()),
                Some("doga-lib-add") => add_folder_dialog(&mpv),
                Some("doga-update-install") => update::spawn_install(mpv.clone()),
                Some("doga-update-check") => update::spawn_check_now(mpv.clone(), data.clone()),
                Some("doga-network-ask") if args.len() == 3 && args[1].parse::<u64>().is_ok() && matches!(args[2].as_str(), "web" | "share") => {
                    let web = args[2] == "web";
                    let (m, id) = (mpv.clone(), args[1].clone());
                    std::thread::spawn(move || {
                        let owner = m.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0);
                        let answer = if sys::ask_playlist(owner, web, &id) { "yes" } else { "no" };
                        let _ = m.command(&["script-message-to", "doga", "doga-network-answer", &id, answer]);
                    });
                }
                Some("doga-network-cancel") if args.len() == 2 => sys::cancel_playlist_question(&args[1]),
                Some("doga-problem" | "doga-problems") => trouble::message(&mpv, &args, |report| mpv.command(&["set", "clipboard/text", report]).is_ok()),
                Some("doga-explorer") if args.len() == 2 && matches!(args[1].as_str(), "on" | "off") => {
                    let (m, dir, want) = (mpv.clone(), exe_dir.clone(), args[1] == "on");
                    std::thread::spawn(move || {
                        if !want {
                            explorer::switch_off();
                        } else if explorer::state(&dir, portable) != "none" {
                            explorer::switch_on(&dir);
                        }
                        let _ = m.command(&["script-message-to", "doga", "doga-explorer", explorer::state(&dir, portable)]);
                    });
                }
                Some("doga-lang") => words::set(args.get(1).and_then(|t| Lang::from_tag(t)).unwrap_or(Lang::En)),
                Some("doga-open-data") => open_outside(&data.to_string_lossy()),
                Some("doga-copy-frame") => copy_frame(&mpv),
                Some("doga-saved") => ipc::saved(args.get(1).and_then(|n| n.parse().ok()).unwrap_or(0)),
                Some("doga-title-bar") => title_bar::set(args.get(1).map_or("", String::as_str)),
                // off the event loop: the folder may be on a drive that has to wake up first
                Some("doga-next") => {
                    if let Some(p) = args.get(1).cloned() {
                        let m = mpv.clone();
                        std::thread::spawn(move || publish_next(&m, &p));
                    }
                }
                Some("doga-open-shots") => {
                    if let Some(dir) = screenshot_dir() {
                        let _ = std::fs::create_dir_all(&dir);
                        open_outside(&dir.to_string_lossy());
                    }
                }
                // only Dōga's own pages, never an arbitrary URL from a message
                Some("doga-open-url") if args.get(1).is_some_and(|u| host::own_page(u)) => {
                    open_outside(&args[1])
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
                _ => {}
            },
            _ => {}
        }
    }
    // mpv is closing. The core keeps serving its clients until they have all left, so give the
    // UI script a moment to finish writing settings and recents: it says "doga-bye" when done.
    // (Returning straight away ended the process in the middle of those writes.)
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
    if !dev_run {
        ipc::finish();
    }
}

/// Dōga ends before it has a window.
fn cannot_start(why: &str) {
    problems::finish();
    win::message_box("Dōga", why);
}

/// A folder in Explorer, or a page in the browser.
fn open_outside(target: &str) {
    if !sys::shell_open(target) {
        trouble::note(Problem::Shell, Detail::None);
    }
}

fn waiting_for_window(elapsed: std::time::Duration) -> bool {
    elapsed < std::time::Duration::from_secs(30)
}

#[test]
fn wait_for_a_slow_player() {
    use std::time::Duration;
    assert!(waiting_for_window(Duration::from_millis(29_999)));
    assert!(!waiting_for_window(Duration::from_secs(30)));
}

/// When a launch last opened files, this one (the first of an Explorer multi-select) or another.
type Opened = Arc<std::sync::Mutex<Option<std::time::Instant>>>;

/// Fills the playlist with the video's series. Several files opened together arrive one after the other,
/// so right after an opening it waits until no more come: they are the list then.
fn fill_when_all_are_here(m: &Arc<Mpv>, data: &Path, opened: &Opened) {
    let left = |o: &Opened| {
        let t = (*o.lock().unwrap())?;
        std::time::Duration::from_millis(ipc::TOGETHER_MS as u64).checked_sub(t.elapsed()).filter(|d| !d.is_zero())
    };
    if left(opened).is_none() {
        return on_file_loaded(m, data);
    }
    let (m, data, opened) = (m.clone(), data.to_path_buf(), opened.clone());
    std::thread::spawn(move || {
        while let Some(d) = left(&opened) {
            std::thread::sleep(d);
        }
        on_file_loaded(&m, &data);
    });
}

/// Files from other launches, and drops on the player window.
fn ipc_loop(m: Arc<Mpv>, rx: std::sync::mpsc::Receiver<ipc::Event>, opened: Opened) {
    // take over drops once the player window exists
    let t0 = std::time::Instant::now();
    let hwnd = loop {
        if let Some(h) = m.get_prop("window-id").and_then(|s| s.parse::<isize>().ok()).filter(|h| *h != 0) {
            break h;
        }
        if !waiting_for_window(t0.elapsed()) {
            break 0;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    ipc::take_drops(hwnd, m.clone());
    let mut last = String::new();
    let mut remember = || {
        if let Some(saved) = sys::window_state(hwnd) {
            if saved != last && m.get_prop("fullscreen").as_deref() == Some("no")
                && m.command(&["script-message-to", "doga", "doga-window", &saved]).is_ok() {
                last = saved;
            }
        }
    };
    remember();

    // Selecting several files and pressing Enter with Dōga closed starts one launch per file:
    // this one has the first, the rest arrive here a moment later and must queue behind it.
    for ev in rx {
        match ev {
            // too late for this window: ipc::finish opens Dōga again for it
            ipc::Event::Open(_) if ipc::closing() => {}
            ipc::Event::WindowChanged => {
                ipc::window_sampled();
                remember();
            }
            ipc::Event::Open(files) if files.first().map(String::as_str) == Some(SETTINGS) => {
                let _ = m.command(&["script-message-to", "doga", "doga-settings"]);
                if hwnd != 0 {
                    ipc::raise(hwnd);
                }
            }
            ipc::Event::Open(files) => {
                // several files opened together from Explorer arrive as separate launches
                // a moment apart: queue them instead of each replacing the last
                let together = opened.lock().unwrap().is_some_and(|t| t.elapsed().as_millis() < ipc::TOGETHER_MS as u128);
                for (i, f) in files.iter().enumerate() {
                    let mode = if i == 0 && !together { "replace" } else { "append" };
                    let _ = m.command(&["loadfile", f, mode]);
                }
                if !files.is_empty() {
                    *opened.lock().unwrap() = Some(std::time::Instant::now());
                }
                if hwnd != 0 {
                    ipc::raise(hwnd);
                }
            }
            ipc::Event::Drop(x, y, files) => {
                // one argument for all of them: Lua can't take thousands
                let _ = m.command(&["script-message-to", "doga", "doga-drop", &x.to_string(), &y.to_string(), &files.join("\n")]);
            }
        }
    }
}

/// How many folders the player looks in for its engine and its interface: its own. While developing also
/// the four above, so that `target\debug\doga.exe` finds the project's `ui` and `vendor`.
const LEVELS: usize = if cfg!(debug_assertions) { 5 } else { 1 };

/// Look for any of `rels` in `levels` folders, from `start` upwards.
fn find_up(start: &Path, levels: usize, rels: &[&str]) -> Option<PathBuf> {
    start.ancestors().take(levels).flat_map(|d| rels.iter().map(move |r| d.join(r))).find(|p| p.is_file())
}

#[test]
fn a_finished_doga_only_looks_beside_itself() {
    let dir = lua_test::Scratch::new("levels");
    let own = dir.0.join("Doga");
    std::fs::create_dir(&own).unwrap();
    std::fs::write(dir.0.join("libmpv-2.dll"), "somebody's").unwrap();
    assert_eq!(find_up(&own, 5, &["libmpv-2.dll"]), Some(dir.0.join("libmpv-2.dll")));
    assert_eq!(find_up(&own, 1, &["libmpv-2.dll"]), None);
    assert_eq!(LEVELS == 1, !cfg!(debug_assertions));
    std::fs::write(own.join("libmpv-2.dll"), "Dōga's").unwrap();
    assert_eq!(find_up(&own, 1, &["libmpv-2.dll"]), Some(own.join("libmpv-2.dll")));
}

fn saved_placement(settings: &str) -> String {
    json_str_field(settings, "placement").unwrap_or_default().replace("\\\\", "\\")
}

fn configure(m: &Mpv, ui: &Path, data: &Path, portable: bool, settings_page: bool, explorer: &str) {
    let p = |x: &Path| x.to_string_lossy().replace('\\', "/");
    // which of the bundled fonts are there (one look at the folder)
    let fonts: Vec<String> = std::fs::read_dir(ui.join("fonts"))
        .map(|rd| rd.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect())
        .unwrap_or_default();
    let has_font = |prefix: &str| fonts.iter().any(|f| f.starts_with(prefix));
    let ui_font = if has_font("ChakraPetch") { "Chakra Petch" } else { "Segoe UI" };
    let mono_font = if has_font("JetBrainsMono") { "JetBrains Mono" } else { "Consolas" };
    let sub_font = if has_font("NotoSans") { "Noto Sans" } else { "Segoe UI Semibold" };

    // Isolation: ignore any mpv.conf / scripts on this machine. Dōga's behaviour is defined here.
    m.opt("config", "no");
    m.opt("load-scripts", "no");
    m.opt("osc", "no");
    m.opt("ytdl", "no");
    // A "video" or subtitle file can really be a list of other files, on any computer. The script
    // allows this again for the kinds where it's wanted (doga.lua, st.open_as).
    m.opt("access-references", "no");
    for o in ["load-stats-overlay", "load-console", "load-auto-profiles", "load-select", "load-positioning", "load-commands", "load-context-menu"] {
        m.opt(o, "no");
    }
    if cfg!(debug_assertions) {
        m.opt("terminal", "yes");
        // DOGA_MSG_LEVEL=all=v shows the engine's own timings (shader compiles, cache hits)
        match std::env::var("DOGA_MSG_LEVEL") {
            Ok(level) => {
                m.opt("msg-level", &level);
                m.opt("msg-time", "yes");
            }
            Err(_) => m.opt("msg-level", "all=info"),
        }
    }

    // Window: fit the video to the screen, never upscale the window past 100%.
    m.opt("force-window", "yes");
    m.opt("idle", "yes");
    m.opt("keep-open", "yes");
    m.opt("reset-on-next-file", host::PER_FILE);
    m.opt("autofit-larger", "90%x90%");
    // The window opens where it was closed, at the size it had, and keeps that whatever video comes.
    // The engine is told before the window exists: one moved afterwards jumps, and its first video
    // would put it back in the middle. The very first time it fits itself to the video there.
    let settings = read_settings(data);
    let place = sys::opening(&saved_placement(&settings));
    let maximized = match &place {
        Some((i, geometry, maximized)) => {
            m.opt("screen", &i.to_string());
            m.opt("geometry", geometry);
            m.opt("auto-window-resize", "no");
            *maximized
        }
        None => {
            m.opt("geometry", "50%:50%");
            settings.contains("\"maximized\":true")
        }
    };
    if maximized {
        m.opt("window-maximized", "yes");
    }
    // Open on the monitor it was last on. mpv on Windows numbers screens in EnumDisplayMonitors
    // order, so find the saved device's number in that same list. `fs-screen` stays at its
    // default: fullscreen then covers whichever monitor the window is on, also after a drag.
    if let Some(d) = json_str_field(&settings, "display").filter(|_| place.is_none()).map(|v| v.replace("\\\\", "\\")) {
        if let Some(i) = sys::monitors().iter().position(|n| n.eq_ignore_ascii_case(&d)) {
            m.opt("screen", &i.to_string());
        }
    }
    // Screenshots: the exact frame as PNG, into Pictures\Dōga.
    if let Some(dir) = screenshot_dir() {
        m.opt("screenshot-directory", &p(&dir));
    }
    m.opt("screenshot-format", "png");
    m.opt("screenshot-template", "%{filename/no-ext} %wH.%wM.%wS.%wT%#02n");
    m.opt("screenshot-tag-colorspace", "yes");
    // Settings that must be in place before the first file loads.
    let resume = !settings.contains("\"resume\":false");
    let hwdec = !settings.contains("\"hwdec\":false");
    if !resume {
        m.opt("resume-playback", "no");
    }
    // Preferred languages (set from the right-click menu), applied before the first file loads.
    for (key, opt) in [("alang", "alang"), ("slang", "slang")] {
        if let Some(v) = json_str_field(&settings, key).map(|v| v.replace(' ', "")).filter(|v| v.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == ',')) {
            if !v.is_empty() {
                m.opt(opt, &v);
            }
        }
    }
    m.opt("cursor-autohide", "1500");
    // The chrome owns left-drag (seek bar, volume, playlist rows); the title bar moves the window.
    m.opt("window-dragging", "no");
    // Drops are handled by the host (src/ipc.rs) so the UI knows where they landed.
    m.opt("drag-and-drop", "no");
    m.opt("title", "${?media-title:${media-title} — }Dōga");
    m.opt("background-color", "#000000");

    // Picture: honour the file's tags, no enhancements. Scaling is the only pixel change.
    m.opt("vo", "gpu-next");
    m.opt("gpu-api", "d3d11");
    m.opt("hwdec", if hwdec { "auto-safe" } else { "no" });
    m.opt("scale", "ewa_lanczossharp");
    m.opt("cscale", "ewa_lanczossharp");
    m.opt("dscale", "mitchell");
    m.opt("deband", "no");
    m.opt("icc-profile-auto", "no");
    m.opt("target-colorspace-hint", "auto");
    m.opt("tone-mapping", "bt.2390");
    m.opt("hdr-compute-peak", "no");
    m.opt("dither-depth", "auto");

    // Sound: unity gain, no normalisation, real channel layout.
    m.opt("volume", "100");
    m.opt("volume-max", "150");
    m.opt("audio-normalize-downmix", "no");
    m.opt("audio-channels", "auto-safe");
    m.opt("replaygain", "no");

    // Speed: big caches both ways so scrubbing back never touches the disk. Each is at most a
    // 32nd of the PC's memory: 512 MB from 16 GB up, 128 MB on a 4 GB laptop.
    let cache = format!("{}MiB", (sys::memory_mb() / 32).clamp(64, 512));
    m.opt("cache", "yes");
    m.opt("demuxer-max-bytes", &cache);
    m.opt("demuxer-max-back-bytes", &cache);
    m.opt("demuxer-readahead-secs", "30");

    // Subtitles: styled subs as authored; plain-text subs in the Dōga default.
    // "scale" (mpv's default) keeps ASS styling and lets sub-pos lift dialogue above the
    // controls; \pos-placed signs never move.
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

    // Resume where you stopped, with the tracks you picked.
    m.opt("save-position-on-quit", if resume { "yes" } else { "no" });
    m.opt("watch-later-dir", &p(&data.join("watch_later")));
    // Compiled shaders are kept between launches. Without a folder the engine recompiles them on
    // every start (about a third of a second before the first frame). It stores compiled code
    // only, so the picture is the same with or without it.
    m.opt("gpu-shader-cache", "yes");
    m.opt("gpu-shader-cache-dir", &p(&data.join("cache")));
    m.opt("watch-later-options", host::KEPT_WITH_FILE);

    // Keys and chrome.
    m.opt("input-default-bindings", "yes");
    m.opt("input-builtin-bindings", "no");
    m.opt("input-conf", &p(&ui.join("input.conf")));
    m.opt("input-vo-keyboard", "yes");
    // Media keys and the Windows media overlay (play/pause/next from keyboards & headphones)
    m.opt("input-media-keys", "yes");
    m.opt("media-controls", "yes");
    m.opt("scripts", &p(&ui.join("doga.lua")));
    let has_file = std::env::args_os().len() > 1 && !settings_page;
    m.opt(
        "script-opts",
        &format!(
            "doga-datadir={},doga-uidir={},doga-uifont={ui_font},doga-monofont={mono_font},doga-hasfile={},doga-version={},doga-portable={},doga-settings={},doga-explorer={},doga-ended={},doga-syslang={}",
            opt_quote(&p(data)),
            opt_quote(&p(ui)),
            if has_file { "yes" } else { "no" },
            update::VERSION,
            if portable { "yes" } else { "no" },
            if settings_page { "yes" } else { "no" },
            explorer,
            if trouble::ended_badly() { "yes" } else { "no" },
            system_language().tag()
        ),
    );
}

/// Ctrl+C: the frame on screen (the picture only: no subtitles, no controls) onto the clipboard.
fn copy_frame(m: &Mpv) {
    let owner: isize = m.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0);
    let size = m.screenshot_exact().filter(|f| sys::clipboard_set_image(owner, f.w, f.h, &f.data)).map(|f| (f.w, f.h));
    let (state, w, h) = match size {
        Some((w, h)) => ("ok", w, h),
        None => {
            // a file with sound only has no frame: nothing went wrong
            if m.get_prop("video-params/w").is_some() {
                trouble::note(Problem::Shot, Detail::None);
            }
            ("fail", 0, 0)
        }
    };
    let _ = m.command(&["script-message-to", "doga", "doga-copied", state, &w.to_string(), &h.to_string()]);
}

fn screenshot_dir() -> Option<PathBuf> {
    sys::pictures_dir().map(|p| p.join("Dōga"))
}

/// Library and Directories › Add: an Explorer window to pick folders in, one or several.
fn add_folder_dialog(m: &Mpv) {
    let owner: isize = m.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0);
    sys::com_init(); // the dialog needs it
    let dirs: Vec<String> = sys::pick_folders(owner, tr("Choose folders with videos"), Some(tr("Add||a folder")), true)
        .iter()
        .map(|d| d.to_string_lossy().into_owned())
        .collect();
    if !dirs.is_empty() {
        let mut args = vec!["script-message-to", "doga", "doga-lib-picked"];
        args.extend(dirs.iter().map(String::as_str));
        let _ = m.command(&args);
    }
}

/// Settings › "Recent files". Switched off, Windows' own list doesn't get the names either.
fn lists_recents(settings: &str) -> bool {
    !settings.contains("\"recents\":false")
}

#[test]
fn windows_list_follows_the_setting() {
    assert!(lists_recents("") && lists_recents(r#"{"recents":true,"cw_backup":false}"#));
    assert!(!lists_recents(r#"{"volume":100,"recents":false}"#));
}

fn open_dialog(m: &Mpv, data: &Path) {
    let owner: isize = m.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0);
    let dir = m.get_prop("path").and_then(|p| Path::new(&p).parent().map(Path::to_path_buf)).filter(|d| d.is_dir());
    let files = win::open_files(owner, dir.as_deref(), lists_recents(&read_settings(data)));
    for (i, f) in files.iter().enumerate() {
        let _ = m.command(&["loadfile", &f.to_string_lossy(), if i == 0 { "replace" } else { "append" }]);
    }
}
