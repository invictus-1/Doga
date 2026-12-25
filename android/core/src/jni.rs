// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! The JNI entry points of `io.github.invictus1.doga.Native`, written against the raw
//! function table (slot numbers from the NDK's jni.h) instead of a binding crate.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;

use crate::{log, APP};

type Env = *mut *const *const c_void; // JNIEnv*: pointer to the function table pointer
type Obj = *mut c_void; // jobject / jstring / jclass / jobjectArray

// slots in JNINativeInterface (counted from the NDK header, reserved slots included)
const NEW_GLOBAL_REF: usize = 21;
const DELETE_GLOBAL_REF: usize = 22;
const DELETE_LOCAL_REF: usize = 23;
const NEW_STRING_UTF: usize = 167;
const GET_STRING_UTF_CHARS: usize = 169;
const RELEASE_STRING_UTF_CHARS: usize = 170;
const GET_ARRAY_LENGTH: usize = 171;
const GET_OBJECT_ARRAY_ELEMENT: usize = 173;
const GET_JAVA_VM: usize = 219;

unsafe fn slot(env: Env, i: usize) -> *const c_void {
    *(*env).add(i)
}

unsafe fn string(env: Env, s: Obj) -> String {
    if s.is_null() {
        return String::new();
    }
    let get: unsafe extern "C" fn(Env, Obj, *mut u8) -> *const c_char = std::mem::transmute(slot(env, GET_STRING_UTF_CHARS));
    let rel: unsafe extern "C" fn(Env, Obj, *const c_char) = std::mem::transmute(slot(env, RELEASE_STRING_UTF_CHARS));
    let p = get(env, s, std::ptr::null_mut());
    if p.is_null() {
        return String::new();
    }
    let out = CStr::from_ptr(p).to_string_lossy().into_owned();
    rel(env, s, p);
    out
}

unsafe fn new_string(env: Env, s: &str) -> Obj {
    let f: unsafe extern "C" fn(Env, *const c_char) -> Obj = std::mem::transmute(slot(env, NEW_STRING_UTF));
    let c = CString::new(s.replace('\0', "")).unwrap();
    f(env, c.as_ptr())
}

unsafe fn global_ref(env: Env, o: Obj) -> Obj {
    let f: unsafe extern "C" fn(Env, Obj) -> Obj = std::mem::transmute(slot(env, NEW_GLOBAL_REF));
    f(env, o)
}

unsafe fn delete_global_ref(env: Env, o: Obj) {
    let f: unsafe extern "C" fn(Env, Obj) = std::mem::transmute(slot(env, DELETE_GLOBAL_REF));
    f(env, o)
}

unsafe fn string_array(env: Env, arr: Obj) -> Vec<String> {
    if arr.is_null() {
        return Vec::new();
    }
    let len: unsafe extern "C" fn(Env, Obj) -> c_int = std::mem::transmute(slot(env, GET_ARRAY_LENGTH));
    let get: unsafe extern "C" fn(Env, Obj, c_int) -> Obj = std::mem::transmute(slot(env, GET_OBJECT_ARRAY_ELEMENT));
    let del: unsafe extern "C" fn(Env, Obj) = std::mem::transmute(slot(env, DELETE_LOCAL_REF));
    (0..len(env, arr))
        .map(|i| {
            let o = get(env, arr, i);
            let s = string(env, o);
            del(env, o);
            s
        })
        .collect()
}

/// FFmpeg's MediaCodec decoders call back into Java, so they need the VM (and the app context).
unsafe fn give_ffmpeg_the_vm(env: Env, ctx: Obj) {
    let get_vm: unsafe extern "C" fn(Env, *mut *mut c_void) -> c_int = std::mem::transmute(slot(env, GET_JAVA_VM));
    let mut vm: *mut c_void = std::ptr::null_mut();
    if get_vm(env, &mut vm) != 0 || vm.is_null() {
        log("no JavaVM: hardware decoding will be unavailable");
        return;
    }
    let Some(lib) = crate::win::load_library(Path::new("libavcodec.so")) else {
        log("libavcodec.so not loaded");
        return;
    };
    if let Some(f) = crate::win::get_proc(lib, "av_jni_set_java_vm") {
        let f: unsafe extern "C" fn(*mut c_void, *mut c_void) -> c_int = std::mem::transmute(f);
        f(vm, std::ptr::null_mut());
    }
    if !ctx.is_null() {
        if let Some(f) = crate::win::get_proc(lib, "av_jni_set_android_app_ctx") {
            let f: unsafe extern "C" fn(*mut c_void, *mut c_void) -> c_int = std::mem::transmute(f);
            f(global_ref(env, ctx), std::ptr::null_mut()); // kept for the life of the process
        }
    }
}

/// `start(ctx, uiDir, dataDir, scale, hasFile, lang): String?` (null when started, else the error)
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_start(
    env: Env,
    _cls: Obj,
    ctx: Obj,
    ui: Obj,
    data: Obj,
    scale: f32,
    has_file: u8,
    lang: Obj,
) -> Obj {
    // number formatting in mpv and libass expects the C locale
    extern "C" {
        fn setlocale(cat: c_int, locale: *const c_char) -> *mut c_char;
    }
    setlocale(1 /* LC_NUMERIC on bionic */, c"C".as_ptr());
    give_ffmpeg_the_vm(env, ctx);
    let (ui, data, lang) = (string(env, ui), string(env, data), string(env, lang));
    match crate::start(Path::new(&ui), Path::new(&data), scale, has_file != 0, &lang) {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => {
            log(&format!("start failed: {e}"));
            new_string(env, &e)
        }
    }
}

/// `say(key): String`: a text in the language Dōga speaks (`src/words.rs`).
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_say(env: Env, _cls: Obj, key: Obj) -> Obj {
    new_string(env, crate::words::tr(&string(env, key)))
}

/// `attach(surface)`: draw on this Surface from now on.
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_attach(env: Env, _cls: Obj, surface: Obj) {
    let Some(app) = APP.get() else { return };
    let mut cur = app.surface.lock().unwrap();
    let g = global_ref(env, surface);
    app.mpv.opt_i64("wid", g as i64);
    if *cur != 0 {
        delete_global_ref(env, *cur as Obj);
    }
    *cur = g as usize;
    app.mpv.set_prop("force-window", "yes");
    app.mpv.set_prop("vo", "gpu-next");
    let files = std::mem::take(&mut *app.pending.lock().unwrap());
    crate::play(&app.mpv, &files);
}

/// `open(files[], titles[])`: play these, now or once there is a Surface.
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_open(env: Env, _cls: Obj, files: Obj, titles: Obj) {
    let Some(app) = APP.get() else { return };
    let files: Vec<_> = string_array(env, files).into_iter().zip(string_array(env, titles)).collect();
    let surface = app.surface.lock().unwrap();
    if *surface == 0 {
        *app.pending.lock().unwrap() = files;
    } else {
        crate::play(&app.mpv, &files);
    }
}

#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_resize(_env: Env, _cls: Obj, w: c_int, h: c_int) {
    if let Some(app) = APP.get() {
        app.mpv.set_prop("android-surface-size", &format!("{w}x{h}"));
    }
}

/// `detach()`: the Surface is going away; stop drawing before Android frees it.
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_detach(env: Env, _cls: Obj) {
    let Some(app) = APP.get() else { return };
    let mut cur = app.surface.lock().unwrap();
    app.mpv.set_prop("vo", "null");
    app.mpv.set_prop("force-window", "no");
    app.mpv.opt_i64("wid", 0);
    if *cur != 0 {
        delete_global_ref(env, *cur as Obj);
        *cur = 0;
    }
}

/// `command(args[])`: an mpv command, as on the Windows side.
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_command(env: Env, _cls: Obj, args: Obj) {
    let Some(app) = APP.get() else { return };
    let a = string_array(env, args);
    let refs: Vec<&str> = a.iter().map(String::as_str).collect();
    if let Err(e) = app.mpv.command(&refs) {
        log(&format!("command {:?}: {e}", refs.first()));
    }
}

/// `nextEvent(): String?`: blocks until the core has something for Kotlin; null once it quits.
#[no_mangle]
pub unsafe extern "C" fn Java_io_github_invictus1_doga_Native_nextEvent(env: Env, _cls: Obj) -> Obj {
    let Some(app) = APP.get() else { return std::ptr::null_mut() };
    let msg = app.from_core.lock().unwrap().recv();
    match msg {
        Ok(m) => new_string(env, &m),
        Err(_) => std::ptr::null_mut(),
    }
}
