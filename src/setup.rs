// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Installer and uninstaller.
//!
//! The installer is doga.exe with a payload appended (see pack.rs). It unpacks the engine
//! and UI to a temp folder, opens a window drawn by the same engine as the player
//! (ui/installer.lua), and installs per-user — no admin rights, no UAC prompt:
//!   %LOCALAPPDATA%\Programs\Doga\  doga.exe · libmpv-2.dll · doga-thumbs.dll and .exe · ui\
//!   Start menu shortcut, optional desktop shortcut, optional "Open with" registration,
//!   optional pictures of videos in Explorer (explorer.rs),
//!   and an entry in Settings › Apps (uninstall).
//! Set DOGA_SETUP_DRYRUN=1 to install into a folder without touching shortcuts or the registry.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use crate::mpv::{Ev, Mpv};
use crate::pack::Payload;
use crate::trouble::quietly;
use crate::words::{fill, phrase, tr};
use crate::{explorer, series, sys, title_bar, win};

const UNINSTALL_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\Doga";
const PROGID: &str = "Doga.Video";
const MARKER: &str = ".doga-install";
const VERSION: &str = env!("CARGO_PKG_VERSION");

fn dry_run() -> bool {
    std::env::var_os("DOGA_SETUP_DRYRUN").is_some_and(|v| v == "1")
}

fn default_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("DOGA_SETUP_DIR") {
        return PathBuf::from(d);
    }
    if let Some(prev) = sys::reg_get_str(UNINSTALL_KEY, "InstallLocation") {
        return PathBuf::from(prev);
    }
    std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_default().join(r"Programs\Doga")
}

fn fwd(p: &Path) -> String {
    p.to_string_lossy().replace('\\', "/")
}

// ------------------------------------------------------------------ installer

pub fn run_installer(pl: Payload) {
    let tmp = std::env::temp_dir().join(format!("doga-setup-{}", std::process::id()));
    if std::fs::create_dir(&tmp).is_err() {
        win::message_box(tr("Dōga Setup"), tr("Could not make a fresh temporary folder. Please start Setup again."));
        return;
    }
    // Unpack on a worker while a native placeholder window is already on screen.
    let k = sys::dpi_scale();
    let (cw, ch) = ((880.0 * k).round() as i32, (560.0 * k).round() as i32);
    let splash = crate::splash::Splash::show(tr("Dōga Setup"), cw, ch);
    let pl = Arc::new(pl);
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let worker = {
        let (pl, tmp, done) = (pl.clone(), tmp.clone(), done.clone());
        std::thread::spawn(move || {
            let r = unpack(&pl, &tmp);
            done.store(true, std::sync::atomic::Ordering::Release);
            r
        })
    };
    if let Some(s) = &splash {
        s.pump_until(&done);
    }
    let unpacked = worker.join().unwrap_or_else(|_| Err(tr("unpacking stopped").into()));
    if let Err(e) = unpacked {
        drop(splash);
        win::message_box(tr("Dōga Setup"), &fill("The installer could not unpack itself:\n{why}", &[("why", &e)]));
        let _ = std::fs::remove_dir_all(&tmp);
        return;
    }
    let dll = tmp.join("libmpv-2.dll");
    let ui = tmp.join("ui");
    let mpv = match Mpv::load(&dll) {
        Ok(m) => m,
        Err(e) => {
            win::message_box(tr("Dōga Setup"), &fill("Could not start:\n{why}", &[("why", &e)]));
            let _ = std::fs::remove_dir_all(&tmp);
            return;
        }
    };
    let dir = default_dir();
    let has_font = |p: &str| std::fs::read_dir(ui.join("fonts")).map(|rd| rd.filter_map(|e| e.ok()).any(|e| e.file_name().to_string_lossy().starts_with(p))).unwrap_or(false);
    for (k, v) in [
        ("config", "no"),
        ("load-scripts", "no"),
        ("osc", "no"),
        ("ytdl", "no"),
        ("load-stats-overlay", "no"),
        ("load-console", "no"),
        ("load-auto-profiles", "no"),
        ("load-select", "no"),
        ("load-positioning", "no"),
        ("load-commands", "no"),
        ("load-context-menu", "no"),
        ("idle", "yes"),
        ("force-window", "yes"),
        ("keep-open", "yes"),
        ("auto-window-resize", "no"),
        ("keepaspect-window", "no"),
        ("title", tr("Dōga Setup")),
        ("background-color", "#0b0912"),
        ("vo", "gpu-next"),
        ("gpu-api", "d3d11"),
        ("window-dragging", "no"),
        ("cursor-autohide", "no"),
        ("osd-level", "0"),
        ("input-default-bindings", "yes"),
        ("input-builtin-bindings", "no"),
        ("input-vo-keyboard", "yes"),
        ("ao", "null"),
    ] {
        mpv.opt(k, v);
    }
    if cfg!(debug_assertions) {
        mpv.opt("terminal", "yes");
    }
    let k = sys::dpi_scale();
    mpv.opt("geometry", &format!("{}x{}", (880.0 * k).round(), (560.0 * k).round()));
    let ui_font = if has_font("ChakraPetch") { "Chakra Petch" } else { "Segoe UI" };
    let mono_font = if has_font("JetBrainsMono") { "JetBrains Mono" } else { "Consolas" };
    mpv.opt("osd-fonts-dir", &fwd(&ui.join("fonts")));
    mpv.opt("osd-font", ui_font);
    mpv.opt("scripts", &fwd(&ui.join("installer.lua")));
    let existing = dir.join("doga.exe").is_file();
    // `--update` (started by Dōga's updater): install on its own, keep the previous choices,
    // relaunch when done.
    // Only ever unattended for a version newer than the one installed: anything else (the same
    // version, or an older installer) shows the normal screen and waits for a click.
    let installed = std::fs::read_to_string(dir.join(MARKER)).unwrap_or_default();
    let newer = installed.trim().is_empty() || crate::update::is_newer(VERSION, installed.trim());
    let auto = std::env::args_os().any(|a| a == "--update") && existing && newer;
    let (had_desktop, had_assoc) = had();
    // Ticked on a first install, and when updating by hand from a Dōga that didn't have it yet. An
    // update that runs by itself never switches on anything new.
    let thumbs = explorer::on() || !auto && !(existing && dir.join(explorer::FILES[0]).is_file());
    let yn = |b: bool| if b { "yes" } else { "no" };
    mpv.opt(
        "script-opts",
        &format!(
            "doga-uidir={},doga-uifont={ui_font},doga-monofont={mono_font},setup-dir={},setup-version={VERSION},setup-existing={},setup-dryrun={},setup-auto={},setup-desktop={},setup-assoc={},setup-thumbs={},setup-open={},doga-lang={}",
            crate::opt_quote(&fwd(&ui)),
            crate::opt_quote(&fwd(&dir)),
            yn(existing),
            yn(dry_run()),
            yn(auto),
            yn(desktop_ticked(auto, had_desktop, sys::desktop_dir().is_some_and(|d| d.join(SHORTCUT).exists()))),
            yn(if existing { had_assoc } else { true }),
            yn(thumbs),
            // Seikatsu updates apps that weren't open, and they should stay that way
            yn(!std::env::args_os().any(|a| a == "--no-open")),
            crate::words::lang().tag()
        ),
    );
    title_bar::set("0b0912"); // Nightshade, until the script names the theme's
    if let Err(e) = mpv.initialize() {
        win::message_box(tr("Dōga Setup"), &fill("Could not start:\n{why}", &[("why", &e)]));
        drop(mpv);
        sys::unload(&dll);
        let _ = std::fs::remove_dir_all(&tmp);
        return;
    }
    let mpv = Arc::new(mpv);
    // hand over: keep the placeholder until the engine's window exists
    let t0 = std::time::Instant::now();
    while mpv.get_prop("window-id").is_none() && t0.elapsed().as_millis() < 1500 {
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    std::thread::sleep(std::time::Duration::from_millis(60));
    drop(splash);
    crate::access::of(mpv.clone(), "installer");
    crate::access::watch(mpv.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0));
    let mut dev = crate::DevScript::from_env();
    sys::com_init();
    let mut installing: Option<std::thread::JoinHandle<()>> = None;

    loop {
        let ev = mpv.wait(dev.timeout());
        dev.run(&mpv);
        match ev {
            Ev::Shutdown => break,
            Ev::ClientMessage(args) => match args.first().map(String::as_str) {
                Some("setup-browse") => {
                    let owner: isize = mpv.get_prop("window-id").and_then(|s| s.parse().ok()).unwrap_or(0);
                    if let Some(mut d) = sys::pick_folder(owner, tr("Choose where to install Dōga")) {
                        if !d.ends_with("Doga") {
                            d.push("Doga");
                        }
                        let _ = mpv.command(&["script-message-to", "installer", "setup-dir", &fwd(&d)]);
                    }
                }
                // (one install at a time: a second click while one runs is ignored)
                Some("setup-install") if args.len() >= 5 && installing.as_ref().map_or(true, |h| h.is_finished()) => {
                    let (m, p, t) = (mpv.clone(), pl.clone(), tmp.clone());
                    let dir = PathBuf::from(args[1].replace('/', "\\"));
                    let want = Want { desktop: args[2] == "1", assoc: args[3] == "1", thumbs: args[4] == "1" };
                    installing = Some(std::thread::spawn(move || {
                        sys::com_init();
                        let r = install(&m, &p, &t, &dir, want);
                        let (state, msg) = match r {
                            Ok(()) => ("ok", String::new()),
                            Err(e) => ("error", e),
                        };
                        let _ = m.command(&["script-message-to", "installer", "setup-done", state, &msg]);
                    }));
                }
                Some("setup-launch") if args.len() >= 2 => {
                    let exe = PathBuf::from(args[1].replace('/', "\\")).join("doga.exe");
                    let _ = quietly(|| std::process::Command::new(exe).spawn());
                    let _ = mpv.command(&["quit"]);
                }
                Some("doga-access" | "doga-access-at") => crate::access::told(&args),
                Some("setup-title-bar") => title_bar::set(args.get(1).map_or("", String::as_str)),
                Some("setup-default-apps") => {
                    sys::shell_open("ms-settings:defaultapps");
                }
                _ => {}
            },
            _ => {}
        }
    }
    // If the window was closed while files were still being copied, let that finish first:
    // unloading the engine and deleting the unpacked files under it would leave half an install.
    if let Some(h) = installing.take() {
        let _ = h.join();
    }
    crate::access::stop();
    drop(mpv);
    sys::unload(&dll);
    for _ in 0..10 {
        if std::fs::remove_dir_all(&tmp).is_ok() || !tmp.exists() {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
    }
}

fn unpack(pl: &Payload, to: &Path) -> Result<(), String> {
    for e in &pl.entries {
        let dst = to.join(e.path.replace('/', "\\"));
        if let Some(d) = dst.parent() {
            std::fs::create_dir_all(d).map_err(|x| x.to_string())?;
        }
        let data = pl.read(e).ok_or_else(|| fill("{file} is damaged in this setup", &[("file", &e.path)]))?;
        use std::io::Write;
        std::fs::File::create_new(&dst).and_then(|mut f| f.write_all(&data)).map_err(|x| format!("{}: {x}", dst.display()))?;
    }
    Ok(())
}

fn progress(m: &Mpv, frac: f64, label: &str) {
    let _ = m.command(&["script-message-to", "installer", "setup-progress", &format!("{frac:.4}"), label]);
}

const SHORTCUT: &str = "Dōga.lnk";

/// What the last setup added: the desktop shortcut (None: an old one that didn't say), the video types.
fn had() -> (Option<bool>, bool) {
    (sys::reg_get_str(UNINSTALL_KEY, "DesktopShortcut").map(|v| v == "1"), sys::reg_key_exists(&format!(r"Software\Classes\{PROGID}")))
}

/// Whether "Desktop shortcut" starts ticked. An update that runs by itself doesn't bring back one that was
/// deleted by hand.
fn desktop_ticked(auto: bool, had: Option<bool>, there: bool) -> bool {
    had.unwrap_or(true) && (there || !auto)
}

/// What an earlier setup added and is no longer ticked: the desktop shortcut, the video types.
fn unticked(want: &Want, had: (Option<bool>, bool)) -> (bool, bool) {
    (!want.desktop && had.0 == Some(true), !want.assoc && had.1)
}

#[test]
fn what_is_unticked_goes_and_what_was_deleted_stays_away() {
    assert!(desktop_ticked(false, None, false) && desktop_ticked(false, Some(true), false), "by hand");
    assert!(desktop_ticked(true, Some(true), true) && !desktop_ticked(true, Some(true), false), "by itself");
    assert!(!desktop_ticked(true, Some(false), true) && !desktop_ticked(false, Some(false), false));
    let want = |desktop, assoc| Want { desktop, assoc, thumbs: false };
    assert_eq!(unticked(&want(false, false), (Some(true), true)), (true, true));
    assert_eq!(unticked(&want(true, true), (Some(true), true)), (false, false));
    assert_eq!(unticked(&want(false, false), (Some(false), false)), (false, false));
    assert_eq!(unticked(&want(false, false), (None, false)), (false, false), "not known to be setup's");
}

/// What was ticked.
struct Want {
    desktop: bool,
    assoc: bool,
    thumbs: bool,
}

fn install(m: &Mpv, pl: &Payload, unpacked: &Path, dir: &Path, want: Want) -> Result<(), String> {
    let (no_desktop, no_assoc) = unticked(&want, had());
    let Want { desktop, assoc, thumbs } = want;
    let dry = dry_run();
    let exe = pl.exe_bytes().ok_or_else(|| tr("could not read the installer").to_string())?;
    let files: Vec<(String, u64)> = pl.entries.iter().map(|e| (e.path.clone(), e.raw)).collect();
    let total: u64 = exe.len() as u64 + files.iter().map(|f| f.1).sum::<u64>();
    let mut done = 0u64;
    let file_share = 0.9;

    std::fs::create_dir_all(dir).map_err(|e| fill("Could not create {folder}: {why}", &[("folder", &dir.display()), ("why", &e)]))?;
    let target_exe = dir.join("doga.exe");
    // when updating, the old Dōga may still be closing: give it a moment
    let t0 = std::time::Instant::now();
    while in_use(&target_exe) || in_use(&dir.join("libmpv-2.dll")) {
        if t0.elapsed().as_secs() >= 15 {
            return Err(tr("Dōga is running. Close it and try again.").into());
        }
        progress(m, 0.0, tr("Waiting for Dōga to close"));
        std::thread::sleep(std::time::Duration::from_millis(300));
    }

    // Everything is written beside the old files first and swapped in at the end, so a full disk
    // or a power cut on the way leaves the Dōga that was there.
    let mut swap = Swap::default();
    progress(m, 0.0, tr("Copying the player"));
    use std::io::Write;
    swap.reserve(&target_exe).and_then(|mut f| f.write_all(&exe)).map_err(|e| fill("Could not write {file}: {why}", &[("file", &"doga.exe"), ("why", &e)]))?;
    done += exe.len() as u64;

    for (rel, size) in &files {
        let label = if rel == "libmpv-2.dll" { tr("Copying the playback engine") } else { tr("Copying the interface") };
        progress(m, file_share * done as f64 / total as f64, label);
        let src = unpacked.join(rel.replace('/', "\\"));
        let dst = dir.join(rel.replace('/', "\\"));
        if let Some(d) = dst.parent() {
            std::fs::create_dir_all(d).map_err(|e| e.to_string())?;
        }
        copy_with_progress(&src, swap.reserve(&dst).map_err(|e| e.to_string())?, |n| progress(m, file_share * (done + n) as f64 / total as f64, label))
            .map_err(|e| fill("Could not copy {file}: {why}", &[("file", &rel), ("why", &e)]))?;
        done += size;
    }
    swap.reserve(&dir.join(MARKER)).and_then(|mut f| f.write_all(VERSION.as_bytes())).map_err(|e| e.to_string())?;
    swap.finish().map_err(|e| fill("Could not replace the old files, so they were left as they are: {why}", &[("why", &e)]))?;

    let steps: Vec<&str> = [Some(phrase("Adding to the Start menu")), desktop.then_some(phrase("Adding a desktop shortcut")), assoc.then_some(phrase("Registering video file types")), thumbs.then_some(phrase("Adding pictures to Explorer")), (!thumbs || no_desktop || no_assoc).then_some(phrase("Tidying up")), Some(phrase("Registering the uninstaller"))]
        .into_iter()
        .flatten()
        .collect();
    for (i, step) in steps.iter().enumerate() {
        progress(m, file_share + (1.0 - file_share) * i as f64 / steps.len() as f64, tr(step));
        if dry {
            continue;
        }
        match *step {
            "Adding to the Start menu" => {
                if let Some(sm) = sys::start_menu_dir() {
                    sys::create_shortcut(&sm.join("Dōga.lnk"), &target_exe, dir, tr("Plays the file exactly as it was made."));
                }
            }
            "Adding a desktop shortcut" => {
                if let Some(d) = sys::desktop_dir() {
                    sys::create_shortcut(&d.join("Dōga.lnk"), &target_exe, dir, tr("Plays the file exactly as it was made."));
                }
            }
            "Registering video file types" => register_types(&target_exe),
            "Adding pictures to Explorer" => {
                explorer::switch_on(dir);
            }
            "Tidying up" => {
                if !thumbs && explorer::on() {
                    explorer::switch_off();
                }
                if let Some(d) = sys::desktop_dir().filter(|_| no_desktop) {
                    let _ = std::fs::remove_file(d.join(SHORTCUT));
                }
                if no_assoc {
                    unregister_types();
                }
            }
            _ => register_uninstall(dir, &target_exe, total, desktop),
        }
    }
    progress(m, 1.0, "");
    Ok(())
}

/// Whether a file exists and something runs or holds it.
fn in_use(p: &Path) -> bool {
    p.is_file() && std::fs::OpenOptions::new().write(true).open(p).is_err_and(|e| matches!(e.raw_os_error(), Some(5 | 32)))
}

/// New files waiting beside the ones they replace. Dropped before `finish`, it removes them again.
#[derive(Default)]
struct Swap(Vec<PathBuf>);

impl Swap {
    fn beside(p: &Path, end: &str) -> PathBuf {
        let mut s = p.as_os_str().to_owned();
        s.push(end);
        PathBuf::from(s)
    }

    #[cfg(test)]
    fn add(&mut self, p: &Path) -> PathBuf {
        self.0.push(p.to_path_buf());
        Swap::beside(p, ".new")
    }

    fn reserve(&mut self, p: &Path) -> std::io::Result<std::fs::File> {
        // In Dōga's own folder a doga.exe.new or .old can only be left from an earlier run whose
        // cleanup failed (a virus scanner holding the file for a moment, say), or that was cut off
        // on the way. A .new is never the only copy of anything. An .old is only a spare while its
        // main file is here; without it the update stopped between the two renames, so the .old
        // goes back first and is there again should this one fail too.
        Self::clear(&Self::beside(p, ".new"))?;
        let old = Self::beside(p, ".old");
        if std::fs::symlink_metadata(&old).is_ok() {
            let gone = std::fs::symlink_metadata(p).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound);
            if gone && Self::real_file(&old) {
                std::fs::rename(&old, p)?;
            }
            if !Self::real_file(p) {
                let name = p.file_name().unwrap_or_default().to_string_lossy();
                return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, fill("{file} is missing and {file}.old is still here", &[("file", &name)])));
            }
            Self::clear(&old)?;
        }
        let f = std::fs::File::create_new(Self::beside(p, ".new"))?;
        self.0.push(p.to_owned());
        Ok(f)
    }

    fn real_file(p: &Path) -> bool {
        use std::os::windows::fs::MetadataExt;
        std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file() && m.file_attributes() & 0x400 == 0)
    }

    /// Remove a leftover file, trying a few times while something else holds it. Only a real file:
    /// a folder or a link in its place stops the setup.
    fn clear(p: &Path) -> std::io::Result<()> {
        let name = || p.file_name().unwrap_or_default().to_string_lossy().into_owned();
        for i in 0..5u64 {
            match std::fs::symlink_metadata(p) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
                Err(e) => return Err(e),
                Ok(_) if !Self::real_file(p) => {
                    return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, fill("{file} is in the way", &[("file", &name())])));
                }
                Ok(_) if std::fs::remove_file(p).is_ok() => return Ok(()),
                Ok(_) if explorer::is_ours(p) && explorer::clear_away(p) => return Ok(()),
                Ok(_) => std::thread::sleep(std::time::Duration::from_millis(200 * (i + 1))),
            }
        }
        Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, fill("{file} is left from before and couldn't be removed", &[("file", &name())])))
    }

    /// Put every new file in place, or on any error put the old ones back.
    fn finish(mut self) -> std::io::Result<()> {
        let files = std::mem::take(&mut self.0);
        let old = |p: &Path| Swap::beside(p, ".old");
        let mut moved: Vec<(&PathBuf, bool)> = Vec::new();
        let r = files.iter().try_for_each(|p| {
            let had = p.exists();
            if had {
                std::fs::rename(p, old(p))?;
            }
            moved.push((p, had));
            std::fs::rename(Swap::beside(p, ".new"), p)
        });
        for (p, had) in moved.iter().rev() {
            if r.is_ok() {
                // a scanner may still be looking at the old file: try again a few times, and a
                // copy that stays is cleared by the next update
                let _ = Self::clear(&old(p));
            } else if *had {
                let _ = std::fs::rename(old(p), p);
            } else {
                let _ = std::fs::remove_file(p);
            }
        }
        if r.is_err() {
            self.0 = files; // the rest of the new ones go when this is dropped
        }
        r
    }
}

impl Drop for Swap {
    fn drop(&mut self) {
        for p in &self.0 {
            let _ = std::fs::remove_file(Swap::beside(p, ".new"));
        }
    }
}

#[test]
fn leftovers_of_an_earlier_run_are_cleared_and_an_only_copy_goes_back() {
    use std::fs;
    let dir = std::env::temp_dir().join(format!("doga-reserve-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir(&dir).unwrap();
    let (main, old, new) = (dir.join("doga.exe"), dir.join("doga.exe.old"), dir.join("doga.exe.new"));

    // main file here: a leftover .old and .new both go, and the update goes on
    fs::write(&main, "current").unwrap();
    fs::write(&old, "older").unwrap();
    fs::write(&new, "half").unwrap();
    let mut swap = Swap::default();
    std::io::Write::write_all(&mut swap.reserve(&main).unwrap(), b"next").unwrap();
    assert!(!old.exists());
    swap.finish().unwrap();
    assert_eq!(fs::read_to_string(&main).unwrap(), "next");
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "no .old or .new left");

    // cut off between the two renames: only the .old and the .new are there. Stopped again, the old
    // one is back; finished, the new one is there and nothing else
    for finished in [false, true] {
        fs::remove_file(&main).unwrap();
        fs::write(&old, "only copy").unwrap();
        fs::write(&new, "half").unwrap();
        let mut swap = Swap::default();
        std::io::Write::write_all(&mut swap.reserve(&main).unwrap(), b"next").unwrap();
        assert_eq!(fs::read_to_string(&main).unwrap(), "only copy");
        if finished {
            swap.finish().unwrap();
        } else {
            drop(swap);
        }
        assert_eq!(fs::read_to_string(&main).unwrap(), if finished { "next" } else { "only copy" });
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "no .old or .new left");
    }

    // something else in the main file's place: the .old may be the only copy, so it stays
    fs::remove_file(&main).unwrap();
    fs::create_dir(&main).unwrap();
    fs::write(&old, "only copy").unwrap();
    let mut swap = Swap::default();
    let e = swap.reserve(&main).unwrap_err();
    assert!(e.to_string().contains("doga.exe is missing"), "{e}");
    assert!(swap.0.is_empty());
    assert_eq!(fs::read_to_string(&old).unwrap(), "only copy");
    fs::remove_dir(&main).unwrap();

    // a folder in the place of a leftover is not removed
    fs::write(&main, "current").unwrap();
    fs::remove_file(&old).unwrap();
    fs::create_dir(&new).unwrap();
    let mut swap = Swap::default();
    assert!(swap.reserve(&main).is_err());
    assert!(new.is_dir());
    fs::remove_dir_all(&dir).unwrap();
}

fn copy_with_progress(src: &Path, mut w: std::fs::File, mut tick: impl FnMut(u64)) -> std::io::Result<()> {
    use std::io::{Read, Write};
    let mut r = std::fs::File::open(src)?;
    let mut buf = vec![0u8; 4 << 20];
    let mut n = 0u64;
    loop {
        let k = r.read(&mut buf)?;
        if k == 0 {
            break;
        }
        w.write_all(&buf[..k])?;
        n += k as u64;
        tick(n);
    }
    w.sync_all()
}

fn register_types(exe: &Path) {
    let exe_s = exe.to_string_lossy();
    let open = format!("\"{exe_s}\" \"%1\"");
    let icon = format!("\"{exe_s}\",0");
    let cls = format!(r"Software\Classes\{PROGID}");
    sys::reg_str(&cls, "", tr("Video (Dōga)"));
    sys::reg_str(&format!(r"{cls}\DefaultIcon"), "", &icon);
    sys::reg_str(&format!(r"{cls}\shell\open\command"), "", &open);
    let app = r"Software\Classes\Applications\doga.exe";
    sys::reg_str(app, "FriendlyAppName", "Dōga");
    sys::reg_str(&format!(r"{app}\shell\open\command"), "", &open);
    let caps = r"Software\Doga\Capabilities";
    sys::reg_str(caps, "ApplicationName", "Dōga");
    sys::reg_str(caps, "ApplicationDescription", tr("Plays the file exactly as it was made."));
    for ext in series::VIDEO_EXTS {
        sys::reg_none(&format!(r"Software\Classes\.{ext}\OpenWithProgids"), PROGID);
        sys::reg_str(&format!(r"{app}\SupportedTypes"), &format!(".{ext}"), "");
        sys::reg_str(&format!(r"{caps}\FileAssociations"), &format!(".{ext}"), PROGID);
    }
    sys::reg_str(r"Software\RegisteredApplications", "Dōga", caps);
    sys::assoc_changed();
}

fn unregister_types() {
    sys::reg_delete_tree(&format!(r"Software\Classes\{PROGID}"));
    sys::reg_delete_tree(r"Software\Classes\Applications\doga.exe");
    sys::reg_delete_tree(r"Software\Doga");
    for ext in series::VIDEO_EXTS {
        sys::reg_delete_value(&format!(r"Software\Classes\.{ext}\OpenWithProgids"), PROGID);
    }
    sys::reg_delete_value(r"Software\RegisteredApplications", "Dōga");
    sys::assoc_changed();
}

fn register_uninstall(dir: &Path, exe: &Path, bytes: u64, desktop: bool) {
    let exe_s = exe.to_string_lossy();
    sys::reg_str(UNINSTALL_KEY, "DisplayName", "Dōga");
    sys::reg_str(UNINSTALL_KEY, "DisplayVersion", VERSION);
    sys::reg_str(UNINSTALL_KEY, "Publisher", "invictus-1");
    sys::reg_str(UNINSTALL_KEY, "DisplayIcon", &format!("\"{exe_s}\",0"));
    sys::reg_str(UNINSTALL_KEY, "InstallLocation", &dir.to_string_lossy());
    sys::reg_str(UNINSTALL_KEY, "UninstallString", &format!("\"{exe_s}\" --uninstall"));
    sys::reg_str(UNINSTALL_KEY, "DesktopShortcut", if desktop { "1" } else { "0" });
    sys::reg_dword(UNINSTALL_KEY, "NoModify", 1);
    sys::reg_dword(UNINSTALL_KEY, "NoRepair", 1);
    sys::reg_dword(UNINSTALL_KEY, "EstimatedSize", (bytes / 1024) as u32);
}

// ------------------------------------------------------------------ uninstaller

/// `doga.exe --uninstall`: relaunch from a temp copy (an exe can't delete itself),
/// confirm, then remove exactly what the installer created.
pub fn run_uninstaller(args: &[String]) {
    let me = std::env::current_exe().unwrap_or_default();
    let dir = match args.iter().position(|a| a == "--dir").and_then(|i| args.get(i + 1)) {
        Some(d) => PathBuf::from(d),
        None => {
            let here = me.parent().map(Path::to_path_buf).unwrap_or_default();
            let tmp = std::env::temp_dir().join(format!("doga-uninstall-{}.exe", std::process::id()));
            let copy = || -> std::io::Result<()> {
                let mut src = std::fs::File::open(&me)?;
                let mut dst = std::fs::File::create_new(&tmp)?;
                std::io::copy(&mut src, &mut dst)?;
                dst.sync_all()
            };
            if copy().is_ok() {
                let _ = quietly(|| std::process::Command::new(&tmp).arg("--uninstall").arg("--dir").arg(&here).spawn());
            }
            return;
        }
    };
    remove(&dir);
    // This copy can't delete itself. Seikatsu clears away what has this name.
    if me.starts_with(std::env::temp_dir()) {
        let _ = std::fs::rename(&me, me.with_file_name(format!("doga-uninstalled-{}.tmp", std::process::id())));
    }
}

/// Every folder from `dir` down to `file` is a real one, not a link to somewhere else.
fn no_links(dir: &Path, file: &Path) -> bool {
    file.ancestors().skip(1).take_while(|d| d.starts_with(dir)).all(|d| std::fs::symlink_metadata(d).is_ok_and(|m| m.is_dir()))
}

/// Removes the list of problems from Dōga's data folder: its own three files and the folder, never
/// whatever else is there. Run as administrator it doesn't go through a link, which anyone could have
/// put there to lead it to a folder that isn't theirs. The same rule applies without elevation.
fn forget_problems(data: &Path, admin: bool) -> bool {
    const FILES: [&str; 3] = ["problems.txt", "problems.tmp", "open.txt"];
    let dir = data.join("Problems");
    let gone = || FILES.iter().all(|f| std::fs::symlink_metadata(dir.join(f)).is_err());
    if !removal_root(&dir) || admin && !no_links(data, &dir.join(FILES[0])) {
        return gone();
    }
    // Another program may be reading one of them, so this is tried for a moment.
    for wait in [0, 250, 250, 500] {
        std::thread::sleep(std::time::Duration::from_millis(wait));
        for f in FILES {
            let _ = std::fs::remove_file(dir.join(f));
        }
        if std::fs::remove_dir(&dir).is_ok() || !dir.exists() {
            return true;
        }
    }
    gone()
}

/// Refuse to start if any interface file is outside the shipped list.
fn known_ui(dir: &Path) -> bool {
    stray_ui(dir).is_none()
}

/// The folders a setup that was ended from outside left in `parent`, over 120 MB each: only a real folder
/// named `doga-setup-<number>`, older than `age`, with nothing but Dōga's own files in it.
pub fn sweep_unpacked(parent: &Path, age: std::time::Duration) {
    use std::os::windows::fs::MetadataExt;
    let Ok(entries) = std::fs::read_dir(parent) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let number = name.to_str().and_then(|n| n.strip_prefix("doga-setup-"));
        if !number.is_some_and(|n| !n.is_empty() && n.len() <= 10 && n.bytes().all(|c| c.is_ascii_digit())) {
            continue;
        }
        let dir = entry.path();
        let old = |m: std::fs::Metadata| m.is_dir() && m.file_attributes() & 0x400 == 0 && m.modified().is_ok_and(|t| t.elapsed().is_ok_and(|e| e >= age));
        let Ok(inside) = std::fs::read_dir(&dir) else { continue };
        let known = |e: std::io::Result<std::fs::DirEntry>| e.is_ok_and(|e| e.file_name().to_str().is_some_and(|n| inspect(&dir, n).is_ok()));
        if !std::fs::symlink_metadata(&dir).is_ok_and(old) || !inside.into_iter().all(known) {
            continue;
        }
        // a setup that is still open holds its engine, and then the folder stays
        let dll = dir.join("libmpv-2.dll");
        if std::fs::remove_file(&dll).is_err() && dll.exists() {
            continue;
        }
        for f in crate::pack::ASSETS {
            let _ = std::fs::remove_file(dir.join(f));
        }
        for d in ["ui/fonts", "ui/lang", "ui/licenses", "ui", ""] {
            let _ = std::fs::remove_dir(dir.join(d)); // only if empty
        }
    }
}

#[test]
fn only_what_a_stopped_setup_left_is_swept() {
    use std::os::windows::fs::OpenOptionsExt;
    let root = crate::lua_test::Scratch::new("unpacked");
    let put = |name: &str, extra: &str| {
        let d = root.0.join(name);
        for f in crate::pack::ASSETS.iter().copied().chain([extra]).filter(|f| !f.is_empty()) {
            let f = d.join(f);
            std::fs::create_dir_all(f.parent().unwrap()).unwrap();
            std::fs::write(f, "x").unwrap();
        }
        d
    };
    let gone = [put("doga-setup-12", ""), put("doga-setup-13", "")];
    std::fs::remove_file(gone[1].join("ui/kit.lua")).unwrap(); // stopped while unpacking
    let kept = [put("doga-setup-14", "notes.txt"), put("doga-setup-15", "ui/fonts/mine.ttf"), put("doga-setup-1x", ""), put("doga-setup-", ""), put("other", "")];
    let open = put("doga-setup-16", "");
    let held = std::fs::OpenOptions::new().read(true).share_mode(1).open(open.join("libmpv-2.dll")).unwrap();
    let count = |d: &Path| std::fs::read_dir(d).map_or(0, |r| r.count()) + std::fs::read_dir(d.join("ui/fonts")).map_or(0, |r| r.count());
    let full = count(&open);
    let link = root.0.join("doga-setup-17");
    let made = std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(&link).arg(root.0.join("other"))
        .stdout(std::process::Stdio::null()).status().is_ok_and(|s| s.success());

    sweep_unpacked(&root.0, std::time::Duration::from_secs(3600));
    assert!(gone.iter().all(|d| d.exists()), "too new");
    sweep_unpacked(&root.0, std::time::Duration::ZERO);
    assert!(gone.iter().all(|d| !d.exists()));
    assert!(kept.iter().all(|d| count(d) >= full), "touched one that isn't ours");
    assert_eq!(count(&open), full, "touched one in use");
    drop(held);
    if made {
        assert!(link.exists());
        std::fs::remove_dir(&link).unwrap(); // the junction only
    }
}

/// One file or folder of Dōga's, `rel` below `dir`: Err with the first thing that isn't.
fn inspect(dir: &Path, rel: &str) -> Result<(), PathBuf> {
    use std::os::windows::fs::MetadataExt;
    let path = dir.join(rel.replace('/', "\\"));
    let meta = std::fs::symlink_metadata(&path).map_err(|_| path.clone())?;
    if meta.file_attributes() & 0x400 != 0 {
        return Err(path);
    }
    if meta.is_file() {
        return if crate::pack::ASSETS.contains(&rel) { Ok(()) } else { Err(path) };
    }
    if !meta.is_dir() || !matches!(rel, "ui" | "ui/fonts" | "ui/lang" | "ui/licenses") {
        return Err(path);
    }
    for entry in std::fs::read_dir(&path).map_err(|_| path.clone())? {
        let name = entry.map_err(|_| path.clone())?.file_name();
        let Some(name) = name.to_str() else { return Err(path.join(name)) };
        inspect(dir, &format!("{rel}/{name}"))?;
    }
    Ok(())
}

/// The first thing in the ui folder that isn't one of Dōga's own files (a link, a folder of its own,
/// a desktop.ini or Thumbs.db that Windows put there, a note), as a full path to show. None: all known.
fn stray_ui(dir: &Path) -> Option<PathBuf> {
    match std::fs::symlink_metadata(dir.join("ui")) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => Some(dir.join("ui")),
        Ok(_) => inspect(dir, "ui").err(),
    }
}

#[test]
fn foreign_ui_file_stops_removal() {
    let dir = std::env::temp_dir().join(format!("doga-inventory-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    assert!(known_ui(&dir));
    std::fs::create_dir(dir.join("ui")).unwrap();
    std::fs::File::create_new(dir.join("ui/doga.lua")).unwrap();
    assert!(known_ui(&dir));
    std::fs::File::create_new(dir.join("ui/my-notes.txt")).unwrap();
    assert!(!known_ui(&dir));
    assert_eq!(stray_ui(&dir), Some(dir.join("ui").join("my-notes.txt")));
    std::fs::remove_dir_all(&dir).unwrap(); // the test leaves nothing in TEMP
}

fn remove(dir: &Path) {
    let data = std::env::var_os("APPDATA").map(|a| PathBuf::from(a).join("Doga"));
    if !roots_ok(dir, data.as_deref()) {
        sys::info("Dōga", tr("The program or data folder is linked or unreadable. Nothing was removed."));
        return;
    }
    let admin = sys::is_admin();
    // Only ever remove a folder the installer made, and that Windows lists as Dōga's.
    let same = |a: &Path, b: &Path| {
        let norm = |p: &Path| p.to_string_lossy().trim_end_matches(['\\', '/']).to_lowercase();
        norm(a) == norm(b)
    };
    let registered = sys::reg_get_str(UNINSTALL_KEY, "InstallLocation").map(PathBuf::from);
    if !dir.join(MARKER).is_file() || registered.as_deref().is_some_and(|r| !same(r, dir)) {
        sys::info("Dōga", &fill("{folder} doesn't look like a Dōga installation, so nothing was removed.", &[("folder", &dir.display())]));
        return;
    }
    if !no_links(dir, &dir.join("doga.exe")) {
        sys::info("Dōga", &fill("The installation folder, {folder}, is a link to another place or can't be read, so nothing was removed.", &[("folder", &dir.display())]));
        return;
    }
    if let Some(stray) = stray_ui(dir) {
        sys::info("Dōga", &fill("{file} isn't one of Dōga's own files, so nothing was removed. Move it out of Dōga's folder, then uninstall again.", &[("file", &stray.display())]));
        return;
    }
    if !sys::ask(tr("Uninstall Dōga"), tr("Remove Dōga from this PC?\n\nYour settings, recent files and resume positions in %APPDATA%\\Doga are kept. The list of problems is deleted.")) {
        return;
    }
    std::thread::sleep(std::time::Duration::from_millis(600));
    // Nothing is touched while Dōga is still open (its files can't be deleted then).
    while in_use(&dir.join("doga.exe")) || in_use(&dir.join("libmpv-2.dll")) {
        if !sys::ask(tr("Uninstall Dōga"), tr("Dōga is still open.\n\nClose it, then choose Yes to continue. No leaves everything as it is.")) {
            return;
        }
    }

    if let Some(stray) = stray_ui(dir) {
        sys::info("Dōga", &fill("{file} appeared in Dōga's folder while it was closing, so nothing was removed. Move it out, then uninstall again.", &[("file", &stray.display())]));
        return;
    }
    // Files first: only what the installer put there. The marker goes last, and only when the
    // rest is gone, so a run that was blocked can simply be started again.
    explorer::switch_off(); // before its files go
    let mut ok = true;
    for _ in 0..20 {
        ok = explorer::FILES.iter().all(|f| explorer::clear_away(&dir.join(f)));
        for f in ["doga.exe", "libmpv-2.dll"] {
            let p = dir.join(f);
            if p.exists() && std::fs::remove_file(&p).is_err() {
                ok = false;
            }
        }
        let ui = dir.join("ui");
        if !known_ui(dir) || (ui.exists() && std::fs::remove_dir_all(&ui).is_err()) {
            ok = false;
        }
        if ok {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
    if ok {
        let _ = std::fs::remove_file(dir.join(MARKER));
    }

    // The list of problems is no setting worth keeping, and nothing would empty it any more.
    let forgotten = std::env::var_os("APPDATA").is_none_or(|a| forget_problems(&PathBuf::from(a).join("Doga"), admin));

    sys::com_init();
    if let Some(sm) = sys::start_menu_dir() {
        let _ = std::fs::remove_file(sm.join("Dōga.lnk"));
    }
    if let Some(d) = sys::desktop_dir() {
        let _ = std::fs::remove_file(d.join("Dōga.lnk"));
    }
    unregister_types();
    sys::reg_delete_tree(UNINSTALL_KEY);

    // the folder itself, if nothing else is in it
    let _ = std::fs::remove_dir(&dir);
    let mut said = if ok {
        tr("Dōga was removed.").to_string()
    } else {
        fill("Dōga was unregistered, but some files in {folder} are in use. Close Dōga and delete the folder.", &[("folder", &dir.display())])
    };
    if !forgotten {
        said += "\n\n";
        said += tr("The list of problems couldn't be deleted. It is in %APPDATA%\\Doga\\Problems.");
    }
    sys::info("Dōga", &said);
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A link in place of Dōga's data folder, or of the list's own, leads somewhere else.
    #[test]
    fn removing_the_problems_never_empties_another_folder() {
        use std::fs;
        let root = std::env::temp_dir().join(format!("doga-links-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let (data, other) = (root.join("data"), root.join("other"));
        let link = |at: &Path, to: &Path| assert!(std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(at).arg(to).output().unwrap().status.success());
        let fill = |dir: &Path| {
            fs::create_dir_all(dir).unwrap();
            for f in ["problems.txt", "open.txt", "theirs.txt"] {
                fs::write(dir.join(f), "x").unwrap();
            }
        };
        let there = |dir: &Path| fs::read_dir(dir).unwrap().count();

        // The list's folder is a link.
        fill(&other);
        fs::create_dir_all(&data).unwrap();
        link(&data.join("Problems"), &other);
        assert!(!forget_problems(&data, true) && there(&other) == 3);
        assert!(!forget_problems(&data, false) && there(&other) == 3);
        fs::remove_dir_all(&data).unwrap();

        // The data folder is one.
        fill(&other.join("Problems"));
        link(&data, &other);
        assert!(!forget_problems(&data, true) && there(&other.join("Problems")) == 3);
        assert!(!no_links(&data, &data.join("doga.exe")));
        assert!(!forget_problems(&data, false) && there(&other.join("Problems")) == 3);
        fs::remove_dir(&data).unwrap();

        // No links: the list and its folder go, what someone else put there stays.
        fill(&data.join("Problems"));
        assert!(forget_problems(&data, true) && there(&data.join("Problems")) == 1);
        fs::remove_file(data.join("Problems/theirs.txt")).unwrap();
        assert!(forget_problems(&data, true) && !data.join("Problems").exists());
        assert!(forget_problems(&data, true));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_failed_swap_leaves_the_old_files() {
        let dir = std::env::temp_dir().join(format!("doga-swap-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (a, b) = (dir.join("a.exe"), dir.join("b.dll"));
        let read = |p: &Path| std::fs::read_to_string(p).unwrap_or_default();
        std::fs::write(&a, "old").unwrap();

        // the second new file never got written
        let mut s = Swap::default();
        std::fs::write(s.add(&a), "new").unwrap();
        s.add(&b);
        assert!(s.finish().is_err());
        assert_eq!((read(&a).as_str(), b.exists()), ("old", false));
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "nothing left behind");

        // stopped on the way
        let mut s = Swap::default();
        std::fs::write(s.add(&a), "half").unwrap();
        drop(s);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);

        let mut s = Swap::default();
        std::fs::write(s.add(&a), "new").unwrap();
        std::fs::write(s.add(&b), "new").unwrap();
        s.finish().unwrap();
        assert_eq!((read(&a).as_str(), read(&b).as_str()), ("new", "new"));
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 2);
        let _ = std::fs::remove_dir_all(dir);
    }
}

/// Both uninstall modes stop before anything changes if the program folder, the data folder
/// (%APPDATA%\Doga) or a folder above them is a link or can't be read. A linked Problems folder
/// inside the data folder doesn't stop it: forget_problems leaves that one alone, and says so.
fn roots_ok(dir: &Path, data: Option<&Path>) -> bool {
    removal_root(&dir.join("ui")) && data.is_some_and(removal_root)
}

#[test]
fn a_linked_problems_folder_does_not_stop_the_uninstall() {
    use std::fs;
    let root = std::env::temp_dir().join(format!("doga-roots-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let (app, data, elsewhere) = (root.join("Programs").join("Doga"), root.join("Roaming").join("Doga"), root.join("elsewhere"));
    for d in [&app, &data, &elsewhere] {
        fs::create_dir_all(d).unwrap();
    }
    let junction = |at: &Path, to: &Path| {
        std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(at).arg(to)
            .stdout(std::process::Stdio::null()).status().is_ok_and(|s| s.success())
    };
    assert!(roots_ok(&app, Some(&data)));
    assert!(!roots_ok(&app, None));
    assert!(junction(&data.join("Problems"), &elsewhere));
    assert!(roots_ok(&app, Some(&data)), "a linked Problems folder blocked the uninstall");
    fs::write(elsewhere.join("problems.txt"), "kept").unwrap();
    assert!(!forget_problems(&data, false));
    assert_eq!(fs::read_to_string(elsewhere.join("problems.txt")).unwrap(), "kept", "the linked list was touched");
    let linked_data = root.join("Roaming").join("Doga2");
    assert!(junction(&linked_data, &elsewhere));
    assert!(!roots_ok(&app, Some(&linked_data)), "a linked data folder must stop it");
    assert!(junction(&app.join("ui"), &elsewhere));
    assert!(!roots_ok(&app, Some(&data)), "a linked ui folder must stop it");
    for link in [data.join("Problems"), linked_data, app.join("ui")] {
        fs::remove_dir(link).unwrap(); // the junctions only
    }
    fs::remove_dir_all(&root).unwrap();
}

/// Check before closing the app, changing registration or removing any shortcuts.
/// A missing leaf is normal. An unreadable or redirected ancestor is not.
fn removal_root(root: &std::path::Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    removal_chain(root, |p| match std::fs::symlink_metadata(p) {
        Ok(m) => m.is_dir() && m.file_attributes() & 0x400 == 0,
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
    })
}
fn removal_chain(root: &std::path::Path, check: impl FnMut(&std::path::Path) -> bool) -> bool {
    use std::path::{Component, Prefix};
    root.is_absolute() && matches!(root.components().next(), Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_)))
        && root.file_name().is_some()
        && !root.to_string_lossy().split(['/', '\\']).skip(1).any(|s| s.contains(':') || s.ends_with([' ', '.']))
        && root.ancestors().collect::<Vec<_>>().into_iter().rev().all(check)
}

#[test]
fn both_modes_stop_before_a_linked_root() {
    use std::path::Path;
    let root = Path::new(r"Q:\Sample\Books\Local");
    assert!(removal_chain(root, |_| true));
    for denied in root.ancestors() {
        let mut reached = false;
        assert!(!removal_chain(root, |p| {
            assert!(!reached);
            reached = p == denied;
            !reached
        }));
        assert!(reached);
    }
    for bad in [r"relative", r"Q:\Sample\..\Local", r"Q:\Sample. \Local", r"Q:\", r"\\server\share\App"] {
        assert!(!removal_chain(Path::new(bad), |_| true));
    }
}
