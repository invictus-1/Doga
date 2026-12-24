// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Finds every text that goes through `words`, in Rust, the window (Lua) and Kotlin, and holds the
//! translations in `ui/lang` against them. After a text was added or changed, the test
//! `nothing_is_left_in_english` names what each file still needs.

use std::collections::BTreeMap;
use std::path::Path;

use crate::words::{self, fill, parse, tr_in, Lang, Said};

/// Whether a text is a counted one, and where it was found first.
struct Use {
    counted: bool,
    at: String,
}

fn root() -> &'static Path {
    Path::new(env!("CARGO_MANIFEST_DIR"))
}

fn files(dir: &str, kinds: &[&str]) -> Vec<String> {
    let mut names: Vec<_> = std::fs::read_dir(root().join(dir)).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    names.sort();
    names.into_iter().filter(|n| kinds.iter().any(|k| n.ends_with(k))).map(|n| format!("{dir}/{n}")).collect()
}

/// A quoted text at the start of `s`, and where it ends.
fn quoted(s: &str) -> Option<(String, usize)> {
    let quote = s.chars().next().filter(|c| "\"'".contains(*c))?;
    let mut out = String::new();
    let mut signs = s.char_indices().skip(1).peekable();
    while let Some((at, c)) = signs.next() {
        match c {
            _ if c == quote => return Some((out, at + 1)),
            '\\' => match signs.next()?.1 {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                other => out.push(other),
            },
            _ => out.push(c),
        }
    }
    None
}

/// The texts in calls of these names: `name("text"`. A call with anything else than one text in quotes
/// isn't looked at: what it's given has to be marked where it stands (`phrase("text")`).
fn calls(code: &str, names: &[(&str, bool)], mut found: impl FnMut(String, bool, usize)) {
    for (name, counted) in names {
        let call = format!("{name}(");
        for (at, _) in code.match_indices(&call) {
            let line = code[code[..at].rfind('\n').map_or(0, |n| n + 1)..at].trim();
            // another function that only ends like it, a comment, or the function itself
            if code[..at].chars().next_back().is_some_and(|c| c.is_alphanumeric() || "_.".contains(c)) || line.starts_with("//") || line.starts_with("--") || line.ends_with("fn") || line.ends_with("fun") {
                continue;
            }
            let rest = code[at + call.len()..].trim_start();
            if let Some((text, end)) = quoted(rest) {
                assert!(!rest[end..].trim_start().starts_with("..") && !rest[end..].trim_start().starts_with('+'), "a text pieced together: {text}");
                found(text, *counted, at);
            }
        }
    }
}

fn used() -> BTreeMap<String, Use> {
    let mut all: BTreeMap<String, Use> = BTreeMap::new();
    let mut sources = files("ui", &[".lua"]);
    for dir in ["src", "android/core/src", "android/app/src/main/java/io/github/invictus1/doga"] {
        sources.extend(files(dir, &[".rs", ".kt"]));
    }
    for path in sources.iter().filter(|p| !p.ends_with("_test.rs")) {
        let whole = std::fs::read_to_string(root().join(path)).unwrap();
        let code = whole.split("#[cfg(test)]\nmod tests").next().unwrap();
        calls(code, &[("tr", false), ("fill", false), ("phrase", false), ("trn", true)], |text, counted, at| {
            let u = all.entry(text).or_insert_with(|| Use { counted, at: format!("{path}:{}", code[..at].matches('\n').count() + 1) });
            assert_eq!(u.counted, counted, "{}", u.at);
        });
    }
    // the list of what can go wrong has one form in every app, so it doesn't know `words`
    let path = "src/problem_list.rs";
    let whole = std::fs::read_to_string(root().join(path)).unwrap();
    let list = &whole[whole.find("problems! {").unwrap()..];
    let mut rest = &list[..list.find("\n}").unwrap()];
    while let Some(next) = rest.find('"') {
        let (text, len) = quoted(&rest[next..]).unwrap();
        all.entry(text).or_insert(Use { counted: false, at: path.into() });
        rest = &rest[next + len..];
    }
    all
}

fn table(l: Lang) -> Vec<(String, Said)> {
    let all = parse(l.file()).unwrap_or_else(|| panic!("ui/lang/{}.json can't be read", l.tag()));
    assert!(all.is_sorted_by(|a, b| a.0 < b.0), "ui/lang/{}.json: not sorted by key, or one is there twice", l.tag());
    all
}

/// `{n}` and the like, in order.
fn places(text: &str) -> Vec<&str> {
    let mut all: Vec<_> = text.split('{').skip(1).filter_map(|p| p.split_once('}')).map(|p| p.0).collect();
    all.sort_unstable();
    all.dedup();
    all
}

/// What is wrong in one language's file.
fn faults(l: Lang, table: &[(String, Said)], used: &BTreeMap<String, Use>) -> Vec<String> {
    let mut wrong = Vec::new();
    for (key, said) in table {
        let mut say = |what: &str| wrong.push(format!("{}: {key:?} {what}", l.tag()));
        let Some(u) = used.get(key) else {
            say("isn't used anywhere");
            continue;
        };
        let forms: Vec<&String> = match said {
            Said::One(s) if !u.counted => vec![s],
            Said::Counted(all) if u.counted && all.len() == l.forms() => all.iter().collect(),
            _ => {
                say(&if u.counted { format!("needs {} forms", l.forms()) } else { "needs one text".into() });
                continue;
            }
        };
        for f in forms {
            let (want, mut has) = (places(key), places(f));
            // "1 video" may leave out the number's place
            if u.counted && !has.contains(&"n") {
                has.push("n");
                has.sort_unstable();
            }
            if want != has {
                say(&format!("has other places in {f:?}"));
            }
            if f.trim().is_empty() || f.contains("||") || f.contains('\n') != key.contains('\n') {
                say(&format!("is empty, has a hint, or other lines: {f:?}"));
            }
        }
    }
    wrong
}

#[test]
fn translations_fit_what_is_used() {
    let used = used();
    assert!(used.len() > 300, "only {} texts found", used.len());
    let mut wrong: Vec<String> = Lang::ALL.iter().flat_map(|l| faults(*l, &table(*l), &used)).collect();
    let english = table(Lang::En);
    wrong.extend(english.iter().filter(|(_, s)| matches!(s, Said::One(_))).map(|(k, _)| format!("en: {k:?} is its own text")));
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn nothing_is_left_in_english() {
    let used = used();
    let mut left = Vec::new();
    for l in Lang::ALL {
        let table = table(l);
        left.extend(used.iter().filter(|(k, u)| (l != Lang::En || u.counted) && !table.iter().any(|t| t.0 == **k)).map(|(k, u)| format!("{}: {k:?} ({})", l.tag(), u.at)));
    }
    assert!(left.is_empty(), "{} left\n{}", left.len(), left.join("\n"));
}

#[test]
fn faults_are_seen() {
    let used: BTreeMap<String, Use> = [("Save {file}", false), ("{n} videos", true), ("Open", false)].map(|(k, counted)| (k.to_string(), Use { counted, at: String::new() })).into();
    let count = |l, file: &str| faults(l, &parse(file).unwrap(), &used).len();
    assert_eq!(count(Lang::De, r#"{ "Open": "Öffnen", "Save {file}": "{file} speichern", "{n} videos": ["1 Video", "{n} Videos"] }"#), 0);
    assert_eq!(count(Lang::De, r#"{ "Open": "", "Save {file}": "{name} speichern", "{n} videos": ["{n} Videos"], "Gone": "Weg" }"#), 4);
    assert_eq!(count(Lang::Ru, r#"{ "{n} videos": ["{n}", "{n}", "{n}"] }"#) + count(Lang::Ja, r#"{ "{n} videos": ["{n}本"] }"#), 0);
}

#[test]
fn calls_are_found() {
    let mut got = Vec::new();
    let code = "tr('One') str('No') x.tr('No') trn(\"It\\'s {n}\", 3) tr(name)\n -- tr('No')\n// tr(\"No\")\nfn tr(\"No\")\ntr('Two||hint')";
    calls(code, &[("tr", false), ("trn", true)], |t, _, _| got.push(t));
    assert_eq!(got, ["One", "Two||hint", "It's {n}"]);
}

#[test]
fn language_files_are_read() {
    let one = |s: &str| Said::One(s.into());
    assert_eq!(parse("\u{feff}{ \"a\" : \"b\\n\\\"\\u00e4\", \"c\":[\"d\" , \"e\"] }\r\n"), Some(vec![("a".into(), one("b\n\"ä")), ("c".into(), Said::Counted(vec!["d".into(), "e".into()]))]));
    assert_eq!(parse("{}"), Some(vec![]));
    for bad in ["", "{", "{\"a\"}", "{\"a\":1}", "{\"a\":\"b\"", "{\"a\":\"b\",}", "{\"a\":\"b\"} x", "{\"a\":\"\\q\"}", "{\"a\":[]}"] {
        assert_eq!(parse(bad), None, "{bad}");
    }
}

#[test]
fn languages_are_found() {
    for (tag, l) in [("de-AT", Some(Lang::De)), ("zh-TW", Some(Lang::Zh)), ("zh_Hans_CN", Some(Lang::Zh)), ("KO", Some(Lang::Ko)), ("en-GB", Some(Lang::En)), ("pt-BR", None), ("", None), ("deu", None)] {
        assert_eq!(Lang::from_tag(tag), l, "{tag}");
    }
    // en-US, de-AT, es-MX, ru-RU, zh-TW, ja-JP, ko-KR, pt-BR
    for (id, l) in [(0x0409, Lang::En), (0x0c07, Lang::De), (0x080a, Lang::Es), (0x0419, Lang::Ru), (0x0404, Lang::Zh), (0x0411, Lang::Ja), (0x0412, Lang::Ko), (0x0416, Lang::En)] {
        assert_eq!(Lang::from_id(id), l, "{id:#x}");
    }
}

#[test]
fn the_choice_counts_and_a_damaged_one_does_not() {
    let is = |s: &str| words::chosen(s, Lang::Ko);
    assert_eq!((is(r#"{"lang":"ja"}"#), is(r#"{"lang":"en"}"#)), (Lang::Ja, Lang::En));
    for s in ["", r#"{"volume":100}"#, r#"{"lang":""}"#, r#"{"lang":"xx"}"#, r#"{"lang":"DE"}"#, r#"{"lang":7}"#, r#"{"alang":"ja","slang":"de"}"#] {
        assert_eq!(is(s), Lang::Ko, "{s}");
    }
}

#[test]
fn places_are_filled_once() {
    words::set(Lang::En);
    assert_eq!(fill("{a} of {b}, {c}", &[("a", &"{b}"), ("b", &2)]), "{b} of 2, {c}");
    assert_eq!(fill("100 { {}||a hint", &[]), "100 { {}");
    assert_eq!(tr_in(Lang::De, "no such text||hint"), "no such text");
}
