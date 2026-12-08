use crate::planning::AutomaticBar;
use crate::{FrameProfile, Match, matching::row_difference, profile::is_static};

#[derive(Clone, Copy, Default)]
struct Edge {
    rows: usize,
    confidence: f64,
}

impl Edge {
    fn pixels(self, p: &FrameProfile) -> u32 {
        if self.rows == 0 {
            return 0;
        }
        ((self.rows + 1) as f64 * p.row_scale()).ceil() as u32
    }
    fn widest(self, other: Option<Self>) -> Self {
        match other {
            Some(e)
                if e.rows > self.rows
                    || (e.rows == self.rows && e.confidence > self.confidence) =>
            {
                e
            }
            _ => self,
        }
    }
}

fn baseline(profiles: &[FrameProfile], order: &[usize]) -> (Edge, Edge) {
    let rows = profiles.iter().map(FrameProfile::row_count).min().unwrap();
    let held: Vec<_> = (0..rows)
        .map(|r| {
            order
                .windows(2)
                .all(|w| is_static(&profiles[w[0]], &profiles[w[1]], r, true))
        })
        .collect();
    let mut top = held.iter().take_while(|&&v| v).count();
    let mut bottom = held[top..].iter().rev().take_while(|&&v| v).count();

    let mut longest = 0..0;
    let mut start = 0;
    while start < rows {
        if held[start] {
            start += 1;
            continue;
        }
        let end = start + held[start..].iter().take_while(|&&v| !v).count();
        if end - start > longest.len() {
            longest = start..end;
        }
        start = end;
    }
    if !longest.is_empty() {
        let static_enough = |values: &[bool]| {
            values.iter().filter(|&&v| v).count() as f64 >= 0.75 * values.len() as f64
        };
        if static_enough(&held[..longest.start]) {
            top = longest.start;
        }
        if static_enough(&held[longest.end..]) {
            bottom = rows - longest.end;
        }
    }
    if top + bottom > rows / 2 {
        return (Edge::default(), Edge::default());
    }
    (
        Edge {
            rows: top,
            confidence: 0.75,
        },
        Edge {
            rows: bottom,
            confidence: 0.75,
        },
    )
}

/// An edge residual can bridge one missing row if the next value passes.
fn threshold_run(values: &[f32], pass: impl Fn(f32) -> bool) -> Option<Edge> {
    let mut count = 0;
    let mut passing = 0;
    while count < values.len() {
        if pass(values[count]) {
            passing += 1;
        } else if count + 1 >= values.len() || !pass(values[count + 1]) {
            break;
        }
        count += 1;
    }
    if count < 8 {
        return None;
    }
    let confidence = passing as f64 / count as f64;
    (confidence >= 0.75).then_some(Edge {
        rows: count,
        confidence,
    })
}

fn direct(values: &[f32]) -> Option<Edge> {
    let high = threshold_run(values, |x| x >= 0.02 * 3.)?;
    let content = threshold_run(&values[high.rows..], |x| x <= 0.02 * 2.)?;
    Some(Edge {
        rows: high.rows,
        confidence: (high.confidence + content.confidence) / 2.,
    })
}

fn cluster(edges: &[Option<Edge>]) -> Option<Edge> {
    let mut sorted: Vec<_> = edges.iter().flatten().copied().collect();
    sorted.sort_by_key(|e| e.rows);
    let mut best = &sorted[0..0];
    for (i, edge) in sorted.iter().enumerate() {
        let count = sorted[i..].partition_point(|e| e.rows - edge.rows <= 2);
        if count > best.len() {
            best = &sorted[i..i + count];
        }
    }
    (best.len() >= 2).then(|| Edge {
        rows: best[best.len() / 2].rows,
        confidence: best.iter().map(|e| e.confidence).sum::<f64>() / best.len() as f64,
    })
}

pub(crate) fn measure_bars(
    profiles: &[FrameProfile],
    order: &[usize],
    matches: &[Match],
) -> Vec<AutomaticBar> {
    let (baseline_top, baseline_bottom) = baseline(profiles, order);
    let mut tops = vec![None; order.len()];
    let mut bottoms = vec![None; order.len()];
    for (slot, m) in matches.iter().enumerate() {
        let a = &profiles[order[slot]];
        let b = &profiles[order[slot + 1]];
        let offset = m.dy as usize;
        let overlap = (a.row_count() - offset).min(b.row_count());
        let mut residuals: Vec<_> = (0..overlap)
            .map(|i| row_difference(b.row(i), a.row(i + offset)))
            .collect();
        tops[slot + 1] = direct(&residuals);
        residuals.reverse();
        bottoms[slot] = direct(&residuals);
    }
    let top_cluster = cluster(&tops);
    let bottom_cluster = cluster(&bottoms);
    let mut bars = Vec::new();
    for (slot, &index) in order.iter().enumerate() {
        let p = &profiles[index];
        let mut top = baseline_top.widest(tops[slot]).widest(top_cluster);
        let mut bottom = baseline_bottom.widest(bottoms[slot]).widest(bottom_cluster);
        let within_limit =
            |top, bottom| u64::from(top) + u64::from(bottom) <= p.source_height as u64 / 2;
        if !within_limit(top.pixels(p), bottom.pixels(p)) {
            top = baseline_top;
            bottom = baseline_bottom;
        }
        let top_pixels = top.pixels(p);
        let bottom_pixels = bottom.pixels(p);
        // Conversion adds a sample of padding. Even the baseline can exceed the pixel limit.
        if within_limit(top_pixels, bottom_pixels)
            && (top.confidence > 0. || bottom.confidence > 0.)
        {
            bars.push(AutomaticBar {
                input_index: index as u32,
                top: top_pixels,
                bottom: bottom_pixels,
                top_confidence: top.confidence,
                bottom_confidence: bottom.confidence,
            });
        }
    }
    bars
}
