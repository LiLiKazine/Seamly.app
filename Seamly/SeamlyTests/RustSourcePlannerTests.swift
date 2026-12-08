import CoreGraphics
import Foundation
import StitchKit
import Testing
@testable import Seamly

@MainActor
struct RustSourcePlannerTests {
    @Test func generatedWorkerReturnsFrozenGeometryAndTypedFailures() async throws {
        let planner = RustSourcePlanner()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let inputs = try [2, 0, 1].map { index in
            let image = images[index]
            let url = folder.appendingPathComponent("\(index).bgra")
            try KeyframeIO.writeRaw(image, to: url)
            return SourcePlanInput(url: url, pixelWidth: image.width, pixelHeight: image.height,
                                  colorSpaceName: CGColorSpace.sRGB as String)
        }
        let plan = try await planner.planSource(inputs, strategy: .anyChain)
        #expect(plan.orderedInputIndices == [1, 2, 0])
        #expect(plan.seams.map(\.dy) == [140, 140])
        #expect(plan.automaticBars.isEmpty)
        await #expect(throws: SourcePlanningError.insufficientInput) { try await planner.planSource([], strategy: .anyChain) }
        try FileManager.default.removeItem(at: inputs[1].url)
        await #expect(throws: SourcePlanningError.invalidInput) { try await planner.planSource(inputs, strategy: .anyChain) }
    }

    @Test func inputOrderStrategyCrossesTheBridge() async throws {
        let planner = RustSourcePlanner()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let inputs = try [2, 0, 1].map { index in
            let image = images[index]
            let url = folder.appendingPathComponent("\(index).bgra")
            try KeyframeIO.writeRaw(image, to: url)
            return SourcePlanInput(url: url, pixelWidth: image.width, pixelHeight: image.height,
                                   colorSpaceName: CGColorSpace.sRGB as String)
        }
        // Broadcast recovers the shuffled order; video trusts decode order and so cannot chain it.
        let recovered = try await planner.planSource(inputs, strategy: .recoverOrInputOrder)
        #expect(recovered.orderedInputIndices == [1, 2, 0])
        await #expect(throws: SourcePlanningError.disconnected) {
            try await planner.planSource(inputs, strategy: .inputOrder)
        }
        let decoded = try await planner.planSource([1, 2, 0].map { inputs[$0] }, strategy: .inputOrder)
        #expect(decoded.orderedInputIndices == [0, 1, 2])
        #expect(!decoded.orderAssumed)
        #expect(decoded.seams.map(\.dy) == [140, 140])
    }

    @Test func cancellationStillReachesRust() async throws {
        let planner = RustSourcePlanner()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = SourceImportTests.slices(count: 3, width: 120, sliceH: 640, dy: 240)
        let inputs = try images.enumerated().map { i, image in
            let url = folder.appendingPathComponent("\(i).bgra")
            try KeyframeIO.writeRaw(image, to: url)
            return SourcePlanInput(url: url, pixelWidth: image.width, pixelHeight: image.height,
                                  colorSpaceName: CGColorSpace.sRGB as String)
        }
        // Enough pairwise matches to overlap two real generated awaits on the single worker.
        // The Rust worker unit test controls the exact active/queued transition with barriers.
        let largeSelection = Array(repeating: inputs, count: 5).flatMap { $0 }
        let first = Task { try await planner.planSource(largeSelection, strategy: .recoverOrInputOrder) }
        let second = Task { try await planner.planSource(largeSelection, strategy: .recoverOrInputOrder) }
        try await Task.sleep(for: .milliseconds(40))
        first.cancel()
        second.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        let retried = try await planner.planSource(inputs, strategy: .inputOrder)
        #expect(retried.orderedInputIndices == [0, 1, 2])
        #expect(retried.seams.map(\.dy) == [240, 240])
    }

    /// Display P3 keyframes plan exactly as their sRGB conversions do: the bridge converts by the
    /// set's colour space before Rust sees a pixel.
    @Test func displayP3KeyframesPlanAsTheirSRGBEquivalents() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("StitchKit/Tests/StitchKitTests/Fixtures/Screenshots3")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        var p3Inputs: [SourcePlanInput] = []
        var sRGBInputs: [SourcePlanInput] = []
        for n in [1863, 1864, 1865] {
            try autoreleasepool {
                let sRGB = try SourcePlanningParityTests.sRGB(decoding: fixtures.appendingPathComponent("IMG_\(n).PNG"))
                let w = sRGB.width, h = sRGB.height
                let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(sRGB, in: CGRect(x: 0, y: 0, width: w, height: h))
                let converted = try #require(context.makeImage())
                let p3URL = folder.appendingPathComponent("\(n)-p3.bgra")
                let sRGBURL = folder.appendingPathComponent("\(n)-srgb.bgra")
                try KeyframeIO.writeRaw(converted, to: p3URL)
                try KeyframeIO.writeRaw(sRGB, to: sRGBURL)
                p3Inputs.append(SourcePlanInput(url: p3URL, pixelWidth: w, pixelHeight: h, colorSpaceName: p3.name as String?))
                sRGBInputs.append(SourcePlanInput(url: sRGBURL, pixelWidth: w, pixelHeight: h,
                                                  colorSpaceName: CGColorSpace.sRGB as String))
            }
        }
        let fromP3 = try await RustSourcePlanner().planSource(p3Inputs, strategy: .anyChain)
        let fromSRGB = try await RustSourcePlanner().planSource(sRGBInputs, strategy: .anyChain)
        #expect(fromP3.orderedInputIndices == [0, 1, 2])
        #expect(fromP3.orderedInputIndices == fromSRGB.orderedInputIndices)
        #expect(fromP3.orderAssumed == fromSRGB.orderAssumed)
        #expect(fromP3.seams.map(\.dy) == fromSRGB.seams.map(\.dy))
        #expect(fromP3.seams.map(\.dx) == fromSRGB.seams.map(\.dx))
        #expect(fromP3.seams.map(\.isLowConfidence) == fromSRGB.seams.map(\.isLowConfidence))
        #expect(fromP3.automaticBars.map { [$0.inputIndex, $0.top, $0.bottom] }
                == fromSRGB.automaticBars.map { [$0.inputIndex, $0.top, $0.bottom] })
    }

}
