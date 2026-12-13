// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Directories: the folders the user added, scanned for videos (the UI's Directories page).
//!
//! The UI script keeps the list of folders and asks for a scan (`doga-scan <folder>…`). It runs on
//! its own thread and leaves the result in `<data>/library.json`, so the page is there at once the
//! next time, then says `doga-lib-done`. Only names and dates are read: no file is opened or changed.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::host::json_str;
use crate::mpv::Mpv;
use crate::series::{is_video, natural_cmp};

/// Only the newest scan counts: an older one stops as soon as it sees a newer number.
static SCAN: AtomicU64 = AtomicU64::new(0);

const MAX_DEPTH: usize = 32;

/// Folders that are never the user's videos: hidden ones, Windows' own, and the apps' private
/// area at the top of a phone's storage.
fn skip_dir(parent: &Path, name: &str) -> bool {
    name.starts_with('.')
        || name.eq_ignore_ascii_case("$RECYCLE.BIN")
        || name.eq_ignore_ascii_case("System Volume Information")
        || (name == "Android" && parent.join("Android/data").is_dir())
}

/// `.ts` and `.mts` are also TypeScript: source code is small, a recording never is.
fn source_code(p: &Path) -> bool {
    let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    (ext == "ts" || ext == "mts") && std::fs::metadata(p).map(|m| m.len() < 512 * 1024).unwrap_or(false)
}

/// When a file came to be here, in unix seconds: made or last changed, whichever is later (a copy
/// keeps its old date of change). 0 if unknown.
fn since(e: &std::fs::DirEntry) -> u64 {
    let Ok(m) = e.metadata() else { return 0 };
    let secs = |t: std::io::Result<SystemTime>| t.ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map_or(0, |d| d.as_secs());
    secs(m.modified()).max(secs(m.created()))
}

/// The subfolders and videos (with their dates) directly inside `dir`, each in natural order; None
/// if it can't be read.
fn list(dir: &Path) -> Option<(Vec<String>, Vec<(String, u64)>)> {
    let (mut dirs, mut files) = (Vec::new(), Vec::new());
    for e in std::fs::read_dir(dir).ok()?.filter_map(|e| e.ok()) {
        let Ok(kind) = e.file_type() else { continue };
        // a name that isn't valid text could not be opened again from the list
        let Ok(name) = e.file_name().into_string() else { continue };
        if kind.is_dir() {
            if !skip_dir(dir, &name) {
                dirs.push(name);
            }
        } else if !name.starts_with('.') && is_video(Path::new(&name)) {
            // linked files count, linked folders don't (they can lead in circles)
            let p = e.path();
            if (kind.is_file() || p.is_file()) && !source_code(&p) {
                files.push((name, since(&e)));
            }
        }
    }
    dirs.sort_by(|a, b| natural_cmp(a, b));
    files.sort_by(|a, b| natural_cmp(&a.0, &b.0));
    Some((dirs, files))
}

/// Every video under `dir`: subfolders first, then the folder's own, the order the page lists them.
/// `tick` is called per folder with the number found so far; false stops the walk.
fn walk(dir: &Path, depth: usize, out: &mut Vec<(PathBuf, u64)>, tick: &mut dyn FnMut(usize) -> bool) -> bool {
    if depth > MAX_DEPTH {
        return true;
    }
    if !tick(out.len()) {
        return false;
    }
    let Some((dirs, files)) = list(dir) else { return true };
    for d in dirs {
        if !walk(&dir.join(d), depth + 1, out, tick) {
            return false;
        }
    }
    out.extend(files.into_iter().map(|(f, t)| (dir.join(f), t)));
    true
}

/// `{"roots":[{"path":…,"ok":true,"files":[…],"times":[…]},…]}`, or None when a newer scan took over.
fn scan(roots: &[String], tick: &mut dyn FnMut(usize) -> bool) -> Option<String> {
    let mut j = String::from("{\"roots\":[");
    let mut before = 0;
    for (i, root) in roots.iter().enumerate() {
        let dir = Path::new(root);
        let ok = std::fs::read_dir(dir).is_ok();
        let mut files = Vec::new();
        if ok && !walk(dir, 0, &mut files, &mut |n| tick(before + n)) {
            return None;
        }
        before += files.len();
        if i > 0 {
            j.push(',');
        }
        j += &format!("{{\"path\":{},\"ok\":{ok},\"files\":[", json_str(root));
        for (k, f) in files.iter().enumerate() {
            if k > 0 {
                j.push(',');
            }
            j += &json_str(&f.0.to_string_lossy());
        }
        let times: Vec<String> = files.iter().map(|f| f.1.to_string()).collect();
        j += &format!("],\"times\":[{}]}}", times.join(","));
    }
    j += "]}";
    Some(j)
}

fn say(m: &Mpv, args: &[&str]) {
    let mut a = vec!["script-message-to", "doga"];
    a.extend(args);
    let _ = m.command(&a);
}

/// `doga-scan <folder>…`
pub fn spawn_scan(m: Arc<Mpv>, data: PathBuf, roots: Vec<String>) {
    let me = SCAN.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::spawn(move || {
        let mut told = Instant::now();
        let found = scan(&roots, &mut |n| {
            if told.elapsed() > Duration::from_millis(250) {
                told = Instant::now();
                say(&m, &["doga-lib-progress", &n.to_string()]);
            }
            SCAN.load(Ordering::SeqCst) == me
        });
        let Some(j) = found else { return };
        if SCAN.load(Ordering::SeqCst) != me {
            return;
        }
        let tmp = data.join(format!("library.json.{me}.tmp"));
        let saved = std::fs::write(&tmp, j).and_then(|_| std::fs::rename(&tmp, data.join("library.json")));
        if let Err(e) = &saved {
            crate::trouble::note(crate::problem_list::Problem::Save, e);
        }
        say(&m, &["doga-lib-done", if saved.is_ok() { "ok" } else { "fail" }]);
    });
}

/// `doga-dirs <folder>`: what is inside it, for picking a folder in the app (Android).
#[cfg_attr(windows, allow(dead_code))]
pub fn spawn_dirs(m: Arc<Mpv>, dir: String) {
    std::thread::spawn(move || {
        let (dirs, files) = list(Path::new(&dir)).unwrap_or_default();
        let names: Vec<String> = dirs.iter().map(|d| json_str(d)).collect();
        let j = format!("{{\"path\":{},\"dirs\":[{}],\"videos\":{}}}", json_str(&dir), names.join(","), files.len());
        say(&m, &["doga-dirs", &j]);
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tree(name: &str, files: &[&str]) -> PathBuf {
        let root = std::env::temp_dir().join(format!("doga-lib-{}-{name}", std::process::id()));
        for f in files {
            let p = root.join(f);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(p, b"x").unwrap();
        }
        root
    }

    fn found(root: &Path) -> Vec<String> {
        let mut out = Vec::new();
        assert!(walk(root, 0, &mut out, &mut |_| true));
        out.iter().map(|p| p.0.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/")).collect()
    }

    #[test]
    fn folders_first_in_natural_order_videos_only() {
        let root = tree("order", &["b 10.mkv", "b 2.mkv", "notes.txt", "Show/E1.mp4", "Show/Extra/a.avi", "Anime/1.mkv", ".hidden/x.mkv", "$RECYCLE.BIN/y.mkv"]);
        assert_eq!(found(&root), ["Anime/1.mkv", "Show/Extra/a.avi", "Show/E1.mp4", "b 2.mkv", "b 10.mkv"]);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn app_storage_and_source_code_are_left_out() {
        let root = tree("skip", &["Android/data/app/ad.mp4", "Android/media/z.mp4", "Movies/Android/film.mp4", "code/main.ts", "code/mod.mts"]);
        assert_eq!(found(&root), ["Movies/Android/film.mp4"]);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_missing_folder_is_reported_and_a_newer_scan_stops_this_one() {
        let root = tree("json", &["a.mkv"]);
        let gone = root.join("gone").to_string_lossy().into_owned();
        let j = scan(&[root.to_string_lossy().into_owned(), gone], &mut |_| true).unwrap();
        assert!(j.contains("\"ok\":true") && j.contains("a.mkv") && j.ends_with("\"ok\":false,\"files\":[],\"times\":[]}]}"), "{j}");
        let t: u64 = j.split("\"times\":[").nth(1).unwrap().split(']').next().unwrap().parse().unwrap();
        assert!(t > 1_700_000_000, "{j}");
        assert_eq!(scan(&[root.to_string_lossy().into_owned()], &mut |_| false), None);
        let _ = std::fs::remove_dir_all(root);
    }
}
