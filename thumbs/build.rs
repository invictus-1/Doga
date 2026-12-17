// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

// The names Windows shows for the DLL, and where the libraries it names come from: System32 only.
include!("../version.rs");

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=../version.rs");
    let mut res = Vec::new();
    entry(&mut res, 0, 0, 0, &[]);
    entry(&mut res, 16, 1, 0x0030, &version_info("Dōga, pictures of videos in Explorer", "doga-thumbs", "doga-thumbs.dll"));
    let out = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("thumbs.res");
    std::fs::write(&out, res).unwrap();
    println!("cargo:rustc-link-arg-cdylib={}", out.display());
    println!("cargo:rustc-link-arg-cdylib=/DEPENDENTLOADFLAG:0x800");
}
