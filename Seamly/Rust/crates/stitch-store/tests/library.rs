//! Rust owns the app store's records: Source image sets are adopted, stitched, listed and
//! deleted here, and Swift only writes pixel files into a staging folder.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use stitch_core::{FrameId, PlanError, SourceSetId, StitchId};
use stitch_store::{
    Hooks, ItemId, LibraryEntry, NewSourceSet, Origin, SourceFailure, SourceFrame, SourceSetStatus,
    StitchRepository, StoreError,
};

const WIDTH: usize = 32;
const HEIGHT: usize = 96;

/// One window of a tall noise page, `first_row` rows down. Windows 55 rows apart overlap by 41
/// rows and chain; windows 400 rows apart share nothing.
fn frame(first_row: usize) -> Vec<u8> {
    let mut data = Vec::new();
    for y in first_row..first_row + HEIGHT {
        for x in 0..WIDTH {
            let mut v = (y * WIDTH + x) as u32;
            v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
            v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
            let luma = (v ^ (v >> 16)) as u8;
            data.extend([luma, luma, luma, 255]);
        }
    }
    data
}

struct Container {
    path: PathBuf,
}

impl Container {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "stitch-store-library-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&path).unwrap();
        Self {
            path: fs::canonicalize(&path).unwrap(),
        }
    }

    fn repository(&self) -> StitchRepository {
        StitchRepository::new(self.path.clone())
    }

    /// Writes frames the way Swift will: raw BGRA files in a staging folder in the container.
    fn stage(&self, rows: &[usize]) -> (PathBuf, Vec<SourceFrame>) {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let staging = self
            .path
            .join(format!("staging-{}", NEXT.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir_all(&staging).unwrap();
        let frames = rows
            .iter()
            .enumerate()
            .map(|(i, &row)| {
                let filename = format!("kf-{i:04}.bgra");
                fs::write(staging.join(&filename), frame(row)).unwrap();
                SourceFrame {
                    id: frame_id(i as u8 + 1),
                    filename,
                    width: WIDTH as u32,
                    height: HEIGHT as u32,
                    matching_filename: None,
                }
            })
            .collect();
        (staging, frames)
    }

    fn adopt(&self, set: u8, created_at: &str, origin: Origin, rows: &[usize]) -> SourceSetId {
        let (staging, frames) = self.stage(rows);
        let record = self
            .repository()
            .adopt_source_set(staging, new_set(set, created_at, origin, frames))
            .unwrap();
        record.id
    }

    fn stitch_folders(&self) -> Vec<String> {
        names(&self.path.join("sessions"))
    }

    fn set_folders(&self) -> Vec<String> {
        names(&self.path.join("source-images"))
    }
}

impl Drop for Container {
    fn drop(&mut self) {
        // Best-effort temp cleanup; a leftover directory cannot affect another test.
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn names(folder: &Path) -> Vec<String> {
    let Ok(entries) = fs::read_dir(folder) else {
        return Vec::new();
    };
    let mut names: Vec<_> = entries
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

fn uuid(tag: u8, last: u8) -> String {
    format!("{tag:02X}000000-0000-4000-8000-0000000000{last:02X}")
}

fn frame_id(n: u8) -> FrameId {
    uuid(0xF0, n).parse().unwrap()
}

fn set_id(n: u8) -> SourceSetId {
    uuid(0x5E, n).parse().unwrap()
}

fn stitch_id(n: u8) -> StitchId {
    uuid(0x57, n).parse().unwrap()
}

fn new_set(n: u8, created_at: &str, origin: Origin, frames: Vec<SourceFrame>) -> NewSourceSet {
    NewSourceSet {
        id: set_id(n),
        stitch_id: stitch_id(n),
        created_at: created_at.to_owned(),
        origin,
        ended_early: false,
        color_space_name: Some("kCGColorSpaceSRGB".to_owned()),
        icc_profile: vec![0xAC; 64],
        frames,
    }
}

#[test]
fn adopt_is_atomic_and_rejects_staging_outside_the_container() {
    let container = Container::new();
    let outside = Container::new();
    let (staging, frames) = outside.stage(&[0, 55]);
    let error = container
        .repository()
        .adopt_source_set(
            staging.clone(),
            new_set(1, "2026-12-08T10:00:00Z", Origin::Photos, frames),
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::InvalidSourceSet(_)), "{error}");
    assert!(container.set_folders().is_empty());
    assert!(
        staging.join("kf-0000.bgra").exists(),
        "staging is untouched"
    );

    // A frame whose file is not exactly width × height × 4 bytes is refused before anything
    // becomes visible, and the staging folder is left for the caller.
    let (staging, frames) = container.stage(&[0, 55]);
    fs::write(staging.join("kf-0001.bgra"), [0u8; 12]).unwrap();
    let error = container
        .repository()
        .adopt_source_set(
            staging.clone(),
            new_set(2, "2026-12-08T10:00:00Z", Origin::Photos, frames),
        )
        .unwrap_err();
    assert!(matches!(error, StoreError::InvalidSourceSet(_)), "{error}");
    assert!(container.set_folders().is_empty());
    assert!(staging.exists());

    // A good set appears whole, in one rename: the staging folder is gone and the record, the
    // frames and the profile are all in place.
    let (staging, frames) = container.stage(&[0, 55]);
    let record = container
        .repository()
        .adopt_source_set(
            staging.clone(),
            new_set(3, "2026-12-08T10:00:00Z", Origin::Photos, frames),
        )
        .unwrap();
    assert!(!staging.exists());
    assert_eq!(record.id, set_id(3));
    assert_eq!(record.status, SourceSetStatus::Ready);
    assert_eq!(container.set_folders(), [set_id(3).to_string()]);
    let library = container.repository().list_library().unwrap();
    assert!(library.unreadable.is_empty());
    assert!(matches!(&library.entries[..], [LibraryEntry::SourceSet(r)] if *r == record));
}

#[test]
fn stitch_source_saves_once_and_removes_the_set() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[110, 0, 55]);

    let snapshot = container.repository().stitch_source(id, || false).unwrap();

    assert_eq!(snapshot.stitch.id, stitch_id(1));
    assert_eq!(snapshot.stitch.created_at, "2026-12-08T10:00:00Z");
    // Recovered top-to-bottom, and the frames keep their identities.
    let ids: Vec<_> = snapshot.stitch.keyframes.iter().map(|k| k.id).collect();
    assert_eq!(ids, [frame_id(2), frame_id(3), frame_id(1)]);
    let indices: Vec<_> = snapshot.stitch.keyframes.iter().map(|k| k.index).collect();
    assert_eq!(indices, [0, 1, 2]);
    let dys: Vec<_> = snapshot
        .stitch
        .seams
        .iter()
        .map(|s| s.provisional_dy)
        .collect();
    assert_eq!(dys, [55, 55]);
    assert_eq!(snapshot.joins.len(), 2);

    assert!(container.set_folders().is_empty());
    assert_eq!(container.stitch_folders(), [stitch_id(1).to_string()]);
    let folder = container
        .path
        .join("sessions")
        .join(stitch_id(1).to_string());
    for keyframe in &snapshot.stitch.keyframes {
        let bytes = fs::read(folder.join(&keyframe.filename)).unwrap();
        assert_eq!(bytes.len(), WIDTH * HEIGHT * 4);
    }
    assert_eq!(
        fs::read(folder.join("profile.icc")).unwrap(),
        vec![0xAC; 64]
    );
    // What was saved is what opens.
    assert_eq!(
        container.repository().open_stitch(stitch_id(1)).unwrap(),
        snapshot
    );
}

#[test]
fn disconnected_set_records_failure_and_keeps_its_frames() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Video, &[0, 400]);

    let error = container
        .repository()
        .stitch_source(id, || false)
        .unwrap_err();

    assert!(
        matches!(error, StoreError::Planning(PlanError::DisconnectedSet)),
        "{error}"
    );
    assert!(container.stitch_folders().is_empty());
    let library = container.repository().list_library().unwrap();
    let [LibraryEntry::SourceSet(record)] = &library.entries[..] else {
        panic!("expected one source set, got {:?}", library.entries);
    };
    assert_eq!(
        record.status,
        SourceSetStatus::Failed(SourceFailure::Disconnected)
    );
    let folder = container.path.join("source-images").join(id.to_string());
    for frame in &record.frames {
        assert!(folder.join(&frame.filename).exists());
    }
}

#[test]
fn stitching_twice_does_not_create_two_stitches() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Broadcast, &[0, 55]);
    let set_folder = container.path.join("source-images").join(id.to_string());
    let kept = container.path.join("kept-set");
    copy_folder(&set_folder, &kept);

    let first = container.repository().stitch_source(id, || false).unwrap();

    // Asked again after the set is gone: there is nothing to stitch.
    let error = container
        .repository()
        .stitch_source(id, || false)
        .unwrap_err();
    assert!(
        matches!(error, StoreError::SourceSetNotFound { .. }),
        "{error}"
    );

    // A set left behind by an interruption after its Stitch was saved is finished, not
    // stitched again: the same Stitch comes back and the set goes.
    fs::rename(&kept, &set_folder).unwrap();
    let again = container.repository().stitch_source(id, || false).unwrap();
    assert_eq!(again, first);
    assert_eq!(container.stitch_folders(), [stitch_id(1).to_string()]);
    assert!(container.set_folders().is_empty());
}

#[test]
fn delete_racing_stitch_source_has_one_winner() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[0, 55]);

    let (reached_tx, reached_rx) = mpsc::channel();
    let (go_tx, go_rx) = mpsc::channel::<()>();
    let reached_tx = Mutex::new(reached_tx);
    let go_rx = Mutex::new(go_rx);
    let stitcher = StitchRepository::with_hooks(
        container.path.clone(),
        Hooks {
            // Holding the set: tell the test, then wait to be let go.
            before_stitch_publish: Some(Arc::new(move || {
                reached_tx.lock().unwrap().send(()).unwrap();
                go_rx.lock().unwrap().recv().unwrap();
            })),
            ..Hooks::default()
        },
    );
    let (waiting_tx, waiting_rx) = mpsc::channel();
    let waiting_tx = Mutex::new(waiting_tx);
    let deleter = StitchRepository::with_hooks(
        container.path.clone(),
        Hooks {
            on_lock_wait: Some(Arc::new(move |item| {
                waiting_tx.lock().unwrap().send(item).unwrap();
            })),
            ..Hooks::default()
        },
    );

    let stitching = thread::spawn(move || stitcher.stitch_source(id, || false));
    reached_rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let deleting = thread::spawn(move || deleter.delete(ItemId::SourceSet(id)));
    // The delete must queue behind the stitch, not run beside it.
    assert_eq!(
        waiting_rx.recv_timeout(Duration::from_secs(10)).unwrap(),
        ItemId::SourceSet(id)
    );
    go_tx.send(()).unwrap();

    let snapshot = stitching.join().unwrap().unwrap();
    deleting.join().unwrap().unwrap();
    assert!(container.set_folders().is_empty());
    assert_eq!(container.stitch_folders(), [stitch_id(1).to_string()]);
    let folder = container
        .path
        .join("sessions")
        .join(stitch_id(1).to_string());
    for keyframe in &snapshot.stitch.keyframes {
        assert!(folder.join(&keyframe.filename).exists());
    }

    // And the other order: a set deleted first cannot be stitched.
    let other = container.adopt(2, "2026-12-08T11:00:00Z", Origin::Photos, &[0, 55]);
    container
        .repository()
        .delete(ItemId::SourceSet(other))
        .unwrap();
    let error = container
        .repository()
        .stitch_source(other, || false)
        .unwrap_err();
    assert!(
        matches!(error, StoreError::SourceSetNotFound { .. }),
        "{error}"
    );
    assert_eq!(container.stitch_folders(), [stitch_id(1).to_string()]);
}

#[test]
fn cancel_before_replace_leaves_the_set() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[0, 55]);

    let error = container
        .repository()
        .stitch_source(id, || true)
        .unwrap_err();

    assert!(matches!(error, StoreError::Cancelled), "{error}");
    assert!(container.stitch_folders().is_empty(), "no temp folder left");
    assert_eq!(container.set_folders(), [id.to_string()]);
    let library = container.repository().list_library().unwrap();
    let [LibraryEntry::SourceSet(record)] = &library.entries[..] else {
        panic!("expected the set, got {:?}", library.entries);
    };
    assert_eq!(record.status, SourceSetStatus::Ready);
    // Nothing was spent: the set still stitches.
    container.repository().stitch_source(id, || false).unwrap();
}

#[test]
fn library_lists_both_kinds_newest_first() {
    let container = Container::new();
    let oldest = container.adopt(1, "2026-12-01T09:00:00Z", Origin::Photos, &[0, 55]);
    container
        .repository()
        .stitch_source(oldest, || false)
        .unwrap();
    container.adopt(2, "2026-12-03T09:00:00Z", Origin::Video, &[0, 400]);
    let failed = set_id(2);
    container
        .repository()
        .stitch_source(failed, || false)
        .unwrap_err();
    let newest = container.adopt(3, "2026-12-05T09:00:00Z", Origin::Broadcast, &[0, 55]);
    container
        .repository()
        .stitch_source(newest, || false)
        .unwrap();
    container.adopt(4, "2026-12-04T09:00:00Z", Origin::Photos, &[0, 55]);

    let library = container.repository().list_library().unwrap();

    assert!(library.unreadable.is_empty());
    let items: Vec<_> = library.entries.iter().map(LibraryEntry::id).collect();
    assert_eq!(
        items,
        [
            ItemId::Stitch(stitch_id(3)),
            ItemId::SourceSet(set_id(4)),
            ItemId::SourceSet(set_id(2)),
            ItemId::Stitch(stitch_id(1)),
        ]
    );
    let dates: Vec<_> = library
        .entries
        .iter()
        .map(LibraryEntry::created_at)
        .collect();
    assert_eq!(
        dates,
        [
            "2026-12-05T09:00:00Z",
            "2026-12-04T09:00:00Z",
            "2026-12-03T09:00:00Z",
            "2026-12-01T09:00:00Z"
        ]
    );

    // Deleting a Stitch takes it off the list.
    container
        .repository()
        .delete(ItemId::Stitch(stitch_id(3)))
        .unwrap();
    let library = container.repository().list_library().unwrap();
    assert_eq!(library.entries.len(), 3);
    assert_eq!(container.stitch_folders(), [stitch_id(1).to_string()]);
}

/// Builds from before gaps left the saved Stitch wrote shapes no reader accepts now: a manifest
/// carrying `segmentBreaks`, and a set folder holding Swift's `source.json` instead of a record.
/// Pre-release data is disposable, so listing removes exactly those — anything else it cannot
/// read stays, reported.
#[test]
fn listing_removes_pre_release_items_and_keeps_damaged_ones() {
    let container = Container::new();
    let old = container.adopt(1, "2026-12-01T09:00:00Z", Origin::Photos, &[0, 55]);
    container.repository().stitch_source(old, || false).unwrap();
    let damaged = container.adopt(2, "2026-12-02T09:00:00Z", Origin::Photos, &[0, 55]);
    container
        .repository()
        .stitch_source(damaged, || false)
        .unwrap();
    let sessions = container.path.join("sessions");
    let old_manifest = sessions
        .join(stitch_id(1).to_string())
        .join("manifest.json");
    let current = fs::read_to_string(&old_manifest).unwrap();
    fs::write(
        &old_manifest,
        current.replacen('{', "{\"segmentBreaks\":[],", 1),
    )
    .unwrap();
    fs::write(
        sessions
            .join(stitch_id(2).to_string())
            .join("manifest.json"),
        b"{\"id\":",
    )
    .unwrap();
    let old_set = container.path.join("source-images").join(uuid(0x5E, 9));
    fs::create_dir_all(&old_set).unwrap();
    fs::write(old_set.join("source.json"), b"{}").unwrap();
    fs::write(old_set.join("kf-0000.bgra"), frame(0)).unwrap();

    let library = container.repository().list_library().unwrap();

    assert!(library.entries.is_empty(), "{:?}", library.entries);
    let unreadable: Vec<_> = library.unreadable.iter().map(|(id, _)| *id).collect();
    assert_eq!(unreadable, [ItemId::Stitch(stitch_id(2))]);
    assert_eq!(container.stitch_folders(), [stitch_id(2).to_string()]);
    assert!(container.set_folders().is_empty());
}

fn copy_folder(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        fs::copy(entry.path(), to.join(entry.file_name())).unwrap();
    }
}

#[test]
fn debug_publish_saves_the_given_seams_through_the_same_writer() {
    use stitch_core::Seam;
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[0, 55]);

    let snapshot = container
        .repository()
        .debug_publish_source(
            id,
            vec![Seam {
                from_index: 0,
                provisional_dy: 70,
                provisional_dx: 0,
                confidence: 0.2,
                is_low_confidence: true,
            }],
        )
        .unwrap();

    assert_eq!(snapshot.stitch.seams[0].provisional_dy, 70);
    assert!(snapshot.joins[0].is_low_confidence);
    assert!(
        snapshot
            .stitch
            .keyframe_chrome
            .iter()
            .all(|c| c.automatic.is_some_and(|a| a.top_confidence == 0.9))
    );
    assert!(container.set_folders().is_empty());
    assert_eq!(
        container.repository().open_stitch(stitch_id(1)).unwrap(),
        snapshot
    );
}

#[test]
fn a_saved_stitch_exports_from_its_own_folder() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[0, 55, 110]);
    let snapshot = container.repository().stitch_source(id, || false).unwrap();
    let layout = stitch_core::render::layout(&snapshot.stitch).unwrap();
    let png_path = container.path.join("out.png");

    container
        .repository()
        .export_png(stitch_id(1), &png_path)
        .unwrap();

    let decoder = png::Decoder::new(std::io::BufReader::new(fs::File::open(&png_path).unwrap()));
    let mut reader = decoder.read_info().unwrap();
    assert_eq!(reader.info().icc_profile.as_deref(), Some(&[0xAC; 64][..]));
    assert_eq!(
        (reader.info().width, reader.info().height),
        (WIDTH as u32, layout.height)
    );
    let mut rgba = vec![0; reader.output_buffer_size().unwrap()];
    reader.next_frame(&mut rgba).unwrap();
    // The first frame's top row is the image's top row, unconverted.
    let top: Vec<u8> = frame(0)[..WIDTH * 4]
        .chunks(4)
        .flat_map(|p| [p[2], p[1], p[0], p[3]])
        .collect();
    assert_eq!(rgba[..WIDTH * 4], top[..]);

    let pdf_path = container.path.join("out.pdf");
    let pages = container
        .repository()
        .export_pdf(stitch_id(1), &pdf_path)
        .unwrap();
    assert_eq!(pages, 1);
    let pdf = fs::read(&pdf_path).unwrap();
    let media_box = format!("/MediaBox [0 0 {WIDTH} {}]", layout.height);
    assert!(String::from_utf8_lossy(&pdf).contains(&media_box));

    // No Stitch, no file; a Stitch without its profile is refused, not exported untagged.
    let missing = container.path.join("missing.png");
    assert!(matches!(
        container.repository().export_png(stitch_id(9), &missing),
        Err(StoreError::NotFound { .. })
    ));
    assert!(!missing.exists());
    fs::remove_file(
        container
            .path
            .join("sessions")
            .join(stitch_id(1).to_string())
            .join("profile.icc"),
    )
    .unwrap();
    assert!(matches!(
        container.repository().export_png(stitch_id(1), &missing),
        Err(StoreError::Render {
            error: stitch_core::render::RenderError::MissingProfile,
            ..
        })
    ));
    assert!(!missing.exists(), "a failed export leaves no partial file");
}

#[test]
fn a_saved_stitch_carries_its_layout_and_previews_from_its_folder() {
    let container = Container::new();
    let id = container.adopt(1, "2026-12-08T10:00:00Z", Origin::Photos, &[0, 55, 110]);
    let saved = container.repository().stitch_source(id, || false).unwrap();
    let layout = stitch_core::render::layout(&saved.stitch).unwrap();

    // Where every join lands comes from the same rule that draws it, in every snapshot.
    assert_eq!(saved.layout, layout);
    assert_eq!(
        container
            .repository()
            .open_stitch(stitch_id(1))
            .unwrap()
            .layout,
        layout
    );

    let preview = container.repository().render_preview(stitch_id(1)).unwrap();
    assert_eq!(preview.icc_profile, vec![0xAC; 64]);
    assert_eq!(
        (preview.bitmap.width, preview.bitmap.height),
        (layout.width, layout.height),
        "short enough to preview at full size"
    );
    assert_eq!(preview.bitmap.pixels[..WIDTH * 4], frame(0)[..WIDTH * 4]);
    assert!(matches!(
        container.repository().render_preview(stitch_id(9)),
        Err(StoreError::NotFound { .. })
    ));
}
