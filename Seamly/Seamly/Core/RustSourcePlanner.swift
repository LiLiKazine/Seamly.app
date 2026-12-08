import CoreGraphics
import Foundation
import StitchBridge
import StitchKit

nonisolated struct RustSourcePlanner: SourcePlanning {
    @concurrent
    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        var temporaryFiles: [URL] = []
        defer { for url in temporaryFiles { try? FileManager.default.removeItem(at: url) } }
        do {
            let files = try inputs.map { input in
                try Task.checkCancellation()
                return try Self.sourceFile(input, temporaryFiles: &temporaryFiles)
            }
            try Task.checkCancellation()
            let request = SourcePlanRequest()
            let bridgeStrategy = Self.bridged(strategy)
            let cancellation = Cancellation(request: request)
            // BoltFFI 0.32.1 can release a cancelled future before its next poll. The
            // independent task owns the generated await through normal completion.
            let operation = Task.detached(priority: Task.currentPriority) {
                try await request.planSource(inputs: files, strategy: bridgeStrategy)
            }
            let plan = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                cancellation.handle.cancel()
            }
            try Task.checkCancellation()
            return FrozenSourcePlan(
                orderedInputIndices: plan.orderedInputIndices.map(Int.init),
                seams: plan.seams.map {
                    SourcePlanSeam(fromIndex: Int($0.fromIndex), dx: Int($0.dx), dy: Int($0.dy),
                                  confidence: $0.confidence, isLowConfidence: $0.isLowConfidence)
                },
                automaticBars: plan.automaticBars.map {
                    SourcePlanBarMeasurement(inputIndex: Int($0.inputIndex), top: Int($0.top), bottom: Int($0.bottom),
                                            topConfidence: $0.topConfidence, bottomConfidence: $0.bottomConfidence)
                },
                orderAssumed: plan.orderAssumed
            )
        } catch {
            try Task.checkCancellation()
            if let error = error as? SourcePlanningError { throw error }
            switch error as? BridgePlanningError {
            case .cancelled: throw CancellationError()
            case .insufficientInput: throw SourcePlanningError.insufficientInput
            case .invalidInput: throw SourcePlanningError.invalidInput
            case .disconnected: throw SourcePlanningError.disconnected
            default: throw SourcePlanningError.unexpected
            }
        }
    }

    private static func bridged(_ strategy: SourceOrderStrategy) -> BridgeOrderStrategy {
        switch strategy {
        case .anyChain: .anyChain
        case .recoverOrInputOrder: .recoverOrInputOrder
        case .inputOrder: .inputOrder
        }
    }

    // BoltFFI does not annotate generated classes as Sendable. This distinct handle is
    // owned only by the cancellation handler and only sets an atomic flag in Rust.
    private struct Cancellation: @unchecked Sendable {
        let handle: SourcePlanCancellation

        init(request: SourcePlanRequest) {
            handle = request.cancellation()
        }
    }

    private static func sourceFile(_ input: SourcePlanInput, temporaryFiles: inout [URL]) throws -> SourceFile {
        let w = input.pixelWidth, h = input.pixelHeight
        guard let width = UInt32(exactly: w), let height = UInt32(exactly: h),
              w > 0, h > 0, w <= Int.max / 4 / h else { throw SourcePlanningError.invalidInput }
        var url = input.url
        if let name = input.colorSpaceName, name != CGColorSpace.sRGB as String {
            guard let colorSpace = CGColorSpace(name: name as CFString) else { throw SourcePlanningError.invalidInput }
            // Keep the original, display-tagged keyframe. Only matching consumes sRGB pixels.
            url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).bgra")
            temporaryFiles.append(url)
            try autoreleasepool {
                guard let image = try? KeyframeIO.readRaw(from: input.url, width: w, height: h, colorSpace: colorSpace)
                else { throw SourcePlanningError.invalidInput }
                var pixels = Data(count: w * 4 * h)
                try pixels.withUnsafeMutableBytes { bytes in
                    guard let context = CGContext(
                        data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    ) else { throw SourcePlanningError.invalidInput }
                    context.interpolationQuality = .none
                    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
                try pixels.write(to: url)
            }
        }
        return SourceFile(path: url.path, width: width, height: height)
    }
}
