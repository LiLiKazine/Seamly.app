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
        let images = MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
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
        let images = MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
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
        let images = MediaImportTests.slices(count: 3, width: 120, sliceH: 640, dy: 240)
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

    @Test func displayP3KeyframesMatchTheSwiftPlannerAtFullResolution() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("StitchKit/Tests/StitchKitTests/Fixtures/Screenshots3")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        var session = StitchSession(createdAt: Date(), status: .complete, deviceScale: 1, orientation: .portrait,
                                    colorSpaceName: CGColorSpace.displayP3 as String)
        var inputs: [SourcePlanInput] = []
        for (index, n) in [1863, 1864, 1865].enumerated() {
            try autoreleasepool {
                let fixture = try KeyframeIO.read(from: fixtures.appendingPathComponent("IMG_\(n).PNG"))
                let w = fixture.width, h = fixture.height
                let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(fixture, in: CGRect(x: 0, y: 0, width: w, height: h))
                let p3 = try #require(context.makeImage())
                let url = folder.appendingPathComponent("\(n).bgra")
                try KeyframeIO.writeRaw(p3, to: url)
                session.keyframes.append(Keyframe(filename: url.lastPathComponent, pixelWidth: w, pixelHeight: h, index: index))
                inputs.append(SourcePlanInput(url: url, pixelWidth: w, pixelHeight: h, colorSpaceName: space.name as String?))
            }
        }
        let resolved = try StitchAssembler.resolveGeometry(session, in: folder, strategy: .recoverOrInputOrder)
        let oracle = try StitchAssembler.freezeGeometry(resolved, in: folder)
        let plan = try await RustSourcePlanner().planSource(inputs, strategy: .anyChain)
        #expect(plan.orderedInputIndices.map { inputs[$0].url.lastPathComponent } == oracle.keyframes.map(\.filename))
        #expect(plan.orderAssumed == oracle.orderAssumed)
        #expect(plan.seams.map(\.dy) == oracle.seams.map(\.provisionalDy))
        #expect(plan.seams.map(\.dx) == oracle.seams.map(\.provisionalDx))
        #expect(plan.seams.map(\.isLowConfidence) == oracle.seams.map(\.isLowConfidence))
        for (rust, swift) in zip(plan.seams, oracle.seams) {
            #expect(abs(rust.confidence - swift.confidence) < 0.00001)
        }
        #expect(plan.automaticBars.count == 3)
        for bars in plan.automaticBars {
            let id = session.keyframes[bars.inputIndex].id
            let measurement = try #require(oracle.keyframeChrome.first { $0.keyframeID == id }?.automatic)
            #expect(ChromeInsets(top: bars.top, bottom: bars.bottom) == measurement.insets)
            #expect(abs(bars.topConfidence - measurement.topConfidence) < 0.00001)
            #expect(abs(bars.bottomConfidence - measurement.bottomConfidence) < 0.00001)
        }
    }

}
