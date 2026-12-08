//! The app-owned manifest store: Swift publishes, Rust opens and saves repairs.

use std::collections::BTreeSet;
use std::fmt;
use std::fs;
use std::io;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::de::{self, Deserializer, MapAccess, SeqAccess, Visitor};
use sha2::{Digest, Sha256};
use stitch_core::{
    BarAnswer, BarRepair, ChromeOverride, FrameId, JoinAnswer, JoinRepair, RepairBatch,
    RepairError, StitchId,
};
use stitch_store::{StitchRepository, StitchRevision, StoreError, manifest};

/// Real output of Swift's `SessionStore.writeManifest`, pinned by StitchKit's
/// `SharedManifestContractTests`.
const SWIFT_MANIFEST: &[u8] = include_bytes!("fixtures/swift-manifest.json");
const STITCH: &str = "5A1C0E2D-3B4F-4A6B-8C7D-9E0F1A2B3C4D";
const FRAMES: [&str; 5] = [
    "C3D4E5F6-0718-4A29-8B3C-4D5E6F708192",
    "1A2B3C4D-5E6F-4071-8293-A4B5C6D7E8F9",
    "8F9EADBC-CBDA-4E1F-9A0B-1C2D3E4F5A6B",
    "E0F1A2B3-C4D5-46E7-88F9-0A1B2C3D4E5F",
    "4B5C6D7E-8F90-41A2-B3C4-D5E6F7081920",
];

fn stitch_id() -> StitchId {
    STITCH.parse().unwrap()
}

fn frame(i: usize) -> FrameId {
    FRAMES[i].parse().unwrap()
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// A throwaway app container, removed on drop.
struct Container(PathBuf);

impl Container {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "stitch-store-{}-{}-{nanos}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    /// A container holding the Swift golden as the Stitch's manifest, plus keyframe files.
    fn with_swift_manifest() -> Self {
        Self::with_manifest(SWIFT_MANIFEST)
    }

    /// A container holding `manifest` as the Stitch's manifest, plus keyframe files.
    fn with_manifest(manifest: &[u8]) -> Self {
        let container = Self::new();
        let folder = container.folder();
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("manifest.json"), manifest).unwrap();
        for i in 0..FRAMES.len() {
            fs::write(folder.join(format!("kf-{i:04}.bgra")), [i as u8; 16]).unwrap();
        }
        container
    }

    fn folder(&self) -> PathBuf {
        self.0.join("sessions").join(STITCH)
    }

    fn manifest(&self) -> Vec<u8> {
        fs::read(self.folder().join("manifest.json")).unwrap()
    }

    fn entries(&self) -> BTreeSet<String> {
        fs::read_dir(self.folder())
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect()
    }

    fn repository(&self) -> StitchRepository {
        StitchRepository::new(self.0.clone())
    }
}

impl Drop for Container {
    fn drop(&mut self) {
        // Best-effort cleanup of a temp directory; a leftover only wastes temp space.
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn swift_entries() -> BTreeSet<String> {
    let mut names: BTreeSet<String> = (0..FRAMES.len())
        .map(|i| format!("kf-{i:04}.bgra"))
        .collect();
    names.insert("manifest.json".into());
    names
}

fn mixed_batch() -> RepairBatch {
    RepairBatch {
        joins: vec![
            JoinRepair {
                upper: frame(0),
                lower: frame(1),
                answer: JoinAnswer::Confirm,
            },
            JoinRepair {
                upper: frame(2),
                lower: frame(3),
                answer: JoinAnswer::Adjust(980),
            },
        ],
        bars: vec![BarRepair {
            frame: frame(3),
            answer: BarAnswer {
                top: 0,
                bottom: 150,
            },
        }],
    }
}

fn confirm_batch(i: usize) -> RepairBatch {
    RepairBatch {
        joins: vec![JoinRepair {
            upper: frame(i),
            lower: frame(i + 1),
            answer: JoinAnswer::Confirm,
        }],
        bars: vec![],
    }
}

// --- Round trip with Swift's publisher -------------------------------------------------------

#[test]
fn swift_manifest_round_trips_through_open_and_repair() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();

    let opened = repository.open_stitch(stitch_id()).unwrap();
    assert_eq!(container.manifest(), SWIFT_MANIFEST, "open must not write");
    assert_eq!(container.entries(), swift_entries());
    assert_eq!(opened.revision.as_str(), sha256_hex(SWIFT_MANIFEST));

    let original = &opened.stitch;
    assert_eq!(original.id, stitch_id());
    assert_eq!(original.created_at, "2026-11-30T00:53:20Z");
    assert_eq!(original.device_scale, 3.0);
    assert_eq!(
        original.color_space_name.as_deref(),
        Some("kCGColorSpaceSRGB")
    );
    assert_eq!((original.top_trim, original.bottom_trim), (12, 30));
    assert!(original.order_assumed);
    assert_eq!(original.keyframes.len(), 5);
    assert_eq!(original.seams[1].provisional_dx, 4);
    assert!(original.seams[2].is_low_confidence);
    assert_eq!(original.seams.len(), 4, "one continuous chain");
    assert_eq!(original.keyframe_chrome.len(), 3);
    let override_only = original.chrome_record(frame(1)).unwrap();
    assert_eq!(override_only.automatic, None);
    assert_eq!(
        override_only.user_override,
        Some(ChromeOverride {
            top: Some(0),
            bottom: Some(120)
        })
    );
    assert_eq!(opened.joins, original.repairable_joins());
    assert_eq!(
        opened
            .joins
            .iter()
            .map(|j| j.from_index)
            .collect::<Vec<_>>(),
        [0, 1, 2, 3],
        "every join of one chain is repairable"
    );

    let batch = mixed_batch();
    let saved = repository
        .apply_repair(stitch_id(), &opened.revision, &batch, || false)
        .unwrap();
    let expected = original.apply_repair(&batch).unwrap();
    assert_eq!(saved.stitch, expected);
    assert_eq!(saved.joins, expected.repairable_joins());
    assert_eq!(saved.revision.as_str(), sha256_hex(&container.manifest()));
    assert_ne!(saved.revision, opened.revision);
    assert_eq!(container.entries(), swift_entries(), "no temp files remain");

    let reopened = repository.open_stitch(stitch_id()).unwrap();
    assert_eq!(reopened.stitch, expected);
    assert_eq!(reopened.revision, saved.revision);

    // Everything the batch did not answer is exactly as Swift wrote it.
    let after = &reopened.stitch;
    assert_eq!(after.id, original.id);
    assert_eq!(after.manifest_format, original.manifest_format);
    assert_eq!(after.created_at, original.created_at);
    assert_eq!(after.status, original.status);
    assert_eq!(after.device_scale, original.device_scale);
    assert_eq!(after.orientation, original.orientation);
    assert_eq!(after.color_space_name, original.color_space_name);
    assert_eq!(after.keyframes, original.keyframes);
    assert_eq!(after.top_trim, original.top_trim);
    assert_eq!(after.bottom_trim, original.bottom_trim);
    assert_eq!(after.order_assumed, original.order_assumed);
    assert_eq!(
        after.seams[0], original.seams[0],
        "confirmed seam keeps its values"
    );
    assert_eq!(
        after.seams[1], original.seams[1],
        "unanswered seam is untouched"
    );
    assert_eq!(after.seams[2].provisional_dy, 980);
    assert!(!after.seams[2].is_low_confidence);
    for i in 0..3 {
        assert_eq!(
            after.chrome_record(frame(i)),
            original.chrome_record(frame(i))
        );
    }
    assert_eq!(
        after.chrome_record(frame(3)).unwrap().user_override,
        Some(ChromeOverride {
            top: Some(0),
            bottom: Some(150)
        })
    );
    let filenames: Vec<_> = after
        .keyframes
        .iter()
        .map(|k| k.filename.as_str())
        .collect();
    assert_eq!(
        filenames,
        [
            "kf-0000.bgra",
            "kf-0001.bgra",
            "kf-0002.bgra",
            "kf-0003.bgra",
            "kf-0004.bgra"
        ]
    );
}

/// The field-preservation oracle: confirming one join changes exactly the one flag it clears,
/// and every other value Swift wrote — at every depth — comes back as it went in. Compared as
/// JSON values rather than as `SavedStitch`, so a key the codec forgets to carry fails here even
/// though both sides of a model comparison would have lost it alike.
#[test]
fn a_confirm_only_repair_rewrites_nothing_but_the_confirmed_flag() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();
    let opened = repository.open_stitch(stitch_id()).unwrap();
    repository
        .apply_repair(stitch_id(), &opened.revision, &confirm_batch(1), || false)
        .unwrap();

    let mut expected: serde_json::Value = serde_json::from_slice(SWIFT_MANIFEST).unwrap();
    assert_eq!(
        expected["seams"][1]["isLowConfidence"], true,
        "golden flags join 1"
    );
    expected["seams"][1]["isLowConfidence"] = false.into();
    let written: serde_json::Value = serde_json::from_slice(&container.manifest()).unwrap();
    assert_eq!(numbers_as_f64(written), numbers_as_f64(expected));
}

/// Real measurements are not short decimals. These four came off simulator imports of the
/// `Screenshots3` fixtures, and serde_json's default float parser read each of them one ULP off,
/// so the first repair save rewrote confidences nobody touched. Swift writes the shortest text
/// that round-trips, so an exact read re-encodes to the same text.
#[test]
fn a_repair_save_keeps_untouched_measurements_bit_for_bit() {
    let measured = [
        ("\"confidence\":0.97,", "\"confidence\":0.9827371808938629,"),
        ("\"confidence\":0.31,", "\"confidence\":0.9659930586654725,"),
        (
            "\"bottomConfidence\":0.8,",
            "\"bottomConfidence\":0.9965986394557823,",
        ),
        (
            "\"topConfidence\":0.95}",
            "\"topConfidence\":0.9299999999999999}",
        ),
    ];
    let mut manifest = String::from_utf8(SWIFT_MANIFEST.to_vec()).unwrap();
    for (golden, real) in measured {
        assert_eq!(manifest.matches(golden).count(), 1, "golden holds {golden}");
        manifest = manifest.replace(golden, real);
    }
    let container = Container::with_manifest(manifest.as_bytes());
    let repository = container.repository();
    let opened = repository.open_stitch(stitch_id()).unwrap();
    repository
        .apply_repair(stitch_id(), &opened.revision, &confirm_batch(1), || false)
        .unwrap();

    let written = String::from_utf8(container.manifest()).unwrap();
    for (_, real) in measured {
        assert!(written.contains(real), "{real} was rewritten:\n{written}");
    }
}

/// Swift writes whole doubles as `3` and Rust as `3.0`; they are the same value to both decoders.
fn numbers_as_f64(value: serde_json::Value) -> serde_json::Value {
    use serde_json::Value;
    match value {
        Value::Number(n) => Value::from(n.as_f64().unwrap()),
        Value::Array(items) => Value::Array(items.into_iter().map(numbers_as_f64).collect()),
        Value::Object(map) => Value::Object(
            map.into_iter()
                .map(|(k, v)| (k, numbers_as_f64(v)))
                .collect(),
        ),
        other => other,
    }
}

#[test]
fn rust_written_manifest_follows_swift_encoding_rules() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();
    let opened = repository.open_stitch(stitch_id()).unwrap();
    repository
        .apply_repair(stitch_id(), &opened.revision, &mixed_batch(), || false)
        .unwrap();
    let written = container.manifest();

    // Sorted keys at every level and no `null` (nil optionals are omitted).
    let mut d = serde_json::Deserializer::from_slice(&written);
    d.deserialize_any(SortedKeysCheck).unwrap();
    d.end().unwrap();

    let json: serde_json::Value = serde_json::from_slice(&written).unwrap();
    assert_eq!(json["manifestFormat"], "stitch-session.keyframe-chrome.v1");
    assert_eq!(json["id"], STITCH);
    assert_eq!(json["createdAt"], "2026-11-30T00:53:20Z");
    let chrome_ids: Vec<&str> = json["keyframeChrome"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["keyframeID"].as_str().unwrap())
        .collect();
    let mut sorted = chrome_ids.clone();
    sorted.sort();
    assert_eq!(chrome_ids, sorted, "chrome records sorted by uppercase id");
    assert!(chrome_ids.contains(&FRAMES[3]));
    // Frame 2's record keeps an automatic layer and an override with only `bottom`.
    let both = &json["keyframeChrome"][1];
    assert_eq!(both["keyframeID"], FRAMES[2]);
    assert_eq!(both["userOverride"], serde_json::json!({ "bottom": 90 }));

    // And what Rust writes decodes, under the same rules, to the same Stitch.
    let decoded = manifest::decode(&written).unwrap();
    assert_eq!(
        manifest::decode(&manifest::encode(&decoded).unwrap()).unwrap(),
        decoded
    );
}

#[test]
fn manifest_codec_writes_uppercase_ids_from_lowercase_input() {
    let lower = String::from_utf8(SWIFT_MANIFEST.to_vec())
        .unwrap()
        .replace(STITCH, &STITCH.to_lowercase())
        .replace(FRAMES[2], &FRAMES[2].to_lowercase());
    let decoded = manifest::decode(lower.as_bytes()).unwrap();
    assert_eq!(decoded, manifest::decode(SWIFT_MANIFEST).unwrap());
    let encoded = String::from_utf8(manifest::encode(&decoded).unwrap()).unwrap();
    assert!(encoded.contains(STITCH) && encoded.contains(FRAMES[2]));
    assert!(!encoded.contains(&FRAMES[2].to_lowercase()));
}

#[test]
fn unreadable_manifests_are_rejected_on_open() {
    let golden = String::from_utf8(SWIFT_MANIFEST.to_vec()).unwrap();
    let cases = [
        ("not json", "{".to_string()),
        (
            "missing manifestFormat",
            golden.replace(
                "\"manifestFormat\":\"stitch-session.keyframe-chrome.v1\",",
                "",
            ),
        ),
        (
            "old manifestFormat",
            golden.replace("keyframe-chrome.v1", "keyframe-chrome.v0"),
        ),
        (
            "invalid confidence",
            golden.replace("\"topConfidence\":0.95", "\"topConfidence\":1.5"),
        ),
        (
            "dangling chrome record",
            golden.replace(
                &format!("\"keyframeID\":\"{}\"", FRAMES[1]),
                "\"keyframeID\":\"00000000-0000-4000-8000-000000000000\"",
            ),
        ),
        (
            "duplicate chrome record",
            golden.replace(
                &format!("\"keyframeID\":\"{}\"", FRAMES[1]),
                &format!("\"keyframeID\":\"{}\"", FRAMES[2]),
            ),
        ),
        (
            "not a date",
            golden.replace("2026-11-30T00:53:20Z", "yesterday"),
        ),
        ("bad uuid", golden.replace(STITCH, "not-a-uuid")),
        // A key this codec does not know would be dropped by the next save's rewrite, so it must
        // not open at all — at the top level or nested at any depth.
        (
            "unknown top-level key",
            golden.replacen('{', "{\"aNewField\":1,", 1),
        ),
        (
            "unknown keyframe key",
            golden.replace(
                "\"filename\":\"kf-0002.bgra\"",
                "\"filename\":\"kf-0002.bgra\",\"focus\":true",
            ),
        ),
        (
            "unknown seam key",
            golden.replace("\"fromIndex\":1,", "\"fromIndex\":1,\"note\":\"x\","),
        ),
        (
            "unknown chrome record key",
            golden.replace(
                &format!("\"keyframeID\":\"{}\"", FRAMES[1]),
                &format!("\"keyframeID\":\"{}\",\"source\":\"user\"", FRAMES[1]),
            ),
        ),
        (
            "unknown measurement key",
            golden.replace(
                "\"topConfidence\":0.95",
                "\"topConfidence\":0.95,\"left\":0",
            ),
        ),
        (
            "unknown insets key",
            golden.replacen("\"top\":141}", "\"top\":141,\"left\":0}", 1),
        ),
        (
            "unknown override key",
            golden.replace("{\"bottom\":90}", "{\"bottom\":90,\"left\":0}"),
        ),
    ];
    for (name, bytes) in cases {
        assert_ne!(bytes.as_bytes(), SWIFT_MANIFEST, "{name}: case must mutate");
        let container = Container::with_swift_manifest();
        fs::write(container.folder().join("manifest.json"), &bytes).unwrap();
        let result = container.repository().open_stitch(stitch_id());
        assert!(
            matches!(result, Err(StoreError::Unreadable { .. })),
            "{name}: {result:?}"
        );
        assert_eq!(container.manifest(), bytes.as_bytes(), "{name}: unchanged");
    }
}

/// Gaps left the saved Stitch: a manifest still carrying `segmentBreaks` — as every manifest from
/// an earlier build does, even when empty — is a key this codec does not know, so it must not open.
/// Pre-release data is disposable (`docs/superpowers/specs/2026-12-08-rust-one-core-design.md`).
#[test]
fn manifest_with_segment_breaks_is_unreadable() {
    let golden = String::from_utf8(SWIFT_MANIFEST.to_vec()).unwrap();
    let without = match golden.find(",\"segmentBreaks\":[") {
        Some(start) => {
            let end = start + golden[start..].find(']').unwrap() + 1;
            format!("{}{}", &golden[..start], &golden[end..])
        }
        None => golden.clone(),
    };
    let bytes = without.replacen('{', "{\"segmentBreaks\":[],", 1);
    let container = Container::with_swift_manifest();
    fs::write(container.folder().join("manifest.json"), &bytes).unwrap();
    let result = container.repository().open_stitch(stitch_id());
    assert!(
        matches!(result, Err(StoreError::Unreadable { .. })),
        "{result:?}"
    );
}

// --- Concurrency, failure and cancellation ---------------------------------------------------

#[test]
fn stale_revision_keeps_the_first_save() {
    let container = Container::with_swift_manifest();
    // Two repositories on the same container, as two app windows would hold. The second spells
    // the path differently; they must still share one lock.
    let first = container.repository();
    let second = StitchRepository::new(container.0.join("sessions").join(".."));
    let revision = first.open_stitch(stitch_id()).unwrap().revision;
    assert_eq!(second.open_stitch(stitch_id()).unwrap().revision, revision);

    let (at_replace_tx, at_replace_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel::<()>();
    let (second_done_tx, second_done_rx) = mpsc::channel();

    thread::scope(|scope| {
        let (first, revision) = (&first, &revision);
        let first_save = scope.spawn(move || {
            first.apply_repair(stitch_id(), revision, &confirm_batch(1), || {
                at_replace_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                false
            })
        });

        // The first save now holds the Stitch's lock with its temp manifest written.
        at_replace_rx.recv().unwrap();
        scope.spawn(|| {
            let result = second.apply_repair(stitch_id(), revision, &confirm_batch(2), || {
                panic!("a stale save must never reach replacement")
            });
            second_done_tx.send(result).unwrap();
        });
        assert!(
            matches!(
                second_done_rx.recv_timeout(Duration::from_millis(300)),
                Err(mpsc::RecvTimeoutError::Timeout)
            ),
            "the second save must wait for the first save's lock"
        );

        release_tx.send(()).unwrap();
        let saved = first_save.join().unwrap().unwrap();
        let stale = second_done_rx.recv().unwrap();
        assert!(
            matches!(stale, Err(StoreError::StaleRevision { .. })),
            "{stale:?}"
        );

        let on_disk = container.manifest();
        assert_eq!(saved.revision.as_str(), sha256_hex(&on_disk));
        let reopened = first.open_stitch(stitch_id()).unwrap();
        assert_eq!(reopened.stitch, saved.stitch);
        assert!(
            !reopened.stitch.seams[1].is_low_confidence,
            "first save applied"
        );
        assert!(
            reopened.stitch.seams[2].is_low_confidence,
            "second save not applied"
        );
    });
    assert_eq!(container.entries(), swift_entries());
}

#[test]
fn failed_replace_keeps_previous_manifest() {
    let container = Container::with_swift_manifest();
    let failing = StitchRepository::with_replace_fault(container.0.clone(), || {
        Err(io::Error::other("injected failure before replacement"))
    });
    let revision = failing.open_stitch(stitch_id()).unwrap().revision;

    let result = failing.apply_repair(stitch_id(), &revision, &mixed_batch(), || false);
    assert!(
        matches!(result, Err(StoreError::WriteFailed { .. })),
        "{result:?}"
    );
    assert_eq!(container.manifest(), SWIFT_MANIFEST);
    assert_eq!(
        container.entries(),
        swift_entries(),
        "temp manifest removed"
    );

    // The lock was released and the revision is still current, so a retry succeeds.
    let saved = container
        .repository()
        .apply_repair(stitch_id(), &revision, &mixed_batch(), || false)
        .unwrap();
    assert_eq!(saved.revision.as_str(), sha256_hex(&container.manifest()));
}

#[test]
fn cancellation_before_replacement_keeps_previous_manifest() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();
    let revision = repository.open_stitch(stitch_id()).unwrap().revision;
    let calls = AtomicUsize::new(0);

    let result = repository.apply_repair(stitch_id(), &revision, &mixed_batch(), || {
        calls.fetch_add(1, Ordering::SeqCst);
        // Checked under the lock with the temp manifest already beside the real one.
        assert_eq!(container.manifest(), SWIFT_MANIFEST);
        assert_eq!(container.entries().len(), swift_entries().len() + 1);
        true
    });
    assert!(matches!(result, Err(StoreError::Cancelled)), "{result:?}");
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(container.manifest(), SWIFT_MANIFEST);
    assert_eq!(container.entries(), swift_entries());
}

#[test]
fn missing_stitch_is_not_recreated() {
    let revision = StitchRevision::from(sha256_hex(SWIFT_MANIFEST));

    // No container at all.
    let gone = std::env::temp_dir().join(format!("stitch-store-missing-{}", std::process::id()));
    let repository = StitchRepository::new(gone.clone());
    assert!(matches!(
        repository.open_stitch(stitch_id()),
        Err(StoreError::NotFound { .. })
    ));
    assert!(matches!(
        repository.apply_repair(stitch_id(), &revision, &mixed_batch(), || false),
        Err(StoreError::NotFound { .. })
    ));
    assert!(!gone.exists());

    // A container with no folder for this Stitch.
    let container = Container::new();
    let repository = container.repository();
    assert!(matches!(
        repository.open_stitch(stitch_id()),
        Err(StoreError::NotFound { .. })
    ));
    assert!(matches!(
        repository.apply_repair(stitch_id(), &revision, &mixed_batch(), || false),
        Err(StoreError::NotFound { .. })
    ));
    assert!(!container.0.join("sessions").exists());

    // A folder whose manifest was deleted.
    fs::create_dir_all(container.folder()).unwrap();
    assert!(matches!(
        repository.apply_repair(stitch_id(), &revision, &mixed_batch(), || false),
        Err(StoreError::NotFound { .. })
    ));
    assert!(container.entries().is_empty());
}

#[test]
fn stitch_deleted_during_save_is_not_found_and_not_recreated() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();
    let revision = repository.open_stitch(stitch_id()).unwrap().revision;

    // A delete lands after the reread and temp write, just before replacement.
    let result = repository.apply_repair(stitch_id(), &revision, &mixed_batch(), || {
        fs::remove_dir_all(container.folder()).unwrap();
        false
    });
    assert!(
        matches!(result, Err(StoreError::NotFound { .. })),
        "{result:?}"
    );
    assert!(
        !container.folder().exists(),
        "the deleted Stitch was recreated"
    );
}

#[test]
fn invalid_repair_and_garbage_revision_leave_manifest_unchanged() {
    let container = Container::with_swift_manifest();
    let repository = container.repository();
    let revision = repository.open_stitch(stitch_id()).unwrap().revision;

    // Frames 1 and 3 are not adjacent, so there is no join between them to repair.
    let not_adjacent = RepairBatch {
        joins: vec![JoinRepair {
            upper: frame(1),
            lower: frame(3),
            answer: JoinAnswer::Confirm,
        }],
        bars: vec![],
    };
    let result = repository.apply_repair(stitch_id(), &revision, &not_adjacent, || false);
    assert!(
        matches!(
            result,
            Err(StoreError::InvalidRepair(
                RepairError::NotRepairableJoin { .. }
            ))
        ),
        "{result:?}"
    );

    let garbage = StitchRevision::from("not a revision".to_string());
    let result = repository.apply_repair(stitch_id(), &garbage, &mixed_batch(), || false);
    assert!(
        matches!(result, Err(StoreError::StaleRevision { .. })),
        "{result:?}"
    );

    assert_eq!(container.manifest(), SWIFT_MANIFEST);
    assert_eq!(container.entries(), swift_entries());
}

#[test]
fn leftover_temp_manifests_are_swept_on_save() {
    let container = Container::with_swift_manifest();
    let leftover = container.folder().join(".manifest.json.rust-1-0.tmp");
    fs::write(&leftover, b"half a manifest").unwrap();
    // Swift's own atomic-write temp files are not ours to touch.
    let foreign = container.folder().join(".dat.nosync1234.AbCdEf");
    fs::write(&foreign, b"swift").unwrap();

    let repository = container.repository();
    let revision = repository.open_stitch(stitch_id()).unwrap().revision;
    repository
        .apply_repair(stitch_id(), &revision, &mixed_batch(), || false)
        .unwrap();

    assert!(!leftover.exists());
    assert!(foreign.exists());
}

#[test]
fn revision_round_trips_as_a_string() {
    let container = Container::with_swift_manifest();
    let revision = container
        .repository()
        .open_stitch(stitch_id())
        .unwrap()
        .revision;
    let text = revision.to_string();
    assert_eq!(text, revision.as_str());
    assert_eq!(StitchRevision::from(text.clone()), revision);
    assert_eq!(revision.into_string(), text);
}

// --- Helpers ---------------------------------------------------------------------------------

/// Walks JSON as it streams, failing on unsorted object keys or a `null`.
struct SortedKeysCheck;

impl<'de> de::DeserializeSeed<'de> for SortedKeysCheck {
    type Value = ();
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<(), D::Error> {
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for SortedKeysCheck {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("JSON without nulls and with sorted keys")
    }

    fn visit_bool<E>(self, _: bool) -> Result<(), E> {
        Ok(())
    }
    fn visit_i64<E>(self, _: i64) -> Result<(), E> {
        Ok(())
    }
    fn visit_u64<E>(self, _: u64) -> Result<(), E> {
        Ok(())
    }
    fn visit_f64<E>(self, _: f64) -> Result<(), E> {
        Ok(())
    }
    fn visit_str<E>(self, _: &str) -> Result<(), E> {
        Ok(())
    }
    fn visit_unit<E: de::Error>(self) -> Result<(), E> {
        Err(E::custom("null in manifest"))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while seq.next_element_seed(SortedKeysCheck)?.is_some() {}
        Ok(())
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        let mut previous: Option<String> = None;
        while let Some(key) = map.next_key::<String>()? {
            if let Some(previous) = &previous
                && previous.as_str() >= key.as_str()
            {
                return Err(de::Error::custom(format!("{previous:?} before {key:?}")));
            }
            map.next_value_seed(SortedKeysCheck)?;
            previous = Some(key);
        }
        Ok(())
    }
}
