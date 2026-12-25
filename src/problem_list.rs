// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! What can go wrong in Dōga: a number that never changes, where it was, what happened, what to try.
//! These words are all the problem log ever says (see `problems.rs`). Windows and Android share them.
//!
//! What someone watches is their own business, so no entry tells anything about a file except that it
//! couldn't be played. Left out on purpose: a list that leads to the internet, a folder that isn't
//! there, a preview that stays empty. The window says so at once, and here it would tell what someone
//! has or does.

pub const APP: &str = "Dōga";

/// The app's own source files (Windows' and the phone's), the only names an entry may give as its
/// place. A test compares them with the folders in `SOURCES`.
pub const FILES: &[&str] = &[
    "access.rs", "explorer.rs", "folder.rs", "host.rs", "ipc.rs", "jni.rs", "lib.rs", "library.rs", "lua_test.rs", "main.rs", "mpv.rs", "pack.rs", "posters.rs", "preview.rs",
    "problem_list.rs", "problems.rs", "problems_test.rs", "setup.rs", "splash.rs", "sys.rs", "thumbs.rs", "title_bar.rs", "trouble.rs",
    "update.rs", "win.rs", "words.rs", "words_test.rs",
];
#[cfg(test)]
pub const SOURCES: &[&str] = &["src", "android/core/src"];

crate::problems! {
    Crash = 1, "Inside Dōga", "Something failed that shouldn't have.", "If it keeps happening, copy the report and send it to whoever helps you with Dōga.";
    ClosedUnexpectedly = 2, "The last time Dōga was open", "It ended without closing. It crashed, or it was ended from outside, in Task Manager for example.", "If it keeps happening, look for other entries around the same time.";
    Page = 3, "Dōga's window", "The controls stopped working.", "Close Dōga and open it again.";

    Open = 10, "Playing a file", "It couldn't be opened.", "It may be missing, damaged, still downloading, or on a drive that isn't connected.";
    Format = 11, "Playing a file", "There was nothing in it that Dōga can play.", "It may be damaged. If it plays in another player, look for a newer Dōga.";
    Picture = 12, "Showing the picture", "The graphics card couldn't show it, or started over.", "Close Dōga and open it again. If it stays, update the graphics driver.";
    Sound = 13, "Playing sound", "The sound device couldn't be opened.", "Choose another device in Settings, under Audio. Another program may be keeping this one to itself.";
    Previews = 14, "Small pictures and previews", "The part that makes them couldn't be started, so they stay empty.", "Close Dōga and open it again.";

    Engine = 20, "Starting", "The part that plays videos couldn't be started.", "Restart your device. If it stays, install Dōga again.";
    Missing = 21, "Starting", "One of Dōga's own files is missing.", "Install Dōga again. An antivirus may have taken the file away.";

    Reach = 30, "Looking for a new version", "GitHub couldn't be reached.", "Check the internet connection, then try again.";
    Limit = 31, "Looking for a new version", "GitHub is limiting this connection for now.", "Try again in an hour.";
    Web = 32, "Looking for a new version", "GitHub had a problem.", "It's usually over soon. Try again later.";
    Strange = 33, "Looking for a new version", "GitHub's answer wasn't one Dōga understands.", "If it stays, get the new version from Dōga's page on GitHub.";
    Disk = 34, "Updating", "The new version couldn't be saved.", "Check that there is free space, then try again.";
    Refused = 35, "Updating", "The new version didn't pass a check, so nothing was installed.", "Try again later. If it stays, don't install it by hand either.";
    SetupStart = 36, "Updating", "The new version couldn't be installed.", "Try it again. An antivirus may have stopped it.";

    Save = 40, "Saving", "Settings, or what Dōga remembers, couldn't be saved.", "Check that there is free space.";
    Load = 41, "Starting", "One of Dōga's own files couldn't be read. Dōga used the copy from before, or started that file anew.", "Look at your settings. If it happens again, check the disk.";
    Shot = 42, "Keeping a picture of a frame", "It couldn't be saved or copied.", "Try it again, and check that there is free space.";
    Shell = 43, "Opening a page or a folder", "Windows couldn't open it.", "Check that Windows has a standard browser.";
    OldLog = 44, "Starting", "A log from Dōga 0.12.1 or older couldn't be removed. It can hold names of videos.", "Dōga tries again at every start. If this stays, clear Dōga's storage in the phone's Settings, under Apps.";
}
