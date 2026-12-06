//! The app-owned store of saved Stitches: reads the manifests Swift publishes and saves guided
//! repairs to them atomically. The Stitch model lives in `stitch-core`; this crate owns the
//! on-disk encoding and the file-system rules.
pub mod manifest;
mod repository;

pub use manifest::ManifestError;
pub use repository::{StitchRepository, StitchRevision, StitchSnapshot, StoreError};
