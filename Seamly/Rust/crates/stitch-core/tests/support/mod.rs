// Shared by several test crates; each uses a different subset.
#![allow(dead_code)]

use std::{path::Path, process::Command};

/// A fixture frame decoded to the Photos adapter's layout: sRGB, premultiplied BGRA, native size.
pub struct Fixture {
    pub width: u32,
    pub height: u32,
    pub bgra: Vec<u8>,
}

/// Decode `Fixtures/<folder>/<name>` through macOS ImageIO, as the app does.
pub fn fixture(folder: &str, name: &str) -> Fixture {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let path = root.join(format!(
        "../../../StitchKit/Tests/StitchKitTests/Fixtures/{folder}/{name}"
    ));
    let output = Command::new("swift")
        .arg(root.join("tests/support/fixture.swift"))
        .arg(&path)
        .output()
        .expect("macOS Swift is required to decode tagged fixture PNGs");
    assert!(
        output.status.success(),
        "Fetch {folder} with scripts/fetch-fixtures.sh. {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let header = |at: usize| u32::from_le_bytes(output.stdout[at..at + 4].try_into().unwrap());
    let (width, height) = (header(0), header(4));
    let bgra = output.stdout[8..].to_vec();
    assert_eq!(bgra.len(), (width * height * 4) as usize, "{folder}/{name}");
    Fixture {
        width,
        height,
        bgra,
    }
}

/// Every fixture in `folder` whose name starts with `prefix`, in filename order.
pub fn fixture_set(folder: &str, prefix: &str) -> Vec<Fixture> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let dir = root.join(format!(
        "../../../StitchKit/Tests/StitchKitTests/Fixtures/{folder}"
    ));
    let mut names: Vec<String> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("Fetch {folder} with scripts/fetch-fixtures.sh: {e}"))
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .filter(|name| name.starts_with(prefix) && name.to_lowercase().ends_with(".png"))
        .collect();
    names.sort();
    assert!(
        names.len() >= 2,
        "Fetch {folder} with scripts/fetch-fixtures.sh"
    );
    names.iter().map(|name| fixture(folder, name)).collect()
}

pub fn screenshot3(number: u16) -> Vec<u8> {
    fixture("Screenshots3", &format!("IMG_{number}.PNG")).bgra
}
