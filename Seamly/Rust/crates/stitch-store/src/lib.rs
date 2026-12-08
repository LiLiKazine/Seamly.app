//! The app-owned store: every Stitch and Source image set record is written here. Swift writes
//! only pixel files into a staging folder; this crate adopts them, plans and saves Stitches,
//! saves guided repairs atomically, lists the library and deletes. The models live in
//! `stitch-core`; this crate owns the on-disk encoding and the file-system rules.
mod library;
pub mod manifest;
mod render;
mod repository;
mod source_set;

pub use library::{ItemId, Library, LibraryEntry};
pub use manifest::ManifestError;
pub use render::Preview;
#[cfg(feature = "fault-injection")]
pub use repository::Hooks;
pub use repository::{StitchRepository, StitchRevision, StitchSnapshot, StoreError};
pub use source_set::{
    NewSourceSet, Origin, SourceFailure, SourceFrame, SourceSetRecord, SourceSetStatus,
};
