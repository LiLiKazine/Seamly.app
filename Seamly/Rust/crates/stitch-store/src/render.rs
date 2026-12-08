//! Draws a saved Stitch from its own folder: its manifest, its frame files and its `profile.icc`.
//!
//! Exports read the manifest once and render that; they take no lock. Frames never change once
//! saved (a repair rewrites only the manifest), so the only race is a delete, which surfaces as a
//! frame that cannot be read.

use std::borrow::Cow;
use std::fs;
use std::io;
use std::path::Path;

use stitch_core::render::{self, Bitmap, FrameSource, Layout, PREVIEW_MAX_HEIGHT, RenderError};
use stitch_core::{Keyframe, StitchId, export};

use crate::repository::{StitchRepository, StoreError};
use crate::source_set::PROFILE;

/// A Stitch drawn for the screen, with the profile its pixels are encoded in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Preview {
    /// At most `PREVIEW_MAX_HEIGHT` rows, the full width scaled with it.
    pub bitmap: Bitmap,
    pub icc_profile: Vec<u8>,
}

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
    /// Draws the saved Stitch no taller than `PREVIEW_MAX_HEIGHT`, for display.
    pub fn render_preview(&self, id: StitchId) -> Result<Preview, StoreError> {
        let snapshot = self.open_stitch(id)?;
        let folder = self.folder(id);
        let icc_profile = self.profile(id, &folder)?;
        let bitmap = render::render_preview(
            &snapshot.layout,
            &FolderFrames { folder: &folder },
            PREVIEW_MAX_HEIGHT,
        )
        .map_err(|error| StoreError::Render { id, error })?;
        Ok(Preview {
            bitmap,
            icc_profile,
        })
    }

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
        let layout = self.open_stitch(id)?.layout;
        let folder = self.folder(id);
        let rendered = self.profile(id, &folder).and_then(|icc| {
            write(&layout, &FolderFrames { folder: &folder }, &icc)
                .map_err(|error| StoreError::Render { id, error })
        });
        if rendered.is_err() {
            // Best-effort: whether the write failed before creating the file or partway through,
            // the render error is the one to report, and the caller's temp folder sweeps whatever
            // a failed removal leaves.
            let _ = fs::remove_file(to);
        }
        rendered
    }

    /// The Stitch's profile. Its pixels are meaningless without one, so none is an error.
    fn profile(&self, id: StitchId, folder: &Path) -> Result<Vec<u8>, StoreError> {
        match fs::read(folder.join(PROFILE)) {
            Ok(icc) => Ok(icc),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Err(StoreError::Render {
                id,
                error: RenderError::MissingProfile,
            }),
            Err(source) => Err(StoreError::Io {
                context: format!("Stitch {id}'s colour profile could not be read"),
                source,
            }),
        }
    }
}
