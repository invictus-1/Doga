// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Runs doga-thumbs.exe where it can do no harm, and feeds it one video.
//!
//! A video can be made to take over the program that reads it. So that program gets nothing worth taking:
//! - an AppContainer without capabilities, and not even what every app may read ("less privileged"):
//!   no files, no registry of the user, no network, no other programs;
//! - no windows or drawing (win32k is closed to it), no new code in memory, no DLLs from elsewhere;
//! - a job: one process, limited memory and processor time, ended together with this one;
//! - two pipes and no other handle, an empty environment, and no name of the video anywhere.
//!
//! If any of this can't be set up there is no picture. It never runs with less.

use std::ffi::{c_void, OsStr};
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use crate::{container, Handle};

/// The most one request may ask for (PIECE in decoder.c).
const PIECE: usize = 256 << 10;
/// Read from one video in all. Enough for any index and a few frames of the largest kinds.
const MOST_READ: u64 = 1 << 30;
/// Start to finish. Usually a twentieth of a second, but a busy PC can take seconds to start a program.
/// Explorer shows the usual icon while it waits, so nothing stands still.
const LONGEST: Duration = Duration::from_secs(15);
const MEMORY: usize = 1 << 30;
/// Processor time, all threads together, in units of 100 ns.
const WORK: i64 = 12 * 10_000_000;
const LARGEST_SIDE: u32 = 1024;

/// Where the bytes come from.
pub trait Source {
    fn len(&mut self) -> Option<u64>;
    fn read_at(&mut self, at: u64, buf: &mut [u8]) -> Option<usize>;
}

pub struct Picture {
    pub w: u32,
    pub h: u32,
    pub bgra: Vec<u8>,
}

#[repr(C)]
struct StartupInfoEx {
    cb: u32,
    reserved: *mut u16,
    desktop: *mut u16,
    title: *mut u16,
    place: [u32; 8],
    show: u16,
    cb_reserved2: u16,
    reserved2: *mut u8,
    stdin: Handle,
    stdout: Handle,
    stderr: Handle,
    attributes: *mut c_void,
}

#[repr(C)]
struct ProcessInfo {
    process: Handle,
    thread: Handle,
    pid: u32,
    tid: u32,
}

#[repr(C)]
struct SecurityCapabilities {
    sid: *mut c_void,
    capabilities: *mut c_void,
    count: u32,
    reserved: u32,
}

#[repr(C)]
#[derive(Default)]
struct JobLimits {
    process_time: i64,
    job_time: i64,
    flags: u32,
    min_set: usize,
    max_set: usize,
    active: u32,
    affinity: usize,
    priority: u32,
    scheduling: u32,
    io: [u64; 6],
    process_memory: usize,
    job_memory: usize,
    peak_process: usize,
    peak_job: usize,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreatePipe(read: *mut Handle, write: *mut Handle, sa: *const c_void, size: u32) -> i32;
    fn SetHandleInformation(h: Handle, mask: u32, flags: u32) -> i32;
    fn CloseHandle(h: Handle) -> i32;
    fn ReadFile(h: Handle, buf: *mut u8, n: u32, got: *mut u32, o: *mut c_void) -> i32;
    fn WriteFile(h: Handle, buf: *const u8, n: u32, put: *mut u32, o: *mut c_void) -> i32;
    fn CreateJobObjectW(sa: *const c_void, name: *const u16) -> Handle;
    fn SetInformationJobObject(job: Handle, class: i32, info: *const c_void, n: u32) -> i32;
    fn TerminateJobObject(job: Handle, code: u32) -> i32;
    fn InitializeProcThreadAttributeList(list: *mut c_void, count: u32, flags: u32, size: *mut usize) -> i32;
    fn UpdateProcThreadAttribute(list: *mut c_void, flags: u32, what: usize, value: *const c_void, n: usize, old: *mut c_void, got: *mut usize) -> i32;
    fn DeleteProcThreadAttributeList(list: *mut c_void);
    fn CreateProcessW(exe: *const u16, cmd: *mut u16, pa: *const c_void, ta: *const c_void, inherit: i32, flags: u32, env: *const c_void, dir: *const u16, si: *const StartupInfoEx, pi: *mut ProcessInfo) -> i32;
    fn GetSystemDirectoryW(buf: *mut u16, n: u32) -> u32;
    fn GetSystemWindowsDirectoryW(buf: *mut u16, n: u32) -> u32;
}
struct Owned(Handle);
impl Drop for Owned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CloseHandle(self.0) };
        }
    }
}

/// The running program, ended when this goes.
struct Caged {
    job: Owned,
    #[cfg(debug_assertions)]
    process: Owned,
    to: Owned,
    from: Owned,
}
impl Drop for Caged {
    fn drop(&mut self) {
        unsafe { TerminateJobObject(self.job.0, 0) };
    }
}

fn wide(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain([0]).collect()
}

fn system_folder(get: unsafe extern "system" fn(*mut u16, u32) -> u32) -> Option<Vec<u16>> {
    let mut buf = vec![0u16; 300];
    let n = unsafe { get(buf.as_mut_ptr(), buf.len() as u32) } as usize;
    (n > 0 && n < buf.len()).then(|| buf[..n].to_vec())
}

/// (the end kept here, the end given away)
fn pipe(given_reads: bool) -> Option<(Owned, Owned)> {
    let (mut r, mut w) = (std::ptr::null_mut(), std::ptr::null_mut());
    if unsafe { CreatePipe(&mut r, &mut w, std::ptr::null(), PIECE as u32) } == 0 {
        return None;
    }
    let (r, w) = (Owned(r), Owned(w));
    let (kept, given) = if given_reads { (w, r) } else { (r, w) };
    (unsafe { SetHandleInformation(given.0, 1, 1) } != 0).then_some((kept, given))
}

fn job() -> Option<Owned> {
    const CPU: u32 = 0x2;
    const ONE: u32 = 0x8;
    const PROCESS_MEMORY: u32 = 0x100;
    const DIE_QUIETLY: u32 = 0x400;
    const END_WITH_US: u32 = 0x2000;
    let job = Owned(unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) });
    if job.0.is_null() {
        return None;
    }
    let limits = JobLimits {
        process_time: WORK,
        flags: CPU | ONE | PROCESS_MEMORY | DIE_QUIETLY | END_WITH_US,
        active: 1,
        process_memory: MEMORY,
        ..Default::default()
    };
    let ui = 0xFFu32; // no clipboard, no desktops, no settings, no other program's windows
    let set = |class, p: *const c_void, n| unsafe { SetInformationJobObject(job.0, class, p, n as u32) != 0 };
    (set(9, &limits as *const _ as _, std::mem::size_of::<JobLimits>()) && set(4, &ui as *const _ as _, 4)).then_some(job)
}

fn start(exe: &Path) -> Option<Caged> {
    const HANDLES: usize = 0x2_0002;
    const MITIGATIONS: usize = 0x2_0007;
    const CONTAINER: usize = 0x2_0009;
    const JOBS: usize = 0x2_000D;
    const CHILDREN: usize = 0x2_000E;
    const ALL_PACKAGES: usize = 0x2_000F;
    // relocated images, strict heap and handles, high-entropy addresses, no win32k, no extension points,
    // no new code, no fonts of its own, no images from a share or of low trust, System32 first
    const MITIGATE: u64 = 1 << 8 | 1 << 12 | 1 << 16 | 1 << 20 | 1 << 24 | 1 << 28 | 1 << 32 | 1 << 36 | 1 << 48 | 1 << 52 | 1 << 56 | 1 << 60;
    const FLAGS: u32 = 0x8_0000 | 0x400 | 0x0800_0000 | 0x4000; // attributes, Unicode environment, no console, below normal

    let sid = container::sid()?;
    let job = job()?;
    let (to, their_in) = pipe(true)?;
    let (from, their_out) = pipe(false)?;

    let handles = [their_in.0, their_out.0];
    let container = SecurityCapabilities { sid: sid.0, capabilities: std::ptr::null_mut(), count: 0, reserved: 0 };
    let (one, mitigate) = (1u32, MITIGATE);
    let wanted: [(usize, *const c_void, usize); 6] = [
        (HANDLES, handles.as_ptr() as _, std::mem::size_of_val(&handles)),
        (MITIGATIONS, &mitigate as *const _ as _, 8),
        (CONTAINER, &container as *const _ as _, std::mem::size_of::<SecurityCapabilities>()),
        (JOBS, &job.0 as *const _ as _, 8),
        (CHILDREN, &one as *const _ as _, 4),
        (ALL_PACKAGES, &one as *const _ as _, 4),
    ];
    let exe_w = wide(exe.as_os_str());
    let mut command = wide(OsStr::new("doga-thumbs.exe"));
    let mut dir = system_folder(GetSystemDirectoryW)?;
    dir.push(0);
    // Windows wants to change LOCALAPPDATA for the container, so there has to be one.
    let windows = system_folder(GetSystemWindowsDirectoryW)?;
    let mut env = Vec::new();
    for name in ["LOCALAPPDATA=", "SystemRoot="] {
        env.extend(name.encode_utf16());
        env.extend(&windows);
        env.push(0);
    }
    env.push(0);
    let mut pi = ProcessInfo { process: std::ptr::null_mut(), thread: std::ptr::null_mut(), pid: 0, tid: 0 };
    unsafe {
        let mut size = 0usize;
        InitializeProcThreadAttributeList(std::ptr::null_mut(), wanted.len() as u32, 0, &mut size);
        let mut list = vec![0usize; size.div_ceil(8)];
        let list = list.as_mut_ptr() as *mut c_void;
        if InitializeProcThreadAttributeList(list, wanted.len() as u32, 0, &mut size) == 0 {
            return None;
        }
        let ok = wanted.iter().all(|(what, p, n)| UpdateProcThreadAttribute(list, 0, *what, *p, *n, std::ptr::null_mut(), std::ptr::null_mut()) != 0);
        let mut si: StartupInfoEx = std::mem::zeroed();
        si.cb = std::mem::size_of::<StartupInfoEx>() as u32;
        si.place[7] = 0x100; // STARTF_USESTDHANDLES
        si.stdin = their_in.0;
        si.stdout = their_out.0;
        si.attributes = list;
        let ok = ok && CreateProcessW(exe_w.as_ptr(), command.as_mut_ptr(), std::ptr::null(), std::ptr::null(), 1, FLAGS, env.as_ptr() as _, dir.as_ptr(), &si, &mut pi) != 0;
        #[cfg(debug_assertions)]
        if !ok {
            eprintln!("couldn't start it: {}", std::io::Error::last_os_error());
        }
        DeleteProcThreadAttributeList(list);
        if !ok {
            return None;
        }
    }
    let (process, _thread) = (Owned(pi.process), Owned(pi.thread));
    #[cfg(not(debug_assertions))]
    drop(process);
    Some(Caged {
        job,
        #[cfg(debug_assertions)]
        process,
        to,
        from,
    })
}

impl Caged {
    fn get(&self, buf: &mut [u8]) -> Option<()> {
        let mut done = 0;
        while done < buf.len() {
            let mut n = 0u32;
            if unsafe { ReadFile(self.from.0, buf[done..].as_mut_ptr(), (buf.len() - done) as u32, &mut n, std::ptr::null_mut()) } == 0 || n == 0 {
                return None;
            }
            done += n as usize;
        }
        Some(())
    }

    fn put(&self, buf: &[u8]) -> Option<()> {
        let mut done = 0;
        while done < buf.len() {
            let mut n = 0u32;
            if unsafe { WriteFile(self.to.0, buf[done..].as_ptr(), (buf.len() - done) as u32, &mut n, std::ptr::null_mut()) } == 0 || n == 0 {
                return None;
            }
            done += n as usize;
        }
        Some(())
    }

    /// Answer what it asks for until it has a picture. It isn't trusted: every number is checked.
    fn serve(&self, from: &mut dyn Source, size: u64, side: u32) -> Option<Picture> {
        let word = |b: &[u8]| u32::from_le_bytes(b.try_into().unwrap());
        let mut hello = b"DOGT".to_vec();
        hello.extend(side.to_le_bytes());
        hello.extend(size.to_le_bytes());
        self.put(&hello)?;
        let mut piece = vec![0u8; 4 + PIECE];
        let mut read = 0u64;
        loop {
            let mut kind = [0u8; 1];
            let answer = self.get(&mut kind);
            #[cfg(debug_assertions)]
            if answer.is_none() {
                #[link(name = "kernel32")]
                extern "system" {
                    fn WaitForSingleObject(h: Handle, ms: u32) -> u32;
                    fn GetExitCodeProcess(h: Handle, code: *mut u32) -> i32;
                }
                let mut code = 0;
                unsafe { WaitForSingleObject(self.process.0, 500) };
                unsafe { GetExitCodeProcess(self.process.0, &mut code) };
                eprintln!("ended without an answer: {code:#x}");
            }
            answer?;
            match kind[0] {
                b'R' => {
                    let mut ask = [0u8; 12];
                    self.get(&mut ask)?;
                    let at = u64::from_le_bytes(ask[..8].try_into().unwrap());
                    let n = word(&ask[8..]) as usize;
                    read += n as u64;
                    if n > PIECE || at > size || read > MOST_READ {
                        return None;
                    }
                    let got = from.read_at(at, &mut piece[4..4 + n]).unwrap_or(0).min(n);
                    piece[..4].copy_from_slice(&(got as u32).to_le_bytes());
                    self.put(&piece[..4 + got])?;
                }
                b'P' => {
                    let mut head = [0u8; 8];
                    self.get(&mut head)?;
                    let (w, h) = (word(&head[..4]), word(&head[4..]));
                    if w == 0 || h == 0 || w > side || h > side {
                        return None;
                    }
                    let mut bgra = vec![0u8; w as usize * h as usize * 4];
                    self.get(&mut bgra)?;
                    return Some(Picture { w, h, bgra });
                }
                _ => return None,
            }
        }
    }
}

/// One picture out of the video, at most `side` wide and high. `exe` is doga-thumbs.exe.
pub fn picture(exe: &Path, from: &mut dyn Source, side: u32) -> Option<Picture> {
    let size = from.len().filter(|n| *n > 0)?;
    let side = side.clamp(16, LARGEST_SIDE);
    let caged = start(exe)?;
    // Ends it when the time is up; the reads here then fail at once. Joined before returning, because
    // Windows may unload this DLL at any time after that.
    std::thread::scope(|s| {
        let (done, wait) = mpsc::channel::<()>();
        let job = caged.job.0 as usize;
        std::thread::Builder::new()
            .spawn_scoped(s, move || {
                if wait.recv_timeout(LONGEST) == Err(mpsc::RecvTimeoutError::Timeout) {
                    unsafe { TerminateJobObject(job as Handle, 1) };
                }
            })
            .ok()?;
        let picture = caged.serve(from, size, side);
        drop(done);
        picture
    })
}
