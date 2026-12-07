// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Library loading for `mpv.rs` (named `win` so the shared code compiles unchanged):
//! on Android it is dlopen / dlsym. The Kotlin side has already loaded libmpv.so with
//! System.loadLibrary, so dlopen by name just hands back that copy.

use std::ffi::{c_char, c_int, c_void, CString};
use std::path::Path;

pub type Hmodule = *mut c_void;

const RTLD_NOW: c_int = 2;

#[link(name = "dl")]
extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

pub fn load_library(path: &Path) -> Option<Hmodule> {
    let c = CString::new(path.to_string_lossy().as_bytes()).ok()?;
    let h = unsafe { dlopen(c.as_ptr(), RTLD_NOW) };
    (!h.is_null()).then_some(h)
}

pub fn get_proc(m: Hmodule, name: &str) -> Option<*mut c_void> {
    let c = CString::new(name).ok()?;
    let p = unsafe { dlsym(m, c.as_ptr()) };
    (!p.is_null()).then_some(p)
}
