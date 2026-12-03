use std::{path::Path, process::Command};

pub fn screenshot3(number: u16) -> Vec<u8> {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let path = root.join(format!(
        "../../../StitchKit/Tests/StitchKitTests/Fixtures/Screenshots3/IMG_{number}.PNG"
    ));
    let output = Command::new("swift")
        .arg(root.join("tests/support/fixture.swift"))
        .arg(path)
        .output()
        .expect("macOS Swift is required to decode tagged fixture PNGs");
    assert!(
        output.status.success(),
        "Fetch Screenshots3 with scripts/fetch-fixtures.sh. {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}
