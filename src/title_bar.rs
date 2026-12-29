// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! The Windows title bar in the theme's colour, and Dōga's icon on the window. The engine makes the
//! window, lets its bar follow Windows (white on a light one) and gives it its own logo. Only the bar
//! and the icon change, never what is inside the window.

use std::ffi::{c_void, OsStr};
use std::sync::atomic::{AtomicIsize, AtomicU32, Ordering::SeqCst};
use std::time::{Duration, Instant};

use crate::win::wide;

type Hwnd = *mut c_void;

#[repr(C)]
struct HighContrast {
    size: u32,
    flags: u32,
    scheme: *mut u16,
}

#[link(name = "user32")]
extern "system" {
    fn FindWindowExW(parent: Hwnd, after: Hwnd, cls: *const u16, title: *const u16) -> Hwnd;
    fn GetSystemMetrics(i: i32) -> i32;
    fn GetWindowThreadProcessId(h: Hwnd, pid: *mut u32) -> u32;
    fn LoadImageW(inst: *mut c_void, name: *const u16, kind: u32, w: i32, h: i32, flags: u32) -> *mut c_void;
    fn SendMessageTimeoutW(h: Hwnd, m: u32, w: usize, l: isize, flags: u32, timeout: u32, result: *mut usize) -> isize;
    fn SystemParametersInfoW(what: u32, n: u32, p: *mut c_void, flags: u32) -> i32;
}

#[link(name = "kernel32")]
extern "system" {
    fn GetModuleHandleW(name: *const u16) -> *mut c_void;
}

#[link(name = "dwmapi")]
extern "system" {
    fn DwmSetWindowAttribute(h: Hwnd, attr: u32, v: *const c_void, n: u32) -> i32;
}

const DARK_MODE: u32 = 20;
const CAPTION_COLOR: u32 = 35; // Windows 11; older ones ignore it
const DEFAULT: u32 = 0xFFFF_FFFF; // Windows' own colour, and "none set yet" below

static COLOR: AtomicU32 = AtomicU32::new(DEFAULT);
static WINDOW: AtomicIsize = AtomicIsize::new(0);

/// "0b0912" as a COLORREF (0x00BBGGRR).
fn parse(hex: &str) -> Option<u32> {
    if hex.len() != 6 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    u32::from_str_radix(hex, 16).ok().map(|c| c.swap_bytes() >> 8)
}

/// The engine shows the UI's sRGB colours with a plain 2.2 curve, which makes near-black a little
/// lighter (#0b0912 is #131119 on the start screen). The same for the bar, so the two look like one.
fn as_shown(color: u32) -> u32 {
    u32::from_le_bytes(color.to_le_bytes().map(|v| {
        let v = f64::from(v) / 255.0;
        let light = if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) };
        (light.powf(1.0 / 2.2) * 255.0).round() as u8
    }))
}

/// The UI's theme colour, at the start and on every change. The first one waits for the window.
pub fn set(hex: &str) {
    let Some(c) = parse(hex).map(as_shown) else { return };
    if COLOR.swap(c, SeqCst) == DEFAULT {
        std::thread::spawn(wait_for_window);
    }
    refresh();
}

/// Colour the bar again, after the engine set it to what Windows uses.
pub fn refresh() {
    let h = WINDOW.load(SeqCst);
    if h != 0 {
        paint(h as Hwnd, COLOR.load(SeqCst));
    }
}

pub fn paint(h: *mut c_void, color: u32) {
    let [r, g, b, _] = color.to_le_bytes().map(u32::from);
    let dark = i32::from(r * 299 + g * 587 + b * 114 < 128_000);
    let contrast = high_contrast(); // its colours are there for a reason
    let color = if contrast { DEFAULT } else { color };
    unsafe {
        if !contrast {
            DwmSetWindowAttribute(h, DARK_MODE, &dark as *const i32 as *const c_void, 4);
        }
        DwmSetWindowAttribute(h, CAPTION_COLOR, &color as *const u32 as *const c_void, 4);
    }
}

fn high_contrast() -> bool {
    let mut hc = HighContrast { size: std::mem::size_of::<HighContrast>() as u32, flags: 0, scheme: std::ptr::null_mut() };
    unsafe { SystemParametersInfoW(0x42, hc.size, &mut hc as *mut HighContrast as *mut c_void, 0) != 0 && hc.flags & 1 != 0 }
}

/// The engine only names its window (`window-id`) once it is on screen, so look for it here and
/// colour the bar while the window is still hidden.
fn wait_for_window() {
    let t0 = Instant::now();
    while crate::waiting_for_window(t0.elapsed()) {
        if let Some(h) = engine_window() {
            WINDOW.store(h as isize, SeqCst);
            refresh();
            wear_icon(h);
            // The engine may still be setting the window up. It answers once that is done.
            let mut res = 0;
            unsafe { SendMessageTimeoutW(h, 0, 0, 0, 0, 5000, &mut res) };
            refresh();
            return;
        }
        std::thread::sleep(Duration::from_millis(if t0.elapsed().as_secs() < 2 { 2 } else { 50 }));
    }
}

/// Dōga's own icon, large and small. Without it the window has the engine's logo, a play button, wherever
/// the window itself is asked: Alt+Tab, and taskbars other than Windows' own.
fn wear_icon(h: Hwnd) {
    for (which, w, hgt) in [(1, 11, 12), (0, 49, 50)] {
        // ICON_BIG with SM_CXICON, ICON_SMALL with SM_CXSMICON
        let mut res = 0;
        unsafe {
            // Number 1 in this program (build.rs). LR_SHARED: Windows keeps it as long as Dōga runs.
            let icon = LoadImageW(GetModuleHandleW(std::ptr::null()), 1 as *const u16, 1, GetSystemMetrics(w), GetSystemMetrics(hgt), 0x8000);
            if !icon.is_null() {
                SendMessageTimeoutW(h, 0x80, which, icon as isize, 0, 5000, &mut res); // WM_SETICON
            }
        }
    }
}

/// This process's own window of mpv's class (an mpv that runs beside Dōga has one too).
fn engine_window() -> Option<Hwnd> {
    let cls = wide(OsStr::new("mpv"));
    let mut h = std::ptr::null_mut();
    loop {
        h = unsafe { FindWindowExW(std::ptr::null_mut(), h, cls.as_ptr(), std::ptr::null()) };
        if h.is_null() {
            return None;
        }
        let mut pid = 0;
        unsafe { GetWindowThreadProcessId(h, &mut pid) };
        if pid == std::process::id() {
            return Some(h);
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn colours() {
        assert_eq!(super::parse("0b0912"), Some(0x0012_090b));
        assert_eq!(super::parse("ffffff"), Some(0x00ff_ffff));
        for bad in ["", "+b0912", "0b091", "0b09120", "#0b0912", "0b091ō"] {
            assert_eq!(super::parse(bad), None, "{bad}");
        }
        for (theme, shown) in [("0b0912", "131119"), ("05090c", "0d1114"), ("0c0608", "140e11"), ("000000", "000000")] {
            assert_eq!(super::parse(theme).map(super::as_shown), super::parse(shown), "{theme}");
        }
    }
}
