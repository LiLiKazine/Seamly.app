use crate::matching::MINIMUM_OVERLAP;
use crate::profile::TARGET_ROWS;
use crate::{FrameProfile, FrameView, Match, MatchOptions, match_profiles, profile, static_mask};
use crate::{bars::measure_bars, refinement::refine_seams};

#[derive(Debug, PartialEq, Eq)]
pub enum PlanError {
    InsufficientInputs,
    InvalidInputs,
    DisconnectedSet,
}

/// How a source's frame order is decided. Every strategy ends with the same
/// rule: the chosen order must be one continuous chain, or planning fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrderStrategy {
    /// Photos. Picker order carries no meaning, so recover the order from
    /// overlap, fall back to picker order (marked assumed), and finally search
    /// every directed chain. That search only fits [`MAX_CHAIN_SEARCH`] frames,
    /// so a larger set is refused rather than planned with a weaker method.
    AnyChain,
    /// Broadcast. Recover the order from overlap, then fall back to capture
    /// order (marked assumed). Capture order is temporal, so a set neither can
    /// chain is a broken scroll and fails — at any size, never rescued by a
    /// search that only some sizes could afford.
    RecoverOrInputOrder,
    /// Video. Decode order is trusted: only adjacent frames are compared, and
    /// a break anywhere fails the plan. Never reordered, never marked assumed.
    InputOrder,
}

/// The exhaustive chain search memoizes subsets: O(n² 2ⁿ) time and at most
/// 4 MiB of memo at 20 frames, the Photos picker's limit.
pub const MAX_CHAIN_SEARCH: usize = 20;

#[derive(Debug)]
pub struct FrozenPlan {
    pub ordered_input_indices: Vec<u32>,
    pub seams: Vec<FrozenSeam>,
    pub automatic_bars: Vec<AutomaticBar>,
    pub order_assumed: bool,
}

#[derive(Debug)]
pub struct FrozenSeam {
    pub from_index: u32,
    pub dx: i32,
    pub dy: i32,
    pub confidence: f64,
    pub is_low_confidence: bool,
}

#[derive(Debug, Clone, Copy)]
pub struct AutomaticBar {
    pub input_index: u32,
    pub top: u32,
    pub bottom: u32,
    pub top_confidence: f64,
    pub bottom_confidence: f64,
}

fn downward(a: &FrameProfile, b: &FrameProfile, mask: Option<&[bool]>) -> Match {
    let bound = a.row_count().saturating_sub(MINIMUM_OVERLAP) as i32;
    let options = MatchOptions::tiles(1..=bound);
    let plain = match_profiles(a, b, options.clone());
    let masked = mask.map(|mask| {
        match_profiles(
            a,
            b,
            MatchOptions {
                first_mask: Some(mask),
                second_mask: Some(mask),
                ..options
            },
        )
    });
    let mut candidates = [(plain, None), (masked.unwrap_or(plain), mask)];
    if candidates[1].0.confidence >= plain.confidence {
        candidates.swap(0, 1);
    }
    for (matched, mask) in candidates {
        if matched.dy > 0 && has_aligned_texture(a, b, matched.dy as usize, mask) {
            return matched;
        }
    }
    // Keep the measured cost for comparison with the opposite direction.
    Match {
        dy: 0,
        confidence: 0.,
        ..candidates[0].0
    }
}

/// Directional contrast alone can favor a bright half-frame over a dark one.
/// Independently textured rows with the same mean have expected squared error
/// equal to their combined variance. Require the candidate alignment to halve
/// that error on multiple rows, leaving room for bars and animated content.
fn has_aligned_texture(
    a: &FrameProfile,
    b: &FrameProfile,
    dy: usize,
    mask: Option<&[bool]>,
) -> bool {
    let overlap = (a.row_count() - dy).min(b.row_count());
    let mut textured = 0;
    let mut supporting = 0;
    for k in 0..overlap {
        let i = k + dy;
        if mask.is_some_and(|m| {
            !m.get(i).copied().unwrap_or(false) || !m.get(k).copied().unwrap_or(false)
        }) {
            continue;
        }
        let ar = a.row(i);
        let br = b.row(k);
        let n = ar.len().min(br.len());
        let combined_variance = a.variances[i] + b.variances[k];
        if combined_variance <= 1e-6 {
            continue;
        }
        textured += 1;
        let error: f32 = ar.iter().zip(br).map(|(x, y)| (x - y) * (x - y)).sum();
        if error < 0.5 * combined_variance * n as f32 {
            supporting += 1;
        }
    }
    supporting >= MINIMUM_OVERLAP && supporting * 3 >= textured
}

fn qualifies(chosen: Match, opposite: Match) -> bool {
    // Repeated content can produce a confident partial match even when the
    // same pair has pixel-identical overlap in the opposite direction.
    if opposite.dy >= 2 && opposite.cost == 0. && chosen.cost > 0. {
        return false;
    }
    chosen.dy >= 2
        && (chosen.confidence >= 0.45
            || (opposite.cost > 0.
                && opposite.cost.is_finite()
                && chosen.cost / opposite.cost <= 0.80))
}

struct PairMatches {
    // Both directions are used in the spanning forest, weak-edge joins, and
    // final validation. Avoid repeating the expensive pixel matching on fallback.
    matrix: Vec<Vec<Match>>,
}

impl PairMatches {
    /// Every pair, both directions: what recovery and the chain search need.
    fn all(profiles: &[FrameProfile]) -> Self {
        let n = profiles.len();
        Self::measured(
            profiles,
            (0..n).flat_map(|i| (i + 1..n).map(move |j| (i, j))),
        )
    }

    /// Only neighbours in input order: all a trusted order needs, in O(n).
    fn adjacent(profiles: &[FrameProfile]) -> Self {
        Self::measured(profiles, (1..profiles.len()).map(|j| (j - 1, j)))
    }

    fn measured(profiles: &[FrameProfile], pairs: impl Iterator<Item = (usize, usize)>) -> Self {
        let n = profiles.len();
        let mut matrix = vec![vec![Match::empty(0); n]; n];
        for (i, j) in pairs {
            let mask = static_mask(&profiles[i], &profiles[j]);
            matrix[i][j] = downward(&profiles[i], &profiles[j], mask.as_deref());
            matrix[j][i] = downward(&profiles[j], &profiles[i], mask.as_deref());
        }
        Self { matrix }
    }
    fn continuous(&self, order: &[usize]) -> bool {
        order
            .windows(2)
            .all(|w| qualifies(self.matrix[w[0]][w[1]], self.matrix[w[1]][w[0]]))
    }

    /// The confidence-ordered spanning forest can place a repeated tile before
    /// the wrong neighbor. Once both normal candidates fail, search only the
    /// measured directed edges. Memoizing exhausted subsets bounds this search
    /// to O(n² 2ⁿ) and at most 4 MiB of memo storage for the picker's 20 inputs.
    fn alternative_chain(&self) -> Option<Vec<usize>> {
        let n = self.matrix.len();
        debug_assert!(
            n <= MAX_CHAIN_SEARCH,
            "AnyChain refuses larger sets up front"
        );
        let mut next = vec![Vec::new(); n];
        let mut incoming = vec![0usize; n];
        for (a, neighbors) in next.iter_mut().enumerate() {
            for (b, count) in incoming.iter_mut().enumerate() {
                if qualifies(self.matrix[a][b], self.matrix[b][a]) {
                    neighbors.push(b);
                    *count += 1;
                }
            }
            neighbors.sort_by(|&x, &y| self.matrix[a][x].cost.total_cmp(&self.matrix[a][y].cost));
        }
        if incoming.iter().filter(|&&k| k == 0).count() > 1
            || next.iter().filter(|v| v.is_empty()).count() > 1
        {
            return None;
        }
        let mut starts: Vec<_> = (0..n).collect();
        starts.sort_by_key(|&i| incoming[i]);
        let full_mask = (1usize << n) - 1;
        let mut exhausted = vec![0u32; full_mask + 1];
        for start in starts {
            let mut path = vec![start];
            if extend_chain(
                &next,
                start,
                full_mask ^ (1 << start),
                &mut exhausted,
                &mut path,
            ) {
                return Some(path);
            }
        }
        None
    }

    fn recover(&self) -> Option<Vec<usize>> {
        let n = self.matrix.len();
        let mut edges = Vec::new();
        for i in 0..n {
            for j in i + 1..n {
                let (a, b) = if self.matrix[i][j].cost <= self.matrix[j][i].cost {
                    (i, j)
                } else {
                    (j, i)
                };
                let m = self.matrix[a][b];
                if m.confidence >= 0.45 && m.dy >= 2 {
                    edges.push((a, b, m));
                }
            }
        }
        edges.sort_by(|a, b| b.2.confidence.total_cmp(&a.2.confidence));
        let mut chains = Chains::new(n);
        for (a, b, m) in edges {
            chains.join(a, b, m.dy);
        }
        loop {
            let mut components = chains.components();
            if components.len() == 1 {
                return components.pop();
            }
            // Endpoint-to-endpoint directional cost can recover weak but usable
            // joins that the initial confidence cut excluded.
            let mut best: Option<(usize, usize, f32)> = None;
            for above in &components {
                for below in &components {
                    if above[0] == below[0] {
                        continue;
                    }
                    let a = *above.last().unwrap();
                    let b = below[0];
                    let (fwd, rev) = (self.matrix[a][b], self.matrix[b][a]);
                    if qualifies(fwd, rev) {
                        let ratio = fwd.cost / rev.cost;
                        if best.is_none_or(|(_, _, r)| ratio < r) {
                            best = Some((a, b, ratio));
                        }
                    }
                }
            }
            let (a, b, _) = best?;
            chains.join(a, b, self.matrix[a][b].dy);
        }
    }
}

fn extend_chain(
    next: &[Vec<usize>],
    last: usize,
    remaining: usize,
    exhausted: &mut [u32],
    path: &mut Vec<usize>,
) -> bool {
    if remaining == 0 {
        return true;
    }
    if exhausted[remaining] & (1 << last) != 0 {
        return false;
    }
    for &neighbor in &next[last] {
        let bit = 1 << neighbor;
        if remaining & bit == 0 {
            continue;
        }
        path.push(neighbor);
        if extend_chain(next, neighbor, remaining ^ bit, exhausted, path) {
            return true;
        }
        path.pop();
    }
    exhausted[remaining] |= 1 << last;
    false
}

/// Joining components translates every member by the same amount, preserving
/// their already established relative positions.
struct Chains {
    root: Vec<usize>,
    position: Vec<i64>,
}
impl Chains {
    fn new(n: usize) -> Self {
        Self {
            root: (0..n).collect(),
            position: vec![0; n],
        }
    }
    fn join(&mut self, a: usize, b: usize, dy: i32) {
        let left = self.root[a];
        let right = self.root[b];
        if left == right {
            return;
        }
        let shift = self.position[a] + i64::from(dy) - self.position[b];
        for (root, position) in self.root.iter_mut().zip(&mut self.position) {
            if *root == right {
                *root = left;
                *position += shift;
            }
        }
    }
    fn components(&self) -> Vec<Vec<usize>> {
        let mut groups = vec![Vec::new(); self.root.len()];
        for (i, &r) in self.root.iter().enumerate() {
            groups[r].push(i);
        }
        groups.retain(|g| !g.is_empty());
        for group in &mut groups {
            group.sort_by_key(|&i| (self.position[i], i));
        }
        groups
    }
}

/// Plan one Source image set: order, frozen seams and automatic bars, refined
/// once here and never again on the draw path.
pub fn plan_source(
    frames: &[FrameView<'_>],
    strategy: OrderStrategy,
) -> Result<FrozenPlan, PlanError> {
    if frames.len() < 2 {
        return Err(PlanError::InsufficientInputs);
    }
    if u32::try_from(frames.len()).is_err()
        || frames.iter().any(|f| f.height > i32::MAX as usize)
        || (strategy == OrderStrategy::AnyChain && frames.len() > MAX_CHAIN_SEARCH)
    {
        return Err(PlanError::InvalidInputs);
    }
    let shortest = frames.iter().map(|f| f.height).min().unwrap();
    let tallest = frames.iter().map(|f| f.height).max().unwrap();
    // Aim for 32 samples even in a short crop, but never expand a tall
    // photo beyond 1,280 coarse rows to accommodate it. All pairs share
    // the same scale, so an undersampled input cannot join the set.
    let step = (shortest / 32).clamp(
        tallest.div_ceil(2 * TARGET_ROWS),
        tallest.div_ceil(TARGET_ROWS),
    );
    if shortest.div_ceil(step) < MINIMUM_OVERLAP {
        return Err(PlanError::DisconnectedSet);
    }
    let profiles: Vec<_> = if shortest == tallest {
        frames.iter().copied().map(profile).collect()
    } else {
        frames
            .iter()
            .copied()
            .map(|frame| crate::profile::profile_with_row_step(frame, step))
            .collect()
    };
    let input_order: Vec<_> = (0..frames.len()).collect();
    let (pairs, order, order_assumed) = if strategy == OrderStrategy::InputOrder {
        let pairs = PairMatches::adjacent(&profiles);
        if !pairs.continuous(&input_order) {
            return Err(PlanError::DisconnectedSet);
        }
        (pairs, input_order, false)
    } else {
        let pairs = PairMatches::all(&profiles);
        let (order, assumed) = match pairs.recover().filter(|order| pairs.continuous(order)) {
            Some(order) => (order, false),
            None if pairs.continuous(&input_order) => (input_order, true),
            None if strategy == OrderStrategy::AnyChain => (
                pairs
                    .alternative_chain()
                    .ok_or(PlanError::DisconnectedSet)?,
                false,
            ),
            None => return Err(PlanError::DisconnectedSet),
        };
        (pairs, order, assumed)
    };
    let matches: Vec<_> = order.windows(2).map(|w| pairs.matrix[w[0]][w[1]]).collect();
    let automatic_bars = measure_bars(&profiles, &order, &matches);
    let mut seams: Vec<_> = matches
        .iter()
        .enumerate()
        .map(|(slot, m)| FrozenSeam {
            from_index: slot as u32,
            dx: 0,
            dy: (f64::from(m.dy) * profiles[order[slot]].row_scale()).round() as i32,
            confidence: m.confidence,
            is_low_confidence: m.confidence < 0.4,
        })
        .collect();
    let refinement_radius = if tallest == shortest {
        16
    } else {
        16.max(step.div_ceil(2) as i32)
    };
    refine_seams(
        frames,
        &order,
        &automatic_bars,
        &mut seams,
        refinement_radius,
    );
    Ok(FrozenPlan {
        ordered_input_indices: order.into_iter().map(|i| i as u32).collect(),
        seams,
        automatic_bars,
        order_assumed,
    })
}
