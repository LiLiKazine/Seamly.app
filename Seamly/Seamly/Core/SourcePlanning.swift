import Foundation

nonisolated protocol SourcePlanning: Sendable {
    /// The caller keeps the staged files available during this call. Any work continuing after
    /// return must own its inputs, for example through open file descriptors.
    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan
}

/// How a source's frame order is decided. Every strategy ends with the same rule: the order must be
/// one continuous chain, or planning fails with `SourcePlanningError.disconnected`.
nonisolated enum SourceOrderStrategy: Sendable, Equatable {
    /// Photos: picker order means nothing, so any continuous chain will do (at most 20 images).
    case anyChain
    /// Broadcast: recover the order from overlap, then fall back to capture order (marked assumed).
    case recoverOrInputOrder
    /// Video: decode order is trusted and never reordered.
    case inputOrder
}

nonisolated struct SourcePlanInput: Sendable, Equatable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let colorSpaceName: String?
}

nonisolated struct FrozenSourcePlan: Sendable, Equatable {
    let orderedInputIndices: [Int]
    let seams: [SourcePlanSeam]
    let automaticBars: [SourcePlanBarMeasurement]
    let orderAssumed: Bool
}

nonisolated struct SourcePlanSeam: Sendable, Equatable {
    let fromIndex: Int
    let dx: Int
    let dy: Int
    let confidence: Double
    let isLowConfidence: Bool
}

nonisolated struct SourcePlanBarMeasurement: Sendable, Equatable {
    let inputIndex: Int
    let top: Int
    let bottom: Int
    let topConfidence: Double
    let bottomConfidence: Double
}

nonisolated enum SourcePlanningError: Error, Equatable {
    case insufficientInput
    case invalidInput
    case disconnected
    case unexpected
}
