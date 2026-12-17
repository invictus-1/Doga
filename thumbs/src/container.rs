// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! The AppContainer doga-thumbs.exe runs in. Windows has to know it before anything can start in it, so
//! Dōga makes it when the pictures are switched on and removes it when they are switched off. It is this
//! user's own and needs no administrator. (Shared by Dōga and the handler, like kinds.rs.)

use std::ffi::c_void;

#[link(name = "userenv")]
extern "system" {
    fn CreateAppContainerProfile(name: *const u16, title: *const u16, about: *const u16, caps: *const c_void, n: u32, sid: *mut *mut c_void) -> i32;
    fn DeleteAppContainerProfile(name: *const u16) -> i32;
    fn DeriveAppContainerSidFromAppContainerName(name: *const u16, sid: *mut *mut c_void) -> i32;
}
#[link(name = "advapi32")]
extern "system" {
    fn FreeSid(sid: *mut c_void) -> *mut c_void;
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

fn name() -> Vec<u16> {
    wide("invictus-1.Doga.Thumbnails")
}

/// Its number, freed when dropped.
pub struct Sid(pub *mut c_void);
impl Drop for Sid {
    fn drop(&mut self) {
        unsafe { FreeSid(self.0) };
    }
}

#[allow(dead_code)] // Dōga only makes and removes it
pub fn sid() -> Option<Sid> {
    let mut sid = std::ptr::null_mut();
    (unsafe { DeriveAppContainerSidFromAppContainerName(name().as_ptr(), &mut sid) } >= 0 && !sid.is_null()).then(|| Sid(sid))
}

#[allow(dead_code)] // the handler only uses it
pub fn make() -> bool {
    const THERE_ALREADY: i32 = 0x8007_00B7u32 as i32;
    let mut sid = std::ptr::null_mut();
    let (title, about) = (wide("Dōga, pictures of videos"), wide("Reads videos for Explorer's pictures, without any rights."));
    let r = unsafe { CreateAppContainerProfile(name().as_ptr(), title.as_ptr(), about.as_ptr(), std::ptr::null(), 0, &mut sid) };
    if !sid.is_null() {
        drop(Sid(sid));
    }
    r >= 0 || r == THERE_ALREADY
}

#[allow(dead_code)]
pub fn remove() -> bool {
    unsafe { DeleteAppContainerProfile(name().as_ptr()) >= 0 }
}
