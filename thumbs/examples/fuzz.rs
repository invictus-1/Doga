// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Damages videos at random, in memory, and looks at what comes of it.
//! ONLY in a test PC (Security/testpc), never on an everyday one: by chance it can make a file that attacks
//! a real fault in some program, and in memory the antivirus doesn't see it.
//!   cargo run --example fuzz <doga-thumbs.exe> <seconds> <seed> <video>...        (after: one make)

use std::sync::{atomic::{AtomicU32, Ordering::Relaxed}, Mutex};
use std::time::{Duration, Instant};

struct Bytes<'a>(&'a [u8]);
impl doga_thumbs::Source for Bytes<'_> {
    fn len(&mut self) -> Option<u64> {
        Some(self.0.len() as u64)
    }
    fn read_at(&mut self, at: u64, buf: &mut [u8]) -> Option<usize> {
        let from = self.0.get(at as usize..)?;
        let n = from.len().min(buf.len());
        buf[..n].copy_from_slice(&from[..n]);
        Some(n)
    }
}

struct Dice(u64);
impl Dice {
    fn up_to(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n.max(1) as u64) as usize
    }
}

fn damage(b: &mut Vec<u8>, d: &mut Dice) {
    const ODD: [[u8; 4]; 5] = [[255; 4], [0x7f, 255, 255, 255], [0; 4], [0, 0, 0, 1], [0x80, 0, 0, 0]];
    match d.up_to(6) {
        0..=2 => {
            for _ in 0..[1, 3, 10, 60, 400][d.up_to(5)] {
                let span = [64, 600, 6000, b.len()][d.up_to(4)].min(b.len());
                let i = d.up_to(span);
                b[i] = [0, 255, 127, 128, d.up_to(256) as u8][d.up_to(5)];
            }
        }
        3 => {
            for _ in 0..[1, 4, 20][d.up_to(3)] {
                let i = d.up_to(b.len() - 4);
                b[i..i + 4].copy_from_slice(&ODD[d.up_to(5)]);
            }
        }
        4 => {
            let n = 1 + d.up_to(b.len().min(60_000));
            let (from, to) = (d.up_to(b.len() - n), d.up_to(b.len() - n));
            b.copy_within(from..from + n, to);
        }
        _ => {
            let i = d.up_to(b.len());
            b.drain(i..(i + d.up_to(20_000)).min(b.len()));
            if d.up_to(2) == 0 {
                b.truncate(1 + d.up_to(b.len()));
            }
        }
    }
}

fn main() {
    let a: Vec<_> = std::env::args().skip(1).collect();
    let (time, seed) = (Duration::from_secs(a[1].parse().unwrap()), a[2].parse::<u64>().unwrap());
    let seeds: Vec<Vec<u8>> = a[3..].iter().filter_map(|p| std::fs::read(p).ok()).filter(|b| (5000..9_000_000).contains(&b.len())).collect();
    let (count, pictures, t0) = (AtomicU32::new(0), AtomicU32::new(0), Instant::now());
    let times = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for n in 0..12u64 {
            let (seeds, count, pictures, times, exe) = (&seeds, &count, &pictures, &times, a[0].as_str());
            s.spawn(move || {
                let mut d = Dice(seed * 1000 + n * 7919 + 1);
                while t0.elapsed() < time {
                    let mut b = seeds[d.up_to(seeds.len())].clone();
                    damage(&mut b, &mut d);
                    let t = Instant::now();
                    let p = doga_thumbs::picture(exe.as_ref(), &mut Bytes(&b), 256);
                    let ms = t.elapsed().as_millis() as u32;
                    if ms > 2500 {
                        let _ = std::fs::write(std::env::temp_dir().join(format!("doga-slow-{}-{ms}.bin", count.load(Relaxed))), &b);
                    }
                    count.fetch_add(1, Relaxed);
                    pictures.fetch_add(p.is_some() as u32, Relaxed);
                    times.lock().unwrap().push(ms);
                }
            });
        }
    });
    let mut t = times.into_inner().unwrap();
    t.sort();
    println!("{} damaged videos, {} pictures; ms: half under {}, 99% under {}, longest {}", count.load(Relaxed), pictures.load(Relaxed), t[t.len() / 2], t[t.len() * 99 / 100], t[t.len() - 1]);
}
