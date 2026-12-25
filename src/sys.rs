// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Win32 pieces for the installer: compression, registry, shortcuts, known folders,
//! folder picker, shell notifications. Declared by hand (no dependencies).

use std::ffi::{c_void, OsStr, OsString};
use std::os::windows::ffi::OsStringExt;
use std::path::{Path, PathBuf};

use crate::win::wide;
use crate::words::tr;

type Handle = *mut c_void;
type Hkey = isize;
const HKCU: Hkey = 0x8000_0001u32 as i32 as isize;

#[repr(C)]
struct Guid(u32, u16, u16, [u8; 8]);

#[link(name = "cabinet")]
extern "system" {
    fn CreateCompressor(algo: u32, alloc: *const c_void, h: *mut Handle) -> i32;
    fn Compress(h: Handle, src: *const u8, n: usize, dst: *mut u8, cap: usize, out: *mut usize) -> i32;
    fn CloseCompressor(h: Handle) -> i32;
    fn CreateDecompressor(algo: u32, alloc: *const c_void, h: *mut Handle) -> i32;
    fn Decompress(h: Handle, src: *const u8, n: usize, dst: *mut u8, cap: usize, out: *mut usize) -> i32;
    fn CloseDecompressor(h: Handle) -> i32;
}

#[link(name = "advapi32")]
extern "system" {
    fn RegCreateKeyExW(k: Hkey, sub: *const u16, r: u32, class: *const u16, opts: u32, sam: u32, sa: *const c_void, out: *mut Hkey, disp: *mut u32) -> i32;
    fn RegSetValueExW(k: Hkey, name: *const u16, r: u32, ty: u32, data: *const u8, n: u32) -> i32;
    fn RegCloseKey(k: Hkey) -> i32;
    fn RegDeleteTreeW(k: Hkey, sub: *const u16) -> i32;
    fn RegDeleteKeyValueW(k: Hkey, sub: *const u16, name: *const u16) -> i32;
    fn RegGetValueW(k: Hkey, sub: *const u16, name: *const u16, flags: u32, ty: *mut u32, data: *mut c_void, n: *mut u32) -> i32;
}

#[link(name = "ole32")]
extern "system" {
    fn CoInitializeEx(r: *const c_void, flags: u32) -> i32;
    fn CoCreateInstance(clsid: *const Guid, outer: *const c_void, ctx: u32, iid: *const Guid, out: *mut *mut c_void) -> i32;
    fn CoTaskMemFree(p: *mut c_void);
}

#[link(name = "shell32")]
extern "system" {
    fn SHChangeNotify(event: i32, flags: u32, a: *const c_void, b: *const c_void);
    fn SHGetKnownFolderPath(id: *const Guid, flags: u32, token: Handle, out: *mut *mut u16) -> i32;
    fn IsUserAnAdmin() -> i32;
    fn ShellExecuteW(hwnd: *mut c_void, op: *const u16, file: *const u16, params: *const u16, dir: *const u16, show: i32) -> isize;
}

#[link(name = "kernel32")]
extern "system" {
    fn GetModuleHandleW(name: *const u16) -> *mut c_void;
    fn FreeLibrary(m: *mut c_void) -> i32;
    fn SetDllDirectoryW(dir: *const u16) -> i32;
    fn LoadLibraryExW(name: *const u16, file: *mut c_void, flags: u32) -> *mut c_void;
    fn FindResourceW(m: *mut c_void, name: *const u16, kind: *const u16) -> *mut c_void;
    fn LoadResource(m: *mut c_void, r: *mut c_void) -> *mut c_void;
    fn SizeofResource(m: *mut c_void, r: *mut c_void) -> u32;
    fn LockResource(r: *mut c_void) -> *const u8;
    fn GlobalAlloc(flags: u32, bytes: usize) -> *mut c_void;
    fn GlobalLock(mem: *mut c_void) -> *mut c_void;
    fn GlobalUnlock(mem: *mut c_void) -> i32;
    fn GlobalFree(mem: *mut c_void) -> *mut c_void;
}

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(hwnd: *mut c_void, text: *const u16, caption: *const u16, kind: u32) -> i32;
    fn GetDpiForSystem() -> u32;
    fn OpenClipboard(owner: *mut c_void) -> i32;
    fn EmptyClipboard() -> i32;
    fn SetClipboardData(format: u32, mem: *mut c_void) -> *mut c_void;
    fn CloseClipboard() -> i32;
}

/// Explorer starts Dōga in the video's folder. Windows must not look there for DLLs.
pub fn leave_video_folder() {
    unsafe { SetDllDirectoryW([0u16].as_ptr()) };
}

/// The version inside an exe, read without running any of it.
pub fn file_version(exe: &Path) -> Option<(u32, u32, u32)> {
    const AS_DATA: u32 = 0x22; // LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_AS_IMAGE_RESOURCE
    unsafe {
        let m = LoadLibraryExW(wide(exe.as_os_str()).as_ptr(), std::ptr::null_mut(), AS_DATA);
        if m.is_null() {
            return None;
        }
        let r = FindResourceW(m, 1 as *const u16, 16 as *const u16); // the one RT_VERSION
        let data = if r.is_null() { std::ptr::null() } else { LockResource(LoadResource(m, r)) };
        let bytes = if data.is_null() { Vec::new() } else { std::slice::from_raw_parts(data, SizeofResource(m, r) as usize).to_vec() };
        FreeLibrary(m);
        // 40 bytes of name, then: signature, layout, version (two halves)
        let word = |at: usize| Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?));
        let (high, low) = (word(48)?, word(52)?);
        (word(40)? == 0xFEEF_04BD).then_some((high >> 16, high & 0xFFFF, low >> 16))
    }
}

#[repr(C)]
struct MonitorInfoEx {
    size: u32,
    monitor: [i32; 4],
    work: [i32; 4],
    flags: u32,
    device: [u16; 32],
}

#[link(name = "user32")]
extern "system" {
    fn EnumDisplayMonitors(hdc: *mut c_void, clip: *const c_void, cb: unsafe extern "system" fn(*mut c_void, *mut c_void, *mut c_void, isize) -> i32, data: isize) -> i32;
    fn GetMonitorInfoW(m: *mut c_void, info: *mut MonitorInfoEx) -> i32;
}

#[link(name = "shcore")]
extern "system" {
    fn GetDpiForMonitor(m: *mut c_void, kind: i32, x: *mut u32, y: *mut u32) -> i32;
}

unsafe extern "system" fn collect_monitor(m: *mut c_void, _: *mut c_void, _: *mut c_void, data: isize) -> i32 {
    let list = &mut *(data as *mut Vec<Screen>);
    let mut info: MonitorInfoEx = std::mem::zeroed();
    info.size = std::mem::size_of::<MonitorInfoEx>() as u32;
    if GetMonitorInfoW(m, &mut info) != 0 {
        let (mut dpi, mut same) = (96, 96);
        GetDpiForMonitor(m, 0, &mut dpi, &mut same);
        list.push(Screen { dpi, ..screen(&info) });
    }
    1
}

/// Monitors by device name (e.g. "\\.\DISPLAY1"), in the order mpv numbers its screens.
pub fn monitors() -> Vec<String> {
    screens().into_iter().map(|s| s.name).collect()
}

fn screens() -> Vec<Screen> {
    let mut list = Vec::new();
    unsafe { EnumDisplayMonitors(std::ptr::null_mut(), std::ptr::null(), collect_monitor, &mut list as *mut Vec<Screen> as isize) };
    list
}

/// Coordinates from WINDOWPLACEMENT use the workspace origin. Keep the normal
/// rectangle even while minimized or maximized. Never save a fullscreen surface.
#[repr(C)]
#[derive(Default)]
struct Placement {
    size: u32,
    flags: u32,
    show: u32,
    min: [i32; 2],
    max: [i32; 2],
    rect: [i32; 4],
}

#[link(name = "user32")]
extern "system" {
    fn GetWindowPlacement(h: Handle, wp: *mut Placement) -> i32;
    fn AdjustWindowRectExForDpi(r: *mut [i32; 4], style: u32, menu: i32, ex: u32, dpi: u32) -> i32;
    fn GetWindowLongW(h: Handle, index: i32) -> i32;
    fn IsWindowVisible(h: Handle) -> i32;
    fn MonitorFromWindow(h: Handle, flags: u32) -> Handle;
}

struct Screen {
    name: String,
    area: [i32; 4],
    primary: bool,
    dpi: u32,
}

fn screen(info: &MonitorInfoEx) -> Screen {
    let n = info.device.iter().position(|&c| c == 0).unwrap_or(32);
    let [x, y, _, _] = info.monitor;
    let [l, t, r, b] = info.work;
    Screen {
        name: String::from_utf16_lossy(&info.device[..n]),
        area: [x, y, x + (r - l), y + (b - t)],
        primary: info.flags & 1 != 0,
        dpi: 96,
    }
}

pub fn window_state(hwnd: isize) -> Option<String> {
    let h = hwnd as Handle;
    let mut wp = Placement { size: std::mem::size_of::<Placement>() as u32, ..Default::default() };
    let mut info: MonitorInfoEx = unsafe { std::mem::zeroed() };
    info.size = std::mem::size_of::<MonitorInfoEx>() as u32;
    unsafe {
        if h.is_null() || IsWindowVisible(h) == 0 || GetWindowLongW(h, -16) & 0xc00000 != 0xc00000
            || GetWindowPlacement(h, &mut wp) == 0 || GetMonitorInfoW(MonitorFromWindow(h, 2), &mut info) == 0 {
            return None;
        }
    }
    let [x, y, r, b] = wp.rect;
    if r <= x || b <= y || !(1..=3).contains(&wp.show) {
        return None;
    }
    let mode = if wp.show == 2 && wp.flags & 2 != 0 { 4 } else { wp.show };
    Some(format!("{} {x} {y} {r} {b} {mode}", screen(&info).name))
}

fn resolve(saved: &str, screens: &[Screen]) -> Option<(usize, Placement)> {
    let mut fields = saved.split_ascii_whitespace();
    let name = fields.next()?;
    let nums: Vec<i32> = fields.take(6).map(str::parse).collect::<Result<_, _>>().ok()?;
    let [x, y, r, b, mode @ 1..=4] = *nums.as_slice() else { return None };
    let width = r.checked_sub(x)?;
    let height = b.checked_sub(y)?;
    if width <= 0 || height <= 0 {
        return None;
    }
    // (a window at the edge reaches a few pixels past it, with its invisible frame alone)
    let found = screens.iter().position(|s| {
        let [l, t, right, bottom] = s.area;
        s.name.eq_ignore_ascii_case(name) && x < right && y < bottom && r > l && b > t
    });
    let i = found.or_else(|| screens.iter().position(|s| s.primary))?;
    let [mut l, t, mut right, mut bottom] = screens[i].area;
    if found.is_some() {
        // only what can be seen has to stay on the screen
        let hidden = invisible(screens[i].dpi);
        (l, right, bottom) = (l - hidden, right + hidden, bottom + hidden);
    }
    let w = width.max(640).min(right - l);
    let h = height.max(360).min(bottom - t);
    if w <= 0 || h <= 0 { return None; }
    let (x, y) = if found.is_some() {
        (x.min(right - w).max(l), y.min(bottom - h).max(t))
    } else {
        (l + (right - l - w) / 2, t + (bottom - t - h) / 2)
    };
    // Dōga is only ever started by hand (the Start menu, the desktop, a video), never with Windows,
    // so it never opens minimized: a window quit while minimized opens the way it was before,
    // maximized (4) or not (2). Size and place are kept either way.
    Some((i, Placement {
        size: std::mem::size_of::<Placement>() as u32,
        flags: 0,
        show: if matches!(mode, 3 | 4) { 3 } else { 1 },
        min: [-1; 2], max: [-1; 2], rect: [x, y, x + w, y + h],
    }))
}

/// The saved window in the engine's own terms, so that it opens there in one go: the screen's number,
/// `geometry`, and whether it is maximized (`geometry` is what it goes back to then).
pub fn opening(saved: &str) -> Option<(usize, String, bool)> {
    let screens = screens();
    let (i, wp) = resolve(saved, &screens)?;
    let [l, t, ..] = screens[i].area;
    Some((i, geometry([wp.rect[0] - l, wp.rect[1] - t, wp.rect[2] - l, wp.rect[3] - t], frame(screens[i].dpi), invisible(screens[i].dpi)), wp.show == 3))
}

/// The frame Windows puts around the picture: left, top, right, bottom.
fn frame(dpi: u32) -> [i32; 4] {
    let mut f = [0; 4];
    unsafe { AdjustWindowRectExForDpi(&mut f, 0x00CF_0000, 0, 0, dpi) }; // WS_OVERLAPPEDWINDOW
    [-f[0], -f[1], f[2], f[3]]
}

/// How much of that frame can't be seen, left, right and below: all but a thin line.
fn invisible(dpi: u32) -> i32 {
    frame(dpi)[0] - (dpi as i32 / 96).max(1)
}

/// `geometry` for a window at `rect` on its screen, frame included. The engine wants the picture's size,
/// and counts the place from where a window's visible edge touches the screen's.
fn geometry([x, y, r, b]: [i32; 4], [left, top, right, bottom]: [i32; 4], invisible: i32) -> String {
    format!("{}x{}+{}+{y}", r - x - left - right, b - y - top - bottom, x + invisible)
}

#[test]
fn the_engine_gets_the_picture_without_its_frame() {
    let at = |rect| geometry(rect, [8, 31, 8, 8], 7);
    assert_eq!(at([100, 60, 1100, 680]), "984x581+107+60");
    assert_eq!(at([-7, 0, 953, 1047]), "944x1008+0+0");
}

#[cfg(test)]
pub fn opens_at(saved: &str, screen: &str, rect: [i32; 4], show: u32) {
    let screens = [Screen { name: screen.into(), area: [0, 0, 1920, 1032], primary: true, dpi: 96 }];
    let (_, p) = resolve(saved, &screens).unwrap();
    assert_eq!((p.rect, p.show), (rect, show));
}

#[test]
fn safe_window_bounds() {
    let screens = [
        Screen { name: "Left".into(), area: [-1920, 0, 0, 1040], primary: false, dpi: 96 },
        Screen { name: "Main".into(), area: [0, 0, 1280, 720], primary: true, dpi: 96 },
    ];
    let at = |s| resolve(s, &screens).unwrap();
    let (i, p) = at("Left -1500 40 -300 940 4");
    assert_eq!((i, p.rect, p.show, p.flags), (0, [-1500, 40, -300, 940], 3, 0), "minimized from maximized: maximized");
    assert_eq!(at("Left -1500 40 -300 940 2").1.show, 1, "minimized: normal");
    assert_eq!(at("Left -1500 40 -300 940 3").1.show, 3);
    assert_eq!(at("Gone -1500 40 -300 940 3").1.rect, [40, 0, 1240, 720]);
    assert_eq!(at("Left 40 50 720 580 2").0, 1);
    assert_eq!((at("Left -1928 40 -300 940 1").0, at("Left -1928 40 -300 940 1").1.rect), (0, [-1927, 40, -299, 940]), "touching the edge");
    assert_eq!((at("Left -600 -20 200 1100 1").0, at("Left -600 -20 200 1100 1").1.rect), (0, [-793, 0, 7, 1047]), "over three edges");
    assert_eq!(at("Main 1279 719 1280 720 1").1.rect, [647, 367, 1287, 727]);
    for bad in ["", "Main 4 1 2 3 1", "Main -2147483648 2 400 500 1", "Main 1 2 700 500 0"] {
        assert!(resolve(bad, &screens).is_none());
    }
}

/// The PC's memory in MB.
pub fn memory_mb() -> u64 {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetPhysicallyInstalledSystemMemory(kb: *mut u64) -> i32;
        fn GlobalMemoryStatusEx(s: *mut [u64; 8]) -> i32;
    }
    let mut kb = 0u64;
    if unsafe { GetPhysicallyInstalledSystemMemory(&mut kb) } != 0 {
        return kb / 1024;
    }
    // MEMORYSTATUSEX: its size and the load in the first eight bytes, then the total
    let mut s = [64u64, 0, 0, 0, 0, 0, 0, 0];
    if unsafe { GlobalMemoryStatusEx(&mut s) } != 0 { s[1] >> 20 } else { 8192 }
}

/// Display scale (1.0 at 96 DPI, 1.5 at 144 DPI…).
pub fn dpi_scale() -> f64 {
    let d = unsafe { GetDpiForSystem() };
    if d == 0 { 1.0 } else { d as f64 / 96.0 }
}

// ---------------------------------------------------------------- compression

/// Densest, slow to decompress (~60 MB/s).
#[allow(dead_code)]
pub const LZMS: u32 = 5;
/// A little bigger, decompresses at ~1 GB/s — used so the installer window opens fast.
pub const XPRESS_HUFF: u32 = 4;

pub fn compress(algo: u32, data: &[u8]) -> Option<Vec<u8>> {
    unsafe {
        let mut h: Handle = std::ptr::null_mut();
        if CreateCompressor(algo, std::ptr::null(), &mut h) == 0 {
            return None;
        }
        let mut need = 0usize;
        Compress(h, data.as_ptr(), data.len(), std::ptr::null_mut(), 0, &mut need);
        let mut out = vec![0u8; need.max(64)];
        let mut n = 0usize;
        let ok = Compress(h, data.as_ptr(), data.len(), out.as_mut_ptr(), out.len(), &mut n) != 0;
        CloseCompressor(h);
        ok.then(|| {
            out.truncate(n);
            out
        })
    }
}

pub fn decompress(algo: u32, data: &[u8], raw_len: usize) -> Option<Vec<u8>> {
    unsafe {
        let mut h: Handle = std::ptr::null_mut();
        if CreateDecompressor(algo, std::ptr::null(), &mut h) == 0 {
            return None;
        }
        let mut out = vec![0u8; raw_len];
        let mut n = 0usize;
        let ok = Decompress(h, data.as_ptr(), data.len(), out.as_mut_ptr(), out.len(), &mut n) != 0;
        CloseDecompressor(h);
        (ok && n == raw_len).then_some(out)
    }
}

// ---------------------------------------------------------------- hashing & signatures (bcrypt)

#[link(name = "bcrypt")]
extern "system" {
    fn BCryptOpenAlgorithmProvider(h: *mut Handle, alg: *const u16, imp: *const u16, flags: u32) -> i32;
    fn BCryptCloseAlgorithmProvider(h: Handle, flags: u32) -> i32;
    fn BCryptHash(alg: Handle, secret: *const u8, n: u32, input: *const u8, len: u32, out: *mut u8, outlen: u32) -> i32;
    fn BCryptGenerateKeyPair(alg: Handle, key: *mut Handle, bits: u32, flags: u32) -> i32;
    fn BCryptFinalizeKeyPair(key: Handle, flags: u32) -> i32;
    fn BCryptExportKey(key: Handle, exp: Handle, blob_type: *const u16, out: *mut u8, n: u32, written: *mut u32, flags: u32) -> i32;
    fn BCryptImportKeyPair(alg: Handle, imp: Handle, blob_type: *const u16, key: *mut Handle, blob: *const u8, n: u32, flags: u32) -> i32;
    fn BCryptSignHash(key: Handle, pad: *const c_void, hash: *const u8, n: u32, sig: *mut u8, cap: u32, written: *mut u32, flags: u32) -> i32;
    fn BCryptVerifySignature(key: Handle, pad: *const c_void, hash: *const u8, n: u32, sig: *const u8, sn: u32, flags: u32) -> i32;
    fn BCryptDestroyKey(key: Handle) -> i32;
}

fn alg(name: &str) -> Option<Handle> {
    let w = wide(OsStr::new(name));
    let mut h: Handle = std::ptr::null_mut();
    (unsafe { BCryptOpenAlgorithmProvider(&mut h, w.as_ptr(), std::ptr::null(), 0) } == 0).then_some(h)
}

pub fn sha256(data: &[u8]) -> Option<[u8; 32]> {
    let h = alg("SHA256")?;
    let mut out = [0u8; 32];
    let rc = unsafe { BCryptHash(h, std::ptr::null(), 0, data.as_ptr(), data.len() as u32, out.as_mut_ptr(), 32) };
    unsafe { BCryptCloseAlgorithmProvider(h, 0) };
    (rc == 0).then_some(out)
}

/// New ECDSA P-256 key pair → (private blob, public blob).
pub fn ecdsa_generate() -> Option<(Vec<u8>, Vec<u8>)> {
    let a = alg("ECDSA_P256")?;
    let mut key: Handle = std::ptr::null_mut();
    let ok = unsafe { BCryptGenerateKeyPair(a, &mut key, 256, 0) == 0 && BCryptFinalizeKeyPair(key, 0) == 0 };
    let export = |kind: &str| -> Option<Vec<u8>> {
        let t = wide(OsStr::new(kind));
        let mut n = 0u32;
        unsafe { BCryptExportKey(key, std::ptr::null_mut(), t.as_ptr(), std::ptr::null_mut(), 0, &mut n, 0) };
        let mut buf = vec![0u8; n as usize];
        (unsafe { BCryptExportKey(key, std::ptr::null_mut(), t.as_ptr(), buf.as_mut_ptr(), n, &mut n, 0) } == 0).then(|| {
            buf.truncate(n as usize);
            buf
        })
    };
    let r = if ok { export("ECCPRIVATEBLOB").zip(export("ECCPUBLICBLOB")) } else { None };
    unsafe {
        if !key.is_null() {
            BCryptDestroyKey(key);
        }
        BCryptCloseAlgorithmProvider(a, 0);
    }
    r
}

fn with_ecc_key<T>(blob: &[u8], kind: &str, f: impl FnOnce(Handle) -> T) -> Option<T> {
    let a = alg("ECDSA_P256")?;
    let t = wide(OsStr::new(kind));
    let mut key: Handle = std::ptr::null_mut();
    let rc = unsafe { BCryptImportKeyPair(a, std::ptr::null_mut(), t.as_ptr(), &mut key, blob.as_ptr(), blob.len() as u32, 0) };
    let r = (rc == 0).then(|| f(key));
    unsafe {
        if !key.is_null() {
            BCryptDestroyKey(key);
        }
        BCryptCloseAlgorithmProvider(a, 0);
    }
    r
}

/// Sign SHA-256(data) with a private key blob → 64-byte signature (r ‖ s).
pub fn ecdsa_sign(private_blob: &[u8], data: &[u8]) -> Option<Vec<u8>> {
    let hash = sha256(data)?;
    with_ecc_key(private_blob, "ECCPRIVATEBLOB", |k| {
        let mut sig = vec![0u8; 64];
        let mut n = 0u32;
        let rc = unsafe { BCryptSignHash(k, std::ptr::null(), hash.as_ptr(), 32, sig.as_mut_ptr(), 64, &mut n, 0) };
        (rc == 0 && n == 64).then_some(sig)
    })
    .flatten()
}

/// True only if `sig` is a valid signature of SHA-256(data) under the public key blob.
pub fn ecdsa_verify(public_blob: &[u8], data: &[u8], sig: &[u8]) -> bool {
    let Some(hash) = sha256(data) else { return false };
    if sig.len() != 64 || public_blob.is_empty() {
        return false;
    }
    with_ecc_key(public_blob, "ECCPUBLICBLOB", |k| unsafe { BCryptVerifySignature(k, std::ptr::null(), hash.as_ptr(), 32, sig.as_ptr(), 64, 0) == 0 })
        .unwrap_or(false)
}

// ---------------------------------------------------------------- registry (HKCU)

fn with_key<T>(sub: &str, f: impl FnOnce(Hkey) -> T) -> Option<T> {
    const KEY_WRITE: u32 = 0x20006;
    let w = wide(OsStr::new(sub));
    let mut k: Hkey = 0;
    let rc = unsafe { RegCreateKeyExW(HKCU, w.as_ptr(), 0, std::ptr::null(), 0, KEY_WRITE, std::ptr::null(), &mut k, std::ptr::null_mut()) };
    if rc != 0 {
        return None;
    }
    let r = f(k);
    unsafe { RegCloseKey(k) };
    Some(r)
}

/// Set a string value ("" name = the key's default value).
pub fn reg_str(sub: &str, name: &str, value: &str) -> bool {
    with_key(sub, |k| {
        let n = wide(OsStr::new(name));
        let v = wide(OsStr::new(value));
        unsafe { RegSetValueExW(k, if name.is_empty() { std::ptr::null() } else { n.as_ptr() }, 0, 1, v.as_ptr() as *const u8, (v.len() * 2) as u32) == 0 }
    })
    .unwrap_or(false)
}

pub fn reg_dword(sub: &str, name: &str, value: u32) -> bool {
    with_key(sub, |k| {
        let n = wide(OsStr::new(name));
        unsafe { RegSetValueExW(k, n.as_ptr(), 0, 4, value.to_le_bytes().as_ptr(), 4) == 0 }
    })
    .unwrap_or(false)
}

/// An empty REG_NONE value (how OpenWithProgids entries are written).
pub fn reg_none(sub: &str, name: &str) -> bool {
    with_key(sub, |k| {
        let n = wide(OsStr::new(name));
        unsafe { RegSetValueExW(k, n.as_ptr(), 0, 0, std::ptr::null(), 0) == 0 }
    })
    .unwrap_or(false)
}

pub fn reg_get_str(sub: &str, name: &str) -> Option<String> {
    get_str(HKCU, sub, name)
}

/// The default value of a key programs installed for everyone use (HKEY_LOCAL_MACHINE).
pub fn reg_get_machine(sub: &str) -> Option<String> {
    get_str(0x8000_0002u32 as i32 as isize, sub, "")
}

fn get_str(root: Hkey, sub: &str, name: &str) -> Option<String> {
    const RRF_RT_REG_SZ: u32 = 0x2;
    let (s, n) = (wide(OsStr::new(sub)), wide(OsStr::new(name)));
    let mut buf = vec![0u16; 2048];
    let mut len = (buf.len() * 2) as u32;
    let rc = unsafe { RegGetValueW(root, s.as_ptr(), n.as_ptr(), RRF_RT_REG_SZ, std::ptr::null_mut(), buf.as_mut_ptr() as *mut c_void, &mut len) };
    if rc != 0 {
        return None;
    }
    let chars = (len as usize / 2).saturating_sub(1);
    Some(String::from_utf16_lossy(&buf[..chars]))
}

/// Remove HKCU\<sub> and everything under it. `sub` must be a specific key of ours.
pub fn reg_delete_tree(sub: &str) {
    if sub.trim_matches('\\').is_empty() {
        return;
    }
    let w = wide(OsStr::new(sub));
    unsafe { RegDeleteTreeW(HKCU, w.as_ptr()) };
}

pub fn reg_key_exists(sub: &str) -> bool {
    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(k: Hkey, sub: *const u16, o: u32, sam: u32, out: *mut Hkey) -> i32;
    }
    let w = wide(OsStr::new(sub));
    let mut k: Hkey = 0;
    let rc = unsafe { RegOpenKeyExW(HKCU, w.as_ptr(), 0, 0x20019, &mut k) };
    if rc == 0 {
        unsafe { RegCloseKey(k) };
    }
    rc == 0
}

pub fn reg_delete_value(sub: &str, name: &str) {
    let (s, n) = (wide(OsStr::new(sub)), wide(OsStr::new(name)));
    unsafe { RegDeleteKeyValueW(HKCU, s.as_ptr(), n.as_ptr()) };
}

/// Remove the key's default value.
pub fn reg_delete_default(sub: &str) {
    let s = wide(OsStr::new(sub));
    unsafe { RegDeleteKeyValueW(HKCU, s.as_ptr(), std::ptr::null()) };
}

/// Remove HKCU\<sub> if it has neither values nor keys in it. False if it stays.
pub fn reg_drop_empty(sub: &str) -> bool {
    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(k: Hkey, sub: *const u16, o: u32, sam: u32, out: *mut Hkey) -> i32;
        fn RegQueryInfoKeyW(k: Hkey, class: *mut u16, nc: *mut u32, r: *const u32, keys: *mut u32, maxk: *mut u32, maxc: *mut u32, values: *mut u32, maxn: *mut u32, maxv: *mut u32, sd: *mut u32, time: *mut c_void) -> i32;
        fn RegDeleteKeyW(k: Hkey, sub: *const u16) -> i32;
    }
    let s = wide(OsStr::new(sub));
    let none = std::ptr::null_mut();
    let (mut k, mut keys, mut values) = (0, 1u32, 1u32);
    unsafe {
        if RegOpenKeyExW(HKCU, s.as_ptr(), 0, 0x20019, &mut k) != 0 {
            return false;
        }
        let r = RegQueryInfoKeyW(k, std::ptr::null_mut(), none, none, &mut keys, none, none, &mut values, none, none, none, std::ptr::null_mut());
        RegCloseKey(k);
        r == 0 && keys == 0 && values == 0 && RegDeleteKeyW(HKCU, s.as_ptr()) == 0
    }
}

pub fn assoc_changed() {
    const SHCNE_ASSOCCHANGED: i32 = 0x0800_0000;
    unsafe { SHChangeNotify(SHCNE_ASSOCCHANGED, 0, std::ptr::null(), std::ptr::null()) };
}

// ---------------------------------------------------------------- shell

pub fn com_init() {
    unsafe { CoInitializeEx(std::ptr::null(), 0x2) };
}

pub fn desktop_dir() -> Option<PathBuf> {
    known_folder(Guid(0xB4BFCC3A, 0xDB2C, 0x424C, [0xB0, 0x29, 0x7F, 0xE9, 0x9A, 0x87, 0xC6, 0x41]))
}

pub fn pictures_dir() -> Option<PathBuf> {
    known_folder(Guid(0x33E28130, 0x4E1E, 0x4676, [0x83, 0x5A, 0x98, 0x39, 0x5C, 0x3B, 0xC3, 0xBB]))
}

fn known_folder(id: Guid) -> Option<PathBuf> {
    let mut p: *mut u16 = std::ptr::null_mut();
    if unsafe { SHGetKnownFolderPath(&id, 0, std::ptr::null_mut(), &mut p) } != 0 || p.is_null() {
        return None;
    }
    let mut n = 0;
    while unsafe { *p.add(n) } != 0 {
        n += 1;
    }
    let s = OsString::from_wide(unsafe { std::slice::from_raw_parts(p, n) });
    unsafe { CoTaskMemFree(p as *mut c_void) };
    Some(PathBuf::from(s))
}

pub fn start_menu_dir() -> Option<PathBuf> {
    std::env::var_os("APPDATA").map(|a| PathBuf::from(a).join(r"Microsoft\Windows\Start Menu\Programs"))
}

/// Create a .lnk via IShellLinkW + IPersistFile (call com_init on this thread first).
pub fn create_shortcut(lnk: &Path, target: &Path, workdir: &Path, description: &str) -> bool {
    let clsid = Guid(0x00021401, 0, 0, [0xC0, 0, 0, 0, 0, 0, 0, 0x46]);
    let iid_link = Guid(0x000214F9, 0, 0, [0xC0, 0, 0, 0, 0, 0, 0, 0x46]);
    let iid_file = Guid(0x0000010B, 0, 0, [0xC0, 0, 0, 0, 0, 0, 0, 0x46]);
    unsafe {
        let mut link: *mut c_void = std::ptr::null_mut();
        if CoCreateInstance(&clsid, std::ptr::null(), 1, &iid_link, &mut link) != 0 || link.is_null() {
            return false;
        }
        let vt = *(link as *const *const usize);
        type SetW = unsafe extern "system" fn(*mut c_void, *const u16) -> i32;
        type SetIcon = unsafe extern "system" fn(*mut c_void, *const u16, i32) -> i32;
        type Qi = unsafe extern "system" fn(*mut c_void, *const Guid, *mut *mut c_void) -> i32;
        type Rel = unsafe extern "system" fn(*mut c_void) -> u32;
        type Save = unsafe extern "system" fn(*mut c_void, *const u16, i32) -> i32;
        let call = |i: usize| *vt.add(i);
        let t = wide(target.as_os_str());
        let d = wide(workdir.as_os_str());
        let desc = wide(OsStr::new(description));
        std::mem::transmute::<usize, SetW>(call(20))(link, t.as_ptr()); // SetPath
        std::mem::transmute::<usize, SetW>(call(9))(link, d.as_ptr()); // SetWorkingDirectory
        std::mem::transmute::<usize, SetW>(call(7))(link, desc.as_ptr()); // SetDescription
        std::mem::transmute::<usize, SetIcon>(call(17))(link, t.as_ptr(), 0); // SetIconLocation
        let mut pf: *mut c_void = std::ptr::null_mut();
        let ok = std::mem::transmute::<usize, Qi>(call(0))(link, &iid_file, &mut pf) == 0 && !pf.is_null();
        let mut saved = false;
        if ok {
            let pvt = *(pf as *const *const usize);
            let l = wide(lnk.as_os_str());
            saved = std::mem::transmute::<usize, Save>(*pvt.add(6))(pf, l.as_ptr(), 1) == 0;
            std::mem::transmute::<usize, Rel>(*pvt.add(2))(pf);
        }
        std::mem::transmute::<usize, Rel>(call(2))(link);
        saved
    }
}

/// Folder picker. Returns the chosen folder. (Call com_init on this thread first.)
pub fn pick_folder(owner: isize, title: &str) -> Option<PathBuf> {
    pick_folders(owner, title, None, false).into_iter().next()
}

/// Explorer's own window (IFileOpenDialog) for choosing folders, several at once with `many`.
pub fn pick_folders(owner: isize, title: &str, ok: Option<&str>, many: bool) -> Vec<PathBuf> {
    const PICKFOLDERS: u32 = 0x20;
    const REST: u32 = 0x8 | 0x40 | 0x800; // NOCHANGEDIR | FORCEFILESYSTEM | PATHMUSTEXIST
    const MULTI: u32 = 0x200;
    const FILESYSPATH: u32 = 0x8005_8000;
    let clsid = Guid(0xDC1C5A9C, 0xE88A, 0x4DDE, [0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7]);
    let iid = Guid(0xD57C7288, 0xD4AD, 0x4768, [0xBE, 0x02, 0x9D, 0x96, 0x95, 0x32, 0xD9, 0x60]);
    type Obj = *mut c_void;
    type Rel = unsafe extern "system" fn(Obj) -> u32;
    type SetN = unsafe extern "system" fn(Obj, u32) -> i32;
    type GetN = unsafe extern "system" fn(Obj, *mut u32) -> i32;
    type SetW = unsafe extern "system" fn(Obj, *const u16) -> i32;
    type Show = unsafe extern "system" fn(Obj, *mut c_void) -> i32;
    type Get = unsafe extern "system" fn(Obj, *mut Obj) -> i32;
    type At = unsafe extern "system" fn(Obj, u32, *mut Obj) -> i32;
    type Name = unsafe extern "system" fn(Obj, u32, *mut *mut u16) -> i32;
    // method i of a COM object
    unsafe fn f(o: Obj, i: usize) -> usize {
        *(*(o as *const *const usize)).add(i)
    }
    let mut out = Vec::new();
    unsafe {
        let mut d: Obj = std::ptr::null_mut();
        if CoCreateInstance(&clsid, std::ptr::null(), 1, &iid, &mut d) != 0 || d.is_null() {
            return out;
        }
        let mut opts = 0u32;
        std::mem::transmute::<usize, GetN>(f(d, 10))(d, &mut opts);
        std::mem::transmute::<usize, SetN>(f(d, 9))(d, opts | PICKFOLDERS | REST | if many { MULTI } else { 0 });
        let t = wide(OsStr::new(title));
        std::mem::transmute::<usize, SetW>(f(d, 17))(d, t.as_ptr());
        if let Some(ok) = ok {
            let l = wide(OsStr::new(ok));
            std::mem::transmute::<usize, SetW>(f(d, 18))(d, l.as_ptr());
        }
        let mut list: Obj = std::ptr::null_mut();
        if std::mem::transmute::<usize, Show>(f(d, 3))(d, owner as *mut c_void) == 0
            && std::mem::transmute::<usize, Get>(f(d, 27))(d, &mut list) == 0
            && !list.is_null()
        {
            let mut n = 0u32;
            std::mem::transmute::<usize, GetN>(f(list, 7))(list, &mut n);
            for i in 0..n {
                let mut item: Obj = std::ptr::null_mut();
                if std::mem::transmute::<usize, At>(f(list, 8))(list, i, &mut item) != 0 || item.is_null() {
                    continue;
                }
                let mut p: *mut u16 = std::ptr::null_mut();
                if std::mem::transmute::<usize, Name>(f(item, 5))(item, FILESYSPATH, &mut p) == 0 && !p.is_null() {
                    let len = (0..).take_while(|&k| *p.add(k) != 0).count();
                    out.push(PathBuf::from(OsString::from_wide(std::slice::from_raw_parts(p, len))));
                    CoTaskMemFree(p as *mut c_void);
                }
                std::mem::transmute::<usize, Rel>(f(item, 2))(item);
            }
            std::mem::transmute::<usize, Rel>(f(list, 2))(list);
        }
        std::mem::transmute::<usize, Rel>(f(d, 2))(d);
    }
    out
}

/// Put a tightly packed, top-down BGRA image on the clipboard as a plain bitmap (CF_DIB),
/// which every paste target understands. The pixels are copied untouched; only the unused
/// fourth byte is set to opaque, since some programs read it as alpha.
pub fn clipboard_set_image(owner: isize, w: u32, h: u32, bgra: &[u8]) -> bool {
    const CF_DIB: u32 = 8;
    const GMEM_MOVEABLE: u32 = 2;
    const HEAD: usize = 40; // BITMAPINFOHEADER
    let (wu, hu) = (w as usize, h as usize);
    let stride = wu * 4;
    let Some(pixels) = stride.checked_mul(hu).filter(|&n| n > 0 && n <= bgra.len() && n <= u32::MAX as usize) else {
        return false;
    };
    unsafe {
        let mem = GlobalAlloc(GMEM_MOVEABLE, HEAD + pixels);
        if mem.is_null() {
            return false;
        }
        let p = GlobalLock(mem) as *mut u8;
        if p.is_null() {
            GlobalFree(mem);
            return false;
        }
        let mut head = [0u8; HEAD];
        head[0..4].copy_from_slice(&(HEAD as u32).to_le_bytes());
        head[4..8].copy_from_slice(&(w as i32).to_le_bytes());
        head[8..12].copy_from_slice(&(h as i32).to_le_bytes()); // positive: rows run bottom-up
        head[12..14].copy_from_slice(&1u16.to_le_bytes()); // planes
        head[14..16].copy_from_slice(&32u16.to_le_bytes()); // bits per pixel; compression stays 0 (BI_RGB)
        head[20..24].copy_from_slice(&(pixels as u32).to_le_bytes());
        std::ptr::copy_nonoverlapping(head.as_ptr(), p, HEAD);
        let out = std::slice::from_raw_parts_mut(p.add(HEAD), pixels);
        for (y, dst) in out.chunks_exact_mut(stride).enumerate() {
            let from = (hu - 1 - y) * stride;
            dst.copy_from_slice(&bgra[from..from + stride]);
            for px in dst.chunks_exact_mut(4) {
                px[3] = 255;
            }
        }
        GlobalUnlock(mem);
        // another program may be holding the clipboard for a moment
        let mut open = false;
        for _ in 0..10 {
            if OpenClipboard(owner as *mut c_void) != 0 {
                open = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        if !open {
            GlobalFree(mem);
            return false;
        }
        EmptyClipboard();
        // on success the clipboard owns the memory
        let ok = !SetClipboardData(CF_DIB, mem).is_null();
        CloseClipboard();
        if !ok {
            GlobalFree(mem);
        }
        ok
    }
}

/// False if Windows couldn't open it.
pub fn shell_open(target: &str) -> bool {
    let op = wide(OsStr::new("open"));
    let t = wide(OsStr::new(target));
    // (an error is a number up to 32)
    unsafe { ShellExecuteW(std::ptr::null_mut(), op.as_ptr(), t.as_ptr(), std::ptr::null(), std::ptr::null(), 1) as usize > 32 }
}

/// Unload a DLL this process loaded (by path), so its file can be deleted.
pub fn unload(path: &Path) {
    let w = wide(path.as_os_str());
    for _ in 0..4 {
        let m = unsafe { GetModuleHandleW(w.as_ptr()) };
        if m.is_null() {
            break;
        }
        unsafe { FreeLibrary(m) };
    }
}

/// Whether this runs with an administrator's rights. Dōga's setup never asks for them, but someone can
/// start it that way.
pub fn is_admin() -> bool {
    unsafe { IsUserAnAdmin() != 0 }
}

/// The playlist question that is open now: its id and the thread showing it.
static PLAYLIST_QUESTION: std::sync::Mutex<Option<(String, u32)>> = std::sync::Mutex::new(None);

#[link(name = "user32")]
extern "system" {
    fn EnumThreadWindows(thread: u32, cb: unsafe extern "system" fn(*mut c_void, isize) -> i32, data: isize) -> i32;
    fn PostMessageW(hwnd: *mut c_void, msg: u32, w: usize, l: isize) -> i32;
    fn GetDoubleClickTime() -> u32;
}
#[link(name = "kernel32")]
extern "system" {
    fn GetCurrentThreadId() -> u32;
}

/// The player stopped waiting (it counted as No): answer No in the question too, so a late Yes
/// can't look as if it did something.
pub fn cancel_playlist_question(id: &str) {
    unsafe extern "system" fn no(hwnd: *mut c_void, _: isize) -> i32 {
        const WM_COMMAND: u32 = 0x111;
        const IDNO: usize = 7;
        PostMessageW(hwnd, WM_COMMAND, IDNO, 0);
        1
    }
    let open = PLAYLIST_QUESTION.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, thread)) = open.as_ref().filter(|(open, _)| open == id) {
        unsafe { EnumThreadWindows(*thread, no, 0) };
    }
}

/// No is the default. The host never needs the address or title.
pub fn ask_playlist(owner: isize, web: bool, id: &str) -> bool {
    let t = wide(OsStr::new(if web {
        tr("Allow web streams in this playlist?\n\nSites can see your IP address. Redirects can also reach devices on your home network.\n\nChoose Yes only if you trust this playlist. This applies to all its web streams until you reopen it.")
    } else {
        tr("Allow this playlist to open shared files?\n\nWindows may send sign-in information to another computer. On public Wi-Fi someone could impersonate a home server.\n\nChoose Yes only if you trust this playlist and network. This applies to all its shared files until you reopen it.")
    }));
    let c = wide(OsStr::new(tr("Dōga · Playlist network access")));
    let set = |v| *PLAYLIST_QUESTION.lock().unwrap_or_else(|e| e.into_inner()) = v;
    set(Some((id.to_string(), unsafe { GetCurrentThreadId() })));
    let gap = std::time::Duration::from_millis(unsafe { GetDoubleClickTime() } as u64 + 200);
    let yes = meant(gap, || unsafe { MessageBoxW(owner as *mut c_void, t.as_ptr(), c.as_ptr(), 0x4 | 0x30 | 0x100) == 6 });
    set(None);
    yes
}

/// The question comes right after a click (Next, say), and the second half of a double click can land on
/// its Yes. A Yes that quick was never read, so it is asked again. A quick No is a No.
fn meant(gap: std::time::Duration, mut ask: impl FnMut() -> bool) -> bool {
    loop {
        let t0 = std::time::Instant::now();
        let yes = ask();
        if !yes || t0.elapsed() >= gap {
            return yes;
        }
    }
}

/// Yes/No question box; true for Yes.
pub fn ask(title: &str, text: &str) -> bool {
    let (t, c) = (wide(OsStr::new(text)), wide(OsStr::new(title)));
    unsafe { MessageBoxW(std::ptr::null_mut(), t.as_ptr(), c.as_ptr(), 0x4 | 0x20) == 6 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_known_vector() {
        let h = sha256(b"abc").unwrap();
        let hex: String = h.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    #[test]
    fn signatures_accept_signed_and_reject_tampered() {
        let (private, public) = ecdsa_generate().unwrap();
        let data = b"Doga-Setup-9.9.9.exe contents".to_vec();
        let sig = ecdsa_sign(&private, &data).unwrap();
        assert!(ecdsa_verify(&public, &data, &sig));
        let mut tampered = data.clone();
        tampered[0] ^= 1;
        assert!(!ecdsa_verify(&public, &tampered, &sig));
        let mut bad_sig = sig.clone();
        bad_sig[10] ^= 1;
        assert!(!ecdsa_verify(&public, &data, &bad_sig));
        let (_, other_public) = ecdsa_generate().unwrap();
        assert!(!ecdsa_verify(&other_public, &data, &sig));
        assert!(!ecdsa_verify(&[], &data, &sig));
    }

    #[test]
    fn compression_round_trip() {
        let data: Vec<u8> = (0..200_000u32).flat_map(|i| (i % 251).to_le_bytes()).collect();
        for algo in [LZMS, XPRESS_HUFF] {
            let c = compress(algo, &data).unwrap();
            assert!(c.len() < data.len());
            assert_eq!(decompress(algo, &c, data.len()).unwrap(), data);
        }
    }

    #[test]
    fn a_double_click_does_not_allow_the_network() {
        let gap = std::time::Duration::from_millis(60);
        let answers = |list: &[(bool, bool)]| {
            let mut n = 0;
            let yes = meant(gap, || {
                let (yes, read) = list[n];
                n += 1;
                if read {
                    std::thread::sleep(gap);
                }
                yes
            });
            (yes, n)
        };
        assert_eq!(answers(&[(true, false), (true, false), (true, true)]), (true, 3));
        assert_eq!(answers(&[(true, false), (false, false)]), (false, 2));
        assert_eq!(answers(&[(true, true)]), (true, 1));
        assert_eq!(answers(&[(false, false)]), (false, 1));
    }

    // Uses a throwaway key under HKCU\Software and removes it again.
    #[test]
    fn registry_write_read_delete() {
        let key = r"Software\DogaSelfTest\Sub";
        assert!(reg_str(key, "Name", "Dōga ✓"));
        assert!(reg_dword(key, "Num", 7));
        assert!(reg_none(key, "Empty"));
        assert_eq!(reg_get_str(key, "Name").as_deref(), Some("Dōga ✓"));
        reg_delete_value(key, "Name");
        assert_eq!(reg_get_str(key, "Name"), None);
        reg_delete_tree(r"Software\DogaSelfTest");
        assert_eq!(reg_get_str(key, "Num"), None);
        assert!(!with_key_exists(r"Software\DogaSelfTest"));
    }

    fn with_key_exists(sub: &str) -> bool {
        const KEY_READ: u32 = 0x20019;
        #[link(name = "advapi32")]
        extern "system" {
            fn RegOpenKeyExW(k: Hkey, sub: *const u16, o: u32, sam: u32, out: *mut Hkey) -> i32;
        }
        let w = wide(OsStr::new(sub));
        let mut k: Hkey = 0;
        let rc = unsafe { RegOpenKeyExW(HKCU, w.as_ptr(), 0, KEY_READ, &mut k) };
        if rc == 0 {
            unsafe { RegCloseKey(k) };
        }
        rc == 0
    }

    #[test]
    fn shortcut_is_written() {
        com_init();
        let dir = std::env::temp_dir().join(format!("doga-lnk-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let lnk = dir.join("Dōga.lnk");
        let target = std::env::current_exe().unwrap();
        assert!(create_shortcut(&lnk, &target, &dir, "test"));
        assert!(std::fs::metadata(&lnk).unwrap().len() > 0);
        let _ = std::fs::remove_file(&lnk);
        let _ = std::fs::remove_dir(&dir);
    }
}

pub fn info(title: &str, text: &str) {
    let (t, c) = (wide(OsStr::new(text)), wide(OsStr::new(title)));
    unsafe { MessageBoxW(std::ptr::null_mut(), t.as_ptr(), c.as_ptr(), 0x40) };
}
