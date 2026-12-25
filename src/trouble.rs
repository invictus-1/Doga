// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! The problem log's place in Dōga: where it is, what may be noted, and what the Problems page gets.
//! Shared by the Windows app and the Android app.
//!
//! The window (`ui/doga.lua`) and the engine speak in text, and that text can hold a video's name. So
//! what they say is only compared with fixed words here, and never goes any further.

use std::panic::Location;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Mutex, PoisonError};

use crate::host::json_str;
use crate::mpv::Mpv;
use crate::problem_list::Problem;
use crate::problems::{self, Detail};
use crate::words::tr;

/// The last run ended without closing, and nobody was told yet.
static ENDED: AtomicBool = AtomicBool::new(false);
static KEPT: AtomicBool = AtomicBool::new(false);

/// Call as early as possible, in the one Dōga that keeps running: only one program may write to the
/// list. Never in the setup or the uninstaller. As administrator there is no list: someone else could
/// lead it to a folder only administrators may write to.
pub fn start(data: &Path) {
    #[cfg(windows)]
    if raised() {
        return;
    }
    if !KEPT.swap(true, SeqCst) {
        ENDED.store(problems::start(&data.join("Problems")), SeqCst);
    }
}

/// Whether the last run ended without closing. Says yes once.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn ended_badly() -> bool {
    ENDED.swap(false, SeqCst)
}

/// For how many days the same problem isn't noted again: a line for every time would tell when Dōga
/// was used. A day more than it says, for the time zones.
fn quiet_days(problem: Problem) -> i64 {
    use Problem::*;
    match problem {
        // Only when someone does something.
        Open | Format | Disk | Refused | SetupStart | Shot | Shell => 2,
        _ => 7,
    }
}

/// Notes a problem, unless the list has the same one from the last days. The list itself remembers,
/// also after a restart, and an emptied one notes it again.
#[track_caller]
pub fn note(problem: Problem, detail: impl Into<Detail>) {
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(PoisonError::into_inner);
    let (detail, at) = (detail.into(), Location::caller());
    let spot = format!("{} {}", at.file().rsplit(['/', '\\']).next().unwrap_or_default(), at.line());
    let number = match detail {
        Detail::None => String::new(),
        Detail::System(n) => format!("{} {n}", if cfg!(windows) { "Windows error" } else { "system error" }),
        Detail::Http(n) => format!("web answer {n}"),
        Detail::Files(n) => format!("files: {n}"),
        Detail::Page(l, c) => format!("page {l}:{c}"),
    };
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    let today = (now / 86400) as i64;
    let recent = |when: &str| day(when).is_some_and(|d| (today - d).abs() < quiet_days(problem));
    if !problems::list().iter().any(|p| p.code == problem as u16 && p.detail == number && p.spot == spot && p.version == env!("CARGO_PKG_VERSION") && recent(&p.when)) {
        problems::note(problem, detail);
    }
}

/// "2026-12-13 …" as days since 1970.
fn day(when: &str) -> Option<i64> {
    let mut parts = when.get(..10)?.split('-').map(|n| n.parse::<i64>().ok());
    let (y, m, d) = (parts.next()??, parts.next()??, parts.next()??);
    // Years that start in March, so that the leap day comes last.
    let (y, m) = if m > 2 { (y, m - 3) } else { (y - 1, m + 9) };
    Some(365 * y + y / 4 - y / 100 + y / 400 + (153 * m + 2) / 5 + d - 1 - 719468)
}

/// What an answer of GitHub's other than "here it is" means.
pub fn answered(status: u16) -> Problem {
    match status {
        403 | 429 => Problem::Limit,
        500..=599 => Problem::Web,
        _ => Problem::Strange,
    }
}

// ---- from the window and the engine --------------------------------------------------

/// `doga-problem <word> [web answer]` from the window's script or the phone's updater: one of these
/// words, or nothing is noted.
fn from_window(word: &str, number: Option<u16>) {
    match word {
        "open" => note(Problem::Open, Detail::None),
        "format" => note(Problem::Format, Detail::None),
        "save" => note(Problem::Save, Detail::None),
        "load" => note(Problem::Load, Detail::None),
        "shot" => note(Problem::Shot, Detail::None),
        "update-reach" => note(Problem::Reach, Detail::None),
        "update-answer" => note(number.map_or(Problem::Strange, answered), number.map_or(Detail::None, Detail::Http)),
        "update-disk" => note(Problem::Disk, Detail::None),
        "update-refused" => note(Problem::Refused, Detail::None),
        "update-install" => note(Problem::SetupStart, Detail::None),
        _ => {}
    }
}

/// An error the engine wrote: which part of it, and its text. The only thing taken out of the text is
/// the line of Dōga's own script where that stopped.
pub fn from_engine(part: &str, text: &str) {
    if text.starts_with("Could not open/initialize audio device") {
        note(Problem::Sound, Detail::None);
    } else if text.starts_with("Error opening/initializing the selected video_out") {
        note(Problem::Picture, Detail::None);
    } else if part.starts_with("vo/") && text.to_ascii_lowercase().contains("device lost") {
        note(Problem::Picture, Detail::None);
    } else if let Some((script, line)) = stopped(part, text) {
        // two lines, so that an entry tells the two files apart
        match script {
            "kit" => note(Problem::Page, line),
            _ => note(Problem::Page, line),
        }
    }
}

/// "Lua error: C:/…/ui/doga.lua:120: …" as "doga" and line 120.
fn stopped(part: &str, text: &str) -> Option<(&'static str, Detail)> {
    let place = text.strip_prefix("Lua error: ").filter(|_| part == "doga")?.split(": ").next()?;
    let (file, line) = place.trim_end().trim_end_matches(':').rsplit_once(':').unwrap_or_default();
    let line = line.parse().map_or(Detail::None, |n| Detail::Page(n, 0));
    Some(if file.ends_with("kit.lua") {
        ("kit", line)
    } else if file.ends_with("doga.lua") {
        ("doga", line)
    } else {
        ("doga", Detail::None)
    })
}

// ---- the Problems page ---------------------------------------------------------------

/// `doga-problem …` (above), and `doga-problems [clear|on|off|copy]`, which is answered with the page.
pub fn message(m: &Mpv, args: &[String], copy: impl FnOnce(&str) -> bool) {
    let word = args.get(1).map_or("", String::as_str);
    if args[0] == "doga-problem" {
        return from_window(word, args.get(2).and_then(|n| n.parse().ok()));
    }
    let ok = match word {
        "clear" => problems::clear(),
        "on" => problems::set_on(true),
        "off" => problems::set_on(false),
        "copy" => copy(&problems::report()),
        _ => true,
    };
    let _ = m.command(&["script-message-to", "doga", "doga-problems", &page(word, ok)]);
}

/// Everything the page shows, as JSON. The code under each entry and the report stay English: whoever
/// helps has to be able to read them.
fn page(did: &str, ok: bool) -> String {
    // The list first: it reads the file again if that failed before, and so decides what is on.
    let list: Vec<String> = problems::list()
        .iter()
        .map(|p| {
            let mut code = format!("code {}", p.code);
            for more in [&p.detail, &p.spot] {
                if !more.is_empty() {
                    code += ", ";
                    code += more;
                }
            }
            if p.times > 1 {
                code += &format!(", {} times", p.times);
            }
            let f = |k: &str, v: &str| format!("\"{k}\":{}", json_str(v));
            format!("{{{},{},{},{},{},{}}}", f("when", &p.when), f("version", &p.version), f("place", tr(p.place)), f("what", tr(p.what)), f("fix", tr(p.fix)), f("code", &code))
        })
        .collect();
    format!(
        "{{\"did\":{},\"ok\":{ok},\"kept\":{},\"on\":{},\"report\":{},\"list\":[{}]}}",
        json_str(did),
        KEPT.load(SeqCst),
        problems::is_on(),
        json_str(&problems::report()),
        list.join(",")
    )
}

// ---- Windows -------------------------------------------------------------------------

/// Runs `start`, which starts a program or loads a library. If that file is damaged, Windows would show
/// a box of its own and hold Dōga up until someone closes it. This way it just fails.
#[cfg(windows)]
pub fn quietly<T>(start: impl FnOnce() -> T) -> T {
    #[link(name = "kernel32")]
    extern "system" {
        fn SetThreadErrorMode(mode: u32, before: *mut u32) -> i32;
        fn GetLastError() -> u32;
        fn SetLastError(n: u32);
    }
    const FAIL_CRITICAL_ERRORS: u32 = 0x0001;
    const NO_OPEN_FILE_ERROR_BOX: u32 = 0x8000;
    let mut before = 0;
    let set = unsafe { SetThreadErrorMode(FAIL_CRITICAL_ERRORS | NO_OPEN_FILE_ERROR_BOX, &mut before) } != 0;
    let result = start();
    if set {
        unsafe {
            let why = GetLastError(); // the caller may want to know
            SetThreadErrorMode(before, std::ptr::null_mut());
            SetLastError(why);
        }
    }
    result
}

/// Whether someone chose "Run as administrator". Not where Windows gives every program those rights.
#[cfg(windows)]
pub fn raised() -> bool {
    use std::ffi::c_void;
    #[link(name = "advapi32")]
    extern "system" {
        fn OpenProcessToken(process: *mut c_void, access: u32, token: *mut *mut c_void) -> i32;
        fn GetTokenInformation(token: *mut c_void, what: i32, into: *mut c_void, room: u32, size: *mut u32) -> i32;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcess() -> *mut c_void;
        fn CloseHandle(h: *mut c_void) -> i32;
    }
    const TOKEN_QUERY: u32 = 8;
    const TOKEN_ELEVATION_TYPE: i32 = 18;
    const FULL: i32 = 2;
    let (mut token, mut kind, mut size) = (std::ptr::null_mut(), 0i32, 0);
    unsafe {
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return true;
        }
        let asked = GetTokenInformation(token, TOKEN_ELEVATION_TYPE, (&raw mut kind).cast(), 4, &mut size);
        CloseHandle(token);
        asked == 0 || kind == FULL
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn days_are_counted_right() {
        assert_eq!(day("1970-01-01 00:00"), Some(0));
        assert_eq!(day("2024-02-29 12:00"), Some(19782));
        assert_eq!(day("2026-12-13 06:14"), Some(20800));
        assert_eq!(day("nothing"), None);
    }

    /// The log takes its version from each app's own Cargo.toml.
    #[test]
    fn both_apps_have_the_same_version() {
        let version = |s: &str| s.lines().find(|l| l.starts_with("version = ")).unwrap().to_string();
        assert_eq!(version(include_str!("../Cargo.toml")), version(include_str!("../android/core/Cargo.toml")));
    }

    #[test]
    fn an_error_of_the_window_gives_its_line_only() {
        let at = |t: &str| stopped("doga", t);
        assert_eq!(at("Lua error: C:/Users/Someone/ui/doga.lua:120: attempt to index nil\n"), Some(("doga", Detail::Page(120, 0))));
        assert_eq!(at("Lua error: /data/ui/kit.lua:7: bad argument 'My video.mkv:99: x'"), Some(("kit", Detail::Page(7, 0))));
        assert_eq!(at("Lua error: not enough memory"), Some(("doga", Detail::None)));
        assert_eq!(at("Lua error: My video.mkv:2019: x"), Some(("doga", Detail::None)));
        assert_eq!(at("could not play My video.mkv"), None);
        assert_eq!(stopped("ffmpeg", "Lua error: ui/doga.lua:120: x"), None);
    }

    #[cfg(windows)]
    #[test]
    fn a_damaged_program_only_fails_to_start() {
        let dir = std::env::temp_dir();
        let (exe, dll) = (dir.join(format!("doga-damaged-{}.exe", std::process::id())), dir.join(format!("doga-damaged-{}.dll", std::process::id())));
        for f in [&exe, &dll] {
            std::fs::write(f, b"MZ, and then nothing that could run").unwrap();
        }
        let started = quietly(|| std::process::Command::new(&exe).spawn().map(drop));
        let loaded = crate::win::load_library(&dll);
        let why = std::io::Error::last_os_error().raw_os_error();
        for f in [&exe, &dll] {
            std::fs::remove_file(f).unwrap();
        }
        assert!(started.is_err() && loaded.is_none());
        assert_eq!(why, Some(193));
    }
}
