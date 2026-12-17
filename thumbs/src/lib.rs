// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

//! Pictures from videos in Explorer.
//!
//! Windows loads this DLL in its own separate process for thumbnails (a dllhost.exe) and hands it a video
//! as a stream, without its name. Nothing of the video is understood here: it is passed on, piece by
//! piece, to doga-thumbs.exe, which runs without any rights and is ended if it takes too long (see
//! cage.rs). What comes back is a size and that many pixels, and both are checked.

mod cage;
mod com;
pub mod container;
pub mod kinds;

use std::ffi::c_void;

pub use cage::{picture, Picture, Source};

/// Anything that goes wrong is "no picture", and Explorer shows the usual icon.
pub(crate) const E_FAIL: i32 = 0x8000_4005u32 as i32;

pub(crate) type Handle = *mut c_void;
