mod planning_worker;
mod stitch_service;
mod worker;

pub use stitch_service::*;

use boltffi::*;
use std::fs::File;
use std::io::Read;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

boltffi::scaffolding!();

#[data]
#[derive(Clone, Debug)]
pub struct SourceFile {
    pub path: String,
    pub width: u32,
    pub height: u32,
}

#[data]
#[derive(Clone, Copy, Debug)]
pub struct PlannedSeam {
    pub from_index: u32,
    pub dx: i32,
    pub dy: i32,
    pub confidence: f64,
    pub is_low_confidence: bool,
}

#[data]
#[derive(Clone, Copy, Debug)]
pub struct PlannedBars {
    pub input_index: u32,
    pub top: u32,
    pub bottom: u32,
    pub top_confidence: f64,
    pub bottom_confidence: f64,
}

#[data]
#[derive(Clone, Debug)]
pub struct PlannedSource {
    pub ordered_input_indices: Vec<u32>,
    pub seams: Vec<PlannedSeam>,
    pub automatic_bars: Vec<PlannedBars>,
    pub order_assumed: bool,
}

/// How a source's frame order is decided; mirrors `stitch_core::OrderStrategy`.
#[data]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BridgeOrderStrategy {
    /// Photos: any continuous chain, at most 20 frames.
    AnyChain,
    /// Broadcast: recover from overlap, then capture order.
    RecoverOrInputOrder,
    /// Video: decode order, never reordered.
    InputOrder,
}

impl From<BridgeOrderStrategy> for stitch_core::OrderStrategy {
    fn from(strategy: BridgeOrderStrategy) -> Self {
        match strategy {
            BridgeOrderStrategy::AnyChain => Self::AnyChain,
            BridgeOrderStrategy::RecoverOrInputOrder => Self::RecoverOrInputOrder,
            BridgeOrderStrategy::InputOrder => Self::InputOrder,
        }
    }
}

#[error]
#[derive(Clone, Debug, PartialEq)]
pub enum BridgePlanningError {
    InsufficientInput,
    InvalidInput,
    Disconnected,
    Unexpected,
    Cancelled,
}

impl std::fmt::Display for BridgePlanningError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for BridgePlanningError {}

#[export]
#[derive(Default)]
pub struct SourcePlanRequest {
    cancelled: Arc<AtomicBool>,
}

#[export]
impl SourcePlanRequest {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancellation(&self) -> SourcePlanCancellation {
        SourcePlanCancellation {
            cancelled: self.cancelled.clone(),
        }
    }

    pub async fn plan_source(
        &self,
        inputs: Vec<SourceFile>,
        strategy: BridgeOrderStrategy,
    ) -> Result<PlannedSource, BridgePlanningError> {
        planning_worker::run(self.cancelled.clone(), move || {
            if inputs.len() < 2 {
                return Err(BridgePlanningError::InsufficientInput);
            }
            let frames = inputs
                .into_iter()
                .map(read_source)
                .collect::<Result<Vec<_>, _>>()?;
            calculate(frames, strategy.into())
        })
        .await
    }
}

// Give the cancellation handler its own native handle. Swift can transfer the two
// generated (non-Sendable) wrappers independently to their respective executors.
#[export]
pub struct SourcePlanCancellation {
    cancelled: Arc<AtomicBool>,
}

#[export]
impl SourcePlanCancellation {
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

fn read_source(input: SourceFile) -> Result<(u32, u32, Vec<u8>), BridgePlanningError> {
    let invalid = BridgePlanningError::InvalidInput;
    let length = (input.width as usize)
        .checked_mul(input.height as usize)
        .and_then(|pixels| pixels.checked_mul(4))
        .filter(|size| *size > 0 && *size <= isize::MAX as usize)
        .ok_or(invalid.clone())?;
    let file = File::open(input.path).map_err(|_| invalid.clone())?;
    let metadata = file.metadata().map_err(|_| invalid.clone())?;
    if !metadata.is_file() || metadata.len() != length as u64 {
        return Err(invalid);
    }
    let mut bytes = Vec::new();
    bytes
        .try_reserve_exact(length)
        .map_err(|_| BridgePlanningError::Unexpected)?;
    file.take(length as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid.clone())?;
    if bytes.len() != length {
        return Err(invalid);
    }
    Ok((input.width, input.height, bytes))
}

fn calculate(
    frames: Vec<(u32, u32, Vec<u8>)>,
    strategy: stitch_core::OrderStrategy,
) -> Result<PlannedSource, BridgePlanningError> {
    use stitch_core::{FrameView, PlanError};
    let views = frames
        .iter()
        .map(|(width, height, bytes)| {
            FrameView::new(bytes, *width, *height, *width as usize * 4)
                .map_err(|_| BridgePlanningError::InvalidInput)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let plan = stitch_core::plan_source(&views, strategy).map_err(|error| match error {
        PlanError::InsufficientInputs => BridgePlanningError::InsufficientInput,
        PlanError::InvalidInputs => BridgePlanningError::InvalidInput,
        PlanError::DisconnectedSet => BridgePlanningError::Disconnected,
    })?;
    Ok(PlannedSource {
        ordered_input_indices: plan.ordered_input_indices,
        seams: plan
            .seams
            .into_iter()
            .map(|seam| PlannedSeam {
                from_index: seam.from_index,
                dx: seam.dx,
                dy: seam.dy,
                confidence: seam.confidence,
                is_low_confidence: seam.is_low_confidence,
            })
            .collect(),
        automatic_bars: plan
            .automatic_bars
            .into_iter()
            .map(|bars| PlannedBars {
                input_index: bars.input_index,
                top: bars.top,
                bottom: bars.bottom,
                top_confidence: bars.top_confidence,
                bottom_confidence: bars.bottom_confidence,
            })
            .collect(),
        order_assumed: plan.order_assumed,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn descriptors_must_match_the_staged_bytes_before_planning() {
        let input = SourceFile {
            path: format!("{}/Cargo.toml", env!("CARGO_MANIFEST_DIR")),
            width: 2,
            height: 3,
        };
        let result = futures_executor::block_on(
            SourcePlanRequest::new()
                .plan_source(vec![input.clone(), input], BridgeOrderStrategy::InputOrder),
        );
        assert!(matches!(result, Err(BridgePlanningError::InvalidInput)));
    }
}
