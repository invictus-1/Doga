// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Host logic shared by the Windows app and the Android app: what the UI script asks of the
//! host that isn't about windows or the OS (series playlists, the next episode, settings).

use std::path::Path;

use crate::mpv::Mpv;
use crate::series;

/// settings.json as the UI script wrote it, without the blanks around keys and values, for the simple
/// `"key":value` checks the host does. The texts themselves keep theirs. Falls back to the previous copy if the file is missing or was cut short.
pub fn read_settings(data: &Path) -> String {
    for name in ["settings.json", "settings.json.bak"] {
        let s = without_blanks(&std::fs::read_to_string(data.join(name)).unwrap_or_default());
        let t = s.trim();
        if t.starts_with('{') && t.ends_with('}') {
            return s;
        }
    }
    String::new()
}

/// JSON without the blanks between its parts. What stands in quotes stays as it is.
fn without_blanks(json: &str) -> String {
    let (mut quoted, mut escaped) = (false, false);
    json.chars().filter(|&c| {
        if quoted {
            (quoted, escaped) = (escaped || c != '"', !escaped && c == '\\');
            return true;
        }
        quoted = c == '"';
        !c.is_ascii_whitespace()
    }).collect()
}

#[test]
fn blanks_go_only_between_the_parts() {
    assert_eq!(without_blanks("{ \"a\" : false,\r\n\t\"b c\": [ 1, \"d  e\" ] }"), r#"{"a":false,"b c":[1,"d  e"]}"#);
    // a quote inside a text doesn't end it, a backslash before the last quote does
    assert_eq!(without_blanks(r#"{ "a": "x \" : y", "b": "C:\\ d\\", "c": 1 }"#), r#"{"a":"x \" : y","b":"C:\\ d\\","c":1}"#);
}

/// One value inside mpv's comma-separated `script-opts`, length-quoted (`%n%text`) so a path
/// with a comma or quote in it arrives whole.
pub fn opt_quote(v: &str) -> String {
    format!("%{}%{}", v.len(), v)
}

/// Dōga's own pages, the only ones a message may open.
pub fn own_page(url: &str) -> bool {
    matches!(url, "https://github.com/invictus-1/Doga"
        | "https://github.com/invictus-1/Doga#licence"
        | "https://github.com/invictus-1/Doga/releases/latest")
}

#[test]
fn only_the_three_ui_links() {
    for suffix in ["", "#licence", "/releases/latest"] {
        assert!(own_page(&format!("https://github.com/invictus-1/Doga{suffix}")));
    }
    assert!(!own_page("https://github.com/invictus-1/DogaOther"));
}

/// What belongs to one video and goes back to normal for the next: paused, the picked video track, how
/// the picture was turned or stretched, and the subtitle delay (one saved with a file comes back with
/// it). The speed stays: many keep it for a whole series.
pub const PER_FILE: &str = "pause,vid,video-aspect-override,video-rotate,deinterlace,sub-delay";

/// What is kept with a video's place.
pub const KEPT_WITH_FILE: &str = "start,aid,sid,sub-delay";

/// When a single file is opened, fill the playlist with the rest of its series.
pub fn on_file_loaded(m: &Mpv, data: &Path) {
    let t0 = std::time::Instant::now();
    fill_playlist(m, data);
    if cfg!(debug_assertions) && std::env::var_os("DOGA_MSG_LEVEL").is_some() {
        eprintln!("[doga] playlist filled in {:.1} ms", t0.elapsed().as_secs_f64() * 1000.0);
    }
}

pub fn fill_playlist(m: &Mpv, data: &Path) {
    // one at a time, or two would both find a single entry and add the series twice
    static ONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
    fill_with(m, data, series::detect);
}

pub fn fill_with(m: &Mpv, data: &Path, detect: impl Fn(&Path) -> Option<series::Series>) {
    // Settings › General › "Build the playlist from the folder"
    if read_settings(data).contains("\"autoplaylist\":false") {
        return;
    }
    let count: usize = m.get_prop("playlist-count").and_then(|s| s.parse().ok()).unwrap_or(0);
    let Some(path) = m.get_prop("path") else { return };
    let file = Path::new(&path);
    if count != 1 || !file.is_file() {
        return;
    }
    // A list the user trimmed down to one entry (playlist panel › Remove from playlist) stays as
    // it is. The UI notes the newest entry id at the time of a removal; only a file opened
    // afresh, which gets a newer id, is filled in again.
    // (user-data comes back as JSON, so the UI's string arrives in quotes)
    let num = |name: &str| m.get_prop(name).and_then(|s| s.trim_matches('"').parse::<f64>().ok());
    let trimmed = num("user-data/doga/trimmed").unwrap_or(-1.0);
    let id = num("playlist/0/id").unwrap_or(f64::MAX);
    if id <= trimmed {
        return;
    }
    let found = detect(file);
    // the folder may have taken its time, and another video been opened since
    let still = || m.get_prop("path").as_deref() == Some(&path) && num("playlist/0/id").unwrap_or(f64::MAX) == id
        && m.get_prop("playlist-count").as_deref() == Some("1");
    if !still() {
        return;
    }
    let Some(s) = found else {
        // no series: the folder is only counted for the playlist's footer
        let dir_total = file
            .parent()
            .and_then(|d| std::fs::read_dir(d).ok())
            .map(|rd| rd.filter_map(|e| e.ok()).filter(|e| series::is_video(&e.path())).count())
            .unwrap_or(1);
        if !still() {
            return;
        }
        publish_series(m, None, dir_total, &[(path.clone(), String::new())]);
        return;
    };
    let mut entries = Vec::with_capacity(s.files.len());
    for (i, f) in s.files.iter().enumerate() {
        let fs = f.to_string_lossy().into_owned();
        if i == s.current {
            entries.push((path.clone(), s.labels[i].clone()));
            continue;
        }
        if i < s.current {
            // insert before the playing file, keeping order
            if m.command(&["loadfile", &fs, "insert-at", &i.to_string()]).is_err() {
                let _ = m.command(&["loadfile", &fs, "append"]);
                let last = m.get_prop("playlist-count").unwrap_or_default();
                let last: usize = last.parse().unwrap_or(1);
                let _ = m.command(&["playlist-move", &(last - 1).to_string(), &i.to_string()]);
            }
        } else {
            let _ = m.command(&["loadfile", &fs, "append"]);
        }
        entries.push((fs, s.labels[i].clone()));
    }
    publish_series(m, Some(&s.name), s.total, &entries);
}

/// Hand the detection result to the UI script as JSON in user-data/doga/series.
pub fn publish_series(m: &Mpv, name: Option<&str>, total: usize, entries: &[(String, String)]) {
    let mut j = String::from("{");
    j += &format!("\"name\":{},", name.map_or("null".to_string(), json_str));
    j += &format!("\"matched\":{},\"total\":{},\"entries\":{{", entries.len(), total);
    for (i, (p, l)) in entries.iter().enumerate() {
        if i > 0 {
            j.push(',');
        }
        j += &format!("{}:{}", json_str(p), json_str(l));
    }
    j += "}}";
    m.set_prop("user-data/doga/series", &j);
    let _ = m.command(&["script-message-to", "doga", "doga-series", &j]);
}

/// What follows `path` in its series, for the start screen's Continue row:
/// `{"for":path,"name":series|null,"next":[[path,label],…]}`.
pub fn publish_next(m: &Mpv, path: &str) {
    let mut j = format!("{{\"for\":{},", json_str(path));
    match Some(Path::new(path)).filter(|p| p.is_file()).and_then(series::detect) {
        Some(s) => {
            j += &format!("\"name\":{},\"next\":[", json_str(&s.name));
            let after = s.files.iter().zip(&s.labels).skip(s.current + 1).take(300);
            for (i, (f, l)) in after.enumerate() {
                if i > 0 {
                    j.push(',');
                }
                j += &format!("[{},{}]", json_str(&f.to_string_lossy()), json_str(l));
            }
            j += "]}";
        }
        None => j += "\"name\":null,\"next\":[]}",
    }
    let _ = m.command(&["script-message-to", "doga", "doga-next", &j]);
}

/// `"key":"value"` from flat JSON written by the UI script (simple values only).
pub fn json_str_field(json: &str, key: &str) -> Option<String> {
    let pat = format!("\"{key}\":\"");
    let start = json.find(&pat)? + pat.len();
    let end = json[start..].find('"')? + start;
    Some(json[start..end].to_string())
}

pub fn json_str(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o += "\\\"",
            '\\' => o += "\\\\",
            '\n' => o += "\\n",
            '\r' => o += "\\r",
            '\t' => o += "\\t",
            c if (c as u32) < 0x20 => o += &format!("\\u{:04x}", c as u32),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}
