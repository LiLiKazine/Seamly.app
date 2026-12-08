//! Draws a saved Stitch from its own folder: its manifest, its frame files and its `profile.icc`.
//!
//! Exports read the manifest once and render that; they take no lock. Frames never change once
//! saved (a repair rewrites only the manifest), so the only race is a delete, which surfaces as a
//! frame that cannot be read.

use std::borrow::Cow;
use std::fs;
use std::io;
use std::path::Path;

use stitch_core::render::{self, FrameSource, Layout, RenderError};
use stitch_core::{Keyframe, StitchId, export};

use crate::repository::{StitchRepository, StoreError};
use crate::source_set::PROFILE;

/// A Stitch's frame files, read whole on each request.
struct FolderFrames<'a> {
    folder: &'a Path,
}

impl FrameSource for FolderFrames<'_> {
    fn frame(&self, keyframe: &Keyframe) -> Result<Cow<'_, [u8]>, RenderError> {
        fs::read(self.folder.join(&keyframe.filename))
            .map(Cow::Owned)
            .map_err(|e| RenderError::FrameUnreadable {
                frame: keyframe.id,
                detail: e.to_string(),
            })
    }
}

impl StitchRepository {
    /// Writes the Stitch to `to` as a PNG tagged with its profile. A failure leaves no file.
    pub fn export_png(&self, id: StitchId, to: &Path) -> Result<(), StoreError> {
        self.export(id, to, |layout, frames, icc| {
            export::write_png(layout, frames, icc, to)
        })
    }

    /// Writes the Stitch to `to` as a PDF of pages at most `export::PDF_PAGE_HEIGHT_LIMIT` tall
    /// and returns the page count. A failure leaves no file.
    pub fn export_pdf(&self, id: StitchId, to: &Path) -> Result<u32, StoreError> {
        self.export(id, to, |layout, frames, icc| {
            export::write_pdf(layout, frames, icc, to, export::PDF_PAGE_HEIGHT_LIMIT)
        })
    }

    fn export<T>(
        &self,
        id: StitchId,
        to: &Path,
        write: impl FnOnce(&Layout, &FolderFrames<'_>, &[u8]) -> Result<T, RenderError>,
    ) -> Result<T, StoreError> {
        let stitch = self.open_stitch(id)?.stitch;
        let folder = self.folder(id);
        let icc = read_profile(&folder).map_err(|source| StoreError::Io {
            context: format!("Stitch {id}'s colour profile could not be read"),
            source,
        })?;
        let rendered = icc.ok_or(RenderError::MissingProfile).and_then(|icc| {
            let layout = render::layout(&stitch)?;
            write(&layout, &FolderFrames { folder: &folder }, &icc)
        });
        rendered.map_err(|error| {
            // Best-effort: whether the write failed before creating the file or partway through,
            // the render error is the one to report, and the caller's temp folder sweeps whatever
            // a failed removal leaves.
            let _ = fs::remove_file(to);
            StoreError::Render { id, error }
        })
    }
}

/// The profile, or `None` when the Stitch has none.
fn read_profile(folder: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(folder.join(PROFILE)) {
        Ok(icc) => Ok(Some(icc)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}
