//! The `manifest.json` codec shared with Swift's `StitchSession` Codable.
//!
//! Swift writes with `JSONEncoder` (`.sortedKeys`, `.iso8601` dates) and this module reads and
//! writes the same field set under the same names:
//!
//! - keys are written in byte order at every level, because every DTO below declares its fields
//!   in that order; keep it that way when adding one;
//! - optionals Swift encodes with `encodeIfPresent` are omitted when `None`, and a JSON `null`
//!   reads as `None`, as Swift's `decodeIfPresent` does;
//! - `manifestFormat` is required, so a manifest from before the keyframe-chrome schema is
//!   rejected instead of defaulted;
//! - an unknown key at any level is rejected (`deny_unknown_fields`), because a save rewrites
//!   the whole manifest from these DTOs: a field Swift added and this codec did not would be
//!   silently dropped on every repair. Change `StitchSession`'s Codable and this module together,
//!   and regenerate the golden (`SharedManifestContractTests`);
//! - `keyframeChrome` is written sorted by uppercase frame id, and UUIDs are written uppercase;
//! - `createdAt` is kept as the original string, checked only for Swift's ISO-8601 shape;
//! - chrome ownership and confidence are validated on both decode and encode.
//!
//! Byte-identical output with Swift is not a goal (Swift writes `3` where this writes `3.0`);
//! Swift decoding what this writes, with nothing semantic changed, is.

use std::fmt;

use serde::{Deserialize, Serialize};
use stitch_core::{
    CaptureOrientation, ChromeInsets, ChromeMeasurement, ChromeOverride, FrameId, IdParseError,
    Keyframe, KeyframeChrome, KeyframeChromeIssue, ManifestFormat, SavedStitch, Seam, SegmentBreak,
    SegmentBreakReason, StitchId, StitchStatus,
};

/// Why bytes are not a manifest the current build can read, or a Stitch cannot be written.
#[derive(Debug)]
pub enum ManifestError {
    /// Not JSON, a missing, mistyped or unknown field, or an unknown enum value (including an
    /// unknown `manifestFormat`).
    Json(serde_json::Error),
    InvalidId(IdParseError),
    /// `createdAt` is not an ISO-8601 internet date-time, which Swift's decoder would reject.
    InvalidDate(String),
    /// Duplicate or dangling chrome records, or an automatic confidence outside `0...1`.
    InvalidChrome(Vec<KeyframeChromeIssue>),
    /// A non-finite number, which JSON cannot carry and Swift's encoder refuses.
    NonFiniteNumber(&'static str),
}

impl fmt::Display for ManifestError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(f, "malformed manifest: {error}"),
            Self::InvalidId(error) => write!(f, "malformed manifest: {error}"),
            Self::InvalidDate(value) => write!(f, "createdAt is not ISO-8601: {value:?}"),
            Self::InvalidChrome(issues) => write!(f, "invalid keyframe chrome: {issues:?}"),
            Self::NonFiniteNumber(field) => write!(f, "{field} is not finite"),
        }
    }
}

impl std::error::Error for ManifestError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            Self::InvalidId(error) => Some(error),
            _ => None,
        }
    }
}

impl From<serde_json::Error> for ManifestError {
    fn from(error: serde_json::Error) -> Self {
        Self::Json(error)
    }
}

impl From<IdParseError> for ManifestError {
    fn from(error: IdParseError) -> Self {
        Self::InvalidId(error)
    }
}

/// Reads a manifest under Swift's decoding rules.
pub fn decode(bytes: &[u8]) -> Result<SavedStitch, ManifestError> {
    let dto: ManifestDto = serde_json::from_slice(bytes)?;
    let stitch = dto.into_model()?;
    validate(&stitch)?;
    Ok(stitch)
}

/// Writes a manifest Swift's decoder accepts, refusing anything Swift's encoder would refuse.
pub fn encode(stitch: &SavedStitch) -> Result<Vec<u8>, ManifestError> {
    validate(stitch)?;
    Ok(serde_json::to_vec(&ManifestDto::from_model(stitch))?)
}

fn validate(stitch: &SavedStitch) -> Result<(), ManifestError> {
    if !is_internet_date_time(&stitch.created_at) {
        return Err(ManifestError::InvalidDate(stitch.created_at.clone()));
    }
    if !stitch.device_scale.is_finite() {
        return Err(ManifestError::NonFiniteNumber("deviceScale"));
    }
    if stitch.seams.iter().any(|s| !s.confidence.is_finite()) {
        return Err(ManifestError::NonFiniteNumber("seams.confidence"));
    }
    let issues = stitch.keyframe_chrome_issues();
    if !issues.is_empty() {
        return Err(ManifestError::InvalidChrome(issues));
    }
    Ok(())
}

/// The shape `ISO8601DateFormatter`'s default `.withInternetDateTime` accepts:
/// `YYYY-MM-DDTHH:MM:SS` then `Z` or a `±HH:MM` / `±HHMM` offset. Swift always writes `Z`.
fn is_internet_date_time(value: &str) -> bool {
    let b = value.as_bytes();
    let digits = |range: std::ops::Range<usize>| {
        b.get(range.clone())
            .is_some_and(|s| s.iter().all(u8::is_ascii_digit))
            .then(|| value[range].parse::<u32>().ok())
            .flatten()
    };
    let date_time = b.len() >= 20
        && b[4] == b'-'
        && b[7] == b'-'
        && b[10] == b'T'
        && b[13] == b':'
        && b[16] == b':'
        && digits(0..4).is_some()
        && digits(5..7).is_some_and(|m| (1..=12).contains(&m))
        && digits(8..10).is_some_and(|d| (1..=31).contains(&d))
        && digits(11..13).is_some_and(|h| h <= 23)
        && digits(14..16).is_some_and(|m| m <= 59)
        && digits(17..19).is_some_and(|s| s <= 60);
    if !date_time {
        return false;
    }
    match &b[19..] {
        [b'Z'] => true,
        [b'+' | b'-', _, _, b':', _, _] => {
            digits(20..22).is_some_and(|h| h <= 23) && digits(23..25).is_some_and(|m| m <= 59)
        }
        [b'+' | b'-', _, _, _, _] => {
            digits(20..22).is_some_and(|h| h <= 23) && digits(22..24).is_some_and(|m| m <= 59)
        }
        _ => false,
    }
}

// --- DTOs: fields in JSON-key byte order -----------------------------------------------------

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ManifestDto {
    #[serde(rename = "bottomTrim")]
    bottom_trim: i64,
    #[serde(
        rename = "colorSpaceName",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    color_space_name: Option<String>,
    #[serde(rename = "createdAt")]
    created_at: String,
    #[serde(rename = "deviceScale")]
    device_scale: f64,
    id: String,
    #[serde(rename = "keyframeChrome")]
    keyframe_chrome: Vec<KeyframeChromeDto>,
    keyframes: Vec<KeyframeDto>,
    #[serde(rename = "manifestFormat")]
    manifest_format: ManifestFormatDto,
    #[serde(rename = "orderAssumed")]
    order_assumed: bool,
    orientation: OrientationDto,
    seams: Vec<SeamDto>,
    #[serde(rename = "segmentBreaks")]
    segment_breaks: Vec<SegmentBreakDto>,
    status: StatusDto,
    #[serde(rename = "topTrim")]
    top_trim: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct KeyframeChromeDto {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    automatic: Option<MeasurementDto>,
    #[serde(rename = "keyframeID")]
    keyframe_id: String,
    #[serde(
        rename = "userOverride",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    user_override: Option<OverrideDto>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct MeasurementDto {
    #[serde(rename = "bottomConfidence")]
    bottom_confidence: f64,
    insets: InsetsDto,
    #[serde(rename = "topConfidence")]
    top_confidence: f64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct InsetsDto {
    bottom: i64,
    top: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct OverrideDto {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    bottom: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    top: Option<i64>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct KeyframeDto {
    filename: String,
    id: String,
    index: i64,
    #[serde(rename = "pixelHeight")]
    pixel_height: i64,
    #[serde(rename = "pixelWidth")]
    pixel_width: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SeamDto {
    confidence: f64,
    #[serde(rename = "fromIndex")]
    from_index: i64,
    #[serde(rename = "isLowConfidence")]
    is_low_confidence: bool,
    #[serde(rename = "provisionalDx")]
    provisional_dx: i64,
    #[serde(rename = "provisionalDy")]
    provisional_dy: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SegmentBreakDto {
    #[serde(rename = "afterKeyframeIndex")]
    after_keyframe_index: i64,
    reason: ReasonDto,
}

#[derive(Serialize, Deserialize)]
enum ManifestFormatDto {
    #[serde(rename = "stitch-session.keyframe-chrome.v1")]
    KeyframeChromePreRelease,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum StatusDto {
    Recording,
    Complete,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum OrientationDto {
    Portrait,
    Landscape,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum ReasonDto {
    LostLock,
    Rotation,
}

// --- Mapping ---------------------------------------------------------------------------------

impl ManifestDto {
    fn into_model(self) -> Result<SavedStitch, ManifestError> {
        Ok(SavedStitch {
            id: self.id.parse::<StitchId>()?,
            manifest_format: match self.manifest_format {
                ManifestFormatDto::KeyframeChromePreRelease => {
                    ManifestFormat::KeyframeChromePreRelease
                }
            },
            created_at: self.created_at,
            status: match self.status {
                StatusDto::Recording => StitchStatus::Recording,
                StatusDto::Complete => StitchStatus::Complete,
            },
            device_scale: self.device_scale,
            orientation: match self.orientation {
                OrientationDto::Portrait => CaptureOrientation::Portrait,
                OrientationDto::Landscape => CaptureOrientation::Landscape,
            },
            color_space_name: self.color_space_name,
            keyframes: self
                .keyframes
                .into_iter()
                .map(|k| {
                    Ok(Keyframe {
                        id: k.id.parse::<FrameId>()?,
                        filename: k.filename,
                        pixel_width: k.pixel_width,
                        pixel_height: k.pixel_height,
                        index: k.index,
                    })
                })
                .collect::<Result<_, ManifestError>>()?,
            seams: self
                .seams
                .into_iter()
                .map(|s| Seam {
                    from_index: s.from_index,
                    provisional_dy: s.provisional_dy,
                    provisional_dx: s.provisional_dx,
                    confidence: s.confidence,
                    is_low_confidence: s.is_low_confidence,
                })
                .collect(),
            segment_breaks: self
                .segment_breaks
                .into_iter()
                .map(|b| SegmentBreak {
                    after_keyframe_index: b.after_keyframe_index,
                    reason: match b.reason {
                        ReasonDto::LostLock => SegmentBreakReason::LostLock,
                        ReasonDto::Rotation => SegmentBreakReason::Rotation,
                    },
                })
                .collect(),
            keyframe_chrome: self
                .keyframe_chrome
                .into_iter()
                .map(|r| {
                    Ok(KeyframeChrome {
                        keyframe_id: r.keyframe_id.parse::<FrameId>()?,
                        automatic: r.automatic.map(|a| ChromeMeasurement {
                            insets: ChromeInsets {
                                top: a.insets.top,
                                bottom: a.insets.bottom,
                            },
                            top_confidence: a.top_confidence,
                            bottom_confidence: a.bottom_confidence,
                        }),
                        user_override: r.user_override.map(|o| ChromeOverride {
                            top: o.top,
                            bottom: o.bottom,
                        }),
                    })
                })
                .collect::<Result<_, ManifestError>>()?,
            top_trim: self.top_trim,
            bottom_trim: self.bottom_trim,
            order_assumed: self.order_assumed,
        })
    }

    fn from_model(stitch: &SavedStitch) -> Self {
        // `FrameId` orders by bytes, which is the order of Swift's uppercase `uuidString`.
        let mut chrome: Vec<&KeyframeChrome> = stitch.keyframe_chrome.iter().collect();
        chrome.sort_by_key(|r| r.keyframe_id);
        Self {
            bottom_trim: stitch.bottom_trim,
            color_space_name: stitch.color_space_name.clone(),
            created_at: stitch.created_at.clone(),
            device_scale: stitch.device_scale,
            id: stitch.id.to_string(),
            keyframe_chrome: chrome
                .into_iter()
                .map(|r| KeyframeChromeDto {
                    automatic: r.automatic.map(|a| MeasurementDto {
                        bottom_confidence: a.bottom_confidence,
                        insets: InsetsDto {
                            bottom: a.insets.bottom,
                            top: a.insets.top,
                        },
                        top_confidence: a.top_confidence,
                    }),
                    keyframe_id: r.keyframe_id.to_string(),
                    user_override: r.user_override.map(|o| OverrideDto {
                        bottom: o.bottom,
                        top: o.top,
                    }),
                })
                .collect(),
            keyframes: stitch
                .keyframes
                .iter()
                .map(|k| KeyframeDto {
                    filename: k.filename.clone(),
                    id: k.id.to_string(),
                    index: k.index,
                    pixel_height: k.pixel_height,
                    pixel_width: k.pixel_width,
                })
                .collect(),
            manifest_format: match stitch.manifest_format {
                ManifestFormat::KeyframeChromePreRelease => {
                    ManifestFormatDto::KeyframeChromePreRelease
                }
            },
            order_assumed: stitch.order_assumed,
            orientation: match stitch.orientation {
                CaptureOrientation::Portrait => OrientationDto::Portrait,
                CaptureOrientation::Landscape => OrientationDto::Landscape,
            },
            seams: stitch
                .seams
                .iter()
                .map(|s| SeamDto {
                    confidence: s.confidence,
                    from_index: s.from_index,
                    is_low_confidence: s.is_low_confidence,
                    provisional_dx: s.provisional_dx,
                    provisional_dy: s.provisional_dy,
                })
                .collect(),
            segment_breaks: stitch
                .segment_breaks
                .iter()
                .map(|b| SegmentBreakDto {
                    after_keyframe_index: b.after_keyframe_index,
                    reason: match b.reason {
                        SegmentBreakReason::LostLock => ReasonDto::LostLock,
                        SegmentBreakReason::Rotation => ReasonDto::Rotation,
                    },
                })
                .collect(),
            status: match stitch.status {
                StitchStatus::Recording => StatusDto::Recording,
                StitchStatus::Complete => StatusDto::Complete,
            },
            top_trim: stitch.top_trim,
        }
    }
}
