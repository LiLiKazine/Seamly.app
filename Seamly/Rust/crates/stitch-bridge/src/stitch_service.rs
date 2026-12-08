//! The app store's operations for Swift: adopt a Source image set, stitch it, list the library,
//! delete, open a Stitch and apply a guided-repair batch. Rust writes every record.
//!
//! Every value crosses as a plain binding record; ids and the revision cross as strings
//! (uppercase UUIDs, lowercase SHA-256 hex). The store and domain types stay free of BoltFFI.

use crate::worker::Worker;
use boltffi::*;
use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use stitch_core::{
    BarAnswer, BarRepair, CaptureOrientation, FrameId, JoinAnswer, JoinRepair, PlanError,
    RepairBatch, RepairableJoin, SavedStitch, Seam, SourceSetId, StitchId, StitchStatus,
};
use stitch_store::{
    ItemId, Library, LibraryEntry, NewSourceSet, Origin, SourceFailure, SourceFrame,
    SourceSetRecord, SourceSetStatus, StitchRepository, StitchRevision, StitchSnapshot, StoreError,
};

// Saves and opens get their own FIFO thread, so a long photo plan never delays a save. One
// thread also keeps storage I/O off the generated await's polling thread.
static WORKER: Worker = Worker::new("stitch-store");
// A delete waits for any stitch of the same set, which can take seconds; on its own thread it
// never holds up an open or a save of something else.
static DELETE_WORKER: Worker = Worker::new("stitch-store-delete");
// Drawing a long Stitch into a file takes seconds; on its own thread it never delays a save.
static RENDER_WORKER: Worker = Worker::new("stitch-render");

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeStitchStatus {
    Recording,
    Complete,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeCaptureOrientation {
    Portrait,
    Landscape,
}

#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeKeyframe {
    pub id: String,
    pub filename: String,
    pub pixel_width: i64,
    pub pixel_height: i64,
    pub index: i64,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BridgeSeam {
    pub from_index: i64,
    pub provisional_dy: i64,
    pub provisional_dx: i64,
    pub confidence: f64,
    pub is_low_confidence: bool,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BridgeChromeMeasurement {
    pub top: i64,
    pub bottom: i64,
    pub top_confidence: f64,
    pub bottom_confidence: f64,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BridgeChromeOverride {
    pub top: Option<i64>,
    pub bottom: Option<i64>,
}

#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeKeyframeChrome {
    pub keyframe_id: String,
    pub automatic: Option<BridgeChromeMeasurement>,
    pub user_override: Option<BridgeChromeOverride>,
}

/// Every field of the saved manifest except its format marker, which has one value.
#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeSavedStitch {
    pub id: String,
    /// The ISO-8601 string exactly as saved.
    pub created_at: String,
    pub status: BridgeStitchStatus,
    pub device_scale: f64,
    pub orientation: BridgeCaptureOrientation,
    pub color_space_name: Option<String>,
    pub keyframes: Vec<BridgeKeyframe>,
    pub seams: Vec<BridgeSeam>,
    /// Sorted by keyframe id, the order the manifest stores them in.
    pub keyframe_chrome: Vec<BridgeKeyframeChrome>,
    pub top_trim: i64,
    pub bottom_trim: i64,
    pub order_assumed: bool,
}

/// One join the user can answer, with its inclusive offset bounds.
#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeRepairableJoin {
    pub from_index: i64,
    pub upper: String,
    pub lower: String,
    pub dy: i64,
    pub dx: i64,
    pub confidence: f64,
    pub is_low_confidence: bool,
    pub min_dy: i64,
    pub max_dy: i64,
    pub upper_content_bottom: i64,
    pub lower_content_top: i64,
    pub lower_content_bottom: i64,
    pub lower_pixel_height: i64,
}

/// Source rows `src_y..src_y + height` of the keyframe at `keyframe_index`, drawn at `dest_y`.
#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BridgePiece {
    pub keyframe_index: i64,
    pub src_y: u32,
    pub height: u32,
    pub dest_y: u32,
}

/// Where every strip of a Stitch is drawn: the renderer's own layout, top to bottom.
#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeLayout {
    pub width: u32,
    pub height: u32,
    pub pieces: Vec<BridgePiece>,
}

#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeStitchSnapshot {
    pub stitch: BridgeSavedStitch,
    pub joins: Vec<BridgeRepairableJoin>,
    pub layout: BridgeLayout,
    pub revision: String,
}

/// Premultiplied BGRA, top row first, in the colour space `icc_profile` describes.
#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeBitmap {
    pub width: u32,
    pub height: u32,
    pub bytes_per_row: u32,
    pub bytes: Vec<u8>,
    pub icc_profile: Vec<u8>,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeJoinAnswer {
    Confirm,
    Adjust { dy: i64 },
}

#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeJoinRepair {
    pub upper: String,
    pub lower: String,
    pub answer: BridgeJoinAnswer,
}

#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeBarRepair {
    pub frame: String,
    pub top: i64,
    pub bottom: i64,
}

#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeRepairBatch {
    pub joins: Vec<BridgeJoinRepair>,
    pub bars: Vec<BridgeBarRepair>,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeOrigin {
    Photos,
    Video,
    Broadcast,
}

/// One frame of a Source image set, in source order.
#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeSourceFrame {
    pub id: String,
    pub filename: String,
    pub width: u32,
    pub height: u32,
    /// An sRGB copy only planning reads, for a set that is not sRGB.
    pub matching_filename: Option<String>,
}

/// What Swift hands over with a staged folder of frame files.
#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeNewSourceSet {
    pub id: String,
    pub stitch_id: String,
    /// ISO-8601, as Swift's `JSONEncoder.DateEncodingStrategy.iso8601` writes it.
    pub created_at: String,
    pub origin: BridgeOrigin,
    pub ended_early: bool,
    pub color_space_name: Option<String>,
    pub icc_profile: Vec<u8>,
    pub frames: Vec<BridgeSourceFrame>,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeSourceFailure {
    InsufficientInput,
    InvalidInput,
    Disconnected,
    Saving,
}

#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeSourceStatus {
    Ready,
    Failed { failure: BridgeSourceFailure },
}

#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeSourceSet {
    pub id: String,
    pub stitch_id: String,
    pub created_at: String,
    pub origin: BridgeOrigin,
    pub ended_early: bool,
    pub color_space_name: Option<String>,
    pub frames: Vec<BridgeSourceFrame>,
    pub status: BridgeSourceStatus,
}

#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BridgeItemId {
    Stitch { id: String },
    SourceSet { id: String },
}

#[data]
#[derive(Clone, Debug, PartialEq)]
pub enum BridgeLibraryEntry {
    Stitch { snapshot: BridgeStitchSnapshot },
    SourceSet { set: BridgeSourceSet },
}

/// An item that is in the store but could not be read. `detail` is for logs.
#[data]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeUnreadableItem {
    pub item: BridgeItemId,
    pub detail: String,
}

/// Newest first; on a tie, a Stitch before a set.
#[data]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeLibrary {
    pub entries: Vec<BridgeLibraryEntry>,
    pub unreadable: Vec<BridgeUnreadableItem>,
}

/// `detail` is diagnostic text for logs, never for display.
#[error]
#[derive(Clone, Debug, PartialEq)]
pub enum BridgeStitchError {
    /// The container, the Stitch's folder or its manifest is missing, including a Stitch
    /// deleted while a save was in progress.
    NotFound,
    /// The manifest exists but could not be read (permissions, not a file, ...).
    ReadFailed {
        detail: String,
    },
    /// The manifest was read but is not a valid saved Stitch.
    Unreadable {
        detail: String,
    },
    /// The manifest changed since the revision the repair was made against.
    StaleRevision,
    /// The batch does not fit this Stitch; nothing was saved.
    InvalidRepair {
        detail: String,
    },
    /// The repaired manifest could not be written; the previous one is untouched.
    WriteFailed {
        detail: String,
    },
    /// An id string from the caller is not a UUID.
    InvalidArgument {
        detail: String,
    },
    /// Cancelled before the manifest was replaced; nothing was saved.
    Cancelled,
    /// Planning refused the Source image set, which records the same failure. Never `Saving`.
    Planning {
        failure: BridgeSourceFailure,
    },
    /// The set, or the Stitch it would become, is already in the store.
    AlreadyExists,
    /// The Stitch could not be drawn or its file written; no file is left.
    RenderFailed {
        detail: String,
    },
    Unexpected {
        detail: String,
    },
}

impl std::fmt::Display for BridgeStitchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for BridgeStitchError {}

/// One open or repair call against an app container, with its own cancellation flag.
#[export]
pub struct StitchStoreRequest {
    repository: StitchRepository,
    cancelled: Arc<AtomicBool>,
}

#[export]
impl StitchStoreRequest {
    pub fn new(app_container: String) -> Self {
        Self {
            repository: StitchRepository::new(PathBuf::from(app_container)),
            cancelled: Arc::default(),
        }
    }

    pub fn cancellation(&self) -> StitchStoreCancellation {
        StitchStoreCancellation {
            cancelled: self.cancelled.clone(),
        }
    }

    /// Reads a Stitch. Never writes, so cancellation needs no special care.
    pub async fn open_stitch(&self, id: String) -> Result<BridgeStitchSnapshot, BridgeStitchError> {
        let id = parse_id::<StitchId>(&id)?;
        let repository = self.repository.clone();
        let cancelled = self.cancelled.clone();
        if cancelled.load(Ordering::Acquire) {
            return Err(BridgeStitchError::Cancelled);
        }
        WORKER
            .run(move || {
                if cancelled.load(Ordering::Acquire) {
                    return Err(BridgeStitchError::Cancelled);
                }
                repository
                    .open_stitch(id)
                    .map(snapshot)
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// Applies `batch` to the Stitch at `revision` and returns the saved snapshot.
    ///
    /// `Cancelled` means the manifest was not replaced. Once it has been replaced the save
    /// stands and is returned, even if cancellation arrived afterward.
    pub async fn apply_repair(
        &self,
        id: String,
        revision: String,
        batch: BridgeRepairBatch,
    ) -> Result<BridgeStitchSnapshot, BridgeStitchError> {
        repair(self, id, revision, batch, || {}).await
    }

    /// Makes `staging`, a folder of frame files inside the app container, a Source image set.
    pub async fn adopt_source_set(
        &self,
        staging: String,
        set: BridgeNewSourceSet,
    ) -> Result<BridgeSourceSet, BridgeStitchError> {
        let set = new_source_set(set)?;
        let repository = self.repository.clone();
        WORKER
            .run(move || {
                repository
                    .adopt_source_set(PathBuf::from(staging), set)
                    .map(source_set)
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// Plans a set, saves the Stitch it becomes and removes the set. `Cancelled` means nothing
    /// was saved; once the Stitch is saved it is returned, even if cancellation came after.
    /// Runs on the planning thread, so it never delays an open or a save.
    pub async fn stitch_source(
        &self,
        id: String,
    ) -> Result<BridgeStitchSnapshot, BridgeStitchError> {
        let id = parse_id::<SourceSetId>(&id)?;
        let repository = self.repository.clone();
        let cancelled = self.cancelled.clone();
        if cancelled.load(Ordering::Acquire) {
            return Err(BridgeStitchError::Cancelled);
        }
        crate::planning_worker::WORKER
            .run(move || {
                repository
                    .stitch_source(id, || cancelled.load(Ordering::Acquire))
                    .map(snapshot)
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// Every Stitch and set, read on the calling thread. Never writes, except to finish a set
    /// whose Stitch an interruption left saved.
    pub fn list_library(&self) -> Result<BridgeLibrary, BridgeStitchError> {
        self.repository
            .list_library()
            .map(library)
            .map_err(store_error)
    }

    /// Deletes a Stitch or a set after any save or stitch of it ends. Already gone is success.
    pub async fn delete(&self, item: BridgeItemId) -> Result<(), BridgeStitchError> {
        let item = item_id(item)?;
        let repository = self.repository.clone();
        DELETE_WORKER
            .run(move || repository.delete(item).map_err(store_error))
            .await
            .map_err(worker_unavailable)?
    }

    /// Draws the Stitch no taller than 4096 rows, for display.
    pub async fn render_preview(&self, id: String) -> Result<BridgeBitmap, BridgeStitchError> {
        let id = parse_id::<StitchId>(&id)?;
        let repository = self.repository.clone();
        RENDER_WORKER
            .run(move || {
                let preview = repository.render_preview(id).map_err(store_error)?;
                let bitmap = preview.bitmap;
                Ok(BridgeBitmap {
                    width: bitmap.width,
                    height: bitmap.height,
                    bytes_per_row: bitmap.width * 4,
                    bytes: bitmap.pixels,
                    icc_profile: preview.icc_profile,
                })
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// Writes the Stitch as a PNG at `to`, tagged with its colour profile.
    pub async fn export_png(&self, id: String, to: String) -> Result<(), BridgeStitchError> {
        let id = parse_id::<StitchId>(&id)?;
        let repository = self.repository.clone();
        RENDER_WORKER
            .run(move || {
                repository
                    .export_png(id, Path::new(&to))
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// Writes the Stitch as a paginated PDF at `to` and returns its page count.
    pub async fn export_pdf(&self, id: String, to: String) -> Result<u32, BridgeStitchError> {
        let id = parse_id::<StitchId>(&id)?;
        let repository = self.repository.clone();
        RENDER_WORKER
            .run(move || {
                repository
                    .export_pdf(id, Path::new(&to))
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }

    /// For the app's `#if DEBUG` seed only: saves `source` as its Stitch with exactly these
    /// seams. Compiled into every build, because one package serves both app configurations.
    pub async fn debug_publish_stitch(
        &self,
        source: String,
        seams: Vec<BridgeSeam>,
    ) -> Result<BridgeStitchSnapshot, BridgeStitchError> {
        let id = parse_id::<SourceSetId>(&source)?;
        let seams = seams
            .into_iter()
            .map(|seam| Seam {
                from_index: seam.from_index,
                provisional_dy: seam.provisional_dy,
                provisional_dx: seam.provisional_dx,
                confidence: seam.confidence,
                is_low_confidence: seam.is_low_confidence,
            })
            .collect();
        let repository = self.repository.clone();
        WORKER
            .run(move || {
                repository
                    .debug_publish_source(id, seams)
                    .map(snapshot)
                    .map_err(store_error)
            })
            .await
            .map_err(worker_unavailable)?
    }
}

// Give the cancellation handler its own native handle. Swift can transfer the two
// generated (non-Sendable) wrappers independently to their respective executors.
#[export]
pub struct StitchStoreCancellation {
    cancelled: Arc<AtomicBool>,
}

#[export]
impl StitchStoreCancellation {
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

/// `after_store` runs on the worker right after the repository returns; tests use it to
/// cancel after publication. Production passes a no-op.
async fn repair(
    request: &StitchStoreRequest,
    id: String,
    revision: String,
    batch: BridgeRepairBatch,
    after_store: impl FnOnce() + Send + 'static,
) -> Result<BridgeStitchSnapshot, BridgeStitchError> {
    let id = parse_id::<StitchId>(&id)?;
    let batch = repair_batch(batch)?;
    let revision = StitchRevision::from(revision);
    let repository = request.repository.clone();
    let cancelled = request.cancelled.clone();
    if cancelled.load(Ordering::Acquire) {
        return Err(BridgeStitchError::Cancelled);
    }
    WORKER
        .run(move || {
            // The repository reads the flag once, under the Stitch's lock, immediately before
            // replacing the manifest. That is the last moment cancelling can prevent the save.
            let result = repository
                .apply_repair(id, &revision, &batch, || cancelled.load(Ordering::Acquire));
            after_store();
            // Deliberately no second look at the flag: a published save must be reported as
            // saved, or the caller would believe a manifest that is on disk was never written.
            result.map(snapshot).map_err(store_error)
        })
        .await
        .map_err(worker_unavailable)?
}

fn parse_id<T: std::str::FromStr<Err = stitch_core::IdParseError>>(
    text: &str,
) -> Result<T, BridgeStitchError> {
    text.parse().map_err(
        |error: stitch_core::IdParseError| BridgeStitchError::InvalidArgument {
            detail: error.to_string(),
        },
    )
}

fn repair_batch(batch: BridgeRepairBatch) -> Result<RepairBatch, BridgeStitchError> {
    let joins = batch
        .joins
        .into_iter()
        .map(|join| {
            Ok(JoinRepair {
                upper: parse_id::<FrameId>(&join.upper)?,
                lower: parse_id::<FrameId>(&join.lower)?,
                answer: match join.answer {
                    BridgeJoinAnswer::Confirm => JoinAnswer::Confirm,
                    BridgeJoinAnswer::Adjust { dy } => JoinAnswer::Adjust(dy),
                },
            })
        })
        .collect::<Result<_, BridgeStitchError>>()?;
    let bars = batch
        .bars
        .into_iter()
        .map(|bar| {
            Ok(BarRepair {
                frame: parse_id::<FrameId>(&bar.frame)?,
                answer: BarAnswer {
                    top: bar.top,
                    bottom: bar.bottom,
                },
            })
        })
        .collect::<Result<_, BridgeStitchError>>()?;
    Ok(RepairBatch { joins, bars })
}

fn store_error(error: StoreError) -> BridgeStitchError {
    match error {
        StoreError::NotFound { .. } => BridgeStitchError::NotFound,
        StoreError::ReadFailed { .. } => BridgeStitchError::ReadFailed {
            detail: error.to_string(),
        },
        StoreError::Unreadable { .. } => BridgeStitchError::Unreadable {
            detail: error.to_string(),
        },
        StoreError::StaleRevision { .. } => BridgeStitchError::StaleRevision,
        StoreError::InvalidRepair(_) => BridgeStitchError::InvalidRepair {
            detail: error.to_string(),
        },
        StoreError::WriteFailed { .. } => BridgeStitchError::WriteFailed {
            detail: error.to_string(),
        },
        StoreError::Cancelled => BridgeStitchError::Cancelled,
        StoreError::SourceSetNotFound { .. } => BridgeStitchError::NotFound,
        StoreError::SourceSetUnreadable { .. } => BridgeStitchError::Unreadable {
            detail: error.to_string(),
        },
        StoreError::InvalidSourceSet(_) => BridgeStitchError::InvalidArgument {
            detail: error.to_string(),
        },
        StoreError::AlreadyExists(_) => BridgeStitchError::AlreadyExists,
        StoreError::Planning(plan) => BridgeStitchError::Planning {
            failure: match plan {
                PlanError::InsufficientInputs => BridgeSourceFailure::InsufficientInput,
                PlanError::InvalidInputs => BridgeSourceFailure::InvalidInput,
                PlanError::DisconnectedSet => BridgeSourceFailure::Disconnected,
            },
        },
        StoreError::Io { .. } => BridgeStitchError::WriteFailed {
            detail: error.to_string(),
        },
        StoreError::Render { .. } => BridgeStitchError::RenderFailed {
            detail: error.to_string(),
        },
    }
}

fn worker_unavailable(_: crate::worker::WorkerUnavailable) -> BridgeStitchError {
    BridgeStitchError::Unexpected {
        detail: "the stitch-store worker could not run the job".into(),
    }
}

fn snapshot(snapshot: StitchSnapshot) -> BridgeStitchSnapshot {
    BridgeStitchSnapshot {
        stitch: saved_stitch(snapshot.stitch),
        joins: snapshot.joins.into_iter().map(join).collect(),
        layout: BridgeLayout {
            width: snapshot.layout.width,
            height: snapshot.layout.height,
            pieces: snapshot
                .layout
                .pieces
                .into_iter()
                .map(|piece| BridgePiece {
                    keyframe_index: piece.keyframe.index,
                    src_y: piece.src_y,
                    height: piece.height,
                    dest_y: piece.dest_y,
                })
                .collect(),
        },
        revision: snapshot.revision.into_string(),
    }
}

fn saved_stitch(stitch: SavedStitch) -> BridgeSavedStitch {
    let mut chrome = stitch.keyframe_chrome;
    // A repair appends a new record; report the manifest's order (FrameId order is the
    // uppercase-string order Swift encodes and decodes in).
    chrome.sort_by_key(|record| record.keyframe_id);
    BridgeSavedStitch {
        id: stitch.id.to_string(),
        created_at: stitch.created_at,
        status: match stitch.status {
            StitchStatus::Recording => BridgeStitchStatus::Recording,
            StitchStatus::Complete => BridgeStitchStatus::Complete,
        },
        device_scale: stitch.device_scale,
        orientation: match stitch.orientation {
            CaptureOrientation::Portrait => BridgeCaptureOrientation::Portrait,
            CaptureOrientation::Landscape => BridgeCaptureOrientation::Landscape,
        },
        color_space_name: stitch.color_space_name,
        keyframes: stitch
            .keyframes
            .into_iter()
            .map(|keyframe| BridgeKeyframe {
                id: keyframe.id.to_string(),
                filename: keyframe.filename,
                pixel_width: keyframe.pixel_width,
                pixel_height: keyframe.pixel_height,
                index: keyframe.index,
            })
            .collect(),
        seams: stitch
            .seams
            .into_iter()
            .map(|seam| BridgeSeam {
                from_index: seam.from_index,
                provisional_dy: seam.provisional_dy,
                provisional_dx: seam.provisional_dx,
                confidence: seam.confidence,
                is_low_confidence: seam.is_low_confidence,
            })
            .collect(),
        keyframe_chrome: chrome
            .into_iter()
            .map(|record| BridgeKeyframeChrome {
                keyframe_id: record.keyframe_id.to_string(),
                automatic: record.automatic.map(|automatic| BridgeChromeMeasurement {
                    top: automatic.insets.top,
                    bottom: automatic.insets.bottom,
                    top_confidence: automatic.top_confidence,
                    bottom_confidence: automatic.bottom_confidence,
                }),
                user_override: record.user_override.map(|user| BridgeChromeOverride {
                    top: user.top,
                    bottom: user.bottom,
                }),
            })
            .collect(),
        top_trim: stitch.top_trim,
        bottom_trim: stitch.bottom_trim,
        order_assumed: stitch.order_assumed,
    }
}

fn new_source_set(set: BridgeNewSourceSet) -> Result<NewSourceSet, BridgeStitchError> {
    Ok(NewSourceSet {
        id: parse_id(&set.id)?,
        stitch_id: parse_id(&set.stitch_id)?,
        created_at: set.created_at,
        origin: match set.origin {
            BridgeOrigin::Photos => Origin::Photos,
            BridgeOrigin::Video => Origin::Video,
            BridgeOrigin::Broadcast => Origin::Broadcast,
        },
        ended_early: set.ended_early,
        color_space_name: set.color_space_name,
        icc_profile: set.icc_profile,
        frames: set
            .frames
            .into_iter()
            .map(|frame| {
                Ok(SourceFrame {
                    id: parse_id(&frame.id)?,
                    filename: frame.filename,
                    width: frame.width,
                    height: frame.height,
                    matching_filename: frame.matching_filename,
                })
            })
            .collect::<Result<_, BridgeStitchError>>()?,
    })
}

fn source_set(record: SourceSetRecord) -> BridgeSourceSet {
    BridgeSourceSet {
        id: record.id.to_string(),
        stitch_id: record.stitch_id.to_string(),
        created_at: record.created_at,
        origin: match record.origin {
            Origin::Photos => BridgeOrigin::Photos,
            Origin::Video => BridgeOrigin::Video,
            Origin::Broadcast => BridgeOrigin::Broadcast,
        },
        ended_early: record.ended_early,
        color_space_name: record.color_space_name,
        frames: record
            .frames
            .into_iter()
            .map(|frame| BridgeSourceFrame {
                id: frame.id.to_string(),
                filename: frame.filename,
                width: frame.width,
                height: frame.height,
                matching_filename: frame.matching_filename,
            })
            .collect(),
        status: match record.status {
            SourceSetStatus::Ready => BridgeSourceStatus::Ready,
            SourceSetStatus::Failed(failure) => BridgeSourceStatus::Failed {
                failure: match failure {
                    SourceFailure::InsufficientInput => BridgeSourceFailure::InsufficientInput,
                    SourceFailure::InvalidInput => BridgeSourceFailure::InvalidInput,
                    SourceFailure::Disconnected => BridgeSourceFailure::Disconnected,
                    SourceFailure::Saving => BridgeSourceFailure::Saving,
                },
            },
        },
    }
}

fn bridge_item(item: ItemId) -> BridgeItemId {
    match item {
        ItemId::Stitch(id) => BridgeItemId::Stitch { id: id.to_string() },
        ItemId::SourceSet(id) => BridgeItemId::SourceSet { id: id.to_string() },
    }
}

fn item_id(item: BridgeItemId) -> Result<ItemId, BridgeStitchError> {
    Ok(match item {
        BridgeItemId::Stitch { id } => ItemId::Stitch(parse_id(&id)?),
        BridgeItemId::SourceSet { id } => ItemId::SourceSet(parse_id(&id)?),
    })
}

fn library(library: Library) -> BridgeLibrary {
    BridgeLibrary {
        entries: library
            .entries
            .into_iter()
            .map(|entry| match entry {
                LibraryEntry::Stitch(stitch) => BridgeLibraryEntry::Stitch {
                    snapshot: snapshot(stitch),
                },
                LibraryEntry::SourceSet(record) => BridgeLibraryEntry::SourceSet {
                    set: source_set(record),
                },
            })
            .collect(),
        unreadable: library
            .unreadable
            .into_iter()
            .map(|(item, error)| BridgeUnreadableItem {
                item: bridge_item(item),
                detail: error.to_string(),
            })
            .collect(),
    }
}

fn join(join: RepairableJoin) -> BridgeRepairableJoin {
    BridgeRepairableJoin {
        from_index: join.from_index,
        upper: join.upper.to_string(),
        lower: join.lower.to_string(),
        dy: join.dy,
        dx: join.dx,
        confidence: join.confidence,
        is_low_confidence: join.is_low_confidence,
        min_dy: join.min_dy,
        max_dy: join.max_dy,
        upper_content_bottom: join.upper_content_bottom,
        lower_content_top: join.lower_content_top,
        lower_content_bottom: join.lower_content_bottom,
        lower_pixel_height: join.lower_pixel_height,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::AtomicUsize;
    use std::time::{SystemTime, UNIX_EPOCH};

    /// The manifest fixture stitch-store's tests use.
    const MANIFEST_FIXTURE: &[u8] =
        include_bytes!("../../stitch-store/tests/fixtures/manifest.json");
    const STITCH: &str = "5A1C0E2D-3B4F-4A6B-8C7D-9E0F1A2B3C4D";
    const UPPER: &str = "1A2B3C4D-5E6F-4071-8293-A4B5C6D7E8F9";
    const LOWER: &str = "8F9EADBC-CBDA-4E1F-9A0B-1C2D3E4F5A6B";

    struct Container(PathBuf);

    impl Container {
        fn with_swift_manifest() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path = std::env::temp_dir().join(format!(
                "stitch-bridge-{}-{}-{nanos}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            let container = Self(path);
            fs::create_dir_all(container.folder()).unwrap();
            fs::write(container.manifest(), MANIFEST_FIXTURE).unwrap();
            container
        }

        fn folder(&self) -> PathBuf {
            self.0.join("sessions").join(STITCH)
        }

        fn manifest(&self) -> PathBuf {
            self.folder().join("manifest.json")
        }

        fn request(&self) -> StitchStoreRequest {
            StitchStoreRequest::new(self.0.to_string_lossy().into_owned())
        }
    }

    impl Drop for Container {
        fn drop(&mut self) {
            // Best-effort cleanup of a temp directory; a leftover cannot affect other tests.
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn confirm_flagged_join() -> BridgeRepairBatch {
        BridgeRepairBatch {
            joins: vec![BridgeJoinRepair {
                upper: UPPER.into(),
                lower: LOWER.into(),
                answer: BridgeJoinAnswer::Confirm,
            }],
            bars: vec![],
        }
    }

    fn open(container: &Container) -> BridgeStitchSnapshot {
        futures_executor::block_on(container.request().open_stitch(STITCH.into())).unwrap()
    }

    #[test]
    fn open_maps_the_saved_geometry_and_joins() {
        let container = Container::with_swift_manifest();
        let snapshot = open(&container);
        let stitch = &snapshot.stitch;
        assert_eq!(stitch.id, STITCH);
        assert_eq!(stitch.created_at, "2026-11-30T00:53:20Z");
        assert_eq!(stitch.status, BridgeStitchStatus::Complete);
        assert_eq!(stitch.orientation, BridgeCaptureOrientation::Portrait);
        assert_eq!(
            stitch.color_space_name.as_deref(),
            Some("kCGColorSpaceSRGB")
        );
        assert_eq!(stitch.keyframes.len(), 5);
        assert_eq!(stitch.keyframes[1].id, UPPER);
        assert_eq!(stitch.seams[1].provisional_dx, 4);
        let ids: Vec<_> = stitch
            .keyframe_chrome
            .iter()
            .map(|c| c.keyframe_id.as_str())
            .collect();
        assert_eq!(ids, [UPPER, LOWER, "C3D4E5F6-0718-4A29-8B3C-4D5E6F708192"]);
        let explicit_zero = stitch.keyframe_chrome[0].user_override.unwrap();
        assert_eq!(
            (explicit_zero.top, explicit_zero.bottom),
            (Some(0), Some(120))
        );
        assert!(stitch.keyframe_chrome[0].automatic.is_none());
        assert_eq!(
            (stitch.top_trim, stitch.bottom_trim, stitch.order_assumed),
            (12, 30, true)
        );
        let froms: Vec<_> = snapshot.joins.iter().map(|j| j.from_index).collect();
        assert_eq!(froms, [0, 1, 2, 3]);
        assert_eq!(
            (
                snapshot.joins[1].upper.as_str(),
                snapshot.joins[1].lower.as_str()
            ),
            (UPPER, LOWER)
        );
        assert!(snapshot.joins[1].min_dy <= snapshot.joins[1].max_dy);
        assert_eq!(snapshot.revision.len(), 64);
    }

    #[test]
    fn cancellation_after_publication_keeps_the_completed_save() {
        let container = Container::with_swift_manifest();
        let before = open(&container);
        let request = container.request();
        let cancellation = request.cancellation();
        // Runs on the repair worker after the repository has replaced the manifest, exactly
        // where the photo worker would re-check its flag.
        let result = futures_executor::block_on(repair(
            &request,
            STITCH.into(),
            before.revision.clone(),
            confirm_flagged_join(),
            move || cancellation.cancel(),
        ));
        let saved = result.expect("a published save stands even if the caller left");
        assert!(request.cancelled.load(Ordering::Acquire));
        assert_ne!(saved.revision, before.revision);
        assert!(!saved.stitch.seams[1].is_low_confidence);
        assert_eq!(open(&container), saved);
    }

    #[test]
    fn cancellation_before_replacement_keeps_the_previous_manifest() {
        let container = Container::with_swift_manifest();
        let before = open(&container);
        let request = container.request();
        request.cancellation().cancel();
        let result = futures_executor::block_on(request.apply_repair(
            STITCH.into(),
            before.revision.clone(),
            confirm_flagged_join(),
        ));
        assert_eq!(result, Err(BridgeStitchError::Cancelled));
        assert_eq!(fs::read(container.manifest()).unwrap(), MANIFEST_FIXTURE);
    }

    #[test]
    fn store_failures_arrive_as_typed_errors() {
        let container = Container::with_swift_manifest();
        let before = open(&container);
        let request = container.request();
        let first = futures_executor::block_on(request.apply_repair(
            STITCH.into(),
            before.revision.clone(),
            confirm_flagged_join(),
        ))
        .unwrap();
        let stale = futures_executor::block_on(container.request().apply_repair(
            STITCH.into(),
            before.revision.clone(),
            confirm_flagged_join(),
        ));
        assert_eq!(stale, Err(BridgeStitchError::StaleRevision));
        assert_eq!(open(&container), first);

        let missing = futures_executor::block_on(
            container
                .request()
                .open_stitch("00000000-0000-4000-8000-000000000000".into()),
        );
        assert_eq!(missing, Err(BridgeStitchError::NotFound));

        let bad_id = futures_executor::block_on(container.request().open_stitch("nope".into()));
        assert!(matches!(
            bad_id,
            Err(BridgeStitchError::InvalidArgument { .. })
        ));

        let reversed = BridgeRepairBatch {
            joins: vec![BridgeJoinRepair {
                upper: LOWER.into(),
                lower: UPPER.into(),
                answer: BridgeJoinAnswer::Adjust { dy: 900 },
            }],
            bars: vec![],
        };
        let invalid = futures_executor::block_on(container.request().apply_repair(
            STITCH.into(),
            first.revision.clone(),
            reversed,
        ));
        assert!(matches!(
            invalid,
            Err(BridgeStitchError::InvalidRepair { .. })
        ));

        let bad_frame = BridgeRepairBatch {
            joins: vec![],
            bars: vec![BridgeBarRepair {
                frame: "not-a-uuid".into(),
                top: 1,
                bottom: 2,
            }],
        };
        let rejected = futures_executor::block_on(container.request().apply_repair(
            STITCH.into(),
            first.revision.clone(),
            bad_frame,
        ));
        assert!(matches!(
            rejected,
            Err(BridgeStitchError::InvalidArgument { .. })
        ));
        assert_eq!(open(&container), first);
    }

    #[test]
    fn a_repair_with_a_new_bar_record_reports_chrome_in_manifest_order() {
        let container = Container::with_swift_manifest();
        let before = open(&container);
        // Frame 4 has no chrome record; the repair creates one. Its id sorts second, so it
        // must not be reported at the end where the repair appended it.
        let fresh = "4B5C6D7E-8F90-41A2-B3C4-D5E6F7081920";
        let batch = BridgeRepairBatch {
            joins: vec![],
            bars: vec![BridgeBarRepair {
                frame: fresh.into(),
                top: 40,
                bottom: 50,
            }],
        };
        let saved = futures_executor::block_on(container.request().apply_repair(
            STITCH.into(),
            before.revision,
            batch,
        ))
        .unwrap();
        let ids: Vec<_> = saved
            .stitch
            .keyframe_chrome
            .iter()
            .map(|c| c.keyframe_id.clone())
            .collect();
        let mut sorted = ids.clone();
        sorted.sort();
        assert_eq!(ids, sorted);
        assert_eq!(ids.iter().position(|id| id == fresh), Some(1));
        assert_eq!(open(&container), saved);
    }

    #[test]
    fn repairs_do_not_wait_behind_photo_planning() {
        use std::sync::mpsc;
        use std::time::Duration;
        let (started, wait_started) = mpsc::channel();
        let (release, wait_release) = mpsc::channel::<()>();
        let photo = std::thread::spawn(move || {
            futures_executor::block_on(crate::planning_worker::run(
                Arc::new(AtomicBool::new(false)),
                move || {
                    started.send(()).unwrap();
                    wait_release.recv_timeout(Duration::from_secs(30)).unwrap();
                    Ok(())
                },
            ))
        });
        wait_started.recv().unwrap();
        let container = Container::with_swift_manifest();
        open(&container);
        release.send(()).unwrap();
        photo.join().unwrap().unwrap();
    }

    /// A noise page cut into 32 × 96 frames `rows` down; 55 rows apart they chain, 400 apart
    /// they share nothing.
    fn stage_frames(container: &Container, name: &str, rows: &[usize]) -> Vec<BridgeSourceFrame> {
        let staging = container.0.join(name);
        fs::create_dir_all(&staging).unwrap();
        rows.iter()
            .enumerate()
            .map(|(i, &first)| {
                let mut data = Vec::new();
                for y in first..first + 96 {
                    for x in 0..32u32 {
                        let mut v = (y as u32) * 32 + x;
                        v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
                        v = (v ^ (v >> 16)).wrapping_mul(0x45d9f3b);
                        let luma = (v ^ (v >> 16)) as u8;
                        data.extend([luma, luma, luma, 255]);
                    }
                }
                let filename = format!("kf-{i:04}.bgra");
                fs::write(staging.join(&filename), data).unwrap();
                BridgeSourceFrame {
                    id: format!("F0000000-0000-4000-8000-0000000000{:02X}", i + 1),
                    filename,
                    width: 32,
                    height: 96,
                    matching_filename: None,
                }
            })
            .collect()
    }

    fn new_set(n: u8, created_at: &str, frames: Vec<BridgeSourceFrame>) -> BridgeNewSourceSet {
        BridgeNewSourceSet {
            id: format!("5E000000-0000-4000-8000-0000000000{n:02X}"),
            stitch_id: format!("57000000-0000-4000-8000-0000000000{n:02X}"),
            created_at: created_at.into(),
            origin: BridgeOrigin::Video,
            ended_early: false,
            color_space_name: Some("kCGColorSpaceSRGB".into()),
            icc_profile: vec![1, 2, 3],
            frames,
        }
    }

    #[test]
    fn sets_are_adopted_stitched_listed_and_deleted_through_the_bridge() {
        let container = Container::with_swift_manifest();
        let request = container.request();
        let staging = container.0.join("good").to_string_lossy().into_owned();
        let frames = stage_frames(&container, "good", &[0, 55]);
        let set = futures_executor::block_on(
            request.adopt_source_set(staging, new_set(1, "2026-12-08T12:00:00Z", frames)),
        )
        .unwrap();
        assert_eq!(set.status, BridgeSourceStatus::Ready);

        let library = request.list_library().unwrap();
        assert!(library.unreadable.is_empty());
        assert!(matches!(
            &library.entries[..],
            [BridgeLibraryEntry::SourceSet { set: listed }, BridgeLibraryEntry::Stitch { .. }]
                if *listed == set
        ));

        let stitched = futures_executor::block_on(request.stitch_source(set.id.clone())).unwrap();
        assert_eq!(stitched.stitch.id, set.stitch_id);
        assert_eq!(stitched.stitch.seams[0].provisional_dy, 55);

        // A disconnected set fails as planning, and lists with the failure recorded.
        let staging = container.0.join("bad").to_string_lossy().into_owned();
        let frames = stage_frames(&container, "bad", &[0, 400]);
        let bad = futures_executor::block_on(
            request.adopt_source_set(staging, new_set(2, "2026-12-08T13:00:00Z", frames)),
        )
        .unwrap();
        assert_eq!(
            futures_executor::block_on(request.stitch_source(bad.id.clone())),
            Err(BridgeStitchError::Planning {
                failure: BridgeSourceFailure::Disconnected
            })
        );
        let library = request.list_library().unwrap();
        let ids: Vec<_> = library
            .entries
            .iter()
            .map(|entry| match entry {
                BridgeLibraryEntry::Stitch { snapshot } => snapshot.stitch.id.clone(),
                BridgeLibraryEntry::SourceSet { set } => set.id.clone(),
            })
            .collect();
        assert_eq!(
            ids,
            [bad.id.clone(), set.stitch_id.clone(), STITCH.to_owned()]
        );
        let BridgeLibraryEntry::SourceSet { set: failed } = &library.entries[0] else {
            panic!("expected the failed set first");
        };
        assert_eq!(
            failed.status,
            BridgeSourceStatus::Failed {
                failure: BridgeSourceFailure::Disconnected
            }
        );

        for item in [
            BridgeItemId::SourceSet { id: bad.id },
            BridgeItemId::Stitch {
                id: set.stitch_id.clone(),
            },
        ] {
            futures_executor::block_on(request.delete(item.clone())).unwrap();
            // Already gone is what was asked for.
            futures_executor::block_on(request.delete(item)).unwrap();
        }
        assert_eq!(request.list_library().unwrap().entries.len(), 1);
    }

    #[test]
    fn debug_publish_saves_the_seams_it_is_given() {
        let container = Container::with_swift_manifest();
        let request = container.request();
        let staging = container.0.join("seed").to_string_lossy().into_owned();
        let frames = stage_frames(&container, "seed", &[0, 55]);
        let set = futures_executor::block_on(
            request.adopt_source_set(staging, new_set(3, "2026-12-08T12:00:00Z", frames)),
        )
        .unwrap();
        let seam = BridgeSeam {
            from_index: 0,
            provisional_dy: 70,
            provisional_dx: 0,
            confidence: 0.2,
            is_low_confidence: true,
        };
        let saved =
            futures_executor::block_on(request.debug_publish_stitch(set.id, vec![seam])).unwrap();
        assert_eq!(saved.stitch.seams, [seam]);
        assert!(saved.joins[0].is_low_confidence);
    }
}
