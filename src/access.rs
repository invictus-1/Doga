// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Screen readers. Windows asks a window to describe itself (UI Automation). The window is the engine's
//! and what is in it is drawn by the page, so the page also says in words what it draws (`ui/access.lua`),
//! and this answers Windows with the newest description.
//!
//! Until someone asks, none of it runs: Windows' library isn't loaded, there is no thread for it, and the
//! page notes nothing. When nobody has asked for a while, the page rests again.
//!
//! Questions arrive on threads of Windows' own and are answered from a copy: none of them waits for the
//! engine or the picture. What a reader wants done goes to the page as a number and is a click there, at
//! that thing's place. All of it stays inside this process.
#![allow(non_upper_case_globals)] // Windows' own names, in patterns

use std::collections::HashMap;
use std::ffi::{c_void, CStr};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU64, Ordering::SeqCst};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use windows::core::{implement, Error, IUnknown, Interface, Result, BOOL, BSTR, HRESULT, PCWSTR};
use windows::Win32::Foundation::E_FAIL;
use windows::Win32::System::{Com::SAFEARRAY, Ole::{SafeArrayCreateVector, SafeArrayPutElement}, Variant::{VARIANT, VT_I4, VT_UNKNOWN}};
use windows::Win32::UI::Accessibility::*;
use windows_core::IUnknownImpl;

use crate::mpv::Mpv;

type Hwnd = *mut c_void;

#[link(name = "user32")]
extern "system" {
    fn ClientToScreen(h: Hwnd, p: *mut [i32; 2]) -> i32;
    fn ScreenToClient(h: Hwnd, p: *mut [i32; 2]) -> i32;
    fn GetForegroundWindow() -> Hwnd;
    fn GetWindowThreadProcessId(h: Hwnd, pid: *mut u32) -> u32;
    fn IsWindowEnabled(h: Hwnd) -> i32;
    fn SetWindowLongPtrW(h: Hwnd, i: i32, v: isize) -> isize;
    fn GetWindowLongPtrW(h: Hwnd, i: i32) -> isize;
    fn CallWindowProcW(f: isize, h: Hwnd, m: u32, w: usize, l: isize) -> isize;
}
#[link(name = "ole32")]
extern "system" {
    fn CoInitializeEx(reserved: *const c_void, how: u32) -> i32;
}
#[link(name = "kernel32")]
extern "system" {
    fn GetCurrentThreadId() -> u32;
    fn LoadLibraryExW(name: *const u16, file: *mut c_void, flags: u32) -> *mut c_void;
    fn GetProcAddress(m: *mut c_void, name: *const u8) -> *mut c_void;
}

pub const WM_GETOBJECT: u32 = 0x003D;
pub const WM_NCDESTROY: u32 = 0x0082;
/// So long nobody has asked anything: the page may rest, and only sends what is to be said aloud. Longer
/// where Windows says that someone listens. It goes on saying so after the last reader has gone.
const QUIET: (Duration, Duration) = (Duration::from_secs(30), Duration::from_secs(120));

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Role { Window, Button, Choice, Switch, List, Row, Menu, Item, Tab, Text, Group, Dialog, Slider, Progress }

#[derive(Clone, Copy, Default, Debug, PartialEq)]
struct R { x: i32, y: i32, w: i32, h: i32 }
impl R {
    fn has(&self, x: i32, y: i32) -> bool {
        x >= self.x && x < self.x.saturating_add(self.w) && y >= self.y && y < self.y.saturating_add(self.h)
    }
}

#[derive(Clone, Debug)]
struct Node {
    id: u64,
    role: Role,
    name: String,
    help: String,
    value: Option<String>,
    /// In the window.
    r: R,
    on: Option<bool>,
    chosen: Option<bool>,
    open: Option<bool>,
    dead: bool,
    press: bool,
    /// Scrolled out of sight.
    away: bool,
    /// Which one of how many. Of a slider: 1 the place in the video, 2 the volume.
    place: (i32, i32),
    /// One of the things in it is chosen.
    picks: bool,
    up: usize,
    kids: Vec<usize>,
}

/// The window in words. The first node is the window itself.
#[derive(Debug)]
struct Tree {
    nodes: Vec<Node>,
    focus: usize,
    /// The thing the keyboard left without anyone's doing (0: none). A screen reader isn't told, so for it
    /// the keyboard is still there.
    left: u64,
    /// Said aloud when its number changes.
    news: (u64, String),
    by: HashMap<u64, usize>,
}

impl Node {
    /// The keyboard can go there: Tab and the arrows do (`ui/access.lua`).
    fn takes_keys(&self) -> bool {
        !self.dead && (self.press || self.role == Role::Slider)
    }
}

impl Tree {
    /// What `ui/access.lua` sends: a line about the whole, then one for each thing with how deep it is in.
    fn read(text: &str) -> Option<Tree> {
        let mut lines = text.split('\n');
        let mut head = lines.next()?.splitn(3, '\t');
        let (news, top) = (head.next()?.parse().ok()?, head.next()?.parse::<i64>().ok()?);
        let news = (news, head.next().unwrap_or("").to_string());
        let window = Node { id: 1, role: Role::Window, name: String::new(), help: String::new(), value: None, r: R::default(), on: None, chosen: None,
            open: None, dead: false, press: false, away: false, place: (0, 0), picks: false, up: 0, kids: vec![] };
        let mut t = Tree { nodes: vec![window], focus: 0, left: top.min(0).unsigned_abs(), news, by: HashMap::from([(1, 0)]) };
        let mut inside = vec![0]; // the last one of each depth
        for line in lines.filter(|l| !l.is_empty()) {
            let f: Vec<&str> = line.split('\t').collect();
            let [id, depth, role, flags, x, y, w, h, at, of, value, name, help] = f[..] else { return None };
            let n = |s: &str| s.parse::<i32>().ok();
            let id = id.parse::<u64>().ok().filter(|i| *i > 1 && !t.by.contains_key(i))?;
            let depth = depth.parse::<usize>().ok().filter(|d| *d > 0 && *d <= inside.len())?;
            let role = match role {
                "b" => Role::Button, "c" => Role::Choice, "k" => Role::Switch, "l" => Role::List, "r" => Role::Row, "m" => Role::Menu, "i" => Role::Item,
                "t" => Role::Tab, "x" => Role::Text, "g" => Role::Group, "d" => Role::Dialog, "s" => Role::Slider, "p" => Role::Progress,
                _ => return None,
            };
            let either = |yes, no| if flags.contains(yes) { Some(true) } else if flags.contains(no) { Some(false) } else { None };
            let (up, i) = (inside[depth - 1], t.nodes.len());
            inside.truncate(depth);
            inside.push(i);
            let node = Node { id, role, name: name.into(), help: help.into(), value: value.strip_prefix('=').map(String::from),
                r: R { x: n(x)?, y: n(y)?, w: n(w)?, h: n(h)? }, on: either('O', 'o'), chosen: either('C', 'c'), open: either('E', 'e'),
                dead: flags.contains('d'), press: flags.contains('p'), away: flags.contains('a'), place: (n(at)?, n(of)?), picks: false, up, kids: vec![] };
            t.nodes[up].picks |= node.chosen.is_some();
            t.nodes[up].kids.push(i);
            t.by.insert(id, i);
            t.nodes.push(node);
        }
        t.focus = u64::try_from(top).ok().and_then(|id| t.by.get(&id).copied()).unwrap_or(0);
        Some(t)
    }
}

/// What the thread that talks to the page is asked to do.
enum Job {
    /// Someone asks: the page is to tell.
    Wake,
    /// The page told.
    Told(String),
    /// Press, show or set the thing of this number.
    Do(&'static str, u64, f64),
    Stop,
}

static TREE: Mutex<Option<Arc<Tree>>> = Mutex::new(None);
static CAME: Condvar = Condvar::new();
static WINDOW: AtomicIsize = AtomicIsize::new(0);
/// The page is telling.
static AWAKE: AtomicBool = AtomicBool::new(false);
/// The number of the last message that was said.
static SAID: AtomicU64 = AtomicU64::new(0);
/// The thing the keyboard was last told to be on. It outlives a page that rests.
static KEYBOARD: AtomicU64 = AtomicU64::new(1);
static ASKED: Mutex<Option<Instant>> = Mutex::new(None);
static JOBS: Mutex<Option<(Sender<Job>, JoinHandle<()>)>> = Mutex::new(None);
/// Where the video is and how long it is, in seconds.
static AT: (AtomicU64, AtomicU64) = (AtomicU64::new(0), AtomicU64::new(0));

fn window() -> Hwnd {
    WINDOW.load(SeqCst) as Hwnd
}
fn job(j: Job) {
    if let Some((to, _)) = &*lock(&JOBS) {
        let _ = to.send(j);
    }
}
fn at() -> (f64, f64) {
    (f64::from_bits(AT.0.load(SeqCst)), f64::from_bits(AT.1.load(SeqCst)))
}

/// The newest description. The first one may take a moment, which only a thread of Windows' own waits for.
fn tree() -> Arc<Tree> {
    *lock(&ASKED) = Some(Instant::now());
    if !AWAKE.load(SeqCst) {
        job(Job::Wake);
    }
    let mut t = lock(&TREE);
    if t.is_none() && unsafe { GetWindowThreadProcessId(window(), null_mut()) != GetCurrentThreadId() } {
        t = CAME.wait_timeout_while(t, Duration::from_millis(1000), |t| t.is_none()).unwrap_or_else(PoisonError::into_inner).0;
    }
    t.clone().unwrap_or_else(|| Arc::new(Tree::read("0\t0\t").expect("an empty page")))
}

// ---- the program's side ----

/// The engine whose page (`script`) tells what is in the window. Nothing starts yet.
static PAGE: Mutex<Option<(Arc<Mpv>, &'static str)>> = Mutex::new(None);
pub fn of(m: Arc<Mpv>, script: &'static str) {
    *lock(&PAGE) = Some((m, script));
}

/// Answers WM_GETOBJECT, if it is for this. Runs on the window's own thread, so it only hands over.
pub unsafe fn ask(h: Hwnd, w: usize, l: isize) -> Option<isize> {
    if l as i32 != UiaRootObjectId {
        return None;
    }
    let lib = lib()?;
    WINDOW.store(h as isize, SeqCst);
    let mut jobs = lock(&JOBS);
    if jobs.is_none() {
        let (m, script) = lock(&PAGE).clone()?;
        let (to, from) = channel();
        *jobs = Some((to, std::thread::Builder::new().name("access".into()).spawn(move || talk(&m, script, from)).ok()?));
    }
    drop(jobs);
    let e: IRawElementProviderSimple = El(1).into();
    Some((lib.give)(h, w, l, e.as_raw()))
}

/// The window is going away.
pub unsafe fn close(h: Hwnd) {
    if WINDOW.swap(0, SeqCst) != 0 {
        if let Some(l) = lib() {
            (l.give)(h, 0, 0, null_mut());
        }
    }
}

/// Before the engine goes: afterwards nothing here holds it.
pub fn stop() {
    *lock(&PAGE) = None;
    let jobs = lock(&JOBS).take();
    if let Some((to, thread)) = jobs {
        let _ = to.send(Job::Stop);
        let _ = thread.join();
    }
}

/// `doga-access …` and `doga-access-at …`, from the page. Only hands over.
pub fn told(args: &[String]) {
    let Some(text) = args.get(1) else { return };
    if args[0] == "doga-access-at" {
        let mut n = text.split('\t').filter_map(|s| s.parse::<f64>().ok()).filter(|n| n.is_finite());
        if let (Some(pos), Some(dur)) = (n.next(), n.next()) {
            AT.0.store(pos.to_bits(), SeqCst);
            AT.1.store(dur.to_bits(), SeqCst);
        }
    } else {
        job(Job::Told(text.clone()));
    }
}

fn listening() -> bool {
    lib().is_some_and(|l| unsafe { (l.listening)() } != 0)
}

/// The thread that talks to the page and tells Windows what changed. It is the only one that waits for
/// either of them.
fn talk(m: &Mpv, script: &str, jobs: Receiver<Job>) {
    unsafe { CoInitializeEx(std::ptr::null(), 0) }; // of no single thread: this one has no window to take messages with
    let page = |on: bool| {
        AWAKE.store(on, SeqCst);
        let _ = m.command(&["script-message-to", script, "doga-access", if on { "on" } else { "off" }]);
    };
    page(true);
    loop {
        match jobs.recv_timeout(Duration::from_secs(5)) {
            Ok(Job::Wake) if !AWAKE.load(SeqCst) => page(true),
            Ok(Job::Wake) => {}
            Ok(Job::Told(text)) => {
                if !text.contains('\n') {
                    // from a resting page: a message, which comes again with the whole page
                    if !AWAKE.load(SeqCst) && listening() {
                        *lock(&ASKED) = Some(Instant::now());
                        page(true);
                    }
                } else if let Some(t) = Tree::read(&text) {
                    unsafe { changed(t) }
                }
            }
            Ok(Job::Do(what, id, value)) => {
                let _ = m.command(&["script-message-to", script, "doga-access-do", what, &id.to_string(), &value.to_string()]);
            }
            Ok(Job::Stop) | Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {
                let quiet = if listening() { QUIET.1 } else { QUIET.0 };
                if AWAKE.load(SeqCst) && lock(&ASKED).is_none_or(|t| t.elapsed() > quiet) {
                    page(false);
                    *lock(&TREE) = None; // the next one who asks gets a new one
                }
            }
        }
    }
    AWAKE.store(false, SeqCst);
}

/// Setup's window has no other use for this: it gets a procedure of its own.
pub fn watch(h: isize) {
    static BEFORE: OnceLock<isize> = OnceLock::new();
    unsafe extern "system" fn proc_(h: Hwnd, m: u32, w: usize, l: isize) -> isize {
        match m {
            WM_GETOBJECT => {
                if let Some(r) = ask(h, w, l) {
                    return r;
                }
            }
            WM_NCDESTROY => close(h),
            _ => {}
        }
        CallWindowProcW(*BEFORE.get().unwrap_or(&0), h, m, w, l)
    }
    unsafe {
        let before = GetWindowLongPtrW(h as Hwnd, -4); // GWLP_WNDPROC
        if h != 0 && before != 0 && BEFORE.set(before).is_ok() {
            SetWindowLongPtrW(h as Hwnd, -4, proc_ as *const () as isize);
        }
    }
}

/// Windows' library, by hand: linking it would load it every time Dōga opens.
struct Lib {
    give: unsafe extern "system" fn(Hwnd, usize, isize, *mut c_void) -> isize,
    host: unsafe extern "system" fn(Hwnd, *mut *mut c_void) -> i32,
    listening: unsafe extern "system" fn() -> i32,
    event: unsafe extern "system" fn(*mut c_void, i32) -> i32,
    changed: unsafe extern "system" fn(*mut c_void, i32, *const VARIANT, *const VARIANT) -> i32,
    layout: unsafe extern "system" fn(*mut c_void, i32, *mut i32, i32) -> i32,
    notify: unsafe extern "system" fn(*mut c_void, i32, i32, *const c_void, *const c_void) -> i32,
}

fn lib() -> Option<&'static Lib> {
    static LIB: OnceLock<Option<Lib>> = OnceLock::new();
    LIB.get_or_init(|| unsafe {
        let m = LoadLibraryExW(crate::win::wide("UIAutomationCore.dll".as_ref()).as_ptr(), null_mut(), 0x800); // LOAD_LIBRARY_SEARCH_SYSTEM32
        let get = |n: &CStr| if m.is_null() { None } else { Some(GetProcAddress(m, n.as_ptr().cast())).filter(|p| !p.is_null()) };
        macro_rules! get { ($n:literal) => { std::mem::transmute::<*mut c_void, _>(get($n)?) } }
        Some(Lib {
            give: get!(c"UiaReturnRawElementProvider"),
            host: get!(c"UiaHostProviderFromHwnd"),
            listening: get!(c"UiaClientsAreListening"),
            event: get!(c"UiaRaiseAutomationEvent"),
            changed: get!(c"UiaRaiseAutomationPropertyChangedEvent"),
            layout: get!(c"UiaRaiseStructureChangedEvent"),
            notify: get!(c"UiaRaiseNotificationEvent"),
        })
    })
    .as_ref()
}

/// More changes than this at once are another page, which is said as such.
const MANY: usize = 12;

/// The things that are in both and are different: what is said about each.
fn different<'a>(old: &'a Tree, new: &'a Tree) -> Vec<(&'a Node, &'a Node)> {
    let same = |a: &Node, b: &Node| (a.on, a.chosen, a.open, &a.value) == (b.on, b.chosen, b.open, &b.value) && (a.name == b.name || b.role == Role::Text);
    new.nodes.iter().filter_map(|b| Some((&old.nodes[*old.by.get(&b.id)?], b))).filter(|(a, b)| !same(a, b)).collect()
}

/// Of those, what a message has not said already: "Paused" is enough, without the new name of the button
/// the keyboard is on. And nothing of a thing it left quietly: a reader would say that into the film.
fn unsaid<'a>(old: &'a Tree, new: &'a Tree, news: bool) -> Vec<(&'a Node, &'a Node)> {
    different(old, new).into_iter().filter(|(_, b)| b.id != new.left && !(news && new.focus != 0 && b.id == new.nodes[new.focus].id)).collect()
}

/// Where the keyboard is now, if it was elsewhere when this was last asked. A quiet way back to the window
/// is only noted, so that whatever comes after it is told.
fn moved(t: &Tree, last: &AtomicU64) -> Option<u64> {
    let now = t.nodes[t.focus].id;
    (last.swap(now, SeqCst) != now && t.left == 0).then_some(now)
}

/// A new description: keeps it, and tells what is different from the last to those who listen.
unsafe fn changed(t: Tree) {
    let new = Arc::new(t);
    let old = lock(&TREE).replace(new.clone());
    CAME.notify_all();
    let news = SAID.swap(new.news.0, SeqCst) != new.news.0 && !new.news.1.is_empty();
    let Some(l) = lib() else { return };
    if window().is_null() || !listening() {
        return;
    }
    let raise = |id: u64, f: &dyn Fn(*mut c_void)| {
        let e: IRawElementProviderSimple = El(id).into();
        f(e.as_raw());
    };
    if news {
        let (say, what) = (BSTR::from(new.news.1.as_str()), BSTR::from("doga"));
        raise(1, &|e| { (l.notify)(e, NotificationKind_Other.0, NotificationProcessing_MostRecent.0, *(&say as *const BSTR as *const *const c_void), *(&what as *const BSTR as *const *const c_void)); });
    }
    // what is there is another: the things themselves, not their texts
    let shape = |t: &Tree| t.nodes.iter().filter(|n| n.role != Role::Text).map(|n| n.id).collect::<Vec<_>>();
    if old.as_ref().is_some_and(|old| shape(old) != shape(&new)) {
        raise(1, &|e| { (l.layout)(e, StructureChangeType_ChildrenInvalidated.0, null_mut(), 0); });
    }
    // (also after a rest, where there is no old one: it may have been Tab that ended it)
    if let Some(id) = moved(&new, &KEYBOARD) {
        if GetForegroundWindow() == window() {
            raise(id, &|e| { (l.event)(e, UIA_AutomationFocusChangedEventId.0); });
        }
    }
    let Some(old) = old else { return };
    let all = unsaid(&old, &new, news);
    for (a, b) in all.iter().take(if all.len() > MANY { 0 } else { MANY }) {
        let say = |p: UIA_PROPERTY_ID, was: VARIANT, is: VARIANT| raise(b.id, &|e| { (l.changed)(e, p.0, &was, &is); });
        let state = |on: Option<bool>| VARIANT::from(on.map_or(0, |o| o as i32));
        if a.on != b.on {
            say(UIA_ToggleToggleStatePropertyId, state(a.on), state(b.on));
        }
        if a.open != b.open {
            say(UIA_ExpandCollapseExpandCollapseStatePropertyId, state(a.open), state(b.open));
        }
        if a.chosen != b.chosen && b.chosen == Some(true) {
            raise(b.id, &|e| { (l.event)(e, UIA_SelectionItem_ElementSelectedEventId.0); });
        }
        if a.name != b.name {
            say(UIA_NamePropertyId, a.name.as_str().into(), b.name.as_str().into());
        }
        if a.value != b.value {
            say(UIA_RangeValueValuePropertyId, number(a).into(), number(b).into());
        }
    }
}

/// Where a slider stands, and its end.
fn number(n: &Node) -> f64 {
    if n.role == Role::Slider && n.place.0 == 1 { at().0 } else { n.value.as_deref().and_then(|v| v.parse().ok()).unwrap_or(0.0) }
}
fn end(n: &Node) -> f64 {
    match (n.role, n.place.0) { (Role::Slider, 1) => at().1, (Role::Slider, _) => 150.0, _ => 100.0 }
}
/// The same in words: 1:02:03 of a video, 55 % of the volume.
fn words(n: &Node) -> String {
    let time = |t: f64| { let t = t.max(0.0) as u64; if t >= 3600 { format!("{}:{:02}:{:02}", t / 3600, t / 60 % 60, t % 60) } else { format!("{}:{:02}", t / 60, t % 60) } };
    if n.role == Role::Slider && n.place.0 == 1 { format!("{} / {}", time(at().0), time(at().1)) } else { format!("{} %", n.value.as_deref().unwrap_or("0")) }
}

// ---- the answers ----

#[implement(IRawElementProviderSimple, IRawElementProviderFragment, IRawElementProviderFragmentRoot, IInvokeProvider, IToggleProvider, IValueProvider, IRangeValueProvider, ISelectionProvider, ISelectionItemProvider, IExpandCollapseProvider, IScrollItemProvider)]
struct El(u64);

fn ticked(n: &Node) -> ToggleState { if n.on == Some(true) { ToggleState_On } else { ToggleState_Off } }
fn gone() -> Error { Error::from_hresult(HRESULT(UIA_E_ELEMENTNOTAVAILABLE as i32)) }
fn none<T>() -> Result<T> { Err(Error::empty()) }
fn array(n: &[i32]) -> Result<*mut SAFEARRAY> {
    unsafe {
        let a = SafeArrayCreateVector(VT_I4, 0, n.len() as u32);
        if a.is_null() { return Err(E_FAIL.into()); }
        for (i, v) in n.iter().enumerate() { SafeArrayPutElement(a, &(i as i32), v as *const i32 as *const c_void)?; }
        Ok(a)
    }
}
impl El {
    fn find(&self) -> Result<(Arc<Tree>, usize)> { let t = tree(); let i = *t.by.get(&self.0).ok_or_else(gone)?; Ok((t, i)) }
    fn with<T>(&self, f: impl FnOnce(&Node) -> T) -> Result<T> { let (t, i) = self.find()?; Ok(f(&t.nodes[i])) }
    fn tell(&self, what: &'static str, value: f64) -> Result<()> {
        // a window that waits for a box of Windows' own takes no clicks, so it takes none from here either
        if self.with(|n| n.dead)? || unsafe { IsWindowEnabled(window()) == 0 } { return Err(Error::from_hresult(HRESULT(UIA_E_ELEMENTNOTENABLED as i32))); }
        job(Job::Do(what, self.0, value));
        Ok(())
    }
}
impl IRawElementProviderSimple_Impl for El_Impl {
    fn ProviderOptions(&self) -> Result<ProviderOptions> { Ok(ProviderOptions_ServerSideProvider) }
    fn GetPatternProvider(&self, p: UIA_PATTERN_ID) -> Result<IUnknown> {
        let has = self.with(|n| match p {
            UIA_InvokePatternId => n.press && n.on.is_none() && n.chosen.is_none(),
            UIA_TogglePatternId => n.on.is_some(),
            UIA_ValuePatternId | UIA_RangeValuePatternId => matches!(n.role, Role::Slider | Role::Progress),
            UIA_SelectionPatternId => n.picks,
            UIA_SelectionItemPatternId => n.chosen.is_some(),
            UIA_ExpandCollapsePatternId => n.open.is_some(),
            UIA_ScrollItemPatternId => n.press,
            _ => false,
        })?;
        if has { Ok(self.to_interface()) } else { none() }
    }
    fn GetPropertyValue(&self, p: UIA_PROPERTY_ID) -> Result<VARIANT> {
        let (t, i) = self.find()?;
        let n = &t.nodes[i];
        Ok(match p {
            UIA_ControlTypePropertyId => match n.role {
                Role::Window | Role::Dialog => UIA_WindowControlTypeId, Role::Group => UIA_GroupControlTypeId, Role::Button => UIA_ButtonControlTypeId,
                Role::Switch => UIA_CheckBoxControlTypeId, Role::Choice => UIA_RadioButtonControlTypeId, Role::List => UIA_ListControlTypeId,
                Role::Row => UIA_ListItemControlTypeId, Role::Menu => UIA_MenuControlTypeId, Role::Item => UIA_MenuItemControlTypeId, Role::Tab => UIA_TabItemControlTypeId,
                Role::Text => UIA_TextControlTypeId, Role::Slider => UIA_SliderControlTypeId, Role::Progress => UIA_ProgressBarControlTypeId,
            }.0.into(),
            // the window has its own name, which Windows knows
            UIA_NamePropertyId if i > 0 => n.name.as_str().into(),
            UIA_HelpTextPropertyId if !n.help.is_empty() => n.help.as_str().into(),
            UIA_AutomationIdPropertyId => format!("{:x}", n.id).as_str().into(),
            UIA_IsEnabledPropertyId => (!n.dead).into(),
            UIA_IsKeyboardFocusablePropertyId => (i == 0 || i == t.focus || n.takes_keys()).into(),
            UIA_HasKeyboardFocusPropertyId => (i == t.focus && unsafe { GetForegroundWindow() } == window()).into(),
            UIA_IsOffscreenPropertyId if i > 0 => n.away.into(),
            UIA_IsControlElementPropertyId | UIA_IsContentElementPropertyId => true.into(),
            // without it a screen reader takes it for another program's, and says each typed letter twice
            UIA_ProcessIdPropertyId => (std::process::id() as i32).into(),
            UIA_IsDialogPropertyId => (n.role == Role::Dialog).into(),
            UIA_PositionInSetPropertyId if n.role == Role::Row && n.place.0 > 0 => n.place.0.into(),
            UIA_SizeOfSetPropertyId if n.role == Role::Row && n.place.1 > 0 => n.place.1.into(),
            _ => VARIANT::default(),
        })
    }
    fn HostRawElementProvider(&self) -> Result<IRawElementProviderSimple> {
        let (1, Some(l)) = (self.0, lib()) else { return none() };
        unsafe {
            let mut p = null_mut();
            let e = (l.host)(window(), &mut p);
            if e < 0 || p.is_null() { return Err(E_FAIL.into()); }
            Ok(IRawElementProviderSimple::from_raw(p))
        }
    }
}
impl IRawElementProviderFragment_Impl for El_Impl {
    fn Navigate(&self, d: NavigateDirection) -> Result<IRawElementProviderFragment> {
        let (t, i) = self.find()?;
        let (n, up) = (&t.nodes[i], &t.nodes[t.nodes[i].up]);
        let beside = |by: isize| { if i == 0 { return None; } let at = up.kids.iter().position(|k| *k == i)?; up.kids.get(at.checked_add_signed(by)?).copied() };
        let to = match d {
            NavigateDirection_Parent if i > 0 => Some(n.up),
            NavigateDirection_FirstChild => n.kids.first().copied(),
            NavigateDirection_LastChild => n.kids.last().copied(),
            NavigateDirection_NextSibling => beside(1),
            NavigateDirection_PreviousSibling => beside(-1),
            _ => None,
        };
        to.map_or_else(none, |k| Ok(El(t.nodes[k].id).into()))
    }
    fn GetRuntimeId(&self) -> Result<*mut SAFEARRAY> { if self.0 == 1 { return none(); } array(&[UiaAppendRuntimeId as i32, (self.0 >> 32) as i32, self.0 as i32]) }
    fn BoundingRectangle(&self) -> Result<UiaRect> {
        let r = self.with(|n| n.r)?;
        if r.w <= 0 || r.h <= 0 || self.0 == 1 { return Ok(UiaRect::default()); }
        let mut p = [r.x, r.y];
        unsafe { ClientToScreen(window(), &mut p); }
        Ok(UiaRect { left: p[0] as f64, top: p[1] as f64, width: r.w as f64, height: r.h as f64 })
    }
    fn GetEmbeddedFragmentRoots(&self) -> Result<*mut SAFEARRAY> { none() }
    fn SetFocus(&self) -> Result<()> { if self.0 != 1 && self.with(Node::takes_keys)? { self.tell("focus", 0.0)?; } Ok(()) }
    fn FragmentRoot(&self) -> Result<IRawElementProviderFragmentRoot> { Ok(El(1).into()) }
}
impl IRawElementProviderFragmentRoot_Impl for El_Impl {
    fn ElementProviderFromPoint(&self, x: f64, y: f64) -> Result<IRawElementProviderFragment> {
        let t = tree();
        let mut p = [x as i32, y as i32];
        unsafe { ScreenToClient(window(), &mut p); }
        // what is in a thing comes after it, so the last is the innermost
        let at = t.nodes.iter().rposition(|n| n.r.has(p[0], p[1])).unwrap_or(0);
        Ok(El(t.nodes[at].id).into())
    }
    fn GetFocus(&self) -> Result<IRawElementProviderFragment> { let t = tree(); if t.focus == 0 { none() } else { Ok(El(t.nodes[t.focus].id).into()) } }
}
impl IInvokeProvider_Impl for El_Impl {
    fn Invoke(&self) -> Result<()> { self.tell("press", 0.0) }
}
impl IToggleProvider_Impl for El_Impl {
    fn Toggle(&self) -> Result<()> { self.tell("press", 0.0) }
    fn ToggleState(&self) -> Result<ToggleState> { self.with(ticked) }
}
impl IValueProvider_Impl for El_Impl {
    fn SetValue(&self, _: &PCWSTR) -> Result<()> { Err(Error::from_hresult(HRESULT(UIA_E_INVALIDOPERATION as i32))) }
    fn Value(&self) -> Result<BSTR> { self.with(|n| BSTR::from(words(n))) }
    fn IsReadOnly(&self) -> Result<BOOL> { Ok(true.into()) }
}
impl IRangeValueProvider_Impl for El_Impl {
    fn SetValue(&self, v: f64) -> Result<()> {
        if !v.is_finite() || self.with(|n| n.role != Role::Slider)? { return Err(Error::from_hresult(HRESULT(UIA_E_INVALIDOPERATION as i32))); }
        self.tell("set", v)
    }
    fn Value(&self) -> Result<f64> { self.with(number) }
    fn IsReadOnly(&self) -> Result<BOOL> { self.with(|n| (n.role != Role::Slider).into()) }
    fn Maximum(&self) -> Result<f64> { self.with(end) }
    fn Minimum(&self) -> Result<f64> { Ok(0.0) }
    fn LargeChange(&self) -> Result<f64> { self.with(|n| if n.place.0 == 1 { 60.0 } else { 10.0 }) }
    fn SmallChange(&self) -> Result<f64> { Ok(5.0) }
}
impl ISelectionProvider_Impl for El_Impl {
    fn GetSelection(&self) -> Result<*mut SAFEARRAY> {
        let (t, i) = self.find()?;
        let on: Vec<u64> = t.nodes[i].kids.iter().map(|k| &t.nodes[*k]).filter(|n| n.chosen == Some(true)).map(|n| n.id).collect();
        unsafe {
            let a = SafeArrayCreateVector(VT_UNKNOWN, 0, on.len() as u32);
            if a.is_null() { return Err(E_FAIL.into()); }
            for (i, id) in on.into_iter().enumerate() { let e: IRawElementProviderSimple = El(id).into(); SafeArrayPutElement(a, &(i as i32), e.as_raw())?; }
            Ok(a)
        }
    }
    fn CanSelectMultiple(&self) -> Result<BOOL> { Ok(false.into()) }
    fn IsSelectionRequired(&self) -> Result<BOOL> { Ok(false.into()) }
}
impl ISelectionItemProvider_Impl for El_Impl {
    fn Select(&self) -> Result<()> { self.tell("press", 0.0) }
    fn AddToSelection(&self) -> Result<()> { self.tell("press", 0.0) }
    fn RemoveFromSelection(&self) -> Result<()> { Err(Error::from_hresult(HRESULT(UIA_E_INVALIDOPERATION as i32))) }
    fn IsSelected(&self) -> Result<BOOL> { self.with(|n| (n.chosen == Some(true)).into()) }
    fn SelectionContainer(&self) -> Result<IRawElementProviderSimple> { let (t, i) = self.find()?; Ok(El(t.nodes[t.nodes[i].up].id).into()) }
}
impl IExpandCollapseProvider_Impl for El_Impl {
    fn Expand(&self) -> Result<()> { if self.with(|n| n.open)? == Some(false) { self.tell("press", 0.0)?; } Ok(()) }
    fn Collapse(&self) -> Result<()> { if self.with(|n| n.open)? == Some(true) { self.tell("press", 0.0)?; } Ok(()) }
    fn ExpandCollapseState(&self) -> Result<ExpandCollapseState> { self.with(|n| if n.open == Some(true) { ExpandCollapseState_Expanded } else { ExpandCollapseState_Collapsed }) }
}
impl IScrollItemProvider_Impl for El_Impl { fn ScrollIntoView(&self) -> Result<()> { self.tell("show", 0.0) } }

#[cfg(test)]
mod tests {
    use super::*;

    const PAGE: &str = "3\t5\tMade up\n2\t1\tl\t\t0\t0\t100\t60\t0\t0\t\tPlaylist\t\n3\t2\tr\tpC\t0\t0\t100\t30\t1\t2\t\t01 Made up\t\n4\t2\tr\tpac\t0\t0\t0\t0\t2\t2\t\t02 Made up\t\n5\t1\ts\t\t0\t70\t100\t10\t2\t0\t=40\tVolume\thelp\n";

    #[test]
    fn a_page_is_read_as_it_was_told() {
        let t = Tree::read(PAGE).unwrap();
        assert_eq!((t.nodes.len(), t.focus, t.news.0, t.news.1.as_str()), (5, 4, 3, "Made up"));
        assert_eq!((t.nodes[0].kids.clone(), t.nodes[1].kids.clone(), t.nodes[1].picks), (vec![1, 4], vec![2, 3], true));
        let (first, second, volume) = (&t.nodes[2], &t.nodes[3], &t.nodes[4]);
        assert_eq!((first.name.as_str(), first.press, first.chosen, first.away, first.place, first.up), ("01 Made up", true, Some(true), false, (1, 2), 1));
        assert_eq!((second.chosen, second.away, second.on, second.open), (Some(false), true, None, None));
        assert_eq!((number(volume), end(volume), words(volume)), (40.0, 150.0, "40 %".to_string()));
        assert!(first.r.has(99, 29) && !first.r.has(100, 29) && !second.r.has(0, 0));
    }

    #[test]
    fn the_keyboard_is_told_once_where_it_goes() {
        let (at, last) = (|id: &str| Tree::read(&PAGE.replacen("3\t5\t", &format!("3\t{id}\t"), 1)).unwrap(), AtomicU64::new(1));
        assert_eq!(moved(&at("0"), &last), None); // the window, as at the start
        assert_eq!([moved(&at("3"), &last), moved(&at("3"), &last), moved(&at("5"), &last), moved(&at("0"), &last)], [Some(3), None, Some(5), Some(1)]);
        let t = at("0");
        let takes: Vec<u64> = t.nodes.iter().filter(|n| n.takes_keys()).map(|n| n.id).collect();
        assert_eq!(takes, [3, 4, 5]); // rows and the slider, not the list
    }

    #[test]
    fn a_quiet_way_back_to_the_window_is_not_told() {
        let (at, last) = (|id: &str| Tree::read(&PAGE.replacen("3\t5\t", &format!("3\t{id}\t"), 1)).unwrap(), AtomicU64::new(1));
        assert_eq!([moved(&at("5"), &last), moved(&at("-5"), &last), moved(&at("-5"), &last)], [Some(5), None, None]);
        assert_eq!((at("-5").focus, at("-5").left, at("5").left), (0, 5, 0)); // it is on the window all the same
        assert_eq!(moved(&at("5"), &last), Some(5)); // the next Tab is told, on the same thing too
        // what the video's keys change on the thing that was left isn't told of that thing
        let (old, new) = (at("-5"), Tree::read(&PAGE.replacen("3\t5\t", "3\t-5\t", 1).replace("=40", "=45").replace("pac", "paC")).unwrap());
        assert_eq!(unsaid(&old, &new, false).iter().map(|(_, b)| b.id).collect::<Vec<_>>(), [4]);
    }

    #[test]
    fn the_small_print_of_a_part_is_its_description() {
        let t = Tree::read("0\t0\t\n2\t1\tg\t\t0\t0\t0\t0\t0\t0\t\tResume\tMade up\n").unwrap();
        *lock(&TREE) = Some(Arc::new(t));
        let e: IRawElementProviderSimple = El(2).into();
        let of = |p| unsafe { e.GetPropertyValue(p).unwrap().Anonymous.Anonymous.Anonymous.bstrVal.to_string() };
        assert_eq!((of(UIA_NamePropertyId), of(UIA_HelpTextPropertyId)), ("Resume".to_string(), "Made up".to_string()));
        *lock(&TREE) = None;
    }

    #[test]
    fn a_message_and_the_thing_under_the_keyboard_are_not_said_twice() {
        let (old, new) = (Tree::read(PAGE).unwrap(), Tree::read(&PAGE.replace("=40", "=45").replace("pac", "paC")).unwrap());
        let ids = |news| unsaid(&old, &new, news).iter().map(|(_, b)| b.id).collect::<Vec<_>>();
        assert_eq!((ids(false), ids(true)), (vec![4, 5], vec![4])); // the keyboard is on 5
    }

    #[test]
    fn it_says_whose_window_it_is() {
        let e: IRawElementProviderSimple = El(1).into();
        assert_eq!(i32::try_from(&unsafe { e.GetPropertyValue(UIA_ProcessIdPropertyId) }.unwrap()).unwrap(), std::process::id() as i32);
    }

    #[test]
    fn a_damaged_page_is_none_at_all() {
        // cut anywhere it is a shorter page or none, and never a fault
        for end in (0..PAGE.len()).filter(|i| PAGE.is_char_boundary(*i)) {
            let _ = Tree::read(&PAGE[..end]);
        }
        let line = |id: &str, depth: &str, role: &str, x: &str| format!("0\t0\t\n{id}\t{depth}\t{role}\tp\t{x}\t0\t9\t9\t0\t0\t\tname\t\n");
        assert!(Tree::read(&line("2", "1", "b", "0")).is_some());
        for (id, depth, role, x) in [("1", "1", "b", "0"), ("2", "0", "b", "0"), ("2", "2", "b", "0"), ("2", "1", "?", "0"), ("2", "1", "b", "1.5"), ("-2", "1", "b", "0")] {
            assert!(Tree::read(&line(id, depth, role, x)).is_none(), "{id} {depth} {role} {x}");
        }
        assert!(Tree::read("").is_none() && Tree::read("a\t0\t").is_none());
        assert_eq!(Tree::read("0\t0\t").unwrap().nodes.len(), 1); // what is answered before the page has told
    }

    #[test]
    fn only_what_changed_is_said() {
        let old = Tree::read(PAGE).unwrap();
        let ids = |text: String| different(&old, &Tree::read(&text).unwrap()).iter().map(|(_, b)| b.id).collect::<Vec<_>>();
        assert!(ids(PAGE.into()).is_empty());
        assert_eq!(ids(PAGE.replace("=40", "=45")), [5]);
        assert_eq!(ids(PAGE.replace("pC", "pc").replace("pac", "paC")), [3, 4]);
        assert!(ids(PAGE.replace("\t70\t", "\t90\t")).is_empty()); // it only moved
        assert!(ids(PAGE.replace("\n5\t", "\n6\t")).is_empty()); // another thing isn't a change of one
    }
}
