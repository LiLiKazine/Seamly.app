//! Platform-independent photo stitching over top-down sRGB BGRA frames.
mod matching;
mod pixels;
mod profile;

pub use matching::{Match, MatchOptions, match_profiles};
pub use pixels::{FrameView, InputError};
pub use profile::{FrameProfile, profile, static_mask};

mod bars;
mod photos;
mod refinement;
pub use photos::{AutomaticBar, FrozenPhotoPlan, FrozenSeam, PhotoPlanError, plan_photos};

mod repair;
mod saved_stitch;
pub use repair::{
    BarAnswer, BarRepair, JoinAnswer, JoinRepair, RepairBatch, RepairError, RepairableJoin,
};
pub use saved_stitch::{
    CaptureOrientation, ChromeEdge, ChromeInsets, ChromeMeasurement, ChromeOverride, FrameId,
    IdParseError, Keyframe, KeyframeChrome, KeyframeChromeIssue, ManifestFormat, SavedStitch, Seam,
    SegmentBreak, SegmentBreakReason, StitchId, StitchStatus,
};
