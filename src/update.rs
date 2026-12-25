// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Quiet daily update check.
//!
//! A few seconds after launch, at most once every 24 hours, ask GitHub for the latest
//! release. If it's newer, tell the UI (it shows "Update to x.y.z"). Nothing is downloaded
//! until the user clicks. Then: download the installer and its .sig, verify the signature
//! against the public key built into this exe (ECDSA P-256, Windows CNG), and only if it
//! matches, run the installer in update mode and quit so it can replace us.
//!
//! The only network traffic is these HTTPS requests to GitHub. Set "updates": false in
//! %APPDATA%\Doga\settings.json to switch the check off.

use std::ffi::{c_void, OsStr};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::mpv::Mpv;
use crate::problem_list::Problem;
use crate::problems::Detail;
use crate::sys;
use crate::trouble::{answered, note, quietly};
use crate::win::wide;
use crate::words::{fill, tr};

const REPO: &str = "invictus-1/Doga";
const USER_AGENT: &str = "Doga-Updater";
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Public half of the release signing key (empty when built without one: updates off).
const PUBLIC_KEY: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/update.pub"));

// ------------------------------------------------------------------ WinHTTP

type H = *mut c_void;

#[link(name = "winhttp")]
extern "system" {
    fn WinHttpOpen(agent: *const u16, access: u32, proxy: *const u16, bypass: *const u16, flags: u32) -> H;
    fn WinHttpConnect(s: H, host: *const u16, port: u16, r: u32) -> H;
    fn WinHttpOpenRequest(c: H, verb: *const u16, path: *const u16, ver: *const u16, referrer: *const u16, accept: *const *const u16, flags: u32) -> H;
    fn WinHttpSetTimeouts(h: H, resolve: i32, connect: i32, send: i32, receive: i32) -> i32;
    fn WinHttpAddRequestHeaders(r: H, headers: *const u16, len: u32, mods: u32) -> i32;
    fn WinHttpSendRequest(r: H, headers: *const u16, hlen: u32, opt: *const c_void, olen: u32, total: u32, ctx: usize) -> i32;
    fn WinHttpReceiveResponse(r: H, reserved: *mut c_void) -> i32;
    fn WinHttpQueryHeaders(r: H, level: u32, name: *const u16, buf: *mut c_void, len: *mut u32, index: *mut u32) -> i32;
    fn WinHttpQueryDataAvailable(r: H, n: *mut u32) -> i32;
    fn WinHttpReadData(r: H, buf: *mut c_void, n: u32, read: *mut u32) -> i32;
    fn WinHttpCloseHandle(h: H) -> i32;
}

struct Handle(H);
impl Drop for Handle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { WinHttpCloseHandle(self.0) };
        }
    }
}

/// Why a request failed: words for the window, and what the problem log may know.
#[derive(Debug)]
struct Fault {
    text: String,
    problem: Problem,
    detail: Detail,
}

impl Fault {
    /// Windows just said no. Call before anything else asks Windows something.
    fn reach(text: &str) -> Fault {
        let detail = Detail::from(&std::io::Error::last_os_error());
        Fault { text: text.into(), problem: Problem::Reach, detail }
    }
    fn strange(text: &str) -> Fault {
        Fault { text: text.into(), problem: Problem::Strange, detail: Detail::None }
    }
    /// Writes it in the problem log, and gives the words.
    #[track_caller]
    fn noted(self) -> String {
        note(self.problem, self.detail);
        self.text
    }
}

/// HTTPS GET (follows redirects). `progress(done, total)` is called while reading.
fn https_get(url: &str, accept: Option<&str>, mut progress: impl FnMut(u64, u64)) -> Result<Vec<u8>, Fault> {
    let rest = url.strip_prefix("https://").ok_or_else(|| Fault::strange(tr("only https is allowed")))?;
    let (host, path) = rest.split_once('/').map(|(h, p)| (h, format!("/{p}"))).unwrap_or((rest, "/".into()));
    unsafe {
        let agent = wide(OsStr::new(USER_AGENT));
        let s = Handle(WinHttpOpen(agent.as_ptr(), 4, std::ptr::null(), std::ptr::null(), 0)); // automatic proxy
        if s.0.is_null() {
            return Err(Fault::reach(tr("network unavailable")));
        }
        WinHttpSetTimeouts(s.0, 10_000, 10_000, 15_000, 30_000);
        let h = wide(OsStr::new(host));
        let c = Handle(WinHttpConnect(s.0, h.as_ptr(), 443, 0));
        if c.0.is_null() {
            return Err(Fault::reach(tr("could not connect")));
        }
        let verb = wide(OsStr::new("GET"));
        let p = wide(OsStr::new(&path));
        let r = Handle(WinHttpOpenRequest(c.0, verb.as_ptr(), p.as_ptr(), std::ptr::null(), std::ptr::null(), std::ptr::null(), 0x0080_0000)); // SECURE
        if r.0.is_null() {
            return Err(Fault::reach(tr("could not open request")));
        }
        if let Some(a) = accept {
            let hdr = wide(OsStr::new(&format!("Accept: {a}")));
            WinHttpAddRequestHeaders(r.0, hdr.as_ptr(), u32::MAX, 0x2000_0000); // ADD
        }
        if WinHttpSendRequest(r.0, std::ptr::null(), 0, std::ptr::null(), 0, 0, 0) == 0 || WinHttpReceiveResponse(r.0, std::ptr::null_mut()) == 0 {
            return Err(Fault::reach(tr("request failed")));
        }
        let mut status = 0u32;
        let mut len = 4u32;
        WinHttpQueryHeaders(r.0, 19 | 0x2000_0000, std::ptr::null(), &mut status as *mut u32 as *mut c_void, &mut len, std::ptr::null_mut());
        if status != 200 {
            let status = status as u16;
            return Err(Fault { text: format!("HTTP {status}"), problem: answered(status), detail: Detail::Http(status) });
        }
        let mut total = 0u32;
        let mut len = 4u32;
        WinHttpQueryHeaders(r.0, 5 | 0x2000_0000, std::ptr::null(), &mut total as *mut u32 as *mut c_void, &mut len, std::ptr::null_mut());
        // (the header is the server's claim: reserve at most 64 MB up front, grow if it's real)
        let mut out = Vec::with_capacity((total as usize).min(64 << 20));
        loop {
            let mut n = 0u32;
            if WinHttpQueryDataAvailable(r.0, &mut n) == 0 {
                return Err(Fault::reach(tr("download interrupted")));
            }
            if n == 0 {
                break;
            }
            let start = out.len();
            if n as usize > (512 << 20) - start {
                return Err(Fault::strange(tr("download too large")));
            }
            out.try_reserve(n as usize).map_err(|_| Fault::strange(tr("download too large")))?;
            out.resize(start + n as usize, 0);
            let mut read = 0u32;
            if WinHttpReadData(r.0, out[start..].as_mut_ptr() as *mut c_void, n, &mut read) == 0 {
                return Err(Fault::reach(tr("download interrupted")));
            }
            if read == 0 {
                return Err(Fault::strange(tr("download interrupted")));
            }
            out.truncate(start + read as usize);
            progress(out.len() as u64, total as u64);
        }
        Ok(out)
    }
}

// ------------------------------------------------------------------ versions & release info

fn parse_version(v: &str) -> Option<(u32, u32, u32)> {
    let v = v.trim().trim_start_matches('v');
    let mut it = v.split(['.', '-', '+']).map(|p| p.parse::<u32>());
    Some((it.next()?.ok()?, it.next()?.ok()?, it.next().unwrap_or(Ok(0)).ok()?))
}

/// This build's version (debug builds may pretend to be older to test the updater).
fn current() -> String {
    if cfg!(debug_assertions) {
        if let Ok(v) = std::env::var("DOGA_FAKE_VERSION") {
            return v;
        }
    }
    VERSION.to_string()
}

pub fn is_newer(candidate: &str, current: &str) -> bool {
    matches!((parse_version(candidate), parse_version(current)), (Some(a), Some(b)) if a > b)
}

fn json_field<'a>(json: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{key}\":");
    let i = json.find(&pat)? + pat.len();
    let rest = json[i..].trim_start().strip_prefix('"')?;
    Some(&rest[..rest.find('"')?])
}

#[derive(Clone, Debug, PartialEq)]
pub struct Release {
    pub version: String,
    pub installer: String,
    pub signature: String,
}

/// Pick out the version and the signed installer from GitHub's "latest release" JSON.
pub fn parse_release(json: &str) -> Option<Release> {
    let tag = json_field(json, "tag_name")?;
    let version = tag.strip_prefix('v').unwrap_or(tag).to_string();
    if version.split('.').count() != 3 || !version.split('.').all(|n| {
        n.bytes().all(|c| c.is_ascii_digit()) && n.parse::<u16>().is_ok()
    }) {
        return None;
    }
    let urls: Vec<&str> = json.match_indices("\"browser_download_url\":").filter_map(|(i, _)| json_field(&json[i..], "browser_download_url")).collect();
    let wanted = format!("https://github.com/{REPO}/releases/download/{tag}/Doga-Setup-{version}.exe");
    let installer = urls.iter().find(|u| **u == wanted)?.to_string();
    let signature = urls.iter().find(|u| **u == format!("{installer}.sig"))?.to_string();
    Some(Release { version, installer, signature })
}

// ------------------------------------------------------------------ the check

fn state_file(data: &Path) -> PathBuf {
    data.join("update.json")
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// No release to offer: either one without a signed setup, which is fine, or no release at all.
fn odd(body: &str) {
    if json_field(body, "tag_name").is_none() {
        note(Problem::Strange, Detail::None);
    }
}

/// Remembers when GitHub was asked, and its answer.
fn remember(data: &Path, latest: &str) {
    if let Err(e) = std::fs::write(state_file(data), format!("{{\"checked\":{},\"latest\":\"{latest}\"}}", now())) {
        note(Problem::Save, &e);
    }
}

fn notify(m: &Mpv, args: &[&str]) {
    let mut v = vec!["script-message-to", "doga", "doga-update"];
    v.extend_from_slice(args);
    let _ = m.command(&v);
}

/// Background thread: check at most daily; remember the result so a known update shows at
/// once on the next launch without asking the network again.
pub fn spawn_daily_check(m: Arc<Mpv>, data: PathBuf) {
    // the setups that brought this version (or an older one) are done with: don't leave them in TEMP
    std::thread::spawn(sweep);
    if PUBLIC_KEY.is_empty() {
        return;
    }
    if crate::read_settings(&data).contains("\"updates\":false") {
        return;
    }
    std::thread::spawn(move || {
        let saved = std::fs::read_to_string(state_file(&data)).unwrap_or_default();
        let last: u64 = saved.split("\"checked\":").nth(1).and_then(|s| s.split([',', '}']).next()).and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        let known = json_field(&saved, "latest").map(str::to_string);
        if let Some(v) = known.as_deref().filter(|v| is_newer(v, &current())) {
            std::thread::sleep(std::time::Duration::from_secs(2));
            notify(&m, &["available", v]);
        }
        // (a date in the future, from a clock that was wrong, counts as long ago)
        if now().abs_diff(last) < 24 * 3600 && std::env::var_os("DOGA_UPDATE_FORCE").is_none() {
            return;
        }
        std::thread::sleep(std::time::Duration::from_secs(8)); // never compete with startup
        let url = format!("https://api.github.com/repos/{REPO}/releases/latest");
        let body = match https_get(&url, Some("application/vnd.github+json"), |_, _| {}) {
            Ok(b) => b,
            Err(e) => {
                e.noted();
                return;
            }
        };
        let body = String::from_utf8_lossy(&body);
        let Some(rel) = parse_release(&body) else { return odd(&body) };
        remember(&data, &rel.version);
        if is_newer(&rel.version, &current()) && known.as_deref() != Some(rel.version.as_str()) {
            notify(&m, &["available", &rel.version]);
        }
    });
}

/// Settings › About › "Check now": always asks, always answers (available / current / error).
pub fn spawn_check_now(m: Arc<Mpv>, data: PathBuf) {
    std::thread::spawn(move || {
        let url = format!("https://api.github.com/repos/{REPO}/releases/latest");
        let body = match https_get(&url, Some("application/vnd.github+json"), |_, _| {}) {
            Ok(b) => b,
            Err(e) => return notify(&m, &["error", &fill("couldn't reach GitHub ({why})", &[("why", &e.noted())])]),
        };
        let body = String::from_utf8_lossy(&body);
        match parse_release(&body) {
            Some(rel) => {
                remember(&data, &rel.version);
                if is_newer(&rel.version, &current()) {
                    notify(&m, &["available", &rel.version]);
                } else {
                    notify(&m, &["current", &current()]);
                }
            }
            None => {
                odd(&body);
                notify(&m, &["current", &current()]);
            }
        }
    });
}

// The staging directory is new for each attempt. Keep the directory and
// the checked file open without delete sharing until CreateProcess returns.
fn stage(parent: &Path, version: &str, data: &[u8]) -> std::io::Result<(PathBuf, std::fs::File, std::fs::File)> {
    use std::fs::{self, OpenOptions};
    use std::io::{Read, Write};
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    const OPEN_REPARSE_POINT: u32 = 0x00200000;
    const BACKUP_SEMANTICS: u32 = 0x02000000;
    let refused = || std::io::Error::from(std::io::ErrorKind::InvalidData);
    if version.split('.').count() != 3 || !version.split('.').all(|n| n.bytes().all(|c| c.is_ascii_digit()) && n.parse::<u16>().is_ok()) {
        return Err(refused());
    }
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
    let dir = parent.canonicalize()?.join(format!("doga-update-{}-{stamp}", std::process::id()));
    fs::create_dir(&dir)?;
    let folder = OpenOptions::new().access_mode(0).share_mode(3)
        .custom_flags(OPEN_REPARSE_POINT | BACKUP_SEMANTICS).open(&dir)?;
    let meta = folder.metadata()?;
    if !meta.is_dir() || meta.file_attributes() & 0x400 != 0 {
        return Err(refused());
    }
    let exe = dir.join(format!("Doga-Setup-{version}.exe"));
    {
        let mut out = OpenOptions::new().create_new(true).write(true).share_mode(0).open(&exe)?;
        out.write_all(data)?;
        out.sync_all()?;
    }
    let mut held = OpenOptions::new().read(true).share_mode(1).custom_flags(OPEN_REPARSE_POINT).open(&exe)?;
    let meta = held.metadata()?;
    if !meta.is_file() || meta.file_attributes() & 0x400 != 0 || meta.len() != data.len() as u64 {
        return Err(refused());
    }
    let mut buf = vec![0u8; 64 << 10];
    for part in data.chunks(buf.len()) {
        held.read_exact(&mut buf[..part.len()])?;
        if &buf[..part.len()] != part {
            return Err(refused());
        }
    }
    Ok((exe, folder, held))
}

/// A version written as exactly three plain numbers ("0.15.0"), nothing else.
fn strict_version(v: &str) -> Option<(u32, u32, u32)> {
    let mut it = v.split('.').map(|n| (!n.is_empty() && n.len() <= 5 && n.bytes().all(|c| c.is_ascii_digit())).then(|| n.parse().ok()).flatten());
    let v = (it.next()??, it.next()??, it.next()??);
    it.next().is_none().then_some(v)
}

/// Clears away what earlier updates, setups and uninstallers left in the temporary folders.
fn sweep() {
    for dir in crate::explorer::temp_dirs() {
        sweep_staged(&dir, parse_version(VERSION).unwrap_or_default());
        crate::setup::sweep_unpacked(&dir, std::time::Duration::from_secs(3600));
    }
}

/// Remove Dōga's own staging folders from earlier updates, and only those: a real folder (not a
/// link) named exactly `doga-update-<number>-<number>`, holding nothing but one real
/// `Doga-Setup-x.y.z.exe` that isn't newer than this version. And the files an update had to move out of the way because Windows
/// was using them (`explorer::clear_away`): real files named `doga-uninstalled-<number>.tmp`.
/// Anything else is left alone.
fn sweep_staged(parent: &Path, current: (u32, u32, u32)) {
    use std::os::windows::fs::MetadataExt;
    const LINK: u32 = 0x400; // FILE_ATTRIBUTE_REPARSE_POINT
    let numbers = |s: &str| !s.is_empty() && s.len() <= 40 && s.bytes().all(|c| c.is_ascii_digit());
    let Ok(entries) = std::fs::read_dir(parent) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_str().and_then(|n| n.strip_prefix("doga-uninstalled-")?.strip_suffix(".tmp")).is_some_and(numbers) {
            if std::fs::symlink_metadata(entry.path()).is_ok_and(|m| m.is_file() && m.file_attributes() & LINK == 0) {
                let _ = std::fs::remove_file(entry.path());
            }
            continue;
        }
        let Some(rest) = name.to_str().and_then(|n| n.strip_prefix("doga-update-")) else { continue };
        if !rest.split_once('-').is_some_and(|(a, b)| numbers(a) && numbers(b)) {
            continue;
        }
        let dir = entry.path();
        if !std::fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir() && m.file_attributes() & LINK == 0) {
            continue;
        }
        let Ok(inside) = std::fs::read_dir(&dir) else { continue };
        let inside: Vec<_> = inside.take(2).collect();
        let [Ok(setup)] = &inside[..] else { continue };
        let setup_name = setup.file_name();
        let version = setup_name.to_str().and_then(|n| n.strip_prefix("Doga-Setup-")?.strip_suffix(".exe")).and_then(strict_version);
        if !version.is_some_and(|v| v <= current) {
            continue;
        }
        let file = setup.path();
        if !std::fs::symlink_metadata(&file).is_ok_and(|m| m.is_file() && m.file_attributes() & LINK == 0) {
            continue;
        }
        // a setup that is still running keeps its file, and the folder stays until next time
        if std::fs::remove_file(&file).is_ok() {
            let _ = std::fs::remove_dir(&dir); // only if empty
        }
    }
}

#[test]
fn only_old_staging_folders_of_doga_are_swept() {
    use std::fs;
    let root = std::env::temp_dir().join(format!("doga-sweep-test-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir(&root).unwrap();
    let put = |dir: &str, files: &[&str]| {
        let d = root.join(dir);
        fs::create_dir(&d).unwrap();
        for f in files {
            fs::write(d.join(f), b"sample").unwrap();
        }
    };
    put("doga-update-12-345", &["Doga-Setup-0.15.0.exe"]); // this version: swept
    put("doga-update-12-346", &["Doga-Setup-0.14.0.exe"]); // older: swept
    put("doga-update-12-347", &["Doga-Setup-0.16.0.exe"]); // newer: kept
    put("doga-update-12-348", &["Doga-Setup-0.15.0.exe", "note.txt"]); // something else in it: kept
    put("doga-update-12-349", &["note.txt"]);
    put("doga-update-12-x", &["Doga-Setup-0.14.0.exe"]); // not the exact name
    put("doga-update-12-350-1", &["Doga-Setup-0.14.0.exe"]);
    put("other-update-12-351", &["Doga-Setup-0.14.0.exe"]);
    put("doga-update-12-352", &["Doga-Setup-0.14.0.1.exe"]); // not a version we write
    put("doga-update-12-353", &["Doga-Setup-0.14.0.exe.txt"]);
    put("target", &["Doga-Setup-0.14.0.exe"]);
    // a link with the right name, pointing at a folder holding an old setup: neither is touched
    let link = root.join("doga-update-12-354");
    let made = std::process::Command::new("cmd").args(["/c", "mklink", "/J"]).arg(&link).arg(root.join("target"))
        .stdout(std::process::Stdio::null()).status().is_ok_and(|s| s.success());
    for f in ["doga-uninstalled-123.tmp", "doga-uninstalled-12x.tmp", "other-uninstalled-123.tmp"] {
        fs::write(root.join(f), b"sample").unwrap();
    }
    fs::create_dir(root.join("doga-uninstalled-124.tmp")).unwrap();
    sweep_staged(&root, (0, 15, 0));
    let left = |d: &str| root.join(d).exists();
    assert!(!left("doga-uninstalled-123.tmp"));
    assert!(left("doga-uninstalled-12x.tmp") && left("other-uninstalled-123.tmp") && left("doga-uninstalled-124.tmp"));
    assert!(!left("doga-update-12-345") && !left("doga-update-12-346"));
    for d in ["doga-update-12-347", "doga-update-12-348", "doga-update-12-349", "doga-update-12-x", "doga-update-12-350-1",
        "other-update-12-351", "doga-update-12-352", "doga-update-12-353"] {
        assert!(left(d), "{d} was removed");
    }
    assert!(root.join("target").join("Doga-Setup-0.14.0.exe").exists());
    if made {
        assert!(link.exists());
        fs::remove_dir(&link).unwrap(); // the junction only
    }
    assert_eq!(strict_version("0.15.0"), Some((0, 15, 0)));
    for bad in ["0.15", "0.15.0.1", "0.15.x", "v0.15.0", "0..1", "+1.0.0", "1.0.0 "] {
        assert_eq!(strict_version(bad), None, "{bad}");
    }
    fs::remove_dir_all(&root).unwrap();
}

#[test]
fn staged_bytes_stay_locked_and_distinct() {
    use std::fs::{self, OpenOptions};
    let root = std::env::temp_dir().join(format!("doga-stage-test-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir(&root).unwrap();
    let name = "99.0.0";
    assert!(stage(&root, "not-a-setup", b"sample").is_err());
    {
        let (one, _dir, _held) = stage(&root, name, b"sample one").unwrap();
        let (two, _other_dir, _other) = stage(&root, name, b"sample two").unwrap();
        assert_ne!(one, two);
        assert_eq!(fs::read(&one).unwrap(), b"sample one");
        assert_eq!(fs::read(&two).unwrap(), b"sample two");
        assert_eq!(OpenOptions::new().write(true).open(&one).unwrap_err().raw_os_error(), Some(32));
    }
    fs::remove_dir_all(&root).unwrap(); // the test leaves nothing in TEMP
}

/// User clicked "Update": download, verify, hand over to the installer, quit.
pub fn spawn_install(m: Arc<Mpv>) {
    static BUSY: Mutex<()> = Mutex::new(());
    std::thread::spawn(move || {
        // one at a time: two would write the same file
        let Ok(_busy) = BUSY.try_lock() else { return };
        let fail = |m: &Mpv, why: &str| notify(m, &["error", why]);
        let url = format!("https://api.github.com/repos/{REPO}/releases/latest");
        let answer = https_get(&url, Some("application/vnd.github+json"), |_, _| {});
        let rel = match answer.and_then(|b| parse_release(&String::from_utf8_lossy(&b)).ok_or_else(|| Fault::strange(tr("no release")))) {
            Ok(r) => r,
            Err(e) => {
                e.noted();
                return fail(&m, tr("couldn't reach GitHub"));
            }
        };
        if !is_newer(&rel.version, &current()) {
            return notify(&m, &["current", &current()]);
        }
        let mut last_pct = u64::MAX;
        let exe = match https_get(&rel.installer, None, |done, total| {
            let pct = if total > 0 { done * 100 / total } else { 0 };
            if pct / 5 != last_pct / 5 {
                last_pct = pct;
                notify(&m, &["downloading", &rel.version, &pct.to_string()]);
            }
        }) {
            Ok(b) => b,
            Err(e) => return fail(&m, &fill("download failed ({why})", &[("why", &e.noted())])),
        };
        let sig = match https_get(&rel.signature, None, |_, _| {}) {
            Ok(b) => b,
            Err(e) => {
                e.noted();
                return fail(&m, tr("signature missing"));
            }
        };
        notify(&m, &["verifying", &rel.version]);
        if !sys::ecdsa_verify(PUBLIC_KEY, &exe, &sig) {
            note(Problem::Refused, Detail::None);
            return fail(&m, tr("signature check failed, so nothing was installed"));
        }
        let (path, _folder, _held) = match stage(&std::env::temp_dir(), &rel.version, &exe) {
            Ok(held) => held,
            Err(e) => {
                note(Problem::Disk, &e);
                return fail(&m, tr("couldn't save the installer"));
            }
        };
        // The signature says who made it, not when: an old setup must not come back as a new one.
        if sys::file_version(&path) != parse_version(&rel.version) {
            note(Problem::Refused, Detail::None);
            return fail(&m, tr("it isn't the version it says it is, so nothing was installed"));
        }
        if std::env::var_os("DOGA_UPDATE_DRYRUN").is_some() {
            return notify(&m, &["verified", &rel.version]);
        }
        if let Err(e) = quietly(|| std::process::Command::new(&path).arg("--update").spawn()) {
            note(Problem::SetupStart, &e);
            return fail(&m, tr("couldn't start the installer"));
        }
        crate::ipc::stay_closed();
        let _ = m.command(&["quit"]);
    });
}

// ------------------------------------------------------------------ release tooling

fn key_path() -> Option<PathBuf> {
    std::env::var_os("USERPROFILE").map(|p| PathBuf::from(p).join(".doga-release").join("update.key"))
}

/// `doga.exe --gen-update-key <project root>`: new signing key. The private half goes to
/// %USERPROFILE%\.doga-release\update.key (never in the repo), the public half to
/// assets/update.pub (committed, built into the exe).
pub fn gen_key(root: &Path) -> Result<(), String> {
    let kp = key_path().ok_or("no USERPROFILE")?;
    if kp.exists() {
        return Err(format!("{} already exists; refusing to overwrite it", kp.display()));
    }
    let (private, public) = sys::ecdsa_generate().ok_or("key generation failed")?;
    std::fs::create_dir_all(kp.parent().unwrap()).map_err(|e| e.to_string())?;
    std::fs::write(&kp, private).map_err(|e| e.to_string())?;
    std::fs::write(root.join("assets").join("update.pub"), public).map_err(|e| e.to_string())?;
    eprintln!("private key: {} (back this up; never commit it)", kp.display());
    eprintln!("public key:  assets/update.pub");
    Ok(())
}

/// `doga.exe --sign <file>`: write <file>.sig with the release key.
pub fn sign(file: &Path) -> Result<(), String> {
    let kp = key_path().ok_or("no USERPROFILE")?;
    let private = std::fs::read(&kp).map_err(|_| format!("no signing key at {}", kp.display()))?;
    let data = std::fs::read(file).map_err(|e| e.to_string())?;
    let sig = sys::ecdsa_sign(&private, &data).ok_or("signing failed")?;
    let out = PathBuf::from(format!("{}.sig", file.display()));
    std::fs::write(&out, &sig).map_err(|e| e.to_string())?;
    if !PUBLIC_KEY.is_empty() && !sys::ecdsa_verify(PUBLIC_KEY, &data, &sig) {
        return Err("signature doesn't match the public key built into this exe".into());
    }
    eprintln!("wrote {}", out.display());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_version_inside() {
        assert_eq!(sys::file_version(Path::new(r"C:\Windows\System32\notepad.exe")).map(|v| v.0), Some(10));
        assert_eq!(sys::file_version(Path::new("Cargo.toml")), None);
        // The setups made here: the old one says what it is, whatever a release calls it.
        let setup = Path::new("dist/Doga-Setup-0.11.0.exe");
        if setup.exists() {
            assert_eq!(sys::file_version(setup), Some((0, 11, 0)));
        }
    }

    #[test]
    fn versions() {
        assert!(is_newer("0.2.0", "0.1.0"));
        assert!(is_newer("v1.0.0", "0.9.9"));
        assert!(is_newer("0.1.10", "0.1.9"));
        assert!(!is_newer("0.1.0", "0.1.0"));
        assert!(!is_newer("0.0.9", "0.1.0"));
        assert!(!is_newer("garbage", "0.1.0"));
    }

    // Network: read-only GET of the public "latest release" JSON. Run with --ignored.
    #[test]
    #[ignore]
    fn live_latest_release_fetch() {
        let url = format!("https://api.github.com/repos/{REPO}/releases/latest");
        let body = https_get(&url, Some("application/vnd.github+json"), |_, _| {}).expect("GitHub reachable over WinHTTP");
        let json = String::from_utf8_lossy(&body);
        let tag = json_field(&json, "tag_name").expect("tag_name present");
        eprintln!("latest release on GitHub: {tag}; signed installer: {}", parse_release(&json).is_some());
    }

    #[test]
    fn picks_signed_installer_from_release_json() {
        let json = r#"{"tag_name":"v0.2.0","assets":[
            {"name":"Doga-Setup-0.2.0.exe","browser_download_url":"https://github.com/invictus-1/Doga/releases/download/v0.2.0/Doga-Setup-0.2.0.exe"},
            {"name":"Doga-Setup-0.2.0.exe.sig","browser_download_url":"https://github.com/invictus-1/Doga/releases/download/v0.2.0/Doga-Setup-0.2.0.exe.sig"}]}"#;
        let r = parse_release(json).unwrap();
        assert_eq!(r.version, "0.2.0");
        assert!(r.installer.ends_with("Doga-Setup-0.2.0.exe"));
        assert!(r.signature.ends_with("Doga-Setup-0.2.0.exe.sig"));
        for text in [json.replace("invictus-1", "elsewhere"), json.replace("Doga-Setup-0.2.0", "Doga-Setup-0.2.1"),
                     json.replace("0.2.0", "0.2.0.7"), json.replace("https:", "http:")] {
            assert!(parse_release(&text).is_none());
        }
        // no signature asset → no update offered
        let unsigned = r#"{"tag_name":"v0.2.0","assets":[{"browser_download_url":"https://x/Doga-Setup-0.2.0.exe"}]}"#;
        assert!(parse_release(unsigned).is_none());
    }
}
