import CoreGraphics
import Foundation
import StitchKit
import Testing
@testable import Seamly

struct SourceImportWorkflowTests {
    @Test func failedPlanningPreservesPickerOrderAndFrameIdentitiesOnDisk() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: DisconnectedPlanner())

        await #expect(throws: SourcePlanningError.disconnected) { try await workflow.stitch(sourceID: picked.id) }

        let reopened = try #require(SourceImageStore(containerURL: fixture.container).loadSources().first)
        #expect(reopened.id == picked.id)
        #expect(reopened.destinationID == picked.destinationID)
        #expect(reopened.status == .failed(.disconnected))
        #expect(reopened.keyframes.map(\.id) == picked.keyframes.map(\.id))
        #expect(reopened.keyframes.map(\.pixelWidth) == [42, 40, 41])
        for keyframe in reopened.keyframes {
            let url = fixture.sources.keyframeURL(keyframe, sourceID: reopened.id)
            let image = try KeyframeIO.readRaw(from: url, width: keyframe.pixelWidth, height: keyframe.pixelHeight)
            #expect(image.width == keyframe.pixelWidth)
        }
        #expect(fixture.sessions.loadAll().isEmpty)
    }

    @Test func failureBeforeManifestPublicationLeavesSourceRetryable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: ConnectedPlanner())
        let destination = try fixture.sessions.createFolder(for: picked.destinationID)
        let manifest = fixture.sessions.manifestURL(in: destination)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data([1]).write(to: manifest.appendingPathComponent("obstruction"))

        await #expect(throws: (any Error).self) { try await workflow.stitch(sourceID: picked.id) }

        let reopenedSources = SourceImageStore(containerURL: fixture.container)
        let reopened = try #require(reopenedSources.loadSources().first)
        #expect(reopened.status == .failed(.saving))
        #expect(reopened.keyframes == picked.keyframes)
        #expect(fixture.sessions.loadAll().isEmpty)

        try FileManager.default.removeItem(at: manifest)
        let restartedWorkflow = SourceImportWorkflow(sourceStore: reopenedSources, planner: ConnectedPlanner())
        let saved = try await restartedWorkflow.stitch(sourceID: picked.id)
        #expect(saved == picked.destinationID)
        #expect(try reopenedSources.loadSources().isEmpty)
        #expect(fixture.sessions.loadAll().map(\.id) == [saved])
    }

    @Test func restartAfterPublicationShowsOnlyTheStitch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let staged = fixture.sources.keyframeURL(picked.keyframes[0], sourceID: picked.id).deletingLastPathComponent()
        let snapshot = fixture.container.appendingPathComponent("before-cleanup")
        try FileManager.default.copyItem(at: staged, to: snapshot)
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: ConnectedPlanner())
        let saved = try await workflow.stitch(sourceID: picked.id)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        // Restore the exact staging state from just before a successful manifest write.
        try FileManager.default.moveItem(at: snapshot, to: staged)

        let reopened = SourceImageStore(containerURL: fixture.container)
        #expect(try reopened.loadSources().isEmpty)
        #expect(fixture.sessions.loadAll().map(\.id) == [saved])
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test func repeatedAttemptsPublishOneStitchWithFrozenSeamsAndSourceIdentities() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let planner = PausedPlanner()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: planner)
        let first = Task { try await workflow.stitch(sourceID: picked.id) }
        await planner.waitForInputs()
        let second = Task { try await workflow.stitch(sourceID: picked.id) }
        await planner.resume()

        let firstID = try await first.value
        let secondID = try await second.value
        #expect(firstID == picked.destinationID)
        #expect(secondID == firstID)
        #expect(fixture.sessions.loadAll().map(\.id) == [firstID])
        let saved = try fixture.sessions.readManifest(for: firstID)
        #expect(saved.keyframes.map(\.id) == [picked.keyframes[1].id, picked.keyframes[2].id, picked.keyframes[0].id])
        #expect(saved.keyframes.map(\.index) == [0, 1, 2])
        #expect(saved.seams.map(\.provisionalDx) == [-2, 1])
        #expect(saved.seams.map(\.provisionalDy) == [16, 21])
        #expect(saved.seams.map(\.isLowConfidence) == [false, true])
        #expect(saved.resolvedChrome(forKeyframeID: picked.keyframes[0].id).insets.top == 6)
        #expect(saved.segmentBreaks.isEmpty)
        #expect(!saved.orderAssumed)
        for keyframe in saved.keyframes {
            let file = fixture.sessions.keyframeURL(keyframe, in: fixture.sessions.folder(for: firstID))
            _ = try KeyframeIO.readRaw(from: file, width: keyframe.pixelWidth, height: keyframe.pixelHeight)
        }
    }

    @Test func attemptsFromTwoWorkflowsShareOnePublishedStitch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let planner = PausedPlanner()
        let firstWorkflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: planner)
        let otherWorkflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: DisconnectedPlanner())
        let first = Task { try await firstWorkflow.stitch(sourceID: picked.id) }
        await planner.waitForInputs()
        let other = Task { try await otherWorkflow.stitch(sourceID: picked.id) }
        await planner.resume()

        #expect(try await first.value == picked.destinationID)
        #expect(try await other.value == picked.destinationID)
        #expect(fixture.sessions.loadAll().map(\.id) == [picked.destinationID])
        let published = try fixture.sessions.readManifest(for: picked.destinationID)
        let folder = fixture.sessions.folder(for: picked.destinationID)
        for frame in published.keyframes {
            let url = fixture.sessions.keyframeURL(frame, in: folder)
            _ = try KeyframeIO.readRaw(from: url, width: frame.pixelWidth, height: frame.pixelHeight)
        }
    }

    @Test func reopeningRemovesAnInterruptedUnpublishedSourceDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let savedFolder = fixture.sources.keyframeURL(picked.keyframes[0], sourceID: picked.id)
            .deletingLastPathComponent()
        let abandoned = savedFolder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        try Data([1, 2, 3, 4]).write(to: abandoned.appendingPathComponent("kf-0000.bgra"))

        let reopened = SourceImageStore(containerURL: fixture.container)
        #expect(try reopened.loadSources().map(\.id) == [picked.id])
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))
    }

    @Test func mixedColorSpacesUseOneTagAndMatchingPixelsInTheStitch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let picked = try fixture.stage(colorSpaces: [sRGB, displayP3, sRGB])
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: ConnectedPlanner())
        let destination = try await workflow.stitch(sourceID: picked.id)
        let session = try fixture.sessions.readManifest(for: destination)

        #expect(picked.colorSpaceNames == Array(repeating: CGColorSpace.sRGB as String, count: 3))
        #expect(session.colorSpaceName == CGColorSpace.sRGB as String)
        let p3Frame = try #require(session.keyframes.first { $0.id == picked.keyframes[1].id })
        let p3Color = try #require(CGColor(colorSpace: displayP3, components: [0.3, 0.5, 0.7, 1]))
        let converted = try #require(p3Color.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        let pixels = try Data(contentsOf: fixture.sessions.keyframeURL(p3Frame, in: fixture.sessions.folder(for: destination)))
        for (component, byte) in zip(converted.prefix(3).reversed(), pixels.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 2)
        }
    }

    @Test func uniformGrayscaleIsStoredAsRGBWithItsConvertedLuminance() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gray = try #require(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let grayColor = try #require(CGColor(colorSpace: gray, components: [0.35, 1]))
        let context = try #require(CGContext(data: nil, width: 8, height: 16, bitsPerComponent: 8,
                                             bytesPerRow: 8, space: gray,
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(grayColor)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
        let image = try #require(context.makeImage())
        let source = try fixture.sources.stage([image, image], origin: .photos)

        #expect(source.colorSpaceNames == [CGColorSpace.sRGB as String, CGColorSpace.sRGB as String])
        let url = fixture.sources.keyframeURL(source.keyframes[0], sourceID: source.id)
        let bytes = try Data(contentsOf: url)
        let converted = try #require(grayColor.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        #expect(bytes.count == 8 * 16 * 4)
        for (component, byte) in zip(converted.prefix(3).reversed(), bytes.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 2)
        }
    }

    @Test func aRetryDoesNotReportADeletedStitchAsSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: ConnectedPlanner())
        let destination = try await workflow.stitch(sourceID: picked.id)
        try fixture.sessions.delete(destination)

        await #expect(throws: (any Error).self) { try await workflow.stitch(sourceID: picked.id) }
        #expect(fixture.sessions.loadAll().isEmpty)
    }

    @Test func aPlanWithNoVerticalOverlapLeavesTheSourceRetryable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: ConnectedPlanner(secondDy: 80))

        await #expect(throws: SourcePlanningError.unexpected) { try await workflow.stitch(sourceID: picked.id) }
        #expect(try fixture.sources.loadSources().map(\.status) == [.failed(.planning)])
        #expect(fixture.sessions.loadAll().isEmpty)
    }

    @Test func cancellationDuringPlanningLeavesStagedFilesAvailable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let picked = try fixture.stage()
        let planner = PausedPlanner()
        let workflow = SourceImportWorkflow(sourceStore: fixture.sources, planner: planner)
        let attempt = Task { try await workflow.stitch(sourceID: picked.id) }
        await planner.waitForInputs()
        attempt.cancel()
        await planner.resume()

        await #expect(throws: CancellationError.self) { try await attempt.value }
        #expect(try fixture.sources.loadSources().map(\.status) == [.ready])
        #expect(fixture.sessions.loadAll().isEmpty)
        for frame in picked.keyframes {
            #expect(FileManager.default.fileExists(atPath: fixture.sources.keyframeURL(frame, sourceID: picked.id).path))
        }
    }

    // MARK: Every source becomes a Source image set first

    @MainActor @Test func disconnectedVideoLeavesAFailedSourceSet() async throws {
        let root = try Self.temporaryContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let planner = RecordingPlanner(result: nil)
        let model = CaptureModel(appContainer: root, groupContainer: nil, sourcePlanner: planner)

        await model.importFrames(MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .video)

        #expect(await planner.strategies == [.inputOrder])
        #expect(model.captures.isEmpty)
        let set = try #require(model.sources.first)
        #expect(model.sources.count == 1)
        #expect(set.origin == .video)
        #expect(set.status == .failed(.disconnected))
    }

    @MainActor @Test func disconnectedBroadcastLeavesAFailedSourceSetAndIsNotReimported() async throws {
        let root = try Self.temporaryContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app", isDirectory: true)
        let group = root.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcastID = try Self.seedBroadcast(in: group)
        let planner = RecordingPlanner(result: nil)

        let model = CaptureModel(appContainer: app, groupContainer: group, sourcePlanner: planner)
        await model.refresh()
        await model.refresh()
        let relaunched = CaptureModel(appContainer: app, groupContainer: group, sourcePlanner: planner)
        await relaunched.refresh()

        // The App Group folder is consumed exactly once: one set, planned once, never re-adopted.
        #expect(!FileManager.default.fileExists(atPath: SessionStore(containerURL: group).folder(for: broadcastID).path))
        #expect(await planner.strategies == [.recoverOrInputOrder])
        #expect(model.captures.isEmpty)
        for sources in [model.sources, relaunched.sources] {
            let set = try #require(sources.first)
            #expect(sources.count == 1)
            #expect(set.origin == .broadcast)
            #expect(set.status == .failed(.disconnected))
            #expect(set.destinationID == broadcastID)
            #expect(set.keyframes.count == 3)
        }
    }

    @MainActor @Test func broadcastPlansWithRecoverThenFallback() async throws {
        let root = try Self.temporaryContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app", isDirectory: true)
        let group = root.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcastID = try Self.seedBroadcast(in: group)
        let planner = RecordingPlanner(result: Self.chainOfThree)

        let model = CaptureModel(appContainer: app, groupContainer: group, sourcePlanner: planner)
        await model.refresh()

        #expect(await planner.strategies == [.recoverOrInputOrder])
        #expect(model.sources.isEmpty)
        #expect(model.captures.map(\.id) == [broadcastID])
        #expect(model.captures.first?.session.seams.map(\.provisionalDy) == [140, 140])
        #expect(model.pendingResult == broadcastID)
    }

    @MainActor @Test func successfulVideoReplacesItsSourceSetWithAStitch() async throws {
        let root = try Self.temporaryContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let planner = RecordingPlanner(result: Self.chainOfThree)
        let model = CaptureModel(appContainer: root, groupContainer: nil, sourcePlanner: planner)

        await model.importFrames(MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .video)

        #expect(await planner.strategies == [.inputOrder])
        #expect(model.sources.isEmpty)
        let stitch = try #require(model.captures.first)
        #expect(model.captures.count == 1)
        #expect(!stitch.session.orderAssumed)
        #expect(model.pendingResult == stitch.id)
    }

    private static let chainOfThree = FrozenSourcePlan(
        orderedInputIndices: [0, 1, 2],
        seams: (0..<2).map { SourcePlanSeam(fromIndex: $0, dx: 0, dy: 140, confidence: 0.9, isLowConfidence: false) },
        automaticBars: [],
        orderAssumed: false
    )

    private static func temporaryContainer() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A finished broadcast as the extension leaves it in the App Group: raw keyframes plus its manifest.
    @MainActor private static func seedBroadcast(in group: URL) throws -> UUID {
        let store = SessionStore(containerURL: group)
        let id = UUID()
        let folder = try store.createFolder(for: id)
        var session = StitchSession(id: id, createdAt: Date(), status: .complete, deviceScale: 3,
                                    orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String)
        for (i, image) in MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140).enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i))
        }
        try store.writeManifest(session)
        return id
    }

    private struct Fixture {
        let container: URL
        var sources: SourceImageStore { SourceImageStore(containerURL: container) }
        var sessions: SessionStore { SessionStore(containerURL: container) }

        init() throws {
            container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false)
        }

        func remove() { try? FileManager.default.removeItem(at: container) }

        func stage(colorSpaces: [CGColorSpace]? = nil) throws -> SavedSourceImages {
            let spaces = colorSpaces ?? Array(repeating: CGColorSpace(name: CGColorSpace.sRGB)!, count: 3)
            let images = try zip([42, 40, 41], spaces).map { width, space in
                let context = try #require(CGContext(
                    data: nil, width: width, height: 80, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                ))
                let color = try #require(CGColor(colorSpace: space, components: [0.3, 0.5, 0.7, 1]))
                context.setFillColor(color)
                context.fill(CGRect(x: 0, y: 0, width: width, height: 80))
                return try #require(context.makeImage())
            }
            return try sources.stage(images, origin: .photos)
        }
    }
}

private struct DisconnectedPlanner: SourcePlanning {
    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        throw SourcePlanningError.disconnected
    }
}

private struct ConnectedPlanner: SourcePlanning {
    var secondDy = 21

    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        guard inputs.map(\.pixelWidth) == [42, 40, 41] else { throw SourcePlanningError.invalidInput }
        for input in inputs {
            _ = try Data(contentsOf: input.url)
        }
        return FrozenSourcePlan(
            orderedInputIndices: [1, 2, 0],
            seams: [
                SourcePlanSeam(fromIndex: 0, dx: -2, dy: 16, confidence: 0.9, isLowConfidence: false),
                SourcePlanSeam(fromIndex: 1, dx: 1, dy: secondDy, confidence: 0.3, isLowConfidence: true),
            ],
            automaticBars: [
                SourcePlanBarMeasurement(inputIndex: 0, top: 6, bottom: 0, topConfidence: 0.9, bottomConfidence: 0),
            ],
            orderAssumed: false
        )
    }
}

private actor PausedPlanner: SourcePlanning {
    private var started = false
    private var released = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        started = true
        startedContinuation?.resume()
        startedContinuation = nil
        if !released {
            await withCheckedContinuation { releaseContinuation = $0 }
        }
        return try await ConnectedPlanner().planSource(inputs, strategy: strategy)
    }

    func waitForInputs() async {
        if !started {
            await withCheckedContinuation { startedContinuation = $0 }
        }
    }

    func resume() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

/// Records the strategy each plan was asked for; `nil` result means every plan is disconnected.
private actor RecordingPlanner: SourcePlanning {
    private(set) var strategies: [SourceOrderStrategy] = []
    let result: FrozenSourcePlan?

    init(result: FrozenSourcePlan?) { self.result = result }

    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        strategies.append(strategy)
        guard let result else { throw SourcePlanningError.disconnected }
        return result
    }
}
