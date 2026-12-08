import Testing
import CoreGraphics
import Foundation
import StitchKit
@testable import Seamly

/// Shared synthetic-frame helpers + coverage for order resolution and media import.
@MainActor
struct MediaImportTests {

    /// A tall source with a monotonic vertical ramp plus horizontal structure that survives
    /// downscaling — scroll position is unambiguous. (Mirrors BatchAssemblyTests.makeSource.)
    static func makeSource(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bpr = width * 4
        var buf = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let v = 60.0 + Double(y) * (120.0 / Double(height))
                    + 50 * sin(Double(x) * 0.35) + 25 * sin(Double(y) * 0.2 + Double(x) * 0.15)
                let b = UInt8(max(0, min(255, v)))
                let o = y * bpr + x * 4
                buf[o] = b; buf[o + 1] = b; buf[o + 2] = b; buf[o + 3] = 255
            }
        }
        let ctx = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// `Diagnostics` with no container: the unified-log channel still runs (harmless under test),
    /// and nothing is written to disk, so import logging can't leak files into the test run.
    static let silentDiagnostics = Diagnostics(containerURL: nil, category: .app)

    static func slices(count: Int, width: Int, sliceH: Int, dy: Int) -> [CGImage] {
        let src = makeSource(width: width, height: sliceH + (count - 1) * dy)
        return (0..<count).map { src.cropping(to: CGRect(x: 0, y: $0 * dy, width: width, height: sliceH))! }
    }

    /// Writes `images` as raw keyframes + a base manifest into a fresh session folder, returning
    /// (store, id, folder). Used to drive resolveGeometry directly.
    func writeBase(_ images: [CGImage], root: URL) throws -> (SessionStore, UUID, URL) {
        let store = SessionStore(containerURL: root)
        let id = UUID()
        let folder = try store.createFolder(for: id)
        var session = StitchSession(id: id, createdAt: Date(), status: .complete, deviceScale: 1, orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String)
        for (i, img) in images.enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(img, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: img.width, pixelHeight: img.height, index: i))
        }
        try store.writeManifest(session)
        return (store, id, folder)
    }

    @Test func inputOrderStrategyTrustsOrderAndDoesNotBadge() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let imgs = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)  // in scroll order
        let (store, id, folder) = try writeBase(imgs, root: root)
        let session = try store.readManifest(for: id)
        let resolved = try StitchAssembler.resolveGeometry(session, in: folder, strategy: .inputOrder)
        #expect(resolved.keyframes.map(\.index) == [0, 1, 2])
        #expect(resolved.segmentBreaks.isEmpty)
        #expect(resolved.orderAssumed == false)
    }

    @Test func recoverOrInputOrderBadgesWhenRecoveryCannotChain() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        // Two non-overlapping halves in pick order: recovery yields 2 segments → fallback + badge.
        let big = Self.makeSource(width: 120, height: 900)
        let a = big.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 300))!
        let b = big.cropping(to: CGRect(x: 0, y: 600, width: 120, height: 300))!
        let (store, id, folder) = try writeBase([a, b], root: root)
        let session = try store.readManifest(for: id)
        let resolved = try StitchAssembler.resolveGeometry(session, in: folder, strategy: .recoverOrInputOrder)
        #expect(resolved.orderAssumed == true)
        #expect(resolved.keyframes.map(\.index) == [0, 1])   // kept pick order in the fallback
    }

    @Test func mediaImporterWritesResolvableSession() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = SessionStore(containerURL: root)
        let imgs = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)

        let id = try await MediaImporter.write(images: imgs, into: store, strategy: .inputOrder, source: .video, diag: Self.silentDiagnostics)
        let session = try store.readManifest(for: id)
        #expect(session.keyframes.count == 3)
        #expect(session.status == .complete)
        #expect(session.segmentBreaks.isEmpty)
        #expect(session.orderAssumed == false)
        // The raw files exist and are readable at the manifest's dims.
        let folder = store.folder(for: id)
        for kf in session.keyframes {
            let img = try KeyframeIO.readRaw(from: folder.appendingPathComponent(kf.filename), width: kf.pixelWidth, height: kf.pixelHeight)
            #expect(img.width == 120)
        }
    }

    @Test func mediaImporterRejectsSingleImage() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = SessionStore(containerURL: root)
        let one = Self.slices(count: 1, width: 120, sliceH: 360, dy: 140)
        await #expect(throws: MediaImporter.ImportError.self) {
            try await MediaImporter.write(images: one, into: store, strategy: .recoverOrInputOrder, source: .photos, diag: Self.silentDiagnostics)
        }
    }

    @Test func importPhotosProducesReadyCapture() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("app")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let model = CaptureModel(appContainer: app, groupContainer: nil)
        // Pick order is the true scroll order → clean recovery, no badge.
        await model.importPhotos(Self.slices(count: 3, width: 120, sliceH: 360, dy: 140))

        #expect(model.captures.count == 1)
        let capture = try #require(model.captures.first)
        #expect(capture.phase == .ready)
        #expect(capture.orderAssumed == false)
        #expect(try #require(capture.proxy).width == 120)
        // A fresh photo import is a new arrival: it must announce itself so the shell can
        // navigate straight to it.
        #expect(model.pendingResult == capture.id)
    }

    @Test func failedPhotoPlanningCanBeRetriedAfterRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let first = CaptureModel(
            appContainer: root,
            groupContainer: nil,
            sourcePlanner: FixedPhotoPlanner(result: .failure(.disconnected))
        )

        await first.importPhotos([images[1], images[2], images[0]])

        let source = try #require(first.photoSources.first)
        #expect(first.captures.isEmpty)
        #expect(first.pendingResult == nil)
        #expect(source.status == .failed(.disconnected))

        let reopened = CaptureModel(
            appContainer: root,
            groupContainer: nil,
            sourcePlanner: FixedPhotoPlanner(result: .success(Self.recoveredPhotoPlan))
        )
        await reopened.refresh()
        #expect(reopened.photoSources.map(\.id) == [source.id])
        let result = await reopened.retryPhotos(sourceID: source.id)

        #expect(reopened.photoSources.isEmpty)
        let stitch = try #require(reopened.captures.first)
        #expect(stitch.id == source.destinationID)
        #expect(stitch.session.keyframes.map(\.id) == [source.keyframes[2].id, source.keyframes[0].id, source.keyframes[1].id])
        #expect(result == stitch.id)
        #expect(reopened.pendingResult == nil)
    }

    @Test func cancelDuringPhotoPlanningKeepsTheSourceImages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let planner = PausedPhotoPlanner()
        let model = CaptureModel(appContainer: root, groupContainer: nil, sourcePlanner: planner)
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let importing = Task { await model.importPhotos([images[1], images[2], images[0]]) }

        await planner.waitUntilStarted()
        importing.cancel()
        await planner.finish(with: Self.recoveredPhotoPlan)
        await importing.value

        #expect(model.photoSources.count == 1)
        #expect(model.captures.isEmpty)
        #expect(model.pendingResult == nil)
        #expect(model.importError == nil)
    }

    @Test func previewFailureKeepsTheSavedPhotoStitch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let planner = FixedPhotoPlanner(result: .success(Self.recoveredPhotoPlan))
        let model = CaptureModel(appContainer: root, groupContainer: nil, sourcePlanner: planner)
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        await model.importPhotos([images[1], images[2], images[0]])
        let stitch = try #require(model.captures.first)
        let keyframe = try #require(stitch.session.keyframes.first)
        let file = stitch.folder.appendingPathComponent(keyframe.filename)
        let bytes = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)

        let reopened = CaptureModel(appContainer: root, groupContainer: nil, sourcePlanner: planner)
        await reopened.refresh()
        let failedStitch = try #require(reopened.captures.first)
        #expect(failedStitch.id == stitch.id)
        #expect(reopened.photoSources.isEmpty)
        guard case .failed = failedStitch.phase else {
            Issue.record("A failed preview should keep the saved stitch visible")
            return
        }
        #expect(reopened.pendingResult == nil)

        try bytes.write(to: file)
        await reopened.refresh()
        #expect(reopened.captures.first?.phase == .ready)
        #expect(reopened.captures.first?.session.seams == stitch.session.seams)
    }

    @Test func cancelledStagingCannotReplaceTheCurrentImportsSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = PausedPhotoStaging()
        let model = CaptureModel(
            appContainer: root,
            groupContainer: nil,
            sourcePlanner: FixedPhotoPlanner(result: .failure(.disconnected)),
            stagePhotoSource: { store, images in try await staging.stage(store, images: images) }
        )
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let first = Task { await model.importPhotos(images) }
        await staging.waitUntilPaused()
        first.cancel()
        await model.importPhotos(images)
        await staging.resume()
        await first.value

        let failure = try #require(model.photoSources.first { $0.status == .failed(.disconnected) })
        #expect(model.photoSources.count == 2)
        #expect(model.importedPhotoSourceID == failure.id)
    }

    private static var recoveredPhotoPlan: FrozenSourcePlan {
        FrozenSourcePlan(
            orderedInputIndices: [2, 0, 1],
            seams: (0..<2).map { index in
                SourcePlanSeam(fromIndex: index, dx: 0, dy: 140, confidence: 0.9, isLowConfidence: false)
            },
            automaticBars: [],
            orderAssumed: false
        )
    }

    /// Launch/foreground re-assembly of a capture already sitting in app storage — as opposed to
    /// one this `CaptureModel` instance just imported — must leave `pendingResult` untouched, or
    /// every relaunch would navigate straight into whatever capture the user last had open. The
    /// session here is written directly via `SessionStore` (mirroring a prior app run), so this
    /// `refresh()` is the first time this model has ever seen it — exactly the launch scenario.
    @Test func refreshOfAnAlreadyStoredCaptureStaysSilent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        _ = try writeBase(Self.slices(count: 3, width: 120, sliceH: 360, dy: 140), root: root)

        let model = CaptureModel(appContainer: root, groupContainer: nil)
        await model.refresh()

        let capture = try #require(model.captures.first)
        #expect(capture.phase != .processing)   // assemble actually ran, not skipped
        #expect(model.pendingResult == nil)
    }

    /// Post-repair re-assembly via `applyRepair` must also stay silent — saving a repair to a
    /// capture the user is already looking at must not re-navigate to it.
    @Test func repairReassemblyStaysSilent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("app")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let model = CaptureModel(appContainer: app, groupContainer: nil)
        await model.importPhotos(Self.slices(count: 3, width: 120, sliceH: 360, dy: 140))
        let capture = try #require(model.captures.first)
        model.consumePendingResult()

        let opened = try await model.openStitch(capture.id)
        let join = try #require(opened.joins.first)
        _ = try await model.applyRepair(capture.id, revision: opened.revision, batch: StitchRepairBatch(
            joins: [StitchRepairBatch.JoinKey(upper: join.upper, lower: join.lower): .adjust(join.dy - 2)]
        ))

        let seam = model.captures.first?.session.seams.first(where: { $0.fromIndex == join.fromIndex })
        #expect(seam?.provisionalDy == join.dy - 2)
        #expect(model.pendingResult == nil)
    }
}

private struct FixedPhotoPlanner: SourcePlanning {
    let result: Result<FrozenSourcePlan, SourcePlanningError>

    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        try result.get()
    }
}

private actor PausedPhotoPlanner: SourcePlanning {
    private var waitingForPlan: CheckedContinuation<FrozenSourcePlan, Never>?
    private var waitingForStart: CheckedContinuation<Void, Never>?

    func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan {
        await withCheckedContinuation { continuation in
            waitingForPlan = continuation
            waitingForStart?.resume()
            waitingForStart = nil
        }
    }

    func waitUntilStarted() async {
        guard waitingForPlan == nil else { return }
        await withCheckedContinuation { waitingForStart = $0 }
    }

    func finish(with plan: FrozenSourcePlan) {
        waitingForPlan?.resume(returning: plan)
        waitingForPlan = nil
    }
}

private actor PausedPhotoStaging {
    private var first = true
    private var staging: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func stage(_ store: PhotoSourceStore, images: [CGImage]) async throws -> SavedPhotoSource {
        let source = try store.stagePhotos(images)
        if first {
            first = false
            await withCheckedContinuation { continuation in
                staging = continuation
                waiter?.resume()
                waiter = nil
            }
        }
        return source
    }

    func waitUntilPaused() async {
        guard staging == nil else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func resume() {
        staging?.resume()
        staging = nil
    }
}
