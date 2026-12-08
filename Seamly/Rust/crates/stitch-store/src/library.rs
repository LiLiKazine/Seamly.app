//! The library: every saved Stitch and Source image set, newest first, and deleting either.

use std::cmp::Reverse;
use std::fmt;
use std::fs;
use std::io;
use std::path::Path;

use stitch_core::{SourceSetId, StitchId};

use crate::StitchRepository;
use crate::repository::{MANIFEST, SESSIONS, SOURCE_SETS, StitchSnapshot, StoreError};
use crate::source_set::{SourceSetRecord, read_record, remove_folder};

/// One item in the store.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ItemId {
    Stitch(StitchId),
    SourceSet(SourceSetId),
}

impl ItemId {
    pub(crate) fn not_found(self) -> StoreError {
        match self {
            Self::Stitch(id) => StoreError::NotFound { id },
            Self::SourceSet(id) => StoreError::SourceSetNotFound { id },
        }
    }
}

impl fmt::Display for ItemId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Stitch(id) => write!(f, "Stitch {id}"),
            Self::SourceSet(id) => write!(f, "Source image set {id}"),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum LibraryEntry {
    Stitch(StitchSnapshot),
    SourceSet(SourceSetRecord),
}

impl LibraryEntry {
    pub fn id(&self) -> ItemId {
        match self {
            Self::Stitch(snapshot) => ItemId::Stitch(snapshot.stitch.id),
            Self::SourceSet(record) => ItemId::SourceSet(record.id),
        }
    }

    pub fn created_at(&self) -> &str {
        match self {
            Self::Stitch(snapshot) => &snapshot.stitch.created_at,
            Self::SourceSet(record) => &record.created_at,
        }
    }
}

/// Everything listed, and every item that is there but could not be read — reported rather
/// than dropped, so a damaged item is never silently missing.
#[derive(Debug)]
pub struct Library {
    /// Newest first; on a tie, a Stitch before a set.
    pub entries: Vec<LibraryEntry>,
    pub unreadable: Vec<(ItemId, StoreError)>,
}

impl StitchRepository {
    /// Lists every Stitch and Source image set. Folders whose names are not ids, and hidden
    /// folders (a stitch being staged, an item being removed), are not items. A set whose Stitch
    /// is already saved — an interruption between saving the Stitch and removing the set — is
    /// finished here: removed, and not listed.
    ///
    /// Items in a pre-release shape no reader accepts (see `is_pre_release_stitch` and
    /// `is_pre_release_set`) are removed too: pre-release data is disposable, and an item nobody
    /// can open or delete would only hold its frames' space forever. Anything else that cannot be
    /// read is reported, never removed.
    pub fn list_library(&self) -> Result<Library, StoreError> {
        let mut library = Library {
            entries: Vec::new(),
            unreadable: Vec::new(),
        };
        for id in self.ids_in(SESSIONS)? {
            match self.open_stitch(id) {
                Ok(snapshot) => library.entries.push(LibraryEntry::Stitch(snapshot)),
                // A folder with no manifest is a publication not yet finished, not an item.
                Err(StoreError::NotFound { .. }) => {}
                Err(_) if is_pre_release_stitch(&self.folder(id)) => {
                    if let Err(error) = self.delete(ItemId::Stitch(id)) {
                        library.unreadable.push((ItemId::Stitch(id), error));
                    }
                }
                Err(error) => library.unreadable.push((ItemId::Stitch(id), error)),
            }
        }
        for id in self.ids_in(SOURCE_SETS)? {
            match read_record(&self.set_folder(id), id) {
                Ok(record) if self.folder(record.stitch_id).join(MANIFEST).exists() => {
                    if let Err(error) = self.delete(ItemId::SourceSet(id)) {
                        library.unreadable.push((ItemId::SourceSet(id), error));
                    }
                }
                Ok(record) => library.entries.push(LibraryEntry::SourceSet(record)),
                Err(StoreError::SourceSetNotFound { .. })
                    if is_pre_release_set(&self.set_folder(id)) =>
                {
                    if let Err(error) = self.delete(ItemId::SourceSet(id)) {
                        library.unreadable.push((ItemId::SourceSet(id), error));
                    }
                }
                // A set appears whole, record included, so a folder without one is not a set.
                Err(StoreError::SourceSetNotFound { .. }) => {}
                Err(error) => library.unreadable.push((ItemId::SourceSet(id), error)),
            }
        }
        // `createdAt` is Swift's ISO-8601, always written in UTC (`Z`), so its text sorts as
        // its time.
        library.entries.sort_by_key(|entry| {
            (
                Reverse(entry.created_at().to_owned()),
                matches!(entry, LibraryEntry::SourceSet(_)),
            )
        });
        Ok(library)
    }

    /// Deletes a Stitch or a set, after any save or stitch of it has finished. An item already
    /// gone is the outcome asked for, not a failure.
    pub fn delete(&self, item: ItemId) -> Result<(), StoreError> {
        let (folder, parent) = match item {
            ItemId::Stitch(id) => (self.folder(id), self.container.join(SESSIONS)),
            ItemId::SourceSet(id) => (self.set_folder(id), self.container.join(SOURCE_SETS)),
        };
        let removed = self.with_lock(item, || {
            remove_folder(&folder, &parent).map_err(|source| StoreError::Io {
                context: format!("{item} could not be deleted"),
                source,
            })
        });
        match removed {
            Err(error)
                if matches!(error, StoreError::NotFound { .. })
                    || matches!(error, StoreError::SourceSetNotFound { .. }) =>
            {
                // No container: nothing was ever saved, so the item is already gone.
                Ok(())
            }
            other => other,
        }
    }

    fn ids_in<T: std::str::FromStr>(&self, folder: &str) -> Result<Vec<T>, StoreError> {
        let path = self.container.join(folder);
        let entries = match fs::read_dir(&path) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(source) => return Err(list_failed(&path, source)),
        };
        let mut ids = Vec::new();
        for entry in entries {
            let entry = entry.map_err(|source| list_failed(&path, source))?;
            // Not every name in the folder is an item: hidden and foreign names are skipped.
            if let Some(id) = entry.file_name().to_str().and_then(|n| n.parse().ok()) {
                ids.push(id);
            }
        }
        Ok(ids)
    }
}

/// A manifest written before gaps left the saved Stitch: it has a top-level `segmentBreaks`.
/// A manifest that cannot be read or parsed at all is damage, not this shape.
fn is_pre_release_stitch(folder: &Path) -> bool {
    let Ok(bytes) = fs::read(folder.join(MANIFEST)) else {
        return false; // Reported by the caller as unreadable.
    };
    serde_json::from_slice::<serde_json::Value>(&bytes)
        .is_ok_and(|manifest| manifest.get("segmentBreaks").is_some())
}

/// A set folder Swift wrote before Rust kept the record: `source.json`, and no `record.json`
/// (the caller has already found none).
fn is_pre_release_set(folder: &Path) -> bool {
    folder.join("source.json").is_file()
}

fn list_failed(path: &Path, source: io::Error) -> StoreError {
    StoreError::Io {
        context: format!("{} could not be listed", path.display()),
        source,
    }
}
