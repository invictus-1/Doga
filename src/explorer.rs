// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Pictures of videos in Explorer: switching them on and off.
//!
//! The work is done by doga-thumbs.dll and doga-thumbs.exe (see thumbs/). Here Windows is told about them,
//! for this user only and only for the kinds Windows shows no picture for. Another program that already
//! makes pictures for one of those kinds keeps it: nothing of anyone else's is ever written over, so there
//! is nothing to put back either.

use std::path::Path;

use crate::sys;

#[path = "../thumbs/src/container.rs"]
mod container;
#[path = "../thumbs/src/kinds.rs"]
mod kinds;
use kinds::{CLSID, KINDS, SLOT};

/// What the two files are called in Dōga's folder.
pub const FILES: [&str; 2] = ["doga-thumbs.dll", "doga-thumbs.exe"];

/// The parts of the registry this touches (tests use a corner of their own).
struct Place<'a> {
    user: &'a str,
    /// Where programs installed for everyone are. Only read.
    everyone: &'a dyn Fn(&str) -> Option<String>,
}

const HERE: Place = Place { user: r"Software\Classes", everyone: &|key| sys::reg_get_machine(&format!(r"Software\Classes\{key}")) };

/// Whether Windows asks Dōga for pictures.
pub fn on() -> bool {
    HERE.on()
}

/// Switch them on, with the DLL in `dir`. Returns whether it is on now.
pub fn switch_on(dir: &Path) -> bool {
    let dll = dir.join(FILES[0]);
    if !dll.is_file() || !dir.join(FILES[1]).is_file() {
        return false;
    }
    let ok = container::make() && HERE.switch_on(&dll);
    if !ok {
        HERE.switch_off();
        container::remove();
    }
    sys::assoc_changed();
    ok
}

pub fn switch_off() {
    HERE.switch_off();
    container::remove();
    sys::assoc_changed();
}

/// For the switch in Dōga's settings: "none" where there is nothing to switch (a portable folder leaves
/// nothing in Windows).
pub fn state(dir: &Path, portable: bool) -> &'static str {
    match () {
        _ if portable || !FILES.iter().all(|f| dir.join(f).is_file()) => "none",
        _ if on() => "on",
        _ => "off",
    }
}

/// Remove one of the two files, or a copy of one. Windows may be using it this moment: then it goes to
/// the temporary folder, under the name Seikatsu clears away. Returns whether the place is free now.
pub fn clear_away(p: &Path) -> bool {
    use std::sync::atomic::{AtomicU32, Ordering};
    static N: AtomicU32 = AtomicU32::new(0);
    if std::fs::remove_file(p).is_ok() || std::fs::symlink_metadata(p).is_err() {
        return true;
    }
    let name = format!("doga-uninstalled-{}{}.tmp", std::process::id(), N.fetch_add(1, Ordering::Relaxed));
    move_away(p, &name, &temp_dirs())
}

/// The temporary folder, and the usual one if that is another: a file in use can only be moved on its own
/// drive.
pub fn temp_dirs() -> Vec<std::path::PathBuf> {
    let mut dirs = vec![std::env::temp_dir()];
    if let Some(usual) = std::env::var_os("LOCALAPPDATA").map(|l| Path::new(&l).join("Temp")) {
        if !dirs.iter().any(|d| d.as_os_str().eq_ignore_ascii_case(&usual) || d == &usual) {
            dirs.push(usual);
        }
    }
    dirs
}

fn move_away(p: &Path, name: &str, to: &[std::path::PathBuf]) -> bool {
    to.iter().any(|d| std::fs::rename(p, d.join(name)).is_ok())
}

#[test]
fn a_file_goes_to_the_next_folder_if_the_first_wont_take_it() {
    let dir = crate::lua_test::Scratch::new("away");
    let (file, there) = (dir.0.join("doga-thumbs.dll"), dir.0.join("Temp"));
    std::fs::create_dir(&there).unwrap();
    std::fs::write(&file, "x").unwrap();
    assert!(!move_away(&file, "a.tmp", &[dir.0.join("gone")]) && file.exists());
    assert!(move_away(&file, "a.tmp", &[dir.0.join("gone"), there.clone()]) && !file.exists() && there.join("a.tmp").exists());
    assert!(temp_dirs().contains(&std::env::temp_dir()));
}

/// Whether this is one of the two, or its .new or .old.
pub fn is_ours(p: &Path) -> bool {
    p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("doga-thumbs."))
}

impl Place<'_> {
    fn class(&self) -> String {
        format!(r"{}\CLSID\{CLSID}", self.user)
    }

    fn slot(&self, kind: &str) -> String {
        format!(r"{}\.{kind}\{SLOT}", self.user)
    }

    fn on(&self) -> bool {
        sys::reg_get_str(&format!(r"{}\InprocServer32", self.class()), "").is_some()
            && KINDS.iter().any(|k| sys::reg_get_str(&self.slot(k), "").is_some_and(|v| v.eq_ignore_ascii_case(CLSID)))
    }

    /// Whether another program, or Windows itself by now, makes the pictures for this kind.
    fn taken(&self, kind: &str) -> bool {
        let others = |v: Option<String>| v.is_some_and(|v| !v.is_empty() && !v.eq_ignore_ascii_case(CLSID));
        [format!(r".{kind}\{SLOT}"), format!(r"SystemFileAssociations\.{kind}\{SLOT}")]
            .iter()
            .any(|key| others(sys::reg_get_str(&format!(r"{}\{key}", self.user), "")) || others((self.everyone)(key)))
    }

    fn switch_on(&self, dll: &Path) -> bool {
        let class = self.class();
        if !sys::reg_str(&class, "", "Dōga, pictures of videos in Explorer")
            || !sys::reg_str(&format!(r"{class}\InprocServer32"), "", &dll.to_string_lossy())
            || !sys::reg_str(&format!(r"{class}\InprocServer32"), "ThreadingModel", "Apartment")
        {
            return false;
        }
        for kind in KINDS {
            if self.taken(kind) {
                self.give_back(kind); // it came after Dōga
            } else {
                sys::reg_str(&self.slot(kind), "", CLSID);
            }
        }
        self.on()
    }

    fn switch_off(&self) {
        for kind in KINDS {
            self.give_back(kind);
        }
        sys::reg_delete_tree(&self.class());
    }

    /// Remove what Dōga wrote for this kind, and the keys around it if nothing else is in them.
    fn give_back(&self, kind: &str) {
        let slot = self.slot(kind);
        if !sys::reg_get_str(&slot, "").is_some_and(|v| v.eq_ignore_ascii_case(CLSID)) {
            return;
        }
        sys::reg_delete_default(&slot);
        let mut key = slot.as_str();
        while let Some((up, _)) = key.rsplit_once('\\').filter(|_| key.len() > self.user.len()) {
            if !sys::reg_drop_empty(key) {
                break;
            }
            key = up;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Uses a throwaway key under HKCU\Software and removes it again.
    #[test]
    fn others_keep_theirs_and_nothing_stays() {
        const ROOT: &str = r"Software\DogaExplorerTest";
        const OTHER: &str = "{11111111-2222-3333-4444-555555555555}";
        sys::reg_delete_tree(ROOT);
        let user = format!(r"{ROOT}\Classes");
        let everyone = |key: &str| match key.split('\\').next() {
            Some(".mxf") => Some(OTHER.to_string()),
            Some("SystemFileAssociations") if key.contains(".divx") => Some(OTHER.to_string()),
            _ => None,
        };
        let p = Place { user: &user, everyone: &everyone };
        let at = |k: &str| sys::reg_get_str(&p.slot(k), "");
        sys::reg_str(&p.slot("rmvb"), "", OTHER);
        sys::reg_none(&format!(r"{user}\.flv\OpenWithProgids"), "Doga.Video");
        assert!(!p.on());
        assert!(p.switch_on(Path::new(r"C:\x\doga-thumbs.dll")) && p.on());
        for k in ["flv", "f4v"] {
            assert_eq!(at(k).as_deref(), Some(CLSID), "{k}");
        }
        assert_eq!(at("rmvb").as_deref(), Some(OTHER));
        assert!(at("mxf").is_none() && at("divx").is_none());

        // another program takes one over later: it stays theirs
        sys::reg_str(&p.slot("f4v"), "", OTHER);
        p.switch_off();
        assert!(!p.on());
        assert_eq!((at("f4v").as_deref(), at("rmvb").as_deref()), (Some(OTHER), Some(OTHER)));
        assert!(!sys::reg_key_exists(&p.class()));
        assert!(!sys::reg_key_exists(&format!(r"{user}\.mxf")), "an empty key stayed");
        assert!(sys::reg_key_exists(&format!(r"{user}\.flv\OpenWithProgids")), "something else of the kind went");
        assert!(!sys::reg_key_exists(&format!(r"{user}\.flv\ShellEx")));
        sys::reg_delete_tree(ROOT);
        assert!(!sys::reg_key_exists(ROOT));
    }
}
