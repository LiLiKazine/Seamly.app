//! Draws a saved Stitch exactly as saved.
//!
//! The geometry is frozen when the Stitch is planned and changed only by a person's repair, so
//! nothing here measures or refines: each join is a hard cut at the stored `dy`, each frame's
//! resolved bars are cropped, and the global trim is applied last. This is the retired Swift
//! `Compositor`'s layout rule at `refinementDelta: 0`, which is the only way the app ever drew.
//!
//! Pixels are tightly packed, premultiplied BGRA, top row first, in the Stitch's own colour space.
//! Rendering works in bands of rows, so a Stitch taller than any one buffer can still be written.

use std::borrow::Cow;
use std::fmt;
use std::ops::Range;

use crate::{FrameId, Keyframe, SavedStitch};

/// The tallest preview the app displays. A GPU texture tops out near 16 384 px a side, and the
/// screen never needs more than this.
pub const PREVIEW_MAX_HEIGHT: u32 = 4096;

/// Where every strip of a Stitch lands. Loads no pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct Layout {
    pub width: u32,
    pub height: u32,
    /// Top to bottom; `dest_y` values are increasing and the strips tile `0..height`.
    pub pieces: Vec<Piece>,
}

/// Source rows `src_y..src_y + height` of `keyframe`, drawn at output row `dest_y`.
#[derive(Debug, Clone, PartialEq)]
pub struct Piece {
    pub keyframe: Keyframe,
    pub src_y: u32,
    pub height: u32,
    pub dest_y: u32,
}

/// A rendered image: `width * height` premultiplied BGRA pixels, top row first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bitmap {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<u8>,
}

/// Supplies a keyframe's pixels: premultiplied BGRA, `pixel_width * 4` bytes a row, top row first.
///
/// Rendering asks for only the rows a band draws, so a source backed by files reads each row
/// about once however many bands a frame spans. `rows` lies within the frame's height.
pub trait FrameSource {
    fn rows(&self, keyframe: &Keyframe, rows: Range<u32>) -> Result<Cow<'_, [u8]>, RenderError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RenderError {
    NoKeyframes,
    /// A keyframe's dimensions are not positive, or do not fit a `u32`.
    InvalidKeyframe {
        frame: FrameId,
    },
    /// A Stitch is one chain, so every consecutive pair has a seam.
    MissingSeam {
        from_index: i64,
    },
    /// The image is too large to address.
    TooLarge,
    /// A keyframe's pixels could not be read.
    FrameUnreadable {
        frame: FrameId,
        detail: String,
    },
    /// A keyframe's pixels are not `width * height * 4` bytes.
    FrameSize {
        frame: FrameId,
        expected: usize,
        actual: usize,
    },
    /// The output buffer does not hold exactly the rows asked for.
    BufferSize {
        expected: usize,
        actual: usize,
    },
    /// The rows asked for run past the image.
    RowsOutOfRange {
        rows: Range<u32>,
        height: u32,
    },
    /// An exported file needs the profile its pixels are encoded in, and none was given.
    MissingProfile,
    /// Writing an exported file failed.
    Write {
        detail: String,
    },
}

impl fmt::Display for RenderError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoKeyframes => write!(f, "the Stitch has no keyframes"),
            Self::InvalidKeyframe { frame } => write!(f, "frame {frame} has invalid dimensions"),
            Self::MissingSeam { from_index } => write!(f, "no seam after frame {from_index}"),
            Self::TooLarge => write!(f, "the image is too large to render"),
            Self::FrameUnreadable { frame, detail } => {
                write!(f, "frame {frame} could not be read: {detail}")
            }
            Self::FrameSize {
                frame,
                expected,
                actual,
            } => write!(f, "frame {frame} is {actual} bytes, not {expected}"),
            Self::BufferSize { expected, actual } => {
                write!(f, "the output buffer is {actual} bytes, not {expected}")
            }
            Self::RowsOutOfRange { rows, height } => {
                write!(f, "rows {rows:?} run past the image's {height} rows")
            }
            Self::MissingProfile => write!(f, "no colour profile to tag the file with"),
            Self::Write { detail } => write!(f, "the file could not be written: {detail}"),
        }
    }
}

impl std::error::Error for RenderError {}

/// Lays `stitch` out with hard cuts at its saved offsets, resolved bars and the global trim.
pub fn layout(stitch: &SavedStitch) -> Result<Layout, RenderError> {
    let mut frames: Vec<&Keyframe> = stitch.keyframes.iter().collect();
    frames.sort_by_key(|k| k.index);
    let first = *frames.first().ok_or(RenderError::NoKeyframes)?;
    for frame in &frames {
        dimensions(frame)?;
    }
    let width = dimensions(first)?.0;

    // Untrimmed strips, in i64 so a malformed offset cannot wrap.
    let mut strips: Vec<(&Keyframe, i64, i64)> = Vec::new();
    fn push<'a>(
        strips: &mut Vec<(&'a Keyframe, i64, i64)>,
        frame: &'a Keyframe,
        src_y: i64,
        height: i64,
    ) {
        if height > 0 {
            strips.push((frame, src_y, height));
        }
    }
    if frames.len() == 1 {
        push(&mut strips, first, 0, first.pixel_height);
    } else {
        let content_bottom = |k: &Keyframe| k.pixel_height - stitch.resolved_chrome(k.id).bottom;
        push(&mut strips, first, 0, content_bottom(first));
        for pair in frames.windows(2) {
            let (previous, current) = (pair[0], pair[1]);
            let dy = stitch
                .seam_from(previous.index)
                .ok_or(RenderError::MissingSeam {
                    from_index: previous.index,
                })?
                .provisional_dy;
            let top = stitch.resolved_chrome(current.id).top;
            let bottom = content_bottom(current);
            let start = content_bottom(previous)
                .saturating_sub(dy)
                .clamp(top, bottom.max(top));
            push(&mut strips, current, start, bottom - start);
        }
        let last = frames[frames.len() - 1];
        let bar = stitch.resolved_chrome(last.id).bottom;
        push(&mut strips, last, last.pixel_height - bar, bar);
    }

    let total: i64 = strips.iter().map(|s| s.2).sum();
    // The trim is ignored when it would leave nothing, as the retired `Compositor.applyTrim` did.
    let (top_trim, bottom_trim) = (stitch.top_trim.max(0), stitch.bottom_trim.max(0));
    let window = if total - top_trim - bottom_trim > 0 {
        top_trim..total - bottom_trim
    } else {
        0..total
    };

    let mut pieces = Vec::with_capacity(strips.len());
    let mut dest = 0i64;
    for (keyframe, src_y, height) in strips {
        let (lo, hi) = (dest.max(window.start), (dest + height).min(window.end));
        if hi > lo {
            pieces.push(Piece {
                keyframe: keyframe.clone(),
                src_y: fits(src_y + (lo - dest))?,
                height: fits(hi - lo)?,
                dest_y: fits(lo - window.start)?,
            });
        }
        dest += height;
    }
    Ok(Layout {
        width,
        height: fits(window.end - window.start)?,
        pieces,
    })
}

/// Writes output rows `rows` into `out`, which holds exactly those rows.
pub fn render_rows(
    layout: &Layout,
    frames: &impl FrameSource,
    rows: Range<u32>,
    out: &mut [u8],
) -> Result<(), RenderError> {
    if rows.start > rows.end || rows.end > layout.height {
        return Err(RenderError::RowsOutOfRange {
            rows,
            height: layout.height,
        });
    }
    let out_row = row_bytes(layout.width)?;
    let expected = out_row
        .checked_mul(rows.len())
        .ok_or(RenderError::TooLarge)?;
    if out.len() != expected {
        return Err(RenderError::BufferSize {
            expected,
            actual: out.len(),
        });
    }
    out.fill(0);
    for piece in &layout.pieces {
        let (lo, hi) = (
            piece.dest_y.max(rows.start),
            (piece.dest_y + piece.height).min(rows.end),
        );
        if hi <= lo {
            continue;
        }
        let (frame_width, _) = dimensions(&piece.keyframe)?;
        let first = piece.src_y + (lo - piece.dest_y);
        let pixels = frames.rows(&piece.keyframe, first..first + (hi - lo))?;
        let frame_row = row_bytes(frame_width)?;
        let expected = frame_row
            .checked_mul((hi - lo) as usize)
            .ok_or(RenderError::TooLarge)?;
        if pixels.len() != expected {
            return Err(RenderError::FrameSize {
                frame: piece.keyframe.id,
                expected,
                actual: pixels.len(),
            });
        }
        // A narrower frame leaves its right edge clear; a wider one is cut at the Stitch's width.
        let copy = frame_row.min(out_row);
        for y in lo..hi {
            let source = (y - lo) as usize * frame_row;
            let dest = (y - rows.start) as usize * out_row;
            out[dest..dest + copy].copy_from_slice(&pixels[source..source + copy]);
        }
    }
    Ok(())
}

/// The whole Stitch, scaled down to at most `max_height` rows with its aspect kept; a Stitch
/// already short enough is drawn at full resolution. Each preview pixel is the mean of the
/// source pixels it covers. Rendered in bands, so the full image never exists at once.
pub fn render_preview(
    layout: &Layout,
    frames: &impl FrameSource,
    max_height: u32,
) -> Result<Bitmap, RenderError> {
    let (source_width, source_height) = (layout.width, layout.height);
    if source_height <= max_height {
        let mut pixels = vec![
            0;
            row_bytes(source_width)?
                .checked_mul(source_height as usize)
                .ok_or(RenderError::TooLarge)?
        ];
        render_rows(layout, frames, 0..source_height, &mut pixels)?;
        return Ok(Bitmap {
            width: source_width,
            height: source_height,
            pixels,
        });
    }

    let height = max_height.max(1);
    let width =
        ((u64::from(source_width) * u64::from(height)) / u64::from(source_height)).max(1) as u32;
    let span = |i: u32, out: u32, source: u32| {
        let lo = (u64::from(i) * u64::from(source) / u64::from(out)) as u32;
        let hi = (u64::from(i + 1) * u64::from(source) / u64::from(out)) as u32;
        lo..hi.max(lo + 1).min(source)
    };
    let columns: Vec<Range<u32>> = (0..width).map(|x| span(x, width, source_width)).collect();

    let source_row = row_bytes(source_width)?;
    let mut pixels = vec![0u8; row_bytes(width)? * height as usize];
    // Rows of the source currently rendered, reused while the preview walks down it.
    const BAND: u32 = 512;
    let mut band: Vec<u8> = Vec::new();
    let mut band_rows = 0..0;
    let mut sums = vec![0u64; width as usize * 4];
    for y in 0..height {
        let needed = span(y, height, source_height);
        if needed.start < band_rows.start || needed.end > band_rows.end {
            band_rows =
                needed.start..(needed.start + BAND.max(needed.len() as u32)).min(source_height);
            band.resize(source_row * band_rows.len(), 0);
            render_rows(layout, frames, band_rows.clone(), &mut band)?;
        }
        sums.fill(0);
        for row in needed.clone() {
            let offset = (row - band_rows.start) as usize * source_row;
            let line = &band[offset..offset + source_row];
            for (x, columns) in columns.iter().enumerate() {
                for column in columns.clone() {
                    let pixel = &line[column as usize * 4..column as usize * 4 + 4];
                    for channel in 0..4 {
                        sums[x * 4 + channel] += u64::from(pixel[channel]);
                    }
                }
            }
        }
        let out =
            &mut pixels[y as usize * width as usize * 4..(y as usize + 1) * width as usize * 4];
        for (x, columns) in columns.iter().enumerate() {
            let count = needed.len() as u64 * columns.len() as u64;
            for channel in 0..4 {
                // Rounded to nearest.
                out[x * 4 + channel] = ((sums[x * 4 + channel] + count / 2) / count) as u8;
            }
        }
    }
    Ok(Bitmap {
        width,
        height,
        pixels,
    })
}

fn dimensions(keyframe: &Keyframe) -> Result<(u32, u32), RenderError> {
    let invalid = RenderError::InvalidKeyframe { frame: keyframe.id };
    let width = u32::try_from(keyframe.pixel_width).map_err(|_| invalid.clone())?;
    let height = u32::try_from(keyframe.pixel_height).map_err(|_| invalid.clone())?;
    if width == 0 || height == 0 {
        return Err(invalid);
    }
    Ok((width, height))
}

fn fits(value: i64) -> Result<u32, RenderError> {
    u32::try_from(value).map_err(|_| RenderError::TooLarge)
}

fn row_bytes(width: u32) -> Result<usize, RenderError> {
    (width as usize).checked_mul(4).ok_or(RenderError::TooLarge)
}
