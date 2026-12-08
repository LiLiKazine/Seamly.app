//! Platform-independent photo stitching over top-down sRGB BGRA frames.
mod matching;
mod pixels;
mod profile;

pub use matching::{Match, MatchOptions, match_profiles};
pub use pixels::{FrameView, InputError};
pub use profile::{FrameProfile, profile, static_mask};

mod bars;
mod planning;
mod refinement;
pub use planning::{AutomaticBar, FrozenPlan, FrozenSeam, OrderStrategy, PlanError, plan_source};

pub mod export;
pub mod render;
mod repair;
mod saved_stitch;
pub use repair::{
    BarAnswer, BarRepair, JoinAnswer, JoinRepair, RepairBatch, RepairError, RepairableJoin,
};
pub use saved_stitch::{
    CaptureOrientation, ChromeEdge, ChromeInsets, ChromeMeasurement, ChromeOverride, FrameId,
    IdParseError, Keyframe, KeyframeChrome, KeyframeChromeIssue, ManifestFormat, SavedStitch, Seam,
    SourceSetId, StitchId, StitchStatus,
};
