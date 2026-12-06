//! The saved Stitch: every field of Swift's `StitchSession` manifest, with no storage
//! dependencies. Encoding belongs to the store; this module owns meaning.
//!
//! Integers are `i64` to hold anything Swift's `Int` decodes, so a manifest round-trips
//! unchanged even where a value is implausible. Plausibility is judged where it is used.

use std::fmt;
use std::str::FromStr;

/// A UUID string was not in Swift's hyphenated 8-4-4-4-12 hexadecimal form.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IdParseError(pub String);

impl fmt::Display for IdParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "not a hyphenated UUID: {:?}", self.0)
    }
}

impl std::error::Error for IdParseError {}

fn parse_uuid(s: &str) -> Result<[u8; 16], IdParseError> {
    let error = || IdParseError(s.to_owned());
    let groups: Vec<&str> = s.split('-').collect();
    let lengths: Vec<usize> = groups.iter().map(|g| g.len()).collect();
    if lengths != [8, 4, 4, 4, 12] {
        return Err(error());
    }
    let hex = groups.concat();
    // `from_str_radix` alone would accept a leading `+`.
    if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(error());
    }
    let mut bytes = [0u8; 16];
    for (i, byte) in bytes.iter_mut().enumerate() {
        let pair = hex.get(2 * i..2 * i + 2).ok_or_else(error)?;
        *byte = u8::from_str_radix(pair, 16).map_err(|_| error())?;
    }
    Ok(bytes)
}

fn format_uuid(bytes: &[u8; 16], f: &mut fmt::Formatter<'_>) -> fmt::Result {
    for (i, byte) in bytes.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            f.write_str("-")?;
        }
        write!(f, "{byte:02X}")?;
    }
    Ok(())
}

macro_rules! uuid_id {
    ($(#[$doc:meta])* $name:ident) => {
        $(#[$doc])*
        ///
        /// Parses Swift's `UUID.uuidString` (either case) and displays it in Swift's uppercase
        /// form. Ordering matches ordering by that uppercase string.
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub struct $name([u8; 16]);

        impl $name {
            pub const fn from_bytes(bytes: [u8; 16]) -> Self {
                Self(bytes)
            }

            pub const fn as_bytes(&self) -> &[u8; 16] {
                &self.0
            }
        }

        impl FromStr for $name {
            type Err = IdParseError;

            fn from_str(s: &str) -> Result<Self, Self::Err> {
                parse_uuid(s).map(Self)
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                format_uuid(&self.0, f)
            }
        }
    };
}

uuid_id!(
    /// A saved Stitch's identity: Swift's `StitchSession.id`, which also names its folder.
    StitchId
);
uuid_id!(
    /// A saved frame's identity: Swift's `Keyframe.id`, which owns its chrome record.
    FrameId
);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManifestFormat {
    /// `stitch-session.keyframe-chrome.v1`
    KeyframeChromePreRelease,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StitchStatus {
    Recording,
    Complete,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureOrientation {
    Portrait,
    Landscape,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SegmentBreakReason {
    LostLock,
    Rotation,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Keyframe {
    pub id: FrameId,
    /// File name within the Stitch's folder.
    pub filename: String,
    pub pixel_width: i64,
    pub pixel_height: i64,
    /// Order within the capture, from 0.
    pub index: i64,
}

/// The join between keyframe `from_index` and `from_index + 1`, in source pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct Seam {
    pub from_index: i64,
    pub provisional_dy: i64,
    pub provisional_dx: i64,
    pub confidence: f64,
    pub is_low_confidence: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SegmentBreak {
    pub after_keyframe_index: i64,
    pub reason: SegmentBreakReason,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ChromeInsets {
    pub top: i64,
    pub bottom: i64,
}

impl ChromeInsets {
    pub const ZERO: Self = Self { top: 0, bottom: 0 };

    /// Swift's `ChromeInsets.isPlausible`: non-negative edges whose sum is at most half the frame.
    /// Exact in integers: `top + bottom <= h * 0.5` is `2 * (top + bottom) <= h`.
    pub fn is_plausible(&self, pixel_height: i64) -> bool {
        pixel_height > 0
            && self.top >= 0
            && self.bottom >= 0
            && (self.top as i128 + self.bottom as i128) * 2 <= pixel_height as i128
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ChromeMeasurement {
    pub insets: ChromeInsets,
    pub top_confidence: f64,
    pub bottom_confidence: f64,
}

impl ChromeMeasurement {
    pub fn is_valid_confidence(confidence: f64) -> bool {
        confidence.is_finite() && (0.0..=1.0).contains(&confidence)
    }
}

/// A user-authored crop. `Some(0)` is an explicit zero, distinct from no override.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ChromeOverride {
    pub top: Option<i64>,
    pub bottom: Option<i64>,
}

impl ChromeOverride {
    pub fn has_any_edge(&self) -> bool {
        self.top.is_some() || self.bottom.is_some()
    }
}

/// The persisted chrome layers for one keyframe, keyed by its `FrameId`.
#[derive(Debug, Clone, PartialEq)]
pub struct KeyframeChrome {
    pub keyframe_id: FrameId,
    pub automatic: Option<ChromeMeasurement>,
    pub user_override: Option<ChromeOverride>,
}

impl KeyframeChrome {
    pub fn empty(keyframe_id: FrameId) -> Self {
        Self {
            keyframe_id,
            automatic: None,
            user_override: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ChromeEdge {
    Top,
    Bottom,
}

impl ChromeEdge {
    pub const ALL: [Self; 2] = [Self::Top, Self::Bottom];

    pub fn other(self) -> Self {
        match self {
            Self::Top => Self::Bottom,
            Self::Bottom => Self::Top,
        }
    }
}

/// Swift's `KeyframeChromeValidationIssue`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyframeChromeIssue {
    DuplicateRecord(FrameId),
    DanglingRecord(FrameId),
    InvalidAutomaticConfidence(FrameId, ChromeEdge),
}

/// Every field of Swift's `StitchSession`.
#[derive(Debug, Clone, PartialEq)]
pub struct SavedStitch {
    pub id: StitchId,
    pub manifest_format: ManifestFormat,
    /// The manifest's own date string, preserved verbatim.
    pub created_at: String,
    pub status: StitchStatus,
    pub device_scale: f64,
    pub orientation: CaptureOrientation,
    pub color_space_name: Option<String>,
    pub keyframes: Vec<Keyframe>,
    pub seams: Vec<Seam>,
    pub segment_breaks: Vec<SegmentBreak>,
    pub keyframe_chrome: Vec<KeyframeChrome>,
    pub top_trim: i64,
    pub bottom_trim: i64,
    pub order_assumed: bool,
}

impl SavedStitch {
    pub fn keyframe(&self, id: FrameId) -> Option<&Keyframe> {
        self.keyframes.iter().find(|k| k.id == id)
    }

    pub fn keyframe_at(&self, index: i64) -> Option<&Keyframe> {
        self.keyframes.iter().find(|k| k.index == index)
    }

    pub fn seam_from(&self, index: i64) -> Option<&Seam> {
        self.seams.iter().find(|s| s.from_index == index)
    }

    pub fn has_segment_break_after(&self, index: i64) -> bool {
        self.segment_breaks
            .iter()
            .any(|b| b.after_keyframe_index == index)
    }

    /// The single chrome record for a frame. Duplicates resolve to none, as in Swift.
    pub fn chrome_record(&self, id: FrameId) -> Option<&KeyframeChrome> {
        let mut matches = self.keyframe_chrome.iter().filter(|r| r.keyframe_id == id);
        let first = matches.next()?;
        matches.next().is_none().then_some(first)
    }

    /// The crop the compositor applies: zero when nothing resolves or the result is implausible.
    pub fn resolved_chrome(&self, id: FrameId) -> ChromeInsets {
        let (Some(keyframe), Some(record)) = (self.keyframe(id), self.chrome_record(id)) else {
            return ChromeInsets::ZERO;
        };
        let insets = ChromeInsets {
            top: resolved_edge(ChromeEdge::Top, record),
            bottom: resolved_edge(ChromeEdge::Bottom, record),
        };
        if insets.is_plausible(keyframe.pixel_height) {
            insets
        } else {
            ChromeInsets::ZERO
        }
    }

    /// The value an editor starts from for one edge, before any plausibility check.
    pub fn chrome_value_for_editing(&self, edge: ChromeEdge, id: FrameId) -> i64 {
        self.chrome_record(id)
            .map_or(0, |record| resolved_edge(edge, record).max(0))
    }

    /// Swift's `keyframeChromeValidationIssues`, in the same order: duplicates, then dangling
    /// records, then invalid confidences, each sorted by frame id.
    pub fn keyframe_chrome_issues(&self) -> Vec<KeyframeChromeIssue> {
        let mut ids: Vec<FrameId> = self.keyframe_chrome.iter().map(|r| r.keyframe_id).collect();
        ids.sort();
        let mut duplicates: Vec<FrameId> = ids
            .windows(2)
            .filter(|w| w[0] == w[1])
            .map(|w| w[0])
            .collect();
        duplicates.dedup();
        ids.dedup();

        let mut issues: Vec<_> = duplicates
            .into_iter()
            .map(KeyframeChromeIssue::DuplicateRecord)
            .collect();
        issues.extend(
            ids.iter()
                .filter(|&&id| self.keyframe(id).is_none())
                .map(|&id| KeyframeChromeIssue::DanglingRecord(id)),
        );
        for &id in &ids {
            for edge in ChromeEdge::ALL {
                let invalid = self
                    .keyframe_chrome
                    .iter()
                    .filter(|r| r.keyframe_id == id)
                    .filter_map(|r| r.automatic.as_ref())
                    .any(|a| !ChromeMeasurement::is_valid_confidence(confidence(edge, a)));
                if invalid {
                    issues.push(KeyframeChromeIssue::InvalidAutomaticConfidence(id, edge));
                }
            }
        }
        issues
    }
}

fn confidence(edge: ChromeEdge, measurement: &ChromeMeasurement) -> f64 {
    match edge {
        ChromeEdge::Top => measurement.top_confidence,
        ChromeEdge::Bottom => measurement.bottom_confidence,
    }
}

/// Override first, then automatic evidence with valid confidence, else zero.
fn resolved_edge(edge: ChromeEdge, record: &KeyframeChrome) -> i64 {
    let user = record.user_override.and_then(|o| match edge {
        ChromeEdge::Top => o.top,
        ChromeEdge::Bottom => o.bottom,
    });
    if let Some(value) = user {
        return value;
    }
    match &record.automatic {
        Some(a) if ChromeMeasurement::is_valid_confidence(confidence(edge, a)) => match edge {
            ChromeEdge::Top => a.insets.top,
            ChromeEdge::Bottom => a.insets.bottom,
        },
        _ => 0,
    }
}
