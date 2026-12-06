//! Which joins a saved Stitch can repair, and how one batch of answers changes it.
//!
//! Join geometry mirrors Swift's `JoinAlignment` (itself a copy of `Compositor.plan`'s placement
//! rule); bar answers use `StitchSession.setChromeOverride`'s clamp.

use std::fmt;

use crate::saved_stitch::{ChromeEdge, FrameId, KeyframeChrome, SavedStitch};

/// One join a person can line up: frame `from_index` over frame `from_index + 1`, with a seam
/// and no segment break between them. All values are source pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct RepairableJoin {
    pub from_index: i64,
    pub upper: FrameId,
    pub lower: FrameId,
    /// The saved offset. It may lie outside `min_dy..=max_dy`.
    pub dy: i64,
    pub dx: i64,
    pub confidence: f64,
    pub is_low_confidence: bool,
    /// Inclusive bounds: exactly the span over which the lower frame's first drawn row moves.
    pub min_dy: i64,
    pub max_dy: i64,
    /// One past the upper frame's last content row.
    pub upper_content_bottom: i64,
    /// The lower frame's first content row.
    pub lower_content_top: i64,
    /// One past the lower frame's last content row.
    pub lower_content_bottom: i64,
    /// The lower frame's full height, including any bottom chrome.
    pub lower_pixel_height: i64,
}

impl RepairableJoin {
    fn clamp(&self, dy: i64) -> i64 {
        dy.clamp(self.min_dy, self.max_dy)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinAnswer {
    /// The saved offset is right. It is kept exactly, even outside the current bounds.
    Confirm,
    /// Use this signed offset, clamped to the join's bounds.
    Adjust(i64),
}

/// The crop a person chose for one frame. Each edge is clamped against the other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BarAnswer {
    pub top: i64,
    pub bottom: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinRepair {
    pub upper: FrameId,
    pub lower: FrameId,
    pub answer: JoinAnswer,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BarRepair {
    pub frame: FrameId,
    pub answer: BarAnswer,
}

/// One pending set of answers, applied together or not at all.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RepairBatch {
    pub joins: Vec<JoinRepair>,
    pub bars: Vec<BarRepair>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RepairError {
    /// The pair is not adjacent, has no seam, spans a segment break, or names a missing frame.
    NotRepairableJoin {
        upper: FrameId,
        lower: FrameId,
    },
    DuplicateJoin {
        upper: FrameId,
        lower: FrameId,
    },
    UnknownFrame(FrameId),
    DuplicateBar(FrameId),
    /// The frame owns more than one chrome record, so no single record can take the answer.
    DuplicateChromeRecord(FrameId),
}

impl fmt::Display for RepairError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotRepairableJoin { upper, lower } => {
                write!(f, "{upper} over {lower} is not a repairable join")
            }
            Self::DuplicateJoin { upper, lower } => {
                write!(f, "join {upper} over {lower} answered more than once")
            }
            Self::UnknownFrame(id) => write!(f, "no frame {id}"),
            Self::DuplicateBar(id) => write!(f, "bars of frame {id} answered more than once"),
            Self::DuplicateChromeRecord(id) => write!(f, "frame {id} has duplicate chrome records"),
        }
    }
}

impl std::error::Error for RepairError {}

impl SavedStitch {
    /// Joins a person can line up, top to bottom.
    pub fn repairable_joins(&self) -> Vec<RepairableJoin> {
        let mut from_indices: Vec<i64> = self.seams.iter().map(|s| s.from_index).collect();
        from_indices.sort_unstable();
        from_indices.dedup();
        from_indices
            .into_iter()
            .filter_map(|i| self.repairable_join(i))
            .collect()
    }

    fn repairable_join(&self, from_index: i64) -> Option<RepairableJoin> {
        if self.has_segment_break_after(from_index) {
            return None;
        }
        let upper = self.keyframe_at(from_index)?;
        let lower = self.keyframe_at(from_index.checked_add(1)?)?;
        let seam = self.seam_from(from_index)?;

        let upper_chrome = self.resolved_chrome(upper.id);
        let lower_chrome = self.resolved_chrome(lower.id);
        let upper_content_bottom = upper.pixel_height.saturating_sub(upper_chrome.bottom);
        let lower_content_top = lower_chrome.top;
        let lower_content_bottom = lower.pixel_height.saturating_sub(lower_chrome.bottom);

        // 1, not 0: a non-advancing join stacks two frames on the same rows.
        let min_dy = upper_content_bottom
            .saturating_sub(lower_content_bottom)
            .max(1);
        let max_dy = upper_content_bottom
            .saturating_sub(lower_content_top)
            .max(min_dy);

        Some(RepairableJoin {
            from_index,
            upper: upper.id,
            lower: lower.id,
            dy: seam.provisional_dy,
            dx: seam.provisional_dx,
            confidence: seam.confidence,
            is_low_confidence: seam.is_low_confidence,
            min_dy,
            max_dy,
            upper_content_bottom,
            lower_content_top,
            lower_content_bottom,
            lower_pixel_height: lower.pixel_height,
        })
    }

    /// Returns this Stitch with the batch applied, or the first invalid target.
    ///
    /// Joins go first, so an adjustment is clamped to the bounds of the chrome in force before
    /// the batch. Each bar answer then sets top, then bottom.
    pub fn apply_repair(&self, batch: &RepairBatch) -> Result<SavedStitch, RepairError> {
        let joins = self.repairable_joins();
        let mut answered_joins = Vec::with_capacity(batch.joins.len());
        for repair in &batch.joins {
            let target = (repair.upper, repair.lower);
            if answered_joins
                .iter()
                .any(|(join, _): &(&RepairableJoin, JoinAnswer)| (join.upper, join.lower) == target)
            {
                return Err(RepairError::DuplicateJoin {
                    upper: repair.upper,
                    lower: repair.lower,
                });
            }
            let join = joins.iter().find(|j| (j.upper, j.lower) == target).ok_or(
                RepairError::NotRepairableJoin {
                    upper: repair.upper,
                    lower: repair.lower,
                },
            )?;
            answered_joins.push((join, repair.answer));
        }

        let mut answered_frames = Vec::with_capacity(batch.bars.len());
        for repair in &batch.bars {
            if answered_frames.contains(&repair.frame) {
                return Err(RepairError::DuplicateBar(repair.frame));
            }
            self.keyframe(repair.frame)
                .ok_or(RepairError::UnknownFrame(repair.frame))?;
            if self.chrome_record_count(repair.frame) > 1 {
                return Err(RepairError::DuplicateChromeRecord(repair.frame));
            }
            answered_frames.push(repair.frame);
        }

        let mut repaired = self.clone();
        for (join, answer) in answered_joins {
            let seam = repaired
                .seams
                .iter_mut()
                .find(|s| s.from_index == join.from_index)
                .ok_or(RepairError::NotRepairableJoin {
                    upper: join.upper,
                    lower: join.lower,
                })?;
            if let JoinAnswer::Adjust(dy) = answer {
                seam.provisional_dy = join.clamp(dy);
            }
            seam.is_low_confidence = false;
        }
        for repair in &batch.bars {
            repaired.set_chrome_override(Some(repair.answer.top), ChromeEdge::Top, repair.frame)?;
            repaired.set_chrome_override(
                Some(repair.answer.bottom),
                ChromeEdge::Bottom,
                repair.frame,
            )?;
        }
        Ok(repaired)
    }

    fn chrome_record_count(&self, id: FrameId) -> usize {
        self.keyframe_chrome
            .iter()
            .filter(|r| r.keyframe_id == id)
            .count()
    }

    /// Swift's `setChromeOverride`: set or clear one edge, clamped so the combined crop stays
    /// within half the frame given the other edge's editing value. Creates the frame's chrome
    /// record if it has none.
    fn set_chrome_override(
        &mut self,
        value: Option<i64>,
        edge: ChromeEdge,
        id: FrameId,
    ) -> Result<(), RepairError> {
        let pixel_height = self
            .keyframe(id)
            .ok_or(RepairError::UnknownFrame(id))?
            .pixel_height;
        match self.chrome_record_count(id) {
            0 => self.keyframe_chrome.push(KeyframeChrome::empty(id)),
            1 => {}
            _ => return Err(RepairError::DuplicateChromeRecord(id)),
        }
        let stored = value.map(|value| {
            // Swift truncates `Double(pixelHeight) * 0.5`, as integer division does.
            let limit =
                (pixel_height / 2).saturating_sub(self.chrome_value_for_editing(edge.other(), id));
            value.max(0).min(limit.max(0))
        });

        let record = self
            .keyframe_chrome
            .iter_mut()
            .find(|r| r.keyframe_id == id)
            .ok_or(RepairError::UnknownFrame(id))?;
        let mut user = record.user_override.unwrap_or_default();
        match edge {
            ChromeEdge::Top => user.top = stored,
            ChromeEdge::Bottom => user.bottom = stored,
        }
        record.user_override = user.has_any_edge().then_some(user);
        Ok(())
    }
}
