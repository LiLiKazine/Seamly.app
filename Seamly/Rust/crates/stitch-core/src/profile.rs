use crate::FrameView;

pub(crate) const TARGET_ROWS: usize = 640;

#[derive(Debug, PartialEq)]
pub struct FrameProfile {
    // Store signatures consecutively to keep vertical matching cache friendly.
    samples: Vec<f32>,
    pixels_per_row: f64,
    pub signature_width: usize,
    pub source_width: usize,
    pub source_height: usize,
    pub means: Vec<f32>,
    pub variances: Vec<f32>,
}

impl FrameProfile {
    pub fn row(&self, index: usize) -> &[f32] {
        &self.samples[index * self.signature_width..(index + 1) * self.signature_width]
    }
    pub fn row_count(&self) -> usize {
        self.means.len()
    }
    pub fn row_scale(&self) -> f64 {
        self.pixels_per_row
    }
}

pub fn profile(frame: FrameView<'_>) -> FrameProfile {
    profile_at_height(frame, frame.height.min(TARGET_ROWS))
}

pub(crate) fn profile_at_height(frame: FrameView<'_>, height: usize) -> FrameProfile {
    let rows = nearest_indices(frame.height, height).map(|y| y..y + 1);
    build_profile(frame, height, frame.height as f64 / height as f64, rows)
}

/// Different source heights need the same scale and sampling phase. Averaging
/// each strip retains correspondence when a true offset falls between bins.
pub(crate) fn profile_with_row_step(frame: FrameView<'_>, step: usize) -> FrameProfile {
    let height = frame.height.div_ceil(step);
    let rows = (0..frame.height)
        .step_by(step)
        .map(|y| y..(y + step).min(frame.height));
    build_profile(frame, height, step as f64, rows)
}

fn nearest_indices(src: usize, dst: usize) -> impl Iterator<Item = usize> {
    // Quartz represents the forward transform in single precision. When the
    // transformed source ends just inside the destination, its final sample
    // extends the edge pixel (observable on 1320 -> 64 screenshot profiles).
    let scale = f64::from(dst as f32 / src as f32);
    (0..dst).map(move |k| {
        if k + 1 == dst && scale * (src as f64) < dst as f64 {
            src - 1
        } else {
            (((k as f64 + 0.5) / scale) as usize).min(src - 1)
        }
    })
}

fn build_profile(
    frame: FrameView<'_>,
    height: usize,
    pixels_per_row: f64,
    rows: impl Iterator<Item = std::ops::Range<usize>>,
) -> FrameProfile {
    let width = frame.width.min(64);
    let mut samples = Vec::with_capacity(width * height);
    let mut means = Vec::with_capacity(height);
    let mut variances = Vec::with_capacity(height);
    let columns: Vec<_> = nearest_indices(frame.width, width).collect();
    for row in rows {
        let mut sum = 0.0;
        let mut square_sum = 0.0;
        for &x in &columns {
            let mut luminance = 0.;
            for y in row.clone() {
                let bgra = frame.pixel(x, y);
                luminance +=
                    (0.299 * bgra[2] as f32 + 0.587 * bgra[1] as f32 + 0.114 * bgra[0] as f32)
                        / 255.;
            }
            luminance /= row.len() as f32;
            samples.push(luminance);
            sum += luminance;
            square_sum += luminance * luminance;
        }
        let mean = sum / width as f32;
        means.push(mean);
        variances.push((square_sum / width as f32 - mean * mean).max(0.));
    }
    FrameProfile {
        samples,
        pixels_per_row,
        signature_width: width,
        source_width: frame.width,
        source_height: frame.height,
        means,
        variances,
    }
}

pub(crate) fn is_static(a: &FrameProfile, b: &FrameProfile, i: usize, translucent: bool) -> bool {
    if (a.variances[i] - b.variances[i]).abs() > 0.02 {
        return false;
    }
    let diff = (a.means[i] - b.means[i]).abs();
    if diff <= 0.02 {
        return true;
    }
    if !translucent
        || diff > 0.20
        || a.signature_width != b.signature_width
        || a.signature_width <= 1
    {
        return false;
    }
    let difference: f32 = a
        .row(i)
        .iter()
        .zip(b.row(i))
        .map(|(x, y)| ((x - a.means[i]) - (y - b.means[i])).abs())
        .sum();
    difference / a.signature_width as f32 <= 0.15
}

pub fn static_mask(a: &FrameProfile, b: &FrameProfile) -> Option<Vec<bool>> {
    let content: Vec<_> = (0..a.row_count().min(b.row_count()))
        .map(|i| !is_static(a, b, i, false))
        .collect();
    (content.iter().filter(|&&moving| moving).count() >= 8).then_some(content)
}
