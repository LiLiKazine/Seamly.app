use crate::planning::{AutomaticBar, FrozenSeam};
use crate::{
    FrameView, MatchOptions, match_profiles, matching::MINIMUM_OVERLAP, profile::profile_at_height,
};

fn content_mask(bar: Option<AutomaticBar>, height: usize) -> Option<Vec<bool>> {
    let bar = bar?;
    let (top, bottom) = (bar.top as usize, bar.bottom as usize);
    if top + bottom == 0 || top + bottom > height / 2 {
        return None;
    }
    Some(
        (0..height)
            .map(|k| k >= top && k < height - bottom)
            .collect(),
    )
}

pub(crate) fn refine_seams(
    frames: &[FrameView<'_>],
    order: &[usize],
    bars: &[AutomaticBar],
    seams: &mut [FrozenSeam],
    radius: i32,
) {
    let mut by_input = vec![None; order.len()];
    for &bar in bars {
        by_input[bar.input_index as usize] = Some(bar);
    }
    let full = |i: usize| profile_at_height(frames[i], frames[i].height);
    // Reuse the previous full-height profile; at most two are resident.
    let mut above = full(order[0]);
    for (slot, seam) in seams.iter_mut().enumerate() {
        let a = order[slot];
        let b = order[slot + 1];
        let below = full(b);
        let lo = 1.max(seam.dy.saturating_sub(radius));
        let hi = (above.row_count().saturating_sub(MINIMUM_OVERLAP) as i32)
            .min(seam.dy.saturating_add(radius));
        if lo <= hi {
            let first = content_mask(by_input[a], above.row_count());
            let second = content_mask(by_input[b], below.row_count());
            let m = match_profiles(
                &above,
                &below,
                MatchOptions {
                    first_mask: first.as_deref(),
                    second_mask: second.as_deref(),
                    ..MatchOptions::tiles(lo..=hi)
                },
            );
            if m.confidence >= 0.3 {
                seam.dy = m.dy;
            }
        }
        above = below;
    }
}
