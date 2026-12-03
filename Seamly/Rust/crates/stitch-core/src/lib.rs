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
