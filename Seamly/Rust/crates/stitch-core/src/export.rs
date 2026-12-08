//! A saved Stitch as a file: a PNG or a paginated PDF, drawn from its `Layout` in bands so the
//! full composite is never in memory twice.
//!
//! No colour management happens here. The pixels are the frames' own bytes, and the file is tagged
//! with the profile they were encoded in, so a capture is never dimmed or shifted on export.

use std::fs::File;
use std::io::{self, BufWriter, Write};
use std::path::Path;

use flate2::Compression;
use flate2::write::ZlibEncoder;

use crate::render::{FrameSource, Layout, RenderError, render_rows};

/// The retired Swift `Compositor.pdfPageHeightLimit`: taller Stitches are split across pages of at most this many
/// rows (one row is one point), below the height PDF viewers reliably open.
pub const PDF_PAGE_HEIGHT_LIMIT: u32 = 14_400;

/// Rows rendered at a time while writing.
const BAND: u32 = 512;

/// Writes the Stitch as an 8-bit RGBA PNG carrying `icc` in its `iCCP` chunk, streaming rows.
pub fn write_png(
    layout: &Layout,
    frames: &impl FrameSource,
    icc: &[u8],
    to: &Path,
) -> Result<(), RenderError> {
    if icc.is_empty() {
        return Err(RenderError::MissingProfile);
    }
    let file = create(to)?;
    let mut info = png::Info::with_size(layout.width, layout.height);
    info.color_type = png::ColorType::Rgba;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = Some(icc.into());
    let encoder = png::Encoder::with_info(BufWriter::new(file), info).map_err(png_error)?;
    let mut writer = encoder.write_header().map_err(png_error)?;
    let mut stream = writer.stream_writer().map_err(png_error)?;
    for_each_band(layout, frames, 0..layout.height, |bgra| {
        let rgba: Vec<u8> = bgra
            .chunks_exact(4)
            .flat_map(|p| [p[2], p[1], p[0], p[3]])
            .collect();
        stream
            .write_all(&rgba)
            .map_err(|e| write_error("PNG rows", e))
    })?;
    stream.finish().map_err(png_error)?;
    writer.finish().map_err(png_error)
}

/// Writes the Stitch as a PDF of pages at most `page_height_limit` rows tall, each one raster in
/// the `icc` colour space, one point per pixel. Returns the page count.
pub fn write_pdf(
    layout: &Layout,
    frames: &impl FrameSource,
    icc: &[u8],
    to: &Path,
    page_height_limit: u32,
) -> Result<u32, RenderError> {
    if icc.is_empty() {
        return Err(RenderError::MissingProfile);
    }
    let limit = page_height_limit.max(1);
    let pages: Vec<std::ops::Range<u32>> = (0..layout.height.div_ceil(limit))
        .map(|i| i * limit..((i + 1) * limit).min(layout.height))
        .collect();
    let mut pdf = PdfWriter::new(create(to)?);
    let io = |e| write_error("PDF", e);

    // Objects: 1 catalog, 2 page tree, 3 profile, then four per page: the page, its content,
    // its image and the image's length (known only once the image is compressed).
    let page_object = |i: usize| 4 + 4 * i;
    pdf.header().map_err(io)?;
    pdf.object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        .map_err(io)?;
    pdf.stream(3, &format!("<< /N 3 /Length {} >>", icc.len()), icc)
        .map_err(io)?;
    for (i, rows) in pages.iter().enumerate() {
        let (page, content, image, length) = (
            page_object(i),
            page_object(i) + 1,
            page_object(i) + 2,
            page_object(i) + 3,
        );
        let (width, height) = (layout.width, rows.len());
        pdf.object(
            page,
            &format!(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {width} {height}] \
                 /Resources << /XObject << /Im0 {image} 0 R >> >> /Contents {content} 0 R >>"
            ),
        )
        .map_err(io)?;
        let draw = format!("q {width} 0 0 {height} 0 0 cm /Im0 Do Q");
        pdf.stream(
            content,
            &format!("<< /Length {} >>", draw.len()),
            draw.as_bytes(),
        )
        .map_err(io)?;

        pdf.begin_object(image).map_err(io)?;
        pdf.write(
            format!(
                "<< /Type /XObject /Subtype /Image /Width {width} /Height {height} \
                 /ColorSpace [/ICCBased 3 0 R] /BitsPerComponent 8 /Filter /FlateDecode \
                 /Length {length} 0 R >>\nstream\n"
            )
            .as_bytes(),
        )
        .map_err(io)?;
        let start = pdf.position;
        let mut deflate = ZlibEncoder::new(&mut pdf, Compression::default());
        for_each_band(layout, frames, rows.clone(), |bgra| {
            let rgb: Vec<u8> = bgra
                .chunks_exact(4)
                .flat_map(|p| [p[2], p[1], p[0]])
                .collect();
            deflate.write_all(&rgb).map_err(io)
        })?;
        deflate.finish().map_err(io)?;
        let compressed = pdf.position - start;
        pdf.write(b"\nendstream\nendobj\n").map_err(io)?;
        pdf.object(length, &compressed.to_string()).map_err(io)?;
    }
    let kids: Vec<String> = (0..pages.len())
        .map(|i| format!("{} 0 R", page_object(i)))
        .collect();
    pdf.object(
        2,
        &format!(
            "<< /Type /Pages /Kids [{}] /Count {} >>",
            kids.join(" "),
            pages.len()
        ),
    )
    .map_err(io)?;
    pdf.finish().map_err(io)?;
    Ok(pages.len() as u32)
}

/// Renders `rows` band by band and hands each band's BGRA bytes to `write`.
fn for_each_band(
    layout: &Layout,
    frames: &impl FrameSource,
    rows: std::ops::Range<u32>,
    mut write: impl FnMut(&[u8]) -> Result<(), RenderError>,
) -> Result<(), RenderError> {
    let row_bytes = layout.width as usize * 4;
    let mut band = Vec::new();
    let mut top = rows.start;
    while top < rows.end {
        let bottom = (top + BAND).min(rows.end);
        band.resize(row_bytes * (bottom - top) as usize, 0);
        render_rows(layout, frames, top..bottom, &mut band)?;
        write(&band)?;
        top = bottom;
    }
    Ok(())
}

fn create(to: &Path) -> Result<File, RenderError> {
    File::create(to).map_err(|e| write_error("the file could not be created", e))
}

fn write_error(context: &str, error: io::Error) -> RenderError {
    RenderError::Write {
        detail: format!("{context}: {error}"),
    }
}

fn png_error(error: png::EncodingError) -> RenderError {
    RenderError::Write {
        detail: format!("PNG: {error}"),
    }
}

/// Writes PDF objects in order, remembering each one's byte offset for the cross-reference table.
struct PdfWriter {
    out: BufWriter<File>,
    position: u64,
    offsets: Vec<u64>,
}

impl Write for PdfWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let written = self.out.write(bytes)?;
        self.position += written as u64;
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.out.flush()
    }
}

impl PdfWriter {
    fn new(file: File) -> Self {
        Self {
            out: BufWriter::new(file),
            position: 0,
            offsets: Vec::new(),
        }
    }

    fn header(&mut self) -> io::Result<()> {
        // The second line's high bytes mark the file as binary, as the PDF spec recommends.
        self.write_all(b"%PDF-1.7\n%\xE2\xE3\xCF\xD3\n")
    }

    fn begin_object(&mut self, number: usize) -> io::Result<()> {
        if self.offsets.len() <= number {
            self.offsets.resize(number + 1, 0);
        }
        self.offsets[number] = self.position;
        self.write_all(format!("{number} 0 obj\n").as_bytes())
    }

    fn object(&mut self, number: usize, body: &str) -> io::Result<()> {
        self.begin_object(number)?;
        self.write_all(body.as_bytes())?;
        self.write_all(b"\nendobj\n")
    }

    fn stream(&mut self, number: usize, dictionary: &str, bytes: &[u8]) -> io::Result<()> {
        self.begin_object(number)?;
        self.write_all(dictionary.as_bytes())?;
        self.write_all(b"\nstream\n")?;
        self.write_all(bytes)?;
        self.write_all(b"\nendstream\nendobj\n")
    }

    fn finish(mut self) -> io::Result<()> {
        let xref = self.position;
        let count = self.offsets.len();
        let mut table = format!("xref\n0 {count}\n0000000000 65535 f \n");
        for offset in &self.offsets[1..] {
            table.push_str(&format!("{offset:010} 00000 n \n"));
        }
        table.push_str(&format!(
            "trailer\n<< /Size {count} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n"
        ));
        self.write_all(table.as_bytes())?;
        self.out.flush()?;
        self.out
            .into_inner()
            .map_err(|e| e.into_error())?
            .sync_all()
    }
}
