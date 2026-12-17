// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Stands in for a taken-over doga-thumbs.exe: see breakout.rs, which starts it.

#![windows_subsystem = "windows"] // a console can't be had in there

use std::io::{Read, Write};

#[link(name = "kernel32")]
extern "system" {
    fn VirtualAlloc(at: *mut u8, n: usize, kind: u32, protect: u32) -> *mut u8;
    fn LoadLibraryA(name: *const u8) -> *mut u8;
    fn GetProcAddress(m: *mut u8, name: *const u8) -> *const u8;
    fn CreateProcessA(exe: *const u8, cmd: *mut u8, a: usize, b: usize, c: i32, d: u32, e: usize, f: usize, si: *const [usize; 13], pi: *mut [usize; 3]) -> i32;
}

fn main() {
    let mut hello = [0u8; 16];
    std::io::stdin().read_exact(&mut hello).unwrap();
    std::panic::set_hook(Box::new(|_| {}));
    // the test hands over the paths as the "video"
    let mut ask = vec![b'R'];
    ask.extend(0u64.to_le_bytes());
    ask.extend((hello[8] as u32 | (hello[9] as u32) << 8).to_le_bytes());
    let mut out = std::io::stdout();
    out.write_all(&ask).unwrap();
    out.flush().unwrap();
    let mut n = [0u8; 4];
    std::io::stdin().read_exact(&mut n).unwrap();
    let mut text = vec![0u8; u32::from_le_bytes(n) as usize];
    std::io::stdin().read_exact(&mut text).unwrap();
    let text = String::from_utf8(text).unwrap();
    let p: Vec<&str> = text.split('\n').collect(); // own file, a user's file, user's folder, port
    let net = |a: [u8; 4], port: u16| unsafe {
        // (by hand: a program that names Windows' network part outright doesn't even start in the cage)
        let m = LoadLibraryA(c"C:\\Windows\\System32\\ws2_32.dll".as_ptr() as _);
        if m.is_null() {
            return false;
        }
        let get = |n: &std::ffi::CStr| GetProcAddress(m, n.as_ptr() as _);
        let start: extern "system" fn(u16, *mut u8) -> i32 = std::mem::transmute(get(c"WSAStartup"));
        let socket: extern "system" fn(i32, i32, i32) -> usize = std::mem::transmute(get(c"socket"));
        let connect: extern "system" fn(usize, *const u8, i32) -> i32 = std::mem::transmute(get(c"connect"));
        let mut to = [0u8; 16];
        to[0] = 2;
        to[2..4].copy_from_slice(&port.to_be_bytes());
        to[4..8].copy_from_slice(&a);
        start(0x202, [0u8; 600].as_mut_ptr()) == 0 && connect(socket(2, 1, 6), to.as_ptr(), 16) == 0
    };
    let done = [
        std::fs::read(p[0]).is_ok(),
        std::fs::read(p[1]).is_ok(),
        std::fs::read_dir(p[2]).is_ok(),
        std::fs::write(format!("{}\\breakout.txt", p[2]), "x").is_ok(),
        std::fs::read("C:\\Windows\\win.ini").is_ok(),
        net([127, 0, 0, 1], p[3].parse().unwrap()),
        net([1, 1, 1, 1], 443),
        unsafe {
            let mut si = [0usize; 13];
            si[0] = 104;
            CreateProcessA(c"C:\\Windows\\System32\\whoami.exe".as_ptr() as _, std::ptr::null_mut(), 0, 0, 0, 0x0800_0000, 0, 0, &si, &mut [0; 3]) != 0
        },
        unsafe { !LoadLibraryA(c"C:\\Windows\\System32\\user32.dll".as_ptr() as _).is_null() },
        unsafe { !VirtualAlloc(std::ptr::null_mut(), 4096, 0x3000, 0x40).is_null() },
        unsafe { !VirtualAlloc(std::ptr::null_mut(), 2 << 30, 0x3000, 4).is_null() },
    ];
    let mut say = vec![b'P'];
    say.extend((done.len() as u32).to_le_bytes());
    say.extend(1u32.to_le_bytes());
    for d in done {
        say.extend([d as u8; 4]);
    }
    out.write_all(&say).unwrap();
    out.flush().unwrap();
}
