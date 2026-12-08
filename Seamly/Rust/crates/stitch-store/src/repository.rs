//! Opening saved Stitches and atomically saving repairs to their manifests.

use std::collections::HashMap;
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError, TryLockError, Weak};

use sha2::{Digest, Sha256};
use stitch_core::render::{self, Layout, RenderError};
use stitch_core::{
    PlanError, RepairBatch, RepairError, RepairableJoin, SavedStitch, SourceSetId, StitchId,
};

use crate::library::ItemId;
use crate::manifest::{self, ManifestError};

pub(crate) const MANIFEST: &str = "manifest.json";
pub(crate) const SESSIONS: &str = "sessions";
pub(crate) const SOURCE_SETS: &str = "source-images";
/// Our temp manifests are `.manifest.json.rust-<pid>-<n>.tmp`, so a sweep never touches the temp
/// files Swift's `Data.write(options: .atomic)` makes in the same folder.
const TEMP_PREFIX: &str = ".manifest.json.rust-";
const TEMP_SUFFIX: &str = ".tmp";

/// Which saved bytes a snapshot came from: the SHA-256 of the exact manifest bytes, as lowercase
/// hex. Opaque to callers, who only hand it back; the string form exists to cross the bridge.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct StitchRevision(String);

impl StitchRevision {
    fn of(bytes: &[u8]) -> Self {
        let digest = Sha256::digest(bytes);
        let mut hex = String::with_capacity(64);
        for byte in digest {
            hex.push_str(&format!("{byte:02x}"));
        }
        Self(hex)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn into_string(self) -> String {
        self.0
    }
}

/// A revision handed back from across the bridge. A string that is not a real revision is simply
/// never current, so a save with it fails as stale.
impl From<String> for StitchRevision {
    fn from(value: String) -> Self {
        Self(value)
    }
}

impl fmt::Display for StitchRevision {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// One saved Stitch as read from disk, with what a person can repair, where every strip of it is
/// drawn, and the revision a save must name.
#[derive(Debug, Clone, PartialEq)]
pub struct StitchSnapshot {
    pub stitch: SavedStitch,
    pub joins: Vec<RepairableJoin>,
    /// The renderer's own layout, so whatever marks a join on screen marks it where it is drawn.
    pub layout: Layout,
    pub revision: StitchRevision,
}

impl StitchSnapshot {
    /// A Stitch that cannot be laid out cannot be drawn, so it is not a Stitch this store hands out.
    pub(crate) fn new(stitch: SavedStitch, bytes: &[u8]) -> Result<Self, StoreError> {
        let layout = render::layout(&stitch).map_err(|error| StoreError::Render {
            id: stitch.id,
            error,
        })?;
        Ok(Self {
            joins: stitch.repairable_joins(),
            layout,
            revision: StitchRevision::of(bytes),
            stitch,
        })
    }
}

#[derive(Debug)]
pub enum StoreError {
    /// The container, the Stitch's folder or its manifest does not exist.
    NotFound {
        id: StitchId,
    },
    /// The manifest exists but could not be read.
    ReadFailed {
        id: StitchId,
        source: io::Error,
    },
    /// The manifest was read but is not one the current build accepts.
    Unreadable {
        id: StitchId,
        error: ManifestError,
    },
    /// The manifest changed since the snapshot the repair was made against.
    StaleRevision {
        id: StitchId,
    },
    InvalidRepair(RepairError),
    /// The repaired manifest could not be written or published; the previous one stands.
    WriteFailed {
        id: StitchId,
        source: io::Error,
    },
    /// Cancelled before publication; the previous manifest stands.
    Cancelled,
    /// The Source image set's folder or record does not exist.
    SourceSetNotFound {
        id: SourceSetId,
    },
    /// The set's record exists but is not one the current build accepts.
    SourceSetUnreadable {
        id: SourceSetId,
        detail: String,
    },
    /// What was handed to `adopt_source_set` is not a set this store will keep.
    InvalidSourceSet(String),
    /// The item is already in the store; adopting it again would make a second copy.
    AlreadyExists(ItemId),
    /// Planning refused the set. A set that was stitched records why on itself.
    Planning(PlanError),
    /// A file-system step on a Source image set or the library failed.
    Io {
        context: String,
        source: io::Error,
    },
    /// The Stitch could not be drawn or its file written; no file is left.
    Render {
        id: StitchId,
        error: RenderError,
    },
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotFound { id } => write!(f, "Stitch {id} not found"),
            Self::ReadFailed { id, source } => write!(f, "Stitch {id} could not be read: {source}"),
            Self::Unreadable { id, error } => write!(f, "Stitch {id} is unreadable: {error}"),
            Self::StaleRevision { id } => write!(f, "Stitch {id} changed since it was opened"),
            Self::InvalidRepair(error) => write!(f, "invalid repair: {error}"),
            Self::WriteFailed { id, source } => {
                write!(f, "Stitch {id} could not be saved: {source}")
            }
            Self::Cancelled => f.write_str("cancelled before the save was published"),
            Self::SourceSetNotFound { id } => write!(f, "Source image set {id} not found"),
            Self::SourceSetUnreadable { id, detail } => {
                write!(f, "Source image set {id} is unreadable: {detail}")
            }
            Self::InvalidSourceSet(detail) => write!(f, "invalid Source image set: {detail}"),
            Self::AlreadyExists(item) => write!(f, "{item} is already in the store"),
            Self::Planning(error) => write!(f, "planning failed: {error:?}"),
            Self::Io { context, source } => write!(f, "{context}: {source}"),
            Self::Render { id, error } => write!(f, "Stitch {id} could not be rendered: {error}"),
        }
    }
}

impl std::error::Error for StoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::ReadFailed { source, .. }
            | Self::WriteFailed { source, .. }
            | Self::Io { source, .. } => Some(source),
            Self::Unreadable { error, .. } => Some(error),
            Self::InvalidRepair(error) => Some(error),
            Self::Render { error, .. } => Some(error),
            _ => None,
        }
    }
}

/// A canonical container path and an item in it.
type LockKey = (PathBuf, ItemId);

/// Test seams, compiled only with the `fault-injection` feature (this crate's own tests).
#[cfg(feature = "fault-injection")]
#[derive(Clone, Default)]
#[allow(clippy::type_complexity)]
pub struct Hooks {
    /// Runs after a repair's temp manifest is written and before replacement; an error is
    /// treated as a failed write.
    pub before_replace: Option<Arc<dyn Fn() -> io::Result<()> + Send + Sync>>,
    /// Runs inside `stitch_source`, holding the set, after the new Stitch is staged and before
    /// cancellation is checked and the Stitch published.
    pub before_stitch_publish: Option<Arc<dyn Fn() + Send + Sync>>,
    /// Runs when a call finds an item held by another and is about to wait for it.
    pub on_lock_wait: Option<Arc<dyn Fn(ItemId) + Send + Sync>>,
}

/// The app-owned store: saved Stitches at `<container>/sessions/<UUID>/manifest.json` (the
/// layout Swift's `SessionStore` reads) and Source image sets at
/// `<container>/source-images/<UUID>/record.json`, each folder beside its frame files.
///
/// Every save and delete of one item is serialized process-wide, across every repository on
/// the same container, so two windows cannot interleave a reread and a replacement, and a
/// delete cannot pull frames out from under a stitch.
#[derive(Clone)]
pub struct StitchRepository {
    pub(crate) container: PathBuf,
    #[cfg(feature = "fault-injection")]
    pub(crate) hooks: Hooks,
}

impl fmt::Debug for StitchRepository {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("StitchRepository")
            .field("container", &self.container)
            .finish_non_exhaustive()
    }
}

impl StitchRepository {
    pub fn new(app_container: PathBuf) -> Self {
        Self {
            container: app_container,
            #[cfg(feature = "fault-injection")]
            hooks: Hooks::default(),
        }
    }

    /// Test seam, compiled only with the `fault-injection` feature (this crate's own tests):
    /// runs `fault` after the temp manifest is written and before replacement, and treats an
    /// error as a failed write.
    #[cfg(feature = "fault-injection")]
    pub fn with_replace_fault(
        app_container: PathBuf,
        fault: impl Fn() -> io::Result<()> + Send + Sync + 'static,
    ) -> Self {
        Self::with_hooks(
            app_container,
            Hooks {
                before_replace: Some(Arc::new(fault)),
                ..Hooks::default()
            },
        )
    }

    /// Test seam, compiled only with the `fault-injection` feature: see [`Hooks`].
    #[cfg(feature = "fault-injection")]
    pub fn with_hooks(app_container: PathBuf, hooks: Hooks) -> Self {
        Self {
            container: app_container,
            hooks,
        }
    }

    /// Reads a Stitch. Never writes.
    pub fn open_stitch(&self, id: StitchId) -> Result<StitchSnapshot, StoreError> {
        let bytes = read_manifest(&self.folder(id), id)?;
        let stitch =
            manifest::decode(&bytes).map_err(|error| StoreError::Unreadable { id, error })?;
        StitchSnapshot::new(stitch, &bytes)
    }

    /// Applies one batch to the Stitch at `expected` and publishes it by atomic replacement.
    ///
    /// Under the Stitch's lock: reread, compare revisions, decode, apply, write a temp manifest
    /// beside the real one, then call `is_cancelled` immediately before replacing. Cancellation
    /// or any failure removes the temp file and leaves the previous manifest. Once replacement
    /// succeeds the save stands and this returns it. A missing folder is never recreated.
    pub fn apply_repair(
        &self,
        id: StitchId,
        expected: &StitchRevision,
        batch: &RepairBatch,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<StitchSnapshot, StoreError> {
        self.with_lock(ItemId::Stitch(id), || {
            self.apply_repair_locked(id, expected, batch, is_cancelled)
        })
    }

    fn apply_repair_locked(
        &self,
        id: StitchId,
        expected: &StitchRevision,
        batch: &RepairBatch,
        is_cancelled: impl Fn() -> bool,
    ) -> Result<StitchSnapshot, StoreError> {
        let folder = self.folder(id);
        let bytes = read_manifest(&folder, id)?;
        if StitchRevision::of(&bytes) != *expected {
            return Err(StoreError::StaleRevision { id });
        }
        let current =
            manifest::decode(&bytes).map_err(|error| StoreError::Unreadable { id, error })?;
        let repaired = current
            .apply_repair(batch)
            .map_err(StoreError::InvalidRepair)?;
        let new_bytes = manifest::encode(&repaired).map_err(|error| StoreError::WriteFailed {
            id,
            source: io::Error::new(io::ErrorKind::InvalidData, error),
        })?;
        // Built before anything is written: a repair that cannot be drawn is never saved.
        let snapshot = StitchSnapshot::new(repaired, &new_bytes)?;

        sweep_leftover_temps(&folder);
        // The folder vanishing after the reread (a delete racing this save) is a missing Stitch,
        // not a failed write; nothing here recreates it.
        let write_failed = |source: io::Error| match source.kind() {
            io::ErrorKind::NotFound => StoreError::NotFound { id },
            _ => StoreError::WriteFailed { id, source },
        };
        let temp = TempManifest::write(&folder, &new_bytes).map_err(write_failed)?;
        #[cfg(feature = "fault-injection")]
        if let Some(fault) = &self.hooks.before_replace {
            fault().map_err(write_failed)?;
        }
        if is_cancelled() {
            return Err(StoreError::Cancelled);
        }
        temp.publish(&folder.join(MANIFEST)).map_err(write_failed)?;
        Ok(snapshot)
    }

    pub(crate) fn folder(&self, id: StitchId) -> PathBuf {
        // Swift names the folder with `UUID.uuidString`, which is uppercase, as is `Display`.
        self.container.join(SESSIONS).join(id.to_string())
    }

    pub(crate) fn set_folder(&self, id: SourceSetId) -> PathBuf {
        self.container.join(SOURCE_SETS).join(id.to_string())
    }

    /// Runs `body` holding `item`, process-wide. The mutex guards no data, so a panic in
    /// another holder leaves nothing inconsistent and a poisoned lock is simply taken.
    pub(crate) fn with_lock<T>(
        &self,
        item: ItemId,
        body: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let lock = item_lock(self.lock_key(item)?);
        let _guard = match lock.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => {
                #[cfg(feature = "fault-injection")]
                if let Some(hook) = &self.hooks.on_lock_wait {
                    hook(item);
                }
                lock.lock().unwrap_or_else(PoisonError::into_inner)
            }
        };
        body()
    }

    fn lock_key(&self, item: ItemId) -> Result<LockKey, StoreError> {
        match fs::canonicalize(&self.container) {
            Ok(container) => Ok((container, item)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Err(item.not_found()),
            Err(source) => Err(StoreError::Io {
                context: format!("the app container for {item} could not be resolved"),
                source,
            }),
        }
    }
}

fn read_manifest(folder: &Path, id: StitchId) -> Result<Vec<u8>, StoreError> {
    fs::read(folder.join(MANIFEST)).map_err(|source| match source.kind() {
        io::ErrorKind::NotFound => StoreError::NotFound { id },
        _ => StoreError::ReadFailed { id, source },
    })
}

/// One mutex per (canonical container, item), shared by every repository in the process.
fn item_lock(key: LockKey) -> Arc<Mutex<()>> {
    static LOCKS: OnceLock<Mutex<HashMap<LockKey, Weak<Mutex<()>>>>> = OnceLock::new();
    let mut locks = LOCKS
        .get_or_init(Default::default)
        .lock()
        // The map holds only weak handles; a panic mid-update cannot leave one half-written.
        .unwrap_or_else(PoisonError::into_inner);
    locks.retain(|_, lock| lock.strong_count() > 0);
    if let Some(lock) = locks.get(&key).and_then(Weak::upgrade) {
        return lock;
    }
    let lock = Arc::new(Mutex::new(()));
    locks.insert(key, Arc::downgrade(&lock));
    lock
}

/// Removes temp manifests an earlier attempt left behind (a crash between write and replace).
/// Called under the Stitch's lock, so none of them belongs to a save in progress.
fn sweep_leftover_temps(folder: &Path) {
    // Best-effort: a leftover temp file is harmless clutter and must not block a save, so a
    // folder that cannot be listed or a file that cannot be removed is ignored on purpose.
    let Ok(entries) = fs::read_dir(folder) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if name.starts_with(TEMP_PREFIX) && name.ends_with(TEMP_SUFFIX) {
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// A fully written, fsynced temp manifest beside the real one. Removed on drop unless published.
struct TempManifest {
    path: PathBuf,
    published: bool,
}

impl TempManifest {
    fn write(folder: &Path, bytes: &[u8]) -> io::Result<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let name = format!(
            "{TEMP_PREFIX}{}-{}{TEMP_SUFFIX}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let path = folder.join(name);
        // `create_new` fails rather than follow or reuse anything at that path, and never
        // creates the folder: a deleted Stitch surfaces as an error here instead.
        let mut file: File = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)?;
        let temp = Self {
            path,
            published: false,
        };
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(temp)
    }

    fn publish(mut self, manifest: &Path) -> io::Result<()> {
        fs::rename(&self.path, manifest)?;
        self.published = true;
        Ok(())
    }
}

impl Drop for TempManifest {
    fn drop(&mut self) {
        if !self.published {
            // Cleanup on a path that is already failing or cancelled; the error being reported
            // is the one that matters, and a leftover is swept by the next save.
            let _ = fs::remove_file(&self.path);
        }
    }
}
