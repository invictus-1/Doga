// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

// Shared by Dōga (which registers the handler) and the handler itself.

/// The kinds of video Dōga plays that Windows 11 itself shows no picture for (tried on a clean one as an
/// ordinary user, 2026-12-16). It does the others in folder.rs on its own, so those are left alone.
/// (With the administrator prompts off it does fewer: its own video add-ons don't work then.)
pub const KINDS: &[&str] = &["flv", "f4v", "rmvb", "divx", "mxf"];

pub const CLSID: &str = "{6D8F0C52-3B1E-4E0A-9C47-D06A2E5B7F16}";
/// Where Windows looks for the program that makes thumbnails, under a kind of file.
pub const SLOT: &str = r"ShellEx\{E357FCCD-A995-4576-B01F-234630154E96}";
