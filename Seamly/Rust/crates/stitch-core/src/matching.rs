use crate::FrameProfile;
use std::ops::RangeInclusive;

pub const MINIMUM_OVERLAP: usize = 8;

#[derive(Clone)]
pub struct MatchOptions<'a> {
    pub range: RangeInclusive<i32>,
    pub tile_consensus: bool,
    pub first_mask: Option<&'a [bool]>,
    pub second_mask: Option<&'a [bool]>,
}

impl MatchOptions<'_> {
    pub fn weighted(range: RangeInclusive<i32>) -> Self {
        Self {
            range,
            tile_consensus: false,
            first_mask: None,
            second_mask: None,
        }
    }

    pub fn tiles(range: RangeInclusive<i32>) -> Self {
        Self {
            tile_consensus: true,
            ..Self::weighted(range)
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Match {
    pub dy: i32,
    pub cost: f32,
    pub confidence: f64,
    pub counted_rows: usize,
    pub countable_rows: usize,
}

impl Match {
    pub(crate) fn empty(countable_rows: usize) -> Self {
        Self {
            dy: 0,
            cost: f32::MAX,
            confidence: 0.,
            counted_rows: 0,
            countable_rows,
        }
    }
}

#[derive(Clone, Copy)]
struct Observation {
    offset: i32,
    cost: f32,
}

#[derive(Default, Clone, Copy)]
struct Tile {
    diff: f32,
    sum_a: f32,
    sum_b: f32,
    squares_a: f32,
    squares_b: f32,
    count: usize,
}

impl Tile {
    fn add(&mut self, a: &[f32], b: &[f32]) {
        for (&x, &y) in a.iter().zip(b) {
            self.diff += (x - y).abs();
            self.sum_a += x;
            self.sum_b += y;
            self.squares_a += x * x;
            self.squares_b += y * y;
        }
        self.count += a.len();
    }
    fn cost(&self) -> Option<f32> {
        if self.count == 0 {
            return None;
        }
        let n = self.count as f32;
        let var_a = self.squares_a / n - (self.sum_a / n).powi(2);
        let var_b = self.squares_b / n - (self.sum_b / n).powi(2);
        (var_a.max(var_b) > 1e-7).then_some(self.diff / n)
    }
}

pub(crate) fn row_difference(a: &[f32], b: &[f32]) -> f32 {
    let sum: f32 = a.iter().zip(b).map(|(x, y)| (x - y).abs()).sum();
    sum / a.len().min(b.len()) as f32
}

/// Score the best alignment against the best alternative outside its contiguous valley.
fn peak(scored: &[Observation], require_adjacent: bool) -> Option<(usize, f64)> {
    let best = scored
        .iter()
        .enumerate()
        .min_by(|(_, a), (_, b)| a.cost.total_cmp(&b.cost))?
        .0;
    let cost = scored[best].cost;
    let worst = scored.iter().map(|o| o.cost).fold(cost, f32::max);
    let level = cost + 0.5 * (worst - cost);
    let mut lo = best;
    let mut hi = best;
    while lo > 0
        && scored[lo - 1].cost <= level
        && (!require_adjacent || scored[lo].offset - scored[lo - 1].offset == 1)
    {
        lo -= 1;
    }
    while hi + 1 < scored.len()
        && scored[hi + 1].cost <= level
        && (!require_adjacent || scored[hi + 1].offset - scored[hi].offset == 1)
    {
        hi += 1;
    }
    let runner = scored[..lo]
        .iter()
        .chain(&scored[hi + 1..])
        .map(|o| o.cost)
        .fold(f32::MAX, f32::min);
    let confidence = if runner == f32::MAX {
        0.5
    } else if runner <= 1e-9 {
        0.
    } else {
        (1. - (cost / runner) as f64).clamp(0., 1.)
    };
    Some((best, confidence))
}

pub fn match_profiles(a: &FrameProfile, b: &FrameProfile, options: MatchOptions<'_>) -> Match {
    let rows = a.row_count().min(b.row_count());
    let count_mask =
        |mask: Option<&[bool]>| mask.map_or(rows, |m| m.iter().take(rows).filter(|&&v| v).count());
    let countable_rows = count_mask(options.first_mask).min(count_mask(options.second_mask));
    let geometric_floor = MINIMUM_OVERLAP.max((rows as f64 * 0.25).round() as usize);
    let tiles_enabled = options.tile_consensus && rows >= 64;
    let width = a.signature_width.min(b.signature_width);
    let columns = width.min(4);
    let mut scores = Vec::new();
    let mut counts = Vec::new();
    let mut tile_observations: [Vec<Observation>; 16] = Default::default();
    let lower =
        (*options.range.start()).max(-((b.row_count().saturating_sub(geometric_floor)) as i32));
    let upper = (*options.range.end()).min(a.row_count().saturating_sub(geometric_floor) as i32);
    if rows < geometric_floor {
        return Match::empty(countable_rows);
    }
    for offset in lower..=upper {
        let start = (-offset).max(0) as usize;
        let end = b
            .row_count()
            .min((a.row_count() as i64 - i64::from(offset)) as usize);
        let mut weighted_sum = 0.;
        let mut weight_total = 0.;
        let mut count = 0;
        let mut tiles = [Tile::default(); 16];
        for k in start..end {
            let i = (k as i64 + i64::from(offset)) as usize;
            if options
                .first_mask
                .is_some_and(|m| !m.get(i).copied().unwrap_or(false))
                || options
                    .second_mask
                    .is_some_and(|m| !m.get(k).copied().unwrap_or(false))
            {
                continue;
            }
            let ar = a.row(i);
            let br = b.row(k);
            let weight = (a.variances[i] + b.variances[k]) * 0.5;
            weighted_sum += weight * row_difference(ar, br);
            weight_total += weight;
            count += 1;
            if tiles_enabled {
                // Invert rowTile*height/4 boundaries, including uneven final rows.
                let row_tile = ((k + 1) * 4 - 1) / b.row_count();
                for col in 0..columns {
                    let range = col * width / columns..(col + 1) * width / columns;
                    tiles[row_tile * 4 + col].add(&ar[range.clone()], &br[range]);
                }
            }
        }
        if count < MINIMUM_OVERLAP {
            continue;
        }
        if weight_total > 1e-6 {
            let overlap = count as f32 / rows as f32;
            scores.push(Observation {
                offset,
                cost: (weighted_sum / weight_total) * (1. + 0.8 * (1. - overlap)),
            });
            counts.push(count);
        }
        if tiles_enabled {
            for (tile, observations) in tiles.iter().zip(&mut tile_observations) {
                if let Some(cost) = tile.cost() {
                    observations.push(Observation { offset, cost });
                }
            }
        }
    }

    let Some((best, confidence)) = peak(&scores, false) else {
        return Match::empty(countable_rows);
    };
    let fallback = Match {
        dy: scores[best].offset,
        cost: scores[best].cost,
        confidence,
        counted_rows: counts[best],
        countable_rows,
    };
    if !tiles_enabled {
        return fallback;
    }
    let votes: Vec<_> = tile_observations
        .iter()
        .filter_map(|list| {
            let (i, weight) = peak(list, true)?;
            (weight > 0.05).then_some((list[i].offset, weight))
        })
        .collect();
    let weight_sum: f64 = votes.iter().map(|v| v.1).sum();
    if weight_sum <= 1e-9 {
        return fallback;
    }
    let mut centers: Vec<_> = votes.iter().map(|v| v.0).collect();
    centers.sort_unstable();
    centers.dedup();
    let support = |center: i32| {
        votes
            .iter()
            .filter(|(dy, _)| (dy - center).abs() <= 1)
            .map(|v| v.1)
            .sum::<f64>()
    };
    let mut winner = centers[0];
    let mut best_support = support(winner);
    for &center in &centers[1..] {
        let weight = support(center);
        if weight > best_support
            || ((weight - best_support).abs() <= 1e-9
                && (center - fallback.dy).abs() < (winner - fallback.dy).abs())
        {
            winner = center;
            best_support = weight;
        }
    }
    let weighted_offset: f64 = votes
        .iter()
        .filter(|(dy, _)| (dy - winner).abs() <= 1)
        .map(|&(dy, w)| f64::from(dy) * w)
        .sum();
    let consensus = (weighted_offset / best_support).round() as i32;
    if (consensus - fallback.dy).abs() <= 1 {
        return fallback;
    }
    let fraction = best_support / weight_sum;
    if fraction < 0.72 {
        let runner = centers
            .iter()
            .filter(|&&center| (center - winner).abs() > 2)
            .map(|&center| support(center))
            .fold(0., f64::max)
            / weight_sum;
        return if fraction >= 0.40 && runner >= 0.30 {
            Match {
                confidence: fallback.confidence.min((fraction - runner).max(0.)),
                ..fallback
            }
        } else {
            fallback
        };
    }
    if let Ok(i) = scores.binary_search_by_key(&consensus, |o| o.offset)
        && tile_observations
            .iter()
            .any(|list| list.binary_search_by_key(&consensus, |o| o.offset).is_ok())
    {
        Match {
            dy: consensus,
            confidence: fraction.min(1.),
            cost: scores[i].cost,
            counted_rows: counts[i],
            countable_rows,
        }
    } else {
        fallback
    }
}
