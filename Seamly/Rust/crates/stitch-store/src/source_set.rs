//! Source image sets: frames saved before they become a Stitch, or that could not.
//!
//! Swift writes the pixel files (it owns decoding and colour conversion); this module writes
//! every record. A set lives at `<container>/source-images/<UUID>/` beside its frames:
//!
//! - `record.json` — [`SourceSetRecord`], in this module's own format;
//! - `profile.icc` — the set's one colour profile, which its Stitch carries on;
//! - the frame files, raw top-down premultiplied BGRA, exactly `width × height × 4` bytes;
//! - optionally an sRGB copy of each frame (`matching_filename`), which only planning reads,
//!   for a set whose own colour space is not sRGB.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use stitch_core::{
    CaptureOrientation, ChromeInsets, ChromeMeasurement, FrameId, FrameView, FrozenPlan, Keyframe,
    KeyframeChrome, ManifestFormat, OrderStrategy, PlanError, SavedStitch, Seam, SourceSetId,
    StitchId, StitchStatus, plan_source,
};

use crate::StitchRepository;
use crate::library::ItemId;
use crate::manifest::{self, is_internet_date_time};
use crate::repository::{MANIFEST, SESSIONS, SOURCE_SETS, StitchSnapshot, StoreError};

pub(crate) const RECORD: &str = "record.json";
pub(crate) const PROFILE: &str = "profile.icc";
const FORMAT: &str = "source-set.v1";

/// Where a set's frames came from. It decides how their order is planned.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Origin {
    Photos,
    Video,
    Broadcast,
}

impl Origin {
    pub fn strategy(self) -> OrderStrategy {
        match self {
            Self::Photos => OrderStrategy::AnyChain,
            Self::Broadcast => OrderStrategy::RecoverOrInputOrder,
            Self::Video => OrderStrategy::InputOrder,
        }
    }
}

/// One frame of a set, in source order (picker, decode or capture). Its id is the keyframe id
/// it keeps in the Stitch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceFrame {
    pub id: FrameId,
    pub filename: String,
    pub width: u32,
    pub height: u32,
    /// An sRGB copy that planning reads instead, when the set is not sRGB.
    pub matching_filename: Option<String>,
}

/// Why a set could not become a Stitch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SourceFailure {
    InsufficientInput,
    InvalidInput,
    Disconnected,
    Saving,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceSetStatus {
    /// Saved and not yet stitched, or stitching was cancelled.
    Ready,
    Failed(SourceFailure),
}

/// A saved Source image set.
#[derive(Debug, Clone, PartialEq)]
pub struct SourceSetRecord {
    pub id: SourceSetId,
    /// The Stitch this set becomes. A broadcast keeps its own id here.
    pub stitch_id: StitchId,
    /// ISO-8601, as Swift writes it.
    pub created_at: String,
    pub origin: Origin,
    /// A broadcast that stopped before the extension finished it. Its Stitch keeps saying so.
    pub ended_early: bool,
    pub color_space_name: Option<String>,
    pub frames: Vec<SourceFrame>,
    pub status: SourceSetStatus,
}

/// What Swift hands over with a staged folder of frames.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewSourceSet {
    pub id: SourceSetId,
    pub stitch_id: StitchId,
    pub created_at: String,
    pub origin: Origin,
    pub ended_early: bool,
    pub color_space_name: Option<String>,
    /// The ICC profile every frame is encoded in.
    pub icc_profile: Vec<u8>,
    pub frames: Vec<SourceFrame>,
}

impl StitchRepository {
    /// Takes a folder of frame files Swift has written into the container and makes it a set:
    /// checks every frame, writes the record and profile into the folder, and moves the folder
    /// into place in one rename. Nothing is visible until that rename; a refused set leaves
    /// `staging` as it was given.
    pub fn adopt_source_set(
        &self,
        staging: PathBuf,
        set: NewSourceSet,
    ) -> Result<SourceSetRecord, StoreError> {
        let staging = self.checked_staging(&staging)?;
        validate_new(&set, &staging)?;
        self.with_lock(ItemId::SourceSet(set.id), || {
            if self.folder(set.stitch_id).join(MANIFEST).exists() {
                return Err(StoreError::AlreadyExists(ItemId::Stitch(set.stitch_id)));
            }
            let destination = self.set_folder(set.id);
            if destination.exists() {
                return Err(StoreError::AlreadyExists(ItemId::SourceSet(set.id)));
            }
            let record = SourceSetRecord {
                id: set.id,
                stitch_id: set.stitch_id,
                created_at: set.created_at.clone(),
                origin: set.origin,
                ended_early: set.ended_early,
                color_space_name: set.color_space_name.clone(),
                frames: set.frames.clone(),
                status: SourceSetStatus::Ready,
            };
            let io = |context: &str| {
                let context = format!("Source image set {}: {context}", set.id);
                move |source| StoreError::Io { context, source }
            };
            let added = AddedFiles::new(&staging);
            write_synced(&staging.join(PROFILE), &set.icc_profile)
                .map_err(io("profile could not be written"))?;
            write_synced(&staging.join(RECORD), &encode_record(&record))
                .map_err(io("record could not be written"))?;
            fs::create_dir_all(self.container.join(SOURCE_SETS))
                .map_err(io("the sets folder could not be created"))?;
            fs::rename(&staging, &destination).map_err(|source| {
                if destination.exists() {
                    StoreError::AlreadyExists(ItemId::SourceSet(set.id))
                } else {
                    io("could not be moved into place")(source)
                }
            })?;
            added.keep();
            Ok(record)
        })
    }

    /// Reads a set's record. Never writes.
    pub fn open_source_set(&self, id: SourceSetId) -> Result<SourceSetRecord, StoreError> {
        read_record(&self.set_folder(id), id)
    }

    /// Plans a set with the strategy for its origin, saves the Stitch it becomes, and removes
    /// the set.
    ///
    /// Holding the set and then its Stitch: a set whose Stitch was already saved (an
    /// interruption between saving and removing) is finished rather than planned again.
    /// Otherwise the frames are planned, a planning failure is recorded on the set and
    /// returned, and the new Stitch is staged in a hidden folder that links the set's frame
    /// files. `is_cancelled` is called immediately before that folder is renamed into place;
    /// cancellation, like any failure, leaves the set as it was. Once the rename succeeds the
    /// Stitch stands and the set goes.
    pub fn stitch_source(
        &self,
        id: SourceSetId,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<StitchSnapshot, StoreError> {
        self.with_lock(ItemId::SourceSet(id), || {
            let set_folder = self.set_folder(id);
            let record = read_record(&set_folder, id)?;
            self.with_lock(ItemId::Stitch(record.stitch_id), || {
                match self.open_stitch(record.stitch_id) {
                    Ok(snapshot) => {
                        self.remove_set_folder(id);
                        return Ok(snapshot);
                    }
                    Err(StoreError::NotFound { .. }) => {}
                    Err(error) => return Err(error),
                }
                let stitch = match self.plan(&set_folder, &record) {
                    Ok(stitch) => stitch,
                    Err(error) => {
                        let failure = planning_failure(&error);
                        return self.record_failure(&set_folder, &record, failure, error);
                    }
                };
                match self.publish(&set_folder, &stitch, &is_cancelled) {
                    Ok(snapshot) => {
                        self.remove_set_folder(id);
                        Ok(snapshot)
                    }
                    // Cancelled records nothing: the set is still ready.
                    Err(StoreError::Cancelled) => Err(StoreError::Cancelled),
                    Err(error) => {
                        self.record_failure(&set_folder, &record, SourceFailure::Saving, error)
                    }
                }
            })
        })
    }

    fn checked_staging(&self, staging: &Path) -> Result<PathBuf, StoreError> {
        let invalid = |detail: &str| StoreError::InvalidSourceSet(detail.to_owned());
        let container = fs::canonicalize(&self.container)
            .map_err(|_| invalid("the app container does not exist"))?;
        let staging =
            fs::canonicalize(staging).map_err(|_| invalid("the staging folder does not exist"))?;
        let inside = staging.starts_with(&container)
            && staging != container
            && !staging.starts_with(container.join(SESSIONS))
            && !staging.starts_with(container.join(SOURCE_SETS));
        if !inside || !staging.is_dir() {
            return Err(invalid(
                "the staging folder must be a folder of its own inside the app container",
            ));
        }
        Ok(staging)
    }

    fn plan(&self, folder: &Path, record: &SourceSetRecord) -> Result<SavedStitch, StoreError> {
        let mut pixels = Vec::with_capacity(record.frames.len());
        for frame in &record.frames {
            let name = frame.matching_filename.as_ref().unwrap_or(&frame.filename);
            let bytes = fs::read(folder.join(name)).map_err(|source| StoreError::Io {
                context: format!(
                    "Source image set {}: frame {name} could not be read",
                    record.id
                ),
                source,
            })?;
            if Some(bytes.len()) != frame_length(frame) {
                return Err(StoreError::Planning(PlanError::InvalidInputs));
            }
            pixels.push(bytes);
        }
        let views = record
            .frames
            .iter()
            .zip(&pixels)
            .map(|(frame, bytes)| {
                FrameView::new(bytes, frame.width, frame.height, frame.width as usize * 4)
                    .map_err(|_| StoreError::Planning(PlanError::InvalidInputs))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let plan = plan_source(&views, record.origin.strategy()).map_err(StoreError::Planning)?;
        stitch_from(record, &plan)
    }

    fn publish(
        &self,
        set_folder: &Path,
        stitch: &SavedStitch,
        is_cancelled: &impl Fn() -> bool,
    ) -> Result<StitchSnapshot, StoreError> {
        let id = stitch.id;
        let io = |context: &str| {
            let context = format!("Stitch {id}: {context}");
            move |source| StoreError::Io { context, source }
        };
        let bytes = manifest::encode(stitch).map_err(|error| StoreError::WriteFailed {
            id,
            source: io::Error::new(io::ErrorKind::InvalidData, error),
        })?;
        // What will be saved, as it reads back (the manifest orders chrome by frame id), built
        // before anything is written: a Stitch that cannot be drawn is never saved.
        let saved =
            manifest::decode(&bytes).map_err(|error| StoreError::Unreadable { id, error })?;
        let snapshot = StitchSnapshot::new(saved, &bytes)?;
        let sessions = self.container.join(SESSIONS);
        fs::create_dir_all(&sessions).map_err(io("the sessions folder could not be created"))?;
        let staged = HiddenFolder::create(&sessions, "stitch")
            .map_err(io("a staging folder could not be created"))?;
        // Both folders are in one container, so the immutable frame bytes are linked, not copied.
        for keyframe in &stitch.keyframes {
            fs::hard_link(
                set_folder.join(&keyframe.filename),
                staged.path.join(&keyframe.filename),
            )
            .map_err(io("a frame could not be linked"))?;
        }
        fs::hard_link(set_folder.join(PROFILE), staged.path.join(PROFILE))
            .map_err(io("the profile could not be linked"))?;
        write_synced(&staged.path.join(MANIFEST), &bytes)
            .map_err(io("the manifest could not be written"))?;
        #[cfg(feature = "fault-injection")]
        if let Some(hook) = &self.hooks.before_stitch_publish {
            hook();
        }
        if is_cancelled() {
            return Err(StoreError::Cancelled);
        }
        staged
            .publish(&self.folder(id))
            .map_err(io("could not be moved into place"))?;
        Ok(snapshot)
    }

    /// Removes a set whose Stitch is saved. Not an error when it fails: the Stitch, which is
    /// what was asked for, stands, and the leftover set is recognised by that Stitch and
    /// finished by the next `stitch_source` or `list_library`.
    fn remove_set_folder(&self, id: SourceSetId) {
        let _ = remove_folder(&self.set_folder(id), &self.container.join(SOURCE_SETS));
    }

    fn record_failure(
        &self,
        folder: &Path,
        record: &SourceSetRecord,
        failure: SourceFailure,
        error: StoreError,
    ) -> Result<StitchSnapshot, StoreError> {
        let mut failed = record.clone();
        failed.status = SourceSetStatus::Failed(failure);
        match replace_record(folder, &failed) {
            Ok(()) => Err(error),
            Err(source) => Err(StoreError::Io {
                context: format!(
                    "Source image set {}: {error}, and that could not be recorded",
                    record.id
                ),
                source,
            }),
        }
    }
}

#[cfg(feature = "debug-seed")]
impl StitchRepository {
    /// For the app's debug seed only: saves a set as its Stitch with the given seams instead of
    /// planned ones — frames in source order, a confident zero bar measurement on every frame —
    /// through the same writer, locks and atomic publication as `stitch_source`.
    pub fn debug_publish_source(
        &self,
        id: SourceSetId,
        seams: Vec<Seam>,
    ) -> Result<StitchSnapshot, StoreError> {
        self.with_lock(ItemId::SourceSet(id), || {
            let set_folder = self.set_folder(id);
            let record = read_record(&set_folder, id)?;
            self.with_lock(ItemId::Stitch(record.stitch_id), || {
                let count = record.frames.len();
                let joins: Vec<_> = seams.iter().map(|s| s.from_index).collect();
                if joins != (0..count as i64 - 1).collect::<Vec<_>>() {
                    return Err(StoreError::InvalidSourceSet(format!(
                        "{} frames need joins 0..{}, not {joins:?}",
                        count,
                        count - 1
                    )));
                }
                let plan = FrozenPlan {
                    ordered_input_indices: (0..count as u32).collect(),
                    seams: seams
                        .iter()
                        .map(|seam| {
                            let fits = |v: i64| {
                                i32::try_from(v).map_err(|_| {
                                    StoreError::InvalidSourceSet(format!("{v} does not fit"))
                                })
                            };
                            Ok(stitch_core::FrozenSeam {
                                from_index: seam.from_index as u32,
                                dx: fits(seam.provisional_dx)?,
                                dy: fits(seam.provisional_dy)?,
                                confidence: seam.confidence,
                                is_low_confidence: seam.is_low_confidence,
                            })
                        })
                        .collect::<Result<_, StoreError>>()?,
                    automatic_bars: (0..count as u32)
                        .map(|input_index| stitch_core::AutomaticBar {
                            input_index,
                            top: 0,
                            bottom: 0,
                            top_confidence: 0.9,
                            bottom_confidence: 0.9,
                        })
                        .collect(),
                    order_assumed: false,
                };
                let stitch = stitch_from(&record, &plan)?;
                let snapshot = self.publish(&set_folder, &stitch, &|| false)?;
                self.remove_set_folder(id);
                Ok(snapshot)
            })
        })
    }
}

/// The failure a set records when planning it fails. A frame that cannot be read is input the
/// planner never got.
fn planning_failure(error: &StoreError) -> SourceFailure {
    match error {
        StoreError::Planning(PlanError::InsufficientInputs) => SourceFailure::InsufficientInput,
        StoreError::Planning(PlanError::DisconnectedSet) => SourceFailure::Disconnected,
        _ => SourceFailure::InvalidInput,
    }
}

fn frame_length(frame: &SourceFrame) -> Option<usize> {
    (frame.width as usize)
        .checked_mul(frame.height as usize)?
        .checked_mul(4)
        .filter(|n| *n > 0 && *n <= isize::MAX as usize)
}

fn validate_new(set: &NewSourceSet, staging: &Path) -> Result<(), StoreError> {
    let invalid = |detail: String| Err(StoreError::InvalidSourceSet(detail));
    if set.frames.len() < 2 {
        return Err(StoreError::Planning(PlanError::InsufficientInputs));
    }
    if !is_internet_date_time(&set.created_at) {
        return invalid(format!("createdAt is not ISO-8601: {:?}", set.created_at));
    }
    if set.icc_profile.is_empty() {
        return invalid("the colour profile is empty".to_owned());
    }
    let mut names = std::collections::HashSet::new();
    let mut ids = std::collections::HashSet::new();
    for frame in &set.frames {
        if !ids.insert(frame.id) {
            return invalid(format!("frame {} appears twice", frame.id));
        }
        let Some(length) = frame_length(frame) else {
            return invalid(format!("frame {} has no pixels", frame.id));
        };
        let files = std::iter::once(&frame.filename).chain(&frame.matching_filename);
        for name in files {
            if !is_plain_frame_name(name) || !names.insert(name.clone()) {
                return invalid(format!("{name:?} is not a usable frame file name"));
            }
            let size = fs::symlink_metadata(staging.join(name))
                .ok()
                .filter(|m| m.is_file())
                .map(|m| m.len());
            if size != Some(length as u64) {
                return invalid(format!(
                    "{name} is not {} × {} BGRA pixels",
                    frame.width, frame.height
                ));
            }
        }
    }
    Ok(())
}

fn is_plain_frame_name(name: &str) -> bool {
    name.ends_with(".bgra") && !name.starts_with('.') && !name.contains('/')
}

fn stitch_from(record: &SourceSetRecord, plan: &FrozenPlan) -> Result<SavedStitch, StoreError> {
    let frames = &record.frames;
    let frame = |input: u32| {
        frames
            .get(input as usize)
            .ok_or(StoreError::Planning(PlanError::InvalidInputs))
    };
    let mut keyframes = Vec::with_capacity(frames.len());
    let mut chrome = Vec::with_capacity(frames.len());
    for (slot, &input) in plan.ordered_input_indices.iter().enumerate() {
        let source = frame(input)?;
        keyframes.push(Keyframe {
            id: source.id,
            filename: source.filename.clone(),
            pixel_width: i64::from(source.width),
            pixel_height: i64::from(source.height),
            index: slot as i64,
        });
        // A measurement with no confidence on either edge is no measurement: the frame keeps a
        // record with nothing automatic, which asks the person about its bars.
        let automatic = plan
            .automatic_bars
            .iter()
            .find(|bar| bar.input_index == input)
            .filter(|bar| bar.top_confidence != 0.0 || bar.bottom_confidence != 0.0)
            .map(|bar| ChromeMeasurement {
                insets: ChromeInsets {
                    top: i64::from(bar.top),
                    bottom: i64::from(bar.bottom),
                },
                top_confidence: bar.top_confidence,
                bottom_confidence: bar.bottom_confidence,
            });
        chrome.push(KeyframeChrome {
            keyframe_id: source.id,
            automatic,
            user_override: None,
        });
    }
    let first = frame(0)?;
    Ok(SavedStitch {
        id: record.stitch_id,
        manifest_format: ManifestFormat::KeyframeChromePreRelease,
        created_at: record.created_at.clone(),
        status: if record.ended_early {
            StitchStatus::Recording
        } else {
            StitchStatus::Complete
        },
        device_scale: 1.0,
        orientation: if first.width > first.height {
            CaptureOrientation::Landscape
        } else {
            CaptureOrientation::Portrait
        },
        color_space_name: record.color_space_name.clone(),
        keyframes,
        seams: plan
            .seams
            .iter()
            .map(|seam| Seam {
                from_index: i64::from(seam.from_index),
                provisional_dy: i64::from(seam.dy),
                provisional_dx: i64::from(seam.dx),
                confidence: seam.confidence,
                is_low_confidence: seam.is_low_confidence,
            })
            .collect(),
        keyframe_chrome: chrome,
        top_trim: 0,
        bottom_trim: 0,
        order_assumed: plan.order_assumed,
    })
}

pub(crate) fn read_record(folder: &Path, id: SourceSetId) -> Result<SourceSetRecord, StoreError> {
    let bytes = fs::read(folder.join(RECORD)).map_err(|source| match source.kind() {
        io::ErrorKind::NotFound => StoreError::SourceSetNotFound { id },
        _ => StoreError::Io {
            context: format!("Source image set {id}: record could not be read"),
            source,
        },
    })?;
    let record =
        decode_record(&bytes).map_err(|detail| StoreError::SourceSetUnreadable { id, detail })?;
    if record.id != id {
        return Err(StoreError::SourceSetUnreadable {
            id,
            detail: format!("the record names set {}", record.id),
        });
    }
    Ok(record)
}

fn replace_record(folder: &Path, record: &SourceSetRecord) -> io::Result<()> {
    let temp = folder.join(format!(".{RECORD}.{}", unique_suffix()));
    let written = write_synced(&temp, &encode_record(record))
        .and_then(|()| fs::rename(&temp, folder.join(RECORD)));
    if written.is_err() {
        // The error being returned is the one that matters; a leftover temp file is hidden.
        let _ = fs::remove_file(&temp);
    }
    written
}

/// Writes a new file and syncs it. `create_new` never follows or reuses anything at `path`.
fn write_synced(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file: File = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

pub(crate) fn unique_suffix() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    format!(
        "{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    )
}

/// Takes an item's folder out of sight in one rename, then removes it. Missing is success.
/// A failure after the rename leaves only a hidden folder, which nothing lists.
pub(crate) fn remove_folder(folder: &Path, parent: &Path) -> io::Result<()> {
    let hidden = parent.join(format!(".removing-{}", unique_suffix()));
    match fs::rename(folder, &hidden) {
        Ok(()) => fs::remove_dir_all(&hidden),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

/// The two files `adopt_source_set` adds to a caller's staging folder, taken back out if the
/// adoption fails so the folder is returned as it was given.
struct AddedFiles {
    folder: PathBuf,
    kept: bool,
}

impl AddedFiles {
    fn new(folder: &Path) -> Self {
        Self {
            folder: folder.to_owned(),
            kept: false,
        }
    }

    fn keep(mut self) {
        self.kept = true;
    }
}

impl Drop for AddedFiles {
    fn drop(&mut self) {
        if !self.kept {
            // On a path that is already failing; the error being reported is the one that
            // matters, and the caller owns the staging folder either way.
            let _ = fs::remove_file(self.folder.join(PROFILE));
            let _ = fs::remove_file(self.folder.join(RECORD));
        }
    }
}

/// A hidden folder beside the items, renamed into place whole or removed on drop.
struct HiddenFolder {
    path: PathBuf,
    published: bool,
}

impl HiddenFolder {
    fn create(parent: &Path, kind: &str) -> io::Result<Self> {
        let path = parent.join(format!(".{kind}-{}.tmp", unique_suffix()));
        fs::create_dir(&path)?;
        Ok(Self {
            path,
            published: false,
        })
    }

    fn publish(mut self, destination: &Path) -> io::Result<()> {
        fs::rename(&self.path, destination)?;
        self.published = true;
        Ok(())
    }
}

impl Drop for HiddenFolder {
    fn drop(&mut self) {
        if !self.published {
            // Cleanup on a path that is already failing or cancelled; the error being reported
            // is the one that matters, and a hidden leftover is never listed.
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}

// --- record codec ----------------------------------------------------------------------------

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct RecordDto {
    format: String,
    id: String,
    stitch_id: String,
    created_at: String,
    origin: Origin,
    ended_early: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    color_space_name: Option<String>,
    frames: Vec<FrameDto>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    failure: Option<SourceFailure>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct FrameDto {
    id: String,
    filename: String,
    width: u32,
    height: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    matching_filename: Option<String>,
}

fn encode_record(record: &SourceSetRecord) -> Vec<u8> {
    let dto = RecordDto {
        format: FORMAT.to_owned(),
        id: record.id.to_string(),
        stitch_id: record.stitch_id.to_string(),
        created_at: record.created_at.clone(),
        origin: record.origin,
        ended_early: record.ended_early,
        color_space_name: record.color_space_name.clone(),
        frames: record
            .frames
            .iter()
            .map(|f| FrameDto {
                id: f.id.to_string(),
                filename: f.filename.clone(),
                width: f.width,
                height: f.height,
                matching_filename: f.matching_filename.clone(),
            })
            .collect(),
        failure: match record.status {
            SourceSetStatus::Ready => None,
            SourceSetStatus::Failed(failure) => Some(failure),
        },
    };
    // Strings, integers, booleans and enums only: serialising this cannot fail.
    serde_json::to_vec(&dto).expect("a source set record always serialises")
}

fn decode_record(bytes: &[u8]) -> Result<SourceSetRecord, String> {
    let dto: RecordDto = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
    if dto.format != FORMAT {
        return Err(format!("unknown record format {:?}", dto.format));
    }
    if !is_internet_date_time(&dto.created_at) {
        return Err(format!("createdAt is not ISO-8601: {:?}", dto.created_at));
    }
    let frames = dto
        .frames
        .into_iter()
        .map(|f| {
            Ok(SourceFrame {
                id: f.id.parse().map_err(|e| format!("{e}"))?,
                filename: f.filename,
                width: f.width,
                height: f.height,
                matching_filename: f.matching_filename,
            })
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(SourceSetRecord {
        id: dto.id.parse().map_err(|e| format!("{e}"))?,
        stitch_id: dto.stitch_id.parse().map_err(|e| format!("{e}"))?,
        created_at: dto.created_at,
        origin: dto.origin,
        ended_early: dto.ended_early,
        color_space_name: dto.color_space_name,
        frames,
        status: dto
            .failure
            .map_or(SourceSetStatus::Ready, SourceSetStatus::Failed),
    })
}
