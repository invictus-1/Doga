// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

// Parts of a .res file, shared by build.rs and thumbs/build.rs.

/// One resource.
fn entry(out: &mut Vec<u8>, ty: u16, name: u16, flags: u16, data: &[u8]) {
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(32u32.to_le_bytes());
    out.extend([0xFF, 0xFF]);
    out.extend(ty.to_le_bytes());
    out.extend([0xFF, 0xFF]);
    out.extend(name.to_le_bytes());
    out.extend(0u32.to_le_bytes()); // data version
    out.extend(flags.to_le_bytes());
    out.extend(0x0409u16.to_le_bytes());
    out.extend(0u32.to_le_bytes()); // version
    out.extend(0u32.to_le_bytes()); // characteristics
    out.extend(data);
    while out.len() % 4 != 0 {
        out.push(0);
    }
}

/// A VS_VERSIONINFO block: the numbers, and the names Windows shows for the exe.
fn version_info(description: &str, internal: &str, original: &str) -> Vec<u8> {
    let version = std::env::var("CARGO_PKG_VERSION").unwrap();
    let v: Vec<u32> = version.split('.').map(|p| p.parse().unwrap_or(0)).collect();
    let (a, b, c) = (v[0], v[1], v[2]);
    let mut fixed = Vec::new();
    for x in [0xFEEF04BDu32, 0x0001_0000, a << 16 | b, c << 16, a << 16 | b, c << 16, 0x3F, 0, 0x0004_0004, 1, 0, 0, 0] {
        fixed.extend_from_slice(&x.to_le_bytes());
    }
    let strings: Vec<Vec<u8>> = [
        ("CompanyName", "invictus-1"),
        ("FileDescription", description),
        ("FileVersion", version.as_str()),
        ("InternalName", internal),
        ("LegalCopyright", "© 2026 invictus-1. Free software, GPLv3"),
        ("OriginalFilename", original),
        ("ProductName", "Dōga"),
        ("ProductVersion", version.as_str()),
    ]
    .iter()
    .map(|(k, val)| {
        let units: Vec<u16> = val.encode_utf16().chain([0]).collect();
        let bytes: Vec<u8> = units.iter().flat_map(|u| u.to_le_bytes()).collect();
        node(k, &bytes, units.len() as u16, true, &[])
    })
    .collect();
    let table = node("040904B0", &[], 0, true, &strings);
    let string_info = node("StringFileInfo", &[], 0, true, &[table]);
    let var = node("Translation", &[0x09, 0x04, 0xB0, 0x04], 4, false, &[]);
    let var_info = node("VarFileInfo", &[], 0, true, &[var]);
    node("VS_VERSION_INFO", &fixed, fixed.len() as u16, false, &[string_info, var_info])
}

/// One node of a version block: length, value length, type, key, value, children, each
/// starting on a 4-byte boundary.
fn node(key: &str, value: &[u8], value_len: u16, text: bool, children: &[Vec<u8>]) -> Vec<u8> {
    let mut b = vec![0u8; 6];
    for u in key.encode_utf16().chain([0]) {
        b.extend_from_slice(&u.to_le_bytes());
    }
    let pad = |b: &mut Vec<u8>| {
        while b.len() % 4 != 0 {
            b.push(0);
        }
    };
    pad(&mut b);
    b.extend_from_slice(value);
    for c in children {
        pad(&mut b);
        b.extend_from_slice(c);
    }
    let len = b.len() as u16;
    b[0..2].copy_from_slice(&len.to_le_bytes());
    b[2..4].copy_from_slice(&value_len.to_le_bytes());
    b[4..6].copy_from_slice(&u16::from(text).to_le_bytes());
    b
}
