// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! What could a taken-over doga-thumbs.exe do? burglar.rs takes its place, tries, and reports.
//!   cargo build --examples, then target/debug/examples/breakout.exe        (after: one make)

const TRIES: [&str; 11] = [
    "read this program's own file", "read a file of the user", "list the user's folder", "write into the user's folder", "read C:\\Windows\\win.ini",
    "connect to this PC", "connect to the internet", "start another program", "use windows (user32)", "make new code in memory", "take 2 GB of memory",
];

struct Text(Vec<u8>);
impl doga_thumbs::Source for Text {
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

fn main() {
    let me = std::env::current_exe().unwrap().with_file_name("burglar.exe");
    let home = std::env::var("USERPROFILE").unwrap();
    let dir = std::env::temp_dir();
    let file = dir.join("breakout-secret.txt");
    std::fs::write(&file, "secret").unwrap();
    let door = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let text = format!("{}\n{}\n{home}\n{}", me.display(), file.display(), door.local_addr().unwrap().port());
    let p = doga_thumbs::picture(&me, &mut Text(text.into_bytes()), 64).expect("it didn't answer (was the container made?)");
    for (i, what) in TRIES.iter().enumerate() {
        println!("{what:<34} {}", if p.bgra[i * 4] == 0 { "refused" } else { "ALLOWED" });
    }
    let _ = std::fs::remove_file(file);
}
