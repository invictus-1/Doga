// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! For trying videos without Explorer: `one <doga-thumbs.exe> <side> <folder for .bmp files, or -> <video>...`
//! Before: `one make`. When done: `one remove`.

use std::io::{Read, Seek, SeekFrom, Write};

struct File(std::fs::File, u64);

impl doga_thumbs::Source for File {
    fn len(&mut self) -> Option<u64> {
        self.0.metadata().ok().map(|m| m.len())
    }
    fn read_at(&mut self, at: u64, buf: &mut [u8]) -> Option<usize> {
        self.0.seek(SeekFrom::Start(at)).ok()?;
        let n = self.0.read(buf).ok()?;
        self.1 += n as u64;
        Some(n)
    }
}

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args[0] == "make" || args[0] == "remove" {
        return println!("{}", if args[0] == "make" { doga_thumbs::container::make() } else { doga_thumbs::container::remove() });
    }
    let side = args[1].to_string_lossy().parse().unwrap();
    for video in &args[3..] {
        let name = std::path::Path::new(video).file_name().unwrap().to_string_lossy().into_owned();
        let Ok(f) = std::fs::File::open(video) else { continue };
        let mut f = File(f, 0);
        let t = std::time::Instant::now();
        let p = doga_thumbs::picture(args[0].as_ref(), &mut f, side);
        let ms = t.elapsed().as_millis();
        match p {
            None => println!("{name:<34} none       {ms:>5} ms  {:>7} KB read", f.1 >> 10),
            Some(p) => {
                println!("{name:<34} {:>4}x{:<4}  {ms:>5} ms  {:>7} KB read", p.w, p.h, f.1 >> 10);
                if args[2] != "-" {
                    let mut b = b"BM".to_vec();
                    for n in [54 + p.bgra.len() as u32, 0, 54, 40, p.w, (p.h as i32).wrapping_neg() as u32, 1 | 32 << 16, 0, 0, 0, 0, 0, 0] {
                        b.extend(n.to_le_bytes());
                    }
                    b.extend(&p.bgra);
                    let _ = std::fs::File::create(std::path::Path::new(&args[2]).join(name + ".bmp")).unwrap().write_all(&b);
                }
            }
        }
    }
}
