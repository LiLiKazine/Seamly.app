//! The renderer draws a saved Stitch's geometry exactly as saved: hard cuts at the stored `dy`,
//! resolved bars cropped, the global trim applied, and nothing re-measured.

use std::borrow::Cow;
use std::cell::Cell;
use std::collections::HashMap;
use std::ops::Range;

use stitch_core::render::{Bitmap, FrameSource, Layout, PREVIEW_MAX_HEIGHT, Piece, RenderError};
use stitch_core::{
    CaptureOrientation, ChromeInsets, ChromeMeasurement, ChromeOverride, FrameId, Keyframe,
    KeyframeChrome, ManifestFormat, SavedStitch, Seam, StitchId, StitchStatus,
};

fn frame_id(n: u8) -> FrameId {
    format!("00000000-0000-4000-8000-0000000000{n:02X}")
        .parse()
        .unwrap()
}

fn keyframe(n: u8, width: i64, height: i64) -> Keyframe {
    Keyframe {
        id: frame_id(n),
        filename: format!("kf-{n:04}.bgra"),
        pixel_width: width,
        pixel_height: height,
        index: i64::from(n),
    }
}

fn seam(from_index: i64, dy: i64) -> Seam {
    Seam {
        from_index,
        provisional_dy: dy,
        provisional_dx: 0,
        confidence: 0.9,
        is_low_confidence: false,
    }
}

fn stitch(keyframes: Vec<Keyframe>, dys: &[i64]) -> SavedStitch {
    SavedStitch {
        id: "7D5E1A0C-2B44-4F3A-9C1E-0123456789AB"
            .parse::<StitchId>()
            .unwrap(),
        manifest_format: ManifestFormat::KeyframeChromePreRelease,
        created_at: "2026-12-08T08:00:00Z".to_owned(),
        status: StitchStatus::Complete,
        device_scale: 1.0,
        orientation: CaptureOrientation::Portrait,
        color_space_name: None,
        seams: dys
            .iter()
            .enumerate()
            .map(|(i, &dy)| seam(i as i64, dy))
            .collect(),
        keyframe_chrome: keyframes
            .iter()
            .map(|k| KeyframeChrome::empty(k.id))
            .collect(),
        keyframes,
        top_trim: 0,
        bottom_trim: 0,
        order_assumed: false,
    }
}

/// Frames whose every pixel names its frame and row: B = frame number, G/R = row (big-endian),
/// A = 255. A rendered row therefore says exactly which source row it came from.
struct TaggedFrames(HashMap<FrameId, Vec<u8>>);

impl TaggedFrames {
    fn new(stitch: &SavedStitch) -> Self {
        let frames = stitch
            .keyframes
            .iter()
            .map(|k| {
                let tag = k.index as u8 + 1;
                let mut bytes = Vec::with_capacity((k.pixel_width * k.pixel_height * 4) as usize);
                for row in 0..k.pixel_height {
                    for _ in 0..k.pixel_width {
                        bytes.extend_from_slice(&[tag, (row >> 8) as u8, row as u8, 255]);
                    }
                }
                (k.id, bytes)
            })
            .collect();
        Self(frames)
    }
}

impl FrameSource for TaggedFrames {
    fn rows(&self, keyframe: &Keyframe, rows: Range<u32>) -> Result<Cow<'_, [u8]>, RenderError> {
        let row = keyframe.pixel_width as usize * 4;
        Ok(Cow::Borrowed(
            &self.0[&keyframe.id][rows.start as usize * row..rows.end as usize * row],
        ))
    }
}

/// Counts every source row the renderer asks for.
struct CountingFrames {
    frames: TaggedFrames,
    requested: Cell<u64>,
}

impl FrameSource for CountingFrames {
    fn rows(&self, keyframe: &Keyframe, rows: Range<u32>) -> Result<Cow<'_, [u8]>, RenderError> {
        self.requested
            .set(self.requested.get() + u64::from(rows.end - rows.start));
        self.frames.rows(keyframe, rows)
    }
}

/// (frame tag, source row) of every output row, read from column 0.
fn rows(bitmap: &Bitmap) -> Vec<(u8, u32)> {
    bitmap
        .pixels
        .chunks(bitmap.width as usize * 4)
        .map(|row| (row[0], u32::from(row[1]) << 8 | u32::from(row[2])))
        .collect()
}

fn render_all(layout: &Layout, frames: &impl FrameSource) -> Bitmap {
    let mut pixels = vec![0; layout.width as usize * 4 * layout.height as usize];
    stitch_core::render::render_rows(layout, frames, 0..layout.height, &mut pixels).unwrap();
    Bitmap {
        width: layout.width,
        height: layout.height,
        pixels,
    }
}

fn piece(frame: u8, src_y: u32, height: u32, dest_y: u32) -> (FrameId, u32, u32, u32) {
    (frame_id(frame), src_y, height, dest_y)
}

fn pieces(layout: &Layout) -> Vec<(FrameId, u32, u32, u32)> {
    layout
        .pieces
        .iter()
        .map(|p: &Piece| (p.keyframe.id, p.src_y, p.height, p.dest_y))
        .collect()
}

#[test]
fn layout_uses_saved_dy_verbatim() {
    // The frames would match at 40; the saved 37 is a person's answer and is drawn as given.
    let saved = stitch(vec![keyframe(0, 6, 100), keyframe(1, 6, 100)], &[37]);
    let layout = stitch_core::render::layout(&saved).unwrap();

    assert_eq!(
        pieces(&layout),
        vec![piece(0, 0, 100, 0), piece(1, 63, 37, 100)]
    );
    assert_eq!((layout.width, layout.height), (6, 137));
    let drawn = rows(&render_all(&layout, &TaggedFrames::new(&saved)));
    assert_eq!(drawn[99], (1, 99));
    assert_eq!(drawn[100], (2, 63), "the cut is hard, at the saved offset");
    assert_eq!(drawn[136], (2, 99));
}

#[test]
fn bars_and_trim_crop_like_compositor() {
    let mut saved = stitch(
        vec![
            keyframe(0, 4, 200),
            keyframe(1, 4, 200),
            keyframe(2, 4, 200),
        ],
        &[120, 90],
    );
    let measured = |top, bottom| ChromeMeasurement {
        insets: ChromeInsets { top, bottom },
        top_confidence: 0.9,
        bottom_confidence: 0.9,
    };
    saved.keyframe_chrome[0].automatic = Some(measured(20, 30));
    saved.keyframe_chrome[1].automatic = Some(measured(20, 30));
    // A person's override wins over the measurement; frame 2's bottom bar is 10.
    saved.keyframe_chrome[2].automatic = Some(measured(20, 30));
    saved.keyframe_chrome[2].user_override = Some(ChromeOverride {
        top: None,
        bottom: Some(10),
    });
    saved.top_trim = 5;
    saved.bottom_trim = 4;

    let layout = stitch_core::render::layout(&saved).unwrap();

    // Untrimmed, Compositor draws: frame 0 rows [0, 170); frame 1 from 170 - 120 = 50 to 170;
    // frame 2 from 170 - 90 = 80 to 190; frame 2's bottom bar [190, 200). That is 410 rows,
    // and the trim keeps [5, 406).
    assert_eq!(
        pieces(&layout),
        vec![
            piece(0, 5, 165, 0),
            piece(1, 50, 120, 165),
            piece(2, 80, 110, 285),
            piece(2, 190, 6, 395),
        ]
    );
    assert_eq!(layout.height, 401);

    // Implausible bars (more than half the frame) draw as no bars at all.
    let mut implausible = stitch(vec![keyframe(0, 4, 200), keyframe(1, 4, 200)], &[150]);
    implausible.keyframe_chrome[0].automatic = Some(measured(60, 60));
    let layout = stitch_core::render::layout(&implausible).unwrap();
    assert_eq!(
        pieces(&layout),
        vec![piece(0, 0, 200, 0), piece(1, 50, 150, 200)]
    );

    // A trim that would leave nothing is ignored, as Compositor ignores it.
    let mut whole = stitch(vec![keyframe(0, 4, 200), keyframe(1, 4, 200)], &[150]);
    whole.top_trim = 300;
    whole.bottom_trim = 100;
    assert_eq!(stitch_core::render::layout(&whole).unwrap().height, 350);
}

#[test]
fn bands_concatenate_to_the_full_image() {
    let saved = stitch(
        vec![
            keyframe(0, 5, 300),
            keyframe(1, 5, 300),
            keyframe(2, 5, 300),
        ],
        &[170, 210],
    );
    let frames = TaggedFrames::new(&saved);
    let layout = stitch_core::render::layout(&saved).unwrap();
    let whole = render_all(&layout, &frames);

    let row_bytes = layout.width as usize * 4;
    let mut banded = Vec::new();
    for band in [0..1, 1..299, 299..300, 300..471, 471..layout.height] {
        let mut out = vec![0; row_bytes * band.len()];
        stitch_core::render::render_rows(&layout, &frames, band, &mut out).unwrap();
        banded.extend(out);
    }
    assert_eq!(banded, whole.pixels);

    let mut short = vec![0; row_bytes];
    assert!(matches!(
        stitch_core::render::render_rows(&layout, &frames, 0..2, &mut short),
        Err(RenderError::BufferSize { .. })
    ));
    assert!(matches!(
        stitch_core::render::render_rows(
            &layout,
            &frames,
            0..layout.height + 1,
            &mut vec![0; row_bytes * (layout.height as usize + 1)]
        ),
        Err(RenderError::RowsOutOfRange { .. })
    ));
}

#[test]
fn preview_never_exceeds_4096_rows() {
    assert_eq!(PREVIEW_MAX_HEIGHT, 4096);
    let tall = stitch(
        vec![
            keyframe(0, 9, 3000),
            keyframe(1, 9, 3000),
            keyframe(2, 9, 3000),
        ],
        &[2900, 2900],
    );
    let frames = TaggedFrames::new(&tall);
    let layout = stitch_core::render::layout(&tall).unwrap();
    assert_eq!(layout.height, 8800);

    let preview =
        stitch_core::render::render_preview(&layout, &frames, PREVIEW_MAX_HEIGHT).unwrap();
    assert_eq!(preview.height, 4096);
    assert_eq!(
        preview.width, 4,
        "width scales with height: 9 * 4096 / 8800"
    );
    assert_eq!(preview.pixels.len(), 4 * 4 * 4096);
    let drawn = rows(&preview);
    assert_eq!(drawn[0].0, 1);
    assert_eq!(drawn[4095].0, 3);
    assert!(preview.pixels.chunks(4).all(|p| p[3] == 255));

    // A Stitch already short enough previews at full resolution, pixel for pixel.
    let short = stitch(vec![keyframe(0, 9, 300), keyframe(1, 9, 300)], &[200]);
    let frames = TaggedFrames::new(&short);
    let layout = stitch_core::render::layout(&short).unwrap();
    let preview =
        stitch_core::render::render_preview(&layout, &frames, PREVIEW_MAX_HEIGHT).unwrap();
    assert_eq!(preview, render_all(&layout, &frames));
}

#[test]
fn every_failure_is_its_own_error() {
    let saved = stitch(vec![keyframe(0, 4, 100), keyframe(1, 4, 100)], &[]);
    assert!(matches!(
        stitch_core::render::layout(&saved),
        Err(RenderError::MissingSeam { from_index: 0 })
    ));
    let empty = stitch(vec![], &[]);
    assert!(matches!(
        stitch_core::render::layout(&empty),
        Err(RenderError::NoKeyframes)
    ));

    struct Short;
    impl FrameSource for Short {
        fn rows(&self, _: &Keyframe, _: Range<u32>) -> Result<Cow<'_, [u8]>, RenderError> {
            Ok(Cow::Owned(vec![0; 8]))
        }
    }
    let ok = stitch(vec![keyframe(0, 4, 100), keyframe(1, 4, 100)], &[50]);
    let layout = stitch_core::render::layout(&ok).unwrap();
    let mut out = vec![0; 4 * 4 * layout.height as usize];
    assert!(matches!(
        stitch_core::render::render_rows(&layout, &Short, 0..layout.height, &mut out),
        Err(RenderError::FrameSize { .. })
    ));
}

#[test]
fn a_tall_preview_reads_each_source_row_about_once() {
    // Three tall frames, drawn in 512-row bands: asking for whole frames per band would read
    // each frame once for every band it touches — about ten times the Stitch's height here.
    let saved = stitch(
        vec![
            keyframe(0, 4, 6000),
            keyframe(1, 4, 6000),
            keyframe(2, 4, 6000),
        ],
        &[5000, 5000],
    );
    let layout = stitch_core::render::layout(&saved).unwrap();
    let frames = CountingFrames {
        frames: TaggedFrames::new(&saved),
        requested: Cell::new(0),
    };

    stitch_core::render::render_preview(&layout, &frames, PREVIEW_MAX_HEIGHT).unwrap();

    let height = u64::from(layout.height);
    assert!(
        frames.requested.get() <= height + height / 8,
        "{} rows read for a {height}-row Stitch",
        frames.requested.get()
    );
}

fn temp_path(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "stitch-render-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join(name)
}

/// Stands in for an embedded profile: the writer copies the bytes and never interprets them.
const ICC: &[u8] = b"not really an ICC profile, but carried byte for byte";

#[test]
fn png_carries_the_icc_profile() {
    let saved = stitch(
        vec![
            keyframe(0, 7, 300),
            keyframe(1, 7, 300),
            keyframe(2, 7, 300),
        ],
        &[170, 210],
    );
    let frames = TaggedFrames::new(&saved);
    let layout = stitch_core::render::layout(&saved).unwrap();
    let path = temp_path("stitch.png");

    stitch_core::export::write_png(&layout, &frames, ICC, &path).unwrap();

    let decoder = png::Decoder::new(std::io::BufReader::new(std::fs::File::open(&path).unwrap()));
    let mut reader = decoder.read_info().unwrap();
    assert_eq!(reader.info().icc_profile.as_deref(), Some(ICC));
    assert_eq!(reader.info().color_type, png::ColorType::Rgba);
    assert_eq!(
        (reader.info().width, reader.info().height),
        (layout.width, layout.height)
    );
    let mut rgba = vec![0; reader.output_buffer_size().unwrap()];
    reader.next_frame(&mut rgba).unwrap();
    let bgra = render_all(&layout, &frames).pixels;
    let swizzled: Vec<u8> = bgra
        .chunks(4)
        .flat_map(|p| [p[2], p[1], p[0], p[3]])
        .collect();
    assert_eq!(rgba, swizzled, "every pixel, unconverted");

    assert!(matches!(
        stitch_core::export::write_png(&layout, &frames, &[], &path),
        Err(RenderError::MissingProfile)
    ));
}

#[test]
fn pdf_pages_split_at_14400() {
    assert_eq!(stitch_core::export::PDF_PAGE_HEIGHT_LIMIT, 14_400);
    // 1000 + 3200 + 8 * 3100 = 29 000 rows (frame 1 cannot start above its top): two full
    // pages and a 200-row third.
    let frames: Vec<Keyframe> = (0..10).map(|n| keyframe(n, 3, 3200)).collect();
    let mut saved = stitch(frames, &[3100; 9]);
    saved.keyframes[0].pixel_height = 1000;
    let source = TaggedFrames::new(&saved);
    let layout = stitch_core::render::layout(&saved).unwrap();
    assert_eq!(layout.height, 29_000);
    let path = temp_path("stitch.pdf");

    let pages = stitch_core::export::write_pdf(
        &layout,
        &source,
        ICC,
        &path,
        stitch_core::export::PDF_PAGE_HEIGHT_LIMIT,
    )
    .unwrap();

    assert_eq!(pages, 3);
    let pdf = std::fs::read(&path).unwrap();
    let text = String::from_utf8_lossy(&pdf);
    assert!(text.starts_with("%PDF-1."));
    assert!(text.trim_end().ends_with("%%EOF"));
    let boxes: Vec<&str> = text
        .match_indices("/MediaBox [0 0 3 ")
        .map(|(at, _)| text[at..].split(']').next().unwrap())
        .collect();
    assert_eq!(
        boxes,
        vec![
            "/MediaBox [0 0 3 14400",
            "/MediaBox [0 0 3 14400",
            "/MediaBox [0 0 3 200"
        ]
    );
    assert!(text.contains("/Count 3"));
    assert!(text.contains("/ICCBased"));
    assert_eq!(
        text.matches("/Subtype /Image").count(),
        3,
        "one raster per page"
    );
}
