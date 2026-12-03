import Foundation

nonisolated protocol PhotoPlanning: Sendable {
    /// The caller keeps the staged files available during this call. Any work continuing after
    /// return must own its inputs, for example through open file descriptors.
    func planPhotos(_ inputs: [PhotoPlanInput]) async throws -> FrozenPhotoPlan
}

nonisolated struct PhotoPlanInput: Sendable, Equatable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let colorSpaceName: String?
}

nonisolated struct FrozenPhotoPlan: Sendable, Equatable {
    let orderedInputIndices: [Int]
    let seams: [PhotoPlanSeam]
    let automaticBars: [PhotoPlanBarMeasurement]
    let orderAssumed: Bool
}

nonisolated struct PhotoPlanSeam: Sendable, Equatable {
    let fromIndex: Int
    let dx: Int
    let dy: Int
    let confidence: Double
    let isLowConfidence: Bool
}

nonisolated struct PhotoPlanBarMeasurement: Sendable, Equatable {
    let inputIndex: Int
    let top: Int
    let bottom: Int
    let topConfidence: Double
    let bottomConfidence: Double
}

nonisolated enum PhotoPlanningError: Error, Equatable {
    case insufficientInput
    case invalidInput
    case disconnected
    case unexpected
}
