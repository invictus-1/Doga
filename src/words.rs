// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! What the host says (dialogs, setup, the Problems page), in the language of whoever reads it.
//! The English text is the key; a missing translation stays English. `ui/lang/*.json` hold the rest,
//! and the window reads the same files (`ui/words.lua`). `words_test.rs` finds every key and checks them.
//!
//! In a key, `{name}` is a place to fill, and what follows `||` is a hint for translators nobody sees.

#![allow(dead_code)] // Windows and the phone each use their own part

use std::collections::HashMap;
use std::sync::OnceLock;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lang {
    En,
    De,
    Es,
    Ru,
    Zh,
    Ja,
    Ko,
}

impl Lang {
    /// As Settings lists them (`ui/words.lua`, `NAMES`).
    pub const ALL: [Lang; 7] = [Lang::En, Lang::De, Lang::Es, Lang::Ru, Lang::Zh, Lang::Ja, Lang::Ko];

    pub fn tag(self) -> &'static str {
        ["en", "de", "es", "ru", "zh", "ja", "ko"][self as usize]
    }

    /// `de`, `de-AT` or `zh_Hans_CN`. None if Dōga doesn't speak it.
    pub fn from_tag(tag: &str) -> Option<Lang> {
        let first = tag.split(['-', '_', '.']).next().unwrap_or("");
        Lang::ALL.into_iter().find(|l| l.tag().eq_ignore_ascii_case(first))
    }

    /// The language Windows itself is shown in.
    #[cfg(windows)]
    pub fn of_windows() -> Lang {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetUserDefaultUILanguage() -> u16;
        }
        Lang::from_id(unsafe { GetUserDefaultUILanguage() })
    }

    pub fn from_id(id: u16) -> Lang {
        // the lower ten bits are the language, the others where it's spoken
        match id & 0x3ff {
            0x07 => Lang::De,
            0x0a => Lang::Es,
            0x19 => Lang::Ru,
            0x04 => Lang::Zh,
            0x11 => Lang::Ja,
            0x12 => Lang::Ko,
            _ => Lang::En,
        }
    }

    /// The file with its texts, and of English the one with its two forms for counting.
    pub fn file(self) -> &'static str {
        match self {
            Lang::En => include_str!("../ui/lang/en.json"),
            Lang::De => include_str!("../ui/lang/de.json"),
            Lang::Es => include_str!("../ui/lang/es.json"),
            Lang::Ru => include_str!("../ui/lang/ru.json"),
            Lang::Zh => include_str!("../ui/lang/zh.json"),
            Lang::Ja => include_str!("../ui/lang/ja.json"),
            Lang::Ko => include_str!("../ui/lang/ko.json"),
        }
    }

    /// How many forms a counted thing has.
    pub fn forms(self) -> usize {
        match self {
            Lang::Ru => 3,
            Lang::Zh | Lang::Ja | Lang::Ko => 1,
            _ => 2,
        }
    }
}

#[cfg(not(test))]
mod now {
    use super::Lang;
    use std::sync::atomic::{AtomicU8, Ordering::Relaxed};

    static NOW: AtomicU8 = AtomicU8::new(0);

    pub fn set(l: Lang) {
        NOW.store(l as u8, Relaxed);
    }

    pub fn lang() -> Lang {
        Lang::ALL[NOW.load(Relaxed) as usize % Lang::ALL.len()]
    }
}

/// Tests run side by side, so each has its own.
#[cfg(test)]
mod now {
    use super::Lang;
    use std::cell::Cell;

    thread_local!(static NOW: Cell<Lang> = const { Cell::new(Lang::En) });

    pub fn set(l: Lang) {
        NOW.set(l);
    }

    pub fn lang() -> Lang {
        NOW.get()
    }
}

pub use now::{lang, set};

/// The language chosen in Settings, or else `system`: the one Windows or the phone uses.
pub fn chosen(settings: &str, system: Lang) -> Lang {
    crate::host::json_str_field(settings, "lang").and_then(|t| Lang::ALL.into_iter().find(|l| l.tag() == t)).unwrap_or(system)
}

/// Marks a text that is translated later, where it's shown. So the test that lists all of them has it.
pub const fn phrase(text: &'static str) -> &'static str {
    text
}

pub fn tr(key: &str) -> &str {
    tr_in(lang(), key)
}

pub fn tr_in<'a>(l: Lang, key: &'a str) -> &'a str {
    static TABLES: [OnceLock<HashMap<String, Said>>; Lang::ALL.len()] = [const { OnceLock::new() }; Lang::ALL.len()];
    let plain = key.split_once("||").map_or(key, |(text, _)| text);
    if l == Lang::En {
        return plain;
    }
    match TABLES[l as usize].get_or_init(|| parse(l.file()).unwrap_or_default().into_iter().collect()).get(key) {
        Some(Said::One(text)) => text,
        _ => plain,
    }
}

/// `fill("Couldn't write {file}.", &[("file", &name)])`
pub fn fill(key: &str, with: &[(&str, &dyn std::fmt::Display)]) -> String {
    put(tr(key), with)
}

/// Fills the places of a text. What is put in is never looked at again: a file may be called `{n}`.
fn put(text: &str, with: &[(&str, &dyn std::fmt::Display)]) -> String {
    let mut out = String::with_capacity(text.len() + 32);
    let mut rest = text;
    while let Some(at) = rest.find('{') {
        out.push_str(&rest[..at]);
        rest = &rest[at..];
        let place = rest.find('}').and_then(|end| Some((end, with.iter().find(|w| w.0 == &rest[1..end])?)));
        match place {
            Some((end, w)) => {
                out += &w.1.to_string();
                rest = &rest[end + 1..];
            }
            None => {
                out.push('{');
                rest = &rest[1..];
            }
        }
    }
    out + rest
}

#[derive(Debug, PartialEq)]
pub enum Said {
    One(String),
    /// one form for each kind of number
    Counted(Vec<String>),
}

/// A language file: `{ "key": "text", "key": ["form", "form"] }`, nothing else.
pub fn parse(file: &str) -> Option<Vec<(String, Said)>> {
    let mut at = Reader(file.trim_start_matches('\u{feff}'));
    let mut all = Vec::new();
    at.sign('{')?;
    if at.sign('}').is_some() {
        return at.end().then_some(all);
    }
    loop {
        let key = at.text()?;
        at.sign(':')?;
        let said = if at.sign('[').is_some() {
            let mut forms = vec![at.text()?];
            while at.sign(',').is_some() {
                forms.push(at.text()?);
            }
            at.sign(']')?;
            Said::Counted(forms)
        } else {
            Said::One(at.text()?)
        };
        all.push((key, said));
        if at.sign(',').is_none() {
            at.sign('}')?;
            return at.end().then_some(all);
        }
    }
}

struct Reader<'a>(&'a str);

impl Reader<'_> {
    fn sign(&mut self, c: char) -> Option<()> {
        self.0 = self.0.trim_start().strip_prefix(c)?;
        Some(())
    }

    fn end(&self) -> bool {
        self.0.trim().is_empty()
    }

    fn text(&mut self) -> Option<String> {
        self.sign('"')?;
        let mut out = String::new();
        let mut signs = self.0.char_indices();
        while let Some((i, c)) = signs.next() {
            match c {
                '"' => {
                    self.0 = &self.0[i + 1..];
                    return Some(out);
                }
                '\\' => out.push(match signs.next()?.1 {
                    'n' => '\n',
                    't' => '\t',
                    c @ ('"' | '\\' | '/') => c,
                    'u' => {
                        let code: String = signs.by_ref().take(4).map(|(_, c)| c).collect();
                        char::from_u32(u32::from_str_radix(&code, 16).ok()?)?
                    }
                    _ => return None,
                }),
                c => out.push(c),
            }
        }
        None
    }
}
