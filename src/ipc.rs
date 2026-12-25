// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! One Dōga window, and drops that know where they landed.
//!
//! Single instance: the first Dōga owns a named mutex and an invisible message-only window
//! ("DogaIPC"). A second launch finds it, hands over its files with WM_COPYDATA (or just asks
//! it to come forward), and exits. Several files opened at once from Explorer arrive within a
//! moment of each other and are queued as one playlist instead of replacing each other.
//! A launch that reaches a Dōga that is closing isn't lost: that one opens Dōga again for it.
//!
//! Drops: mpv's own drag-and-drop is off; the player window is subclassed to accept
//! WM_DROPFILES, so the UI gets the drop point and can insert into the playlist where the
//! files were released.

use std::ffi::{c_void, OsStr, OsString};
use std::os::windows::ffi::OsStringExt;
use std::sync::mpsc::Sender;
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::Instant;

use crate::access;
use crate::mpv::Mpv;
use crate::win::wide;

type Hwnd = *mut c_void;

#[repr(C)]
struct CopyData {
    tag: usize,
    size: u32,
    data: *const c_void,
}

#[repr(C)]
struct WndClassW {
    style: u32,
    proc_: unsafe extern "system" fn(Hwnd, u32, usize, isize) -> isize,
    cls_extra: i32,
    wnd_extra: i32,
    instance: *mut c_void,
    icon: *mut c_void,
    cursor: *mut c_void,
    background: *mut c_void,
    menu: *const u16,
    class_name: *const u16,
}

#[repr(C)]
struct Msg {
    hwnd: Hwnd,
    msg: u32,
    w: usize,
    l: isize,
    time: u32,
    pt: [i32; 2],
    private: u32,
}

#[link(name = "user32")]
extern "system" {
    fn RegisterClassW(c: *const WndClassW) -> u16;
    fn CreateWindowExW(ex: u32, cls: *const u16, title: *const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: Hwnd, menu: *mut c_void, inst: *mut c_void, param: *mut c_void) -> Hwnd;
    fn DefWindowProcW(h: Hwnd, m: u32, w: usize, l: isize) -> isize;
    fn GetMessageW(m: *mut Msg, h: Hwnd, a: u32, b: u32) -> i32;
    fn DispatchMessageW(m: *const Msg) -> isize;
    fn FindWindowExW(parent: Hwnd, after: Hwnd, cls: *const u16, title: *const u16) -> Hwnd;
    fn SendMessageTimeoutW(h: Hwnd, m: u32, w: usize, l: isize, flags: u32, timeout: u32, result: *mut usize) -> isize;
    fn GetWindowThreadProcessId(h: Hwnd, pid: *mut u32) -> u32;
    fn AllowSetForegroundWindow(pid: u32) -> i32;
    fn SetForegroundWindow(h: Hwnd) -> i32;
    fn ShowWindow(h: Hwnd, cmd: i32) -> i32;
    fn IsIconic(h: Hwnd) -> i32;
    fn IsWindowVisible(h: Hwnd) -> i32;
    fn SetWindowLongPtrW(h: Hwnd, idx: i32, v: isize) -> isize;
    fn GetWindowLongPtrW(h: Hwnd, idx: i32) -> isize;
    fn CallWindowProcW(prev: isize, h: Hwnd, m: u32, w: usize, l: isize) -> isize;
    fn PostMessageW(h: Hwnd, m: u32, w: usize, l: isize) -> i32;
    fn DestroyWindow(h: Hwnd) -> i32;
    fn IsWindow(h: Hwnd) -> i32;
    fn GetMessageTime() -> i32;
    fn InSendMessage() -> i32;
    fn PeekMessageW(m: *mut Msg, h: Hwnd, a: u32, b: u32, remove: u32) -> i32;
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateMutexW(sa: *const c_void, owner: i32, name: *const u16) -> *mut c_void;
    fn GetLastError() -> u32;
    fn CloseHandle(h: *mut c_void) -> i32;
    fn GetTickCount() -> u32;
    fn GetModuleHandleW(n: *const u16) -> *mut c_void;
}

#[link(name = "shell32")]
extern "system" {
    fn DragAcceptFiles(h: Hwnd, accept: i32);
    fn DragQueryFileW(drop: *mut c_void, i: u32, buf: *mut u16, n: u32) -> u32;
    fn DragQueryPoint(drop: *mut c_void, pt: *mut [i32; 2]) -> i32;
    fn DragFinish(drop: *mut c_void);
}

#[link(name = "ole32")]
extern "system" {
    fn RevokeDragDrop(h: Hwnd) -> i32;
}

const HWND_MESSAGE: isize = -3;
const WM_CLOSE: u32 = 0x0010;
const WM_QUERYENDSESSION: u32 = 0x0011;
const WM_ENDSESSION: u32 = 0x0016;
const WM_SETTINGCHANGE: u32 = 0x001A;
const WM_COPYDATA: u32 = 0x004A;
const WM_DROPFILES: u32 = 0x0233;
const WM_TAKE_DROPS: u32 = 0x8000 + 0x44; // WM_APP + 'D'
const WM_STOP_TAKING: u32 = 0x8000 + 0x45;
const TAG: usize = 0x444F_4741; // "DOGA"

/// Launches this close together are one selection in Explorer.
pub const TOGETHER_MS: u32 = 800;

pub enum Event {
    WindowChanged,
    /// Files from another launch (empty: just come to the front).
    Open(Vec<String>),
    /// Files dropped on the player window at client (x, y).
    Drop(i32, i32, Vec<String>),
}

static TX: OnceLock<Mutex<Sender<Event>>> = OnceLock::new();
static PREV_PROC: OnceLock<isize> = OnceLock::new();

fn send(e: Event) {
    if let Some(tx) = TX.get() {
        let _ = tx.lock().map(|t| t.send(e));
    }
}

/// "Dōga is running": kept for as long as this one takes other launches.
static RUNNING: Mutex<isize> = Mutex::new(0);
static LISTENER: AtomicIsize = AtomicIsize::new(0);

/// Counts this Dōga as running. False when another one is: then it only does with `anyway`.
fn claim(anyway: bool) -> bool {
    let name = wide(OsStr::new(r"Local\DogaPlayerSingleInstance"));
    let h = unsafe { CreateMutexW(std::ptr::null(), 0, name.as_ptr()) };
    let first = h.is_null() || unsafe { GetLastError() } != 183; // ERROR_ALREADY_EXISTS
    if first || anyway {
        *lock(&RUNNING) = h as isize;
    } else {
        unsafe { CloseHandle(h) };
    }
    first
}

pub enum Launch {
    /// No other Dōga is open.
    First,
    /// The open Dōga has the files now.
    Handed,
    /// Another Dōga is open and doesn't answer.
    Alone,
}

/// One window: hands the files to the open Dōga, if there is one. Waits briefly for one that is
/// just starting, and takes the place of one that closes meanwhile.
pub fn launch(files: &[String]) -> Launch {
    let came = unsafe { GetTickCount() };
    let cls = wide(OsStr::new("DogaIPC"));
    let payload: Vec<u16> = files.join("\0").encode_utf16().chain(std::iter::once(0)).collect();
    let t0 = std::time::Instant::now();
    loop {
        let late = t0.elapsed().as_secs_f32() > 4.0;
        if claim(late) {
            return Launch::First;
        }
        let target = unsafe { FindWindowExW(HWND_MESSAGE as Hwnd, std::ptr::null_mut(), cls.as_ptr(), std::ptr::null()) };
        if !target.is_null() {
            if hand_over(target, came, &payload) {
                return Launch::Handed;
            }
            if unsafe { IsWindow(target) } != 0 {
                return if claim(true) { Launch::First } else { Launch::Alone };
            }
        }
        if late {
            return Launch::Alone;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

fn hand_over(target: Hwnd, came: u32, payload: &[u16]) -> bool {
    let mut pid = 0u32;
    unsafe {
        GetWindowThreadProcessId(target, &mut pid);
        AllowSetForegroundWindow(pid);
    }
    let cds = CopyData { tag: TAG, size: (payload.len() * 2) as u32, data: payload.as_ptr() as *const c_void };
    let mut res = 0usize;
    unsafe { SendMessageTimeoutW(target, WM_COPYDATA, came as usize, &cds as *const CopyData as isize, 0x2, 4000, &mut res) != 0 }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

// ------------------------------------------------------------------ launches that meet the close

/// A launch that was handed over, and when it began (Windows' tick count).
struct Start {
    came: u32,
    files: Vec<String>,
}

static STARTS: Mutex<Vec<Start>> = Mutex::new(Vec::new());
/// When the person last asked this window for something (bit 32: ever). The last time before Dōga
/// closes is when the close was asked for.
static ASKED: AtomicU64 = AtomicU64::new(0);
static CLOSING: AtomicBool = AtomicBool::new(false);
static STAY_CLOSED: AtomicBool = AtomicBool::new(false);

/// Older launches have long been answered: whatever closes Dōga now has nothing to do with them.
const FORGET_MS: u32 = 30_000;

/// Whether `a` came before `b`. The tick count starts over every 49 days.
fn before(a: u32, b: u32) -> bool {
    (a.wrapping_sub(b) as i32) < 0
}

fn remember_start(came: u32, files: Vec<String>) {
    let mut starts = lock(&STARTS);
    starts.retain(|s| came.wrapping_sub(s.came) < FORGET_MS);
    starts.push(Start { came, files });
}

/// Runs on the window's own thread, for a key, a click or a close. On a busy PC Windows delivers a
/// later launch before an earlier close, so what counts is when it was asked for, not when it got here.
unsafe fn asked() {
    if !CLOSING.load(SeqCst) {
        let at = if InSendMessage() != 0 { GetTickCount() } else { GetMessageTime() as u32 };
        ASKED.store(1 << 32 | at as u64, SeqCst);
    }
}

/// The window's X was pressed, so Dōga is about to go.
pub fn closing() -> bool {
    CLOSING.load(SeqCst)
}

/// The setup replaces Dōga next and opens it itself, or Windows is shutting down.
pub fn stay_closed() {
    STAY_CLOSED.store(true, SeqCst);
}

/// What the launches that came after the close wanted, as one command line. None: there were none.
/// Files opened together stay one playlist, as in `ipc_loop`.
fn left_behind(starts: &[Start], asked: Option<u32>, now: u32) -> Option<Vec<String>> {
    let mut any = false;
    let (mut files, mut settings, mut last) = (Vec::new(), false, None::<u32>);
    for s in starts.iter().filter(|s| now.wrapping_sub(s.came) < FORGET_MS && !asked.is_some_and(|a| before(s.came, a))) {
        any = true;
        settings |= s.files.first().is_some_and(|f| f == crate::SETTINGS);
        // full paths and addresses only: this goes on a command line
        let mut new: Vec<String> = s.files.iter().filter(|f| !f.starts_with('-')).cloned().collect();
        if new.is_empty() {
            continue;
        }
        if !last.is_some_and(|t| s.came.wrapping_sub(t) < TOGETHER_MS) {
            files.clear();
        }
        files.append(&mut new);
        last = Some(s.came);
    }
    if files.is_empty() && settings {
        files.push(crate::SETTINGS.into());
    }
    any.then_some(files)
}

/// The last thing Dōga does, once everything is saved: takes in the launches already on their way,
/// lets go of "Dōga is running", and opens Dōga again for a launch that would end with it.
pub fn finish() {
    let h = LISTENER.load(SeqCst);
    if h != 0 {
        let mut res = 0usize;
        unsafe { SendMessageTimeoutW(h as Hwnd, WM_STOP_TAKING, 0, 0, 0, 2000, &mut res) };
    }
    let running = std::mem::take(&mut *lock(&RUNNING));
    if running != 0 {
        unsafe { CloseHandle(running as *mut c_void) };
    }
    if STAY_CLOSED.load(SeqCst) {
        return;
    }
    let asked = Some(ASKED.load(SeqCst)).filter(|a| *a != 0).map(|a| a as u32);
    let Some(files) = left_behind(&lock(&STARTS), asked, unsafe { GetTickCount() }) else { return };
    let Ok(exe) = std::env::current_exe() else { return };
    if let Ok(child) = std::process::Command::new(exe).args(files).spawn() {
        unsafe { AllowSetForegroundWindow(child.id()) };
    }
}

unsafe extern "system" fn ipc_proc(h: Hwnd, m: u32, w: usize, l: isize) -> isize {
    if m == WM_COPYDATA && l != 0 {
        let cds = &*(l as *const CopyData);
        if cds.tag == TAG && !cds.data.is_null() {
            let n = cds.size as usize / 2;
            let s = std::slice::from_raw_parts(cds.data as *const u16, n);
            let files: Vec<String> = s
                .split(|&c| c == 0)
                .filter(|p| !p.is_empty())
                .map(|p| OsString::from_wide(p).to_string_lossy().into_owned())
                .collect();
            let came = if w == 0 { GetTickCount() } else { w as u32 };
            remember_start(came, files.clone());
            send(Event::Open(files));
            return 1;
        }
    }
    // launches that came before this one have been taken in by now
    if m == WM_STOP_TAKING {
        LISTENER.store(0, SeqCst);
        DestroyWindow(h);
        return 1;
    }
    DefWindowProcW(h, m, w, l)
}

/// Start listening for other launches. Events arrive on `tx`.
pub fn serve(tx: Sender<Event>) {
    let _ = TX.set(Mutex::new(tx));
    std::thread::spawn(|| unsafe {
        let inst = GetModuleHandleW(std::ptr::null());
        let cls = wide(OsStr::new("DogaIPC"));
        let wc = WndClassW {
            style: 0,
            proc_: ipc_proc,
            cls_extra: 0,
            wnd_extra: 0,
            instance: inst,
            icon: std::ptr::null_mut(),
            cursor: std::ptr::null_mut(),
            background: std::ptr::null_mut(),
            menu: std::ptr::null(),
            class_name: cls.as_ptr(),
        };
        RegisterClassW(&wc);
        let h = CreateWindowExW(0, cls.as_ptr(), cls.as_ptr(), 0, 0, 0, 0, 0, HWND_MESSAGE as Hwnd, std::ptr::null_mut(), inst, std::ptr::null_mut());
        if h.is_null() {
            return;
        }
        LISTENER.store(h as isize, SeqCst);
        let mut m: Msg = std::mem::zeroed();
        while GetMessageW(&mut m, std::ptr::null_mut(), 0, 0) > 0 {
            DispatchMessageW(&m);
        }
    });
}

/// Drop events only, without claiming the single-instance window (debug test runs).
pub fn serve_drops_only(tx: Sender<Event>) -> bool {
    TX.set(Mutex::new(tx)).is_ok()
}

/// The player window has been on the screen. Before that it is hidden because it isn't ready.
static SHOWN: AtomicBool = AtomicBool::new(false);

/// Bring the player window forward, restoring it if minimized, and showing it again if another
/// program hid it.
pub fn raise(hwnd: isize) {
    let h = hwnd as Hwnd;
    unsafe {
        if IsIconic(h) != 0 {
            ShowWindow(h, 9); // SW_RESTORE
        } else if SHOWN.load(SeqCst) && IsWindowVisible(h) == 0 {
            ShowWindow(h, 5); // SW_SHOW: as it was, maximized and fullscreen too
        }
        SetForegroundWindow(h);
    }
}

unsafe fn seen(h: Hwnd) {
    if !SHOWN.load(SeqCst) && IsWindowVisible(h) != 0 {
        SHOWN.store(true, SeqCst);
    }
}

static QUEUED: AtomicBool = AtomicBool::new(false);

pub fn window_sampled() {
    QUEUED.store(false, SeqCst);
}

unsafe extern "system" fn player_proc(h: Hwnd, m: u32, w: usize, l: isize) -> isize {
    let prev = *PREV_PROC.get().unwrap_or(&0);
    // a key, a mouse button (on the picture or the frame), a touch
    if matches!(m, 0x0100 | 0x0104 | 0x0201 | 0x0204 | 0x0207 | 0x020B | 0x00A1 | 0x0112 | 0x0240 | 0x0246) {
        asked();
    }
    match m {
        // a screen reader, or whatever else asks what is in the window
        access::WM_GETOBJECT => match access::ask(h, w, l) {
            Some(answer) => answer,
            None => CallWindowProcW(prev, h, m, w, l),
        },
        access::WM_NCDESTROY => {
            access::close(h);
            CallWindowProcW(prev, h, m, w, l)
        }
        WM_CLOSE => {
            asked();
            CLOSING.store(true, SeqCst);
            CallWindowProcW(prev, h, m, w, l)
        }
        // runs on the window's own thread, which OLE requires
        WM_TAKE_DROPS => {
            RevokeDragDrop(h);
            DragAcceptFiles(h, 1);
            0
        }
        0x0047 => { // WM_WINDOWPOSCHANGED, including Snap, minimize and maximize
            let result = CallWindowProcW(prev, h, m, w, l);
            seen(h);
            if !QUEUED.swap(true, SeqCst) {
                send(Event::WindowChanged);
            }
            result
        }
        WM_DROPFILES => {
            let drop = w as *mut c_void;
            let mut pt = [0i32; 2];
            DragQueryPoint(drop, &mut pt);
            let n = DragQueryFileW(drop, 0xFFFF_FFFF, std::ptr::null_mut(), 0);
            let mut files = Vec::new();
            for i in 0..n {
                let len = DragQueryFileW(drop, i, std::ptr::null_mut(), 0) as usize;
                let mut buf = vec![0u16; len + 1];
                DragQueryFileW(drop, i, buf.as_mut_ptr(), buf.len() as u32);
                files.push(OsString::from_wide(&buf[..len]).to_string_lossy().into_owned());
            }
            DragFinish(drop);
            send(Event::Drop(pt[0], pt[1], files));
            0
        }
        // Windows asks whether it may sign out or shut down: save already, there may be little time later
        WM_QUERYENDSESSION => {
            save();
            CallWindowProcW(prev, h, m, w, l)
        }
        // Windows signs out or shuts down, and ends Dōga without its usual way out
        WM_ENDSESSION if w != 0 => {
            stay_closed();
            wait_saved();
            crate::problems::finish();
            CallWindowProcW(prev, h, m, w, l)
        }
        // Windows switched between light and dark: the engine's title bar went along
        WM_SETTINGCHANGE => {
            let r = CallWindowProcW(prev, h, m, w, l);
            crate::title_bar::refresh();
            r
        }
        _ => CallWindowProcW(prev, h, m, w, l),
    }
}

/// The engine, for the saves at a shutdown.
static ENGINE: OnceLock<Arc<Mpv>> = OnceLock::new();
/// The last save asked for (its number, and when), and the last one the page said is done.
static SAVE: Mutex<(u64, Option<Instant>)> = Mutex::new((0, None));
static SAVED: AtomicU64 = AtomicU64::new(0);

/// Has the page save the place, the list and the settings (doga.lua, `doga-save`). Never on the window's own
/// thread: the engine may be waiting for that one.
fn save() {
    let n = {
        let mut last = lock(&SAVE);
        *last = (last.0 + 1, Some(Instant::now()));
        last.0
    };
    std::thread::spawn(move || {
        if let Some(m) = ENGINE.get() {
            let _ = m.command(&["script-message-to", "doga", "doga-save", &n.to_string()]);
        }
    });
}

/// The page saved everything (`doga-saved`).
pub fn saved(n: u64) {
    SAVED.fetch_max(n, SeqCst);
}

/// Waits until the save made at Windows' question is done, or a new one if that was a while ago. Windows
/// gives a program five seconds before it calls it hung.
unsafe fn wait_saved() {
    let t0 = Instant::now();
    if !lock(&SAVE).1.is_some_and(|t| t.elapsed().as_secs() < 3) {
        save();
    }
    let n = lock(&SAVE).0;
    let mut m: Msg = std::mem::zeroed();
    while SAVED.load(SeqCst) < n && t0.elapsed().as_secs() < 4 {
        // the engine asks this thread for things on the way, by sent messages: this answers only those
        PeekMessageW(&mut m, std::ptr::null_mut(), 0, 0, 0x0040_0000); // PM_NOREMOVE | PM_QS_SENDMESSAGE
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// Route file drops on the player window to us (call once its window exists), and what Windows says as it
/// shuts down.
pub fn take_drops(hwnd: isize, engine: Arc<Mpv>) {
    access::of(engine.clone(), "doga");
    let _ = ENGINE.set(engine);
    if PREV_PROC.get().is_some() || hwnd == 0 {
        return;
    }
    let h = hwnd as Hwnd;
    unsafe {
        // record the original procedure before ours can receive anything
        let prev = GetWindowLongPtrW(h, -4); // GWLP_WNDPROC
        if prev == 0 || PREV_PROC.set(prev).is_err() {
            return;
        }
        SetWindowLongPtrW(h, -4, player_proc as *const () as isize);
        seen(h);
        PostMessageW(h, WM_TAKE_DROPS, 0, 0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn start(came: u32, files: &[&str]) -> Start {
        Start { came, files: files.iter().map(|f| f.to_string()).collect() }
    }
    fn left(starts: &[Start], asked: Option<u32>, now: u32) -> Option<String> {
        left_behind(starts, asked, now).map(|f| f.join("|"))
    }

    #[test]
    fn a_launch_after_the_close_opens_again() {
        let video = [start(1040, &[r"C:\v\two.mkv"])];
        assert_eq!(left(&video, Some(1000), 3000).as_deref(), Some(r"C:\v\two.mkv"));
        // in the same tick, and with a close that nothing noted (the window had only just come)
        assert_eq!(left(&video, Some(1040), 3000).as_deref(), Some(r"C:\v\two.mkv"));
        assert_eq!(left(&video, None, 3000).as_deref(), Some(r"C:\v\two.mkv"));
        // without a video it simply opens
        assert_eq!(left(&[start(1040, &[])], Some(1000), 3000).as_deref(), Some(""));
        // the clock started over in between
        assert_eq!(left(&[start(5, &["a"])], Some(u32::MAX - 5), 900).as_deref(), Some("a"));
    }

    #[test]
    fn a_launch_before_the_close_stays_closed() {
        assert_eq!(left(&[], Some(1000), 3000), None);
        assert_eq!(left(&[start(900, &["a"])], Some(1000), 3000), None);
        assert_eq!(left(&[start(u32::MAX - 5, &["a"])], Some(5), 900), None);
        assert_eq!(left(&[start(1000, &["a"])], None, 1000 + FORGET_MS), None);
    }

    #[test]
    fn several_launches_after_the_close() {
        let s = |later| [start(900, &["old"]), start(1040, &["a"]), start(1100, &["b", "c"]), start(later, &["d"])];
        assert_eq!(left(&s(1200), Some(1000), 3000).as_deref(), Some("a|b|c|d"));
        assert_eq!(left(&s(2500), Some(1000), 3000).as_deref(), Some("d"));
        assert_eq!(left(&[start(1040, &["a"]), start(1900, &[])], Some(1000), 3000).as_deref(), Some("a"));
        assert_eq!(left(&[start(1040, &[crate::SETTINGS])], Some(1000), 3000).as_deref(), Some(crate::SETTINGS));
        // nothing that could be taken for one of Dōga's own switches
        assert_eq!(left(&[start(1040, &["--uninstall", "--quiet"])], Some(1000), 3000).as_deref(), Some(""));
    }
}
