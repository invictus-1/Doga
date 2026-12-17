// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! The COM side: a class factory, and one object with IInitializeWithStream and IThumbnailProvider.

use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicIsize, AtomicPtr, AtomicU32, Ordering::SeqCst};

use crate::cage::{self, Picture, Source};
use crate::{Handle, E_FAIL};

type Hr = i32;
type Obj = *mut c_void;
const S_OK: Hr = 0;
const S_FALSE: Hr = 1;
const E_NOINTERFACE: Hr = 0x8000_4002u32 as i32;
const E_POINTER: Hr = 0x8000_4003u32 as i32;
const E_UNEXPECTED: Hr = 0x8000_FFFFu32 as i32;
const E_INVALIDARG: Hr = 0x8007_0057u32 as i32;
const CLASS_E_NOAGGREGATION: Hr = 0x8004_0110u32 as i32;
const CLASS_E_CLASSNOTAVAILABLE: Hr = 0x8004_0111u32 as i32;
const ALREADY_INITIALIZED: Hr = 0x8007_04DFu32 as i32;

#[repr(C)]
#[derive(PartialEq, Eq, Clone, Copy)]
pub struct Guid(u32, u16, u16, [u8; 8]);

const IUNKNOWN: Guid = Guid(0, 0, 0, [0xC0, 0, 0, 0, 0, 0, 0, 0x46]);
const ICLASSFACTORY: Guid = Guid(1, 0, 0, [0xC0, 0, 0, 0, 0, 0, 0, 0x46]);
const IINITIALIZEWITHSTREAM: Guid = Guid(0xB824_B49D, 0x22AC, 0x4161, [0xAC, 0x8A, 0x99, 0x16, 0xE8, 0xFA, 0x3F, 0x7F]);
const ITHUMBNAILPROVIDER: Guid = Guid(0xE357_FCCD, 0xA995, 0x4576, [0xB0, 0x1F, 0x23, 0x46, 0x30, 0x15, 0x4E, 0x96]);
/// kinds::CLSID
const OURS: Guid = Guid(0x6D8F_0C52, 0x3B1E, 0x4E0A, [0x9C, 0x47, 0xD0, 0x6A, 0x2E, 0x5B, 0x7F, 0x16]);

#[link(name = "gdi32")]
extern "system" {
    fn CreateDIBSection(dc: Handle, info: *const u32, usage: u32, bits: *mut *mut u8, section: Handle, offset: u32) -> Handle;
}
#[link(name = "kernel32")]
extern "system" {
    fn GetModuleFileNameW(module: Handle, name: *mut u16, n: u32) -> u32;
    fn DisableThreadLibraryCalls(module: Handle) -> i32;
}

/// Objects and locks alive: Windows may unload the DLL at 0.
static ALIVE: AtomicIsize = AtomicIsize::new(0);
static MODULE: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());

type Qi = unsafe extern "system" fn(Obj, *const Guid, *mut Obj) -> Hr;
type Count = unsafe extern "system" fn(Obj) -> u32;

fn guarded(f: impl FnOnce() -> Hr) -> Hr {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(E_FAIL)
}

// ---------------------------------------------------------------- the stream Windows gives

/// An IStream that is released when dropped.
struct Stream(Obj);

impl Stream {
    unsafe fn method(&self, i: usize) -> usize {
        *(*(self.0 as *const *const usize)).add(i)
    }

    unsafe fn hold(p: Obj) -> Stream {
        let s = Stream(p);
        std::mem::transmute::<usize, Count>(s.method(1))(p);
        s
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        unsafe { std::mem::transmute::<usize, Count>(self.method(2))(self.0) };
    }
}

impl Source for Stream {
    fn len(&mut self) -> Option<u64> {
        type Seek = unsafe extern "system" fn(Obj, i64, u32, *mut u64) -> Hr;
        let mut end = 0u64;
        (unsafe { std::mem::transmute::<usize, Seek>(self.method(5))(self.0, 0, 2, &mut end) } >= 0).then_some(end)
    }

    fn read_at(&mut self, at: u64, buf: &mut [u8]) -> Option<usize> {
        type Seek = unsafe extern "system" fn(Obj, i64, u32, *mut u64) -> Hr;
        type Read = unsafe extern "system" fn(Obj, *mut u8, u32, *mut u32) -> Hr;
        let (mut now, mut done) = (0u64, 0usize);
        unsafe {
            if std::mem::transmute::<usize, Seek>(self.method(5))(self.0, i64::try_from(at).ok()?, 0, &mut now) < 0 || now != at {
                return None;
            }
            while done < buf.len() {
                let mut n = 0u32;
                let left = &mut buf[done..];
                let r = std::mem::transmute::<usize, Read>(self.method(3))(self.0, left.as_mut_ptr(), left.len() as u32, &mut n);
                if r < 0 {
                    return None;
                }
                if n == 0 || n as usize > left.len() {
                    break;
                }
                done += n as usize;
            }
        }
        Some(done)
    }
}

// ---------------------------------------------------------------- the thumbnail object

/// One object with two faces: a pointer to `init` is IInitializeWithStream, one to `thumb` IThumbnailProvider.
#[repr(C)]
struct Object {
    init: *const InitVtbl,
    thumb: *const ThumbVtbl,
    refs: AtomicU32,
    stream: std::sync::Mutex<Option<Stream>>,
}

#[repr(C)]
struct InitVtbl(Qi, Count, Count, unsafe extern "system" fn(Obj, Obj, u32) -> Hr);
#[repr(C)]
struct ThumbVtbl(Qi, Count, Count, unsafe extern "system" fn(Obj, u32, *mut Handle, *mut u32) -> Hr);

static INIT: InitVtbl = InitVtbl(init_qi, init_add, init_release, initialize);
static THUMB: ThumbVtbl = ThumbVtbl(thumb_qi, thumb_add, thumb_release, get_thumbnail);

unsafe fn from_thumb(p: Obj) -> *mut Object {
    (p as *mut u8).sub(std::mem::offset_of!(Object, thumb)) as *mut Object
}

unsafe fn qi(o: *mut Object, iid: *const Guid, to: *mut Obj) -> Hr {
    if to.is_null() || iid.is_null() {
        return E_POINTER;
    }
    *to = match *iid {
        IUNKNOWN | IINITIALIZEWITHSTREAM => o as Obj,
        ITHUMBNAILPROVIDER => std::ptr::addr_of_mut!((*o).thumb) as Obj,
        _ => {
            *to = std::ptr::null_mut();
            return E_NOINTERFACE;
        }
    };
    add(o);
    S_OK
}

unsafe fn add(o: *mut Object) -> u32 {
    (*o).refs.fetch_add(1, SeqCst) + 1
}

unsafe fn release(o: *mut Object) -> u32 {
    let left = (*o).refs.fetch_sub(1, SeqCst) - 1;
    if left == 0 {
        drop(Box::from_raw(o));
        ALIVE.fetch_sub(1, SeqCst);
    }
    left
}

unsafe extern "system" fn init_qi(p: Obj, iid: *const Guid, to: *mut Obj) -> Hr {
    qi(p as *mut Object, iid, to)
}
unsafe extern "system" fn init_add(p: Obj) -> u32 {
    add(p as *mut Object)
}
unsafe extern "system" fn init_release(p: Obj) -> u32 {
    release(p as *mut Object)
}
unsafe extern "system" fn thumb_qi(p: Obj, iid: *const Guid, to: *mut Obj) -> Hr {
    qi(from_thumb(p), iid, to)
}
unsafe extern "system" fn thumb_add(p: Obj) -> u32 {
    add(from_thumb(p))
}
unsafe extern "system" fn thumb_release(p: Obj) -> u32 {
    release(from_thumb(p))
}

unsafe extern "system" fn initialize(p: Obj, stream: Obj, _mode: u32) -> Hr {
    if stream.is_null() {
        return E_INVALIDARG;
    }
    guarded(|| {
        let mut slot = (*(p as *mut Object)).stream.lock().unwrap_or_else(|e| e.into_inner());
        if slot.is_some() {
            return ALREADY_INITIALIZED;
        }
        *slot = Some(Stream::hold(stream));
        S_OK
    })
}

unsafe extern "system" fn get_thumbnail(p: Obj, side: u32, bitmap: *mut Handle, alpha: *mut u32) -> Hr {
    if bitmap.is_null() || alpha.is_null() {
        return E_POINTER;
    }
    *bitmap = std::ptr::null_mut();
    *alpha = 0;
    guarded(|| {
        let mut slot = (*from_thumb(p)).stream.lock().unwrap_or_else(|e| e.into_inner());
        let Some(stream) = slot.as_mut() else { return E_UNEXPECTED };
        let Some(exe) = decoder() else { return E_FAIL };
        let Some(pic) = cage::picture(&exe, stream, side) else { return E_FAIL };
        let h = to_bitmap(&pic);
        if h.is_null() {
            return E_FAIL;
        }
        *bitmap = h;
        *alpha = 1; // WTSAT_RGB: nothing see-through
        S_OK
    })
}

fn to_bitmap(p: &Picture) -> Handle {
    // BITMAPINFOHEADER: the negative height means the top row comes first
    let info = [40u32, p.w, (-(p.h as i32)) as u32, 1 | 32 << 16, 0, 0, 0, 0, 0, 0, 0];
    let mut bits: *mut u8 = std::ptr::null_mut();
    unsafe {
        let h = CreateDIBSection(std::ptr::null_mut(), info.as_ptr(), 0, &mut bits, std::ptr::null_mut(), 0);
        if !h.is_null() && !bits.is_null() {
            std::ptr::copy_nonoverlapping(p.bgra.as_ptr(), bits, p.bgra.len());
        }
        h
    }
}

/// doga-thumbs.exe, beside this DLL.
fn decoder() -> Option<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    let mut name = vec![0u16; 32768];
    let n = unsafe { GetModuleFileNameW(MODULE.load(SeqCst), name.as_mut_ptr(), name.len() as u32) } as usize;
    if n == 0 || n >= name.len() {
        return None;
    }
    Some(PathBuf::from(std::ffi::OsString::from_wide(&name[..n])).with_file_name("doga-thumbs.exe"))
}

// ---------------------------------------------------------------- the factory, and what Windows calls

#[repr(C)]
struct FactoryVtbl(
    Qi, Count, Count,
    unsafe extern "system" fn(Obj, Obj, *const Guid, *mut Obj) -> Hr,
    unsafe extern "system" fn(Obj, i32) -> Hr,
);
#[repr(C)]
struct Factory(*const FactoryVtbl);
unsafe impl Sync for Factory {}

static FACTORY_VTBL: FactoryVtbl = FactoryVtbl(factory_qi, factory_count, factory_count, create, lock);
/// Always there, so it isn't counted.
static FACTORY: Factory = Factory(&FACTORY_VTBL);

unsafe extern "system" fn factory_qi(p: Obj, iid: *const Guid, to: *mut Obj) -> Hr {
    if to.is_null() || iid.is_null() {
        return E_POINTER;
    }
    let known = matches!(*iid, IUNKNOWN | ICLASSFACTORY);
    *to = if known { p } else { std::ptr::null_mut() };
    if known { S_OK } else { E_NOINTERFACE }
}
unsafe extern "system" fn factory_count(_: Obj) -> u32 {
    1
}
unsafe extern "system" fn create(_: Obj, outer: Obj, iid: *const Guid, to: *mut Obj) -> Hr {
    if to.is_null() {
        return E_POINTER;
    }
    *to = std::ptr::null_mut();
    if !outer.is_null() {
        return CLASS_E_NOAGGREGATION;
    }
    ALIVE.fetch_add(1, SeqCst);
    let o = Box::into_raw(Box::new(Object { init: &INIT, thumb: &THUMB, refs: AtomicU32::new(1), stream: std::sync::Mutex::new(None) }));
    let r = qi(o, iid, to);
    release(o);
    r
}
unsafe extern "system" fn lock(_: Obj, on: i32) -> Hr {
    ALIVE.fetch_add(if on != 0 { 1 } else { -1 }, SeqCst);
    S_OK
}

/// # Safety
/// Called by Windows.
#[no_mangle]
pub unsafe extern "system" fn DllGetClassObject(class: *const Guid, iid: *const Guid, to: *mut Obj) -> Hr {
    if to.is_null() || class.is_null() {
        return E_POINTER;
    }
    *to = std::ptr::null_mut();
    if *class != OURS {
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    factory_qi(&FACTORY as *const Factory as Obj, iid, to)
}

#[no_mangle]
pub extern "system" fn DllCanUnloadNow() -> Hr {
    if ALIVE.load(SeqCst) == 0 { S_OK } else { S_FALSE }
}

/// # Safety
/// Called by Windows.
#[no_mangle]
pub unsafe extern "system" fn DllMain(module: Handle, why: u32, _: *mut c_void) -> i32 {
    if why == 1 {
        MODULE.store(module, SeqCst);
        DisableThreadLibraryCalls(module);
    }
    1
}

#[test]
fn the_number_is_the_one_that_is_registered() {
    let Guid(a, b, c, d) = OURS;
    let text = format!("{{{a:08X}-{b:04X}-{c:04X}-{:02X}{:02X}-{}}}", d[0], d[1], d[2..].iter().map(|x| format!("{x:02X}")).collect::<String>());
    assert_eq!(text, crate::kinds::CLSID);
}
