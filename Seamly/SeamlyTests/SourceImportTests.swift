import Testing
import CoreGraphics
import Foundation
import StitchKit
import Synchronization
@testable import Seamly

/// Shared synthetic-frame helpers, and every source — photos, video, broadcast — becoming a
/// Source image set and then a Stitch through Rust.
@MainActor
struct SourceImportTests {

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
    /// (store, id, folder).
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
        // A saved Stitch is one chain: every consecutive pair has a seam. `slices` steps 140 px.
        session.seams = (0..<(images.count - 1)).map { Seam(fromIndex: $0, provisionalDy: 140, confidence: 0.9) }
        try store.writeAppStitch(session)
        return (store, id, folder)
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

    @Test func anUnstitchedSetCanBeRetriedAfterRelaunch() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let service = HeldStitchService(container: root.url)
        service.failNextStitchSource(with: StitchServiceError.unexpected(detail: "test"))
        let first = CaptureModel(appContainer: root.url, groupContainer: nil, stitchService: service)

        await first.importPhotos([images[1], images[2], images[0]])

        let source = try #require(first.sources.first)
        #expect(first.captures.isEmpty)
        #expect(first.pendingResult == nil)
        #expect(source.status == .ready)

        let reopened = CaptureModel(appContainer: root.url, groupContainer: nil)
        await reopened.refresh()
        #expect(reopened.sources.map(\.id) == [source.id])
        let result = await reopened.retrySource(sourceID: source.id)

        #expect(reopened.sources.isEmpty)
        let stitch = try #require(reopened.captures.first)
        #expect(stitch.id == source.destinationID)
        // Picked [1, 2, 0]: Rust recovers the scroll order and the frames keep their ids.
        #expect(stitch.session.keyframes.map(\.id) == [source.keyframes[2].id, source.keyframes[0].id, source.keyframes[1].id])
        #expect(result == stitch.id)
        #expect(reopened.pendingResult == nil)
    }

    @Test func failedPlanningKeepsPickerOrderAndFrameIdentitiesOnDisk() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)

        await model.importPhotos(TestFrames.unrelated(count: 3))

        let set = try #require(model.sources.first)
        #expect(model.sources.count == 1)
        #expect(model.captures.isEmpty)
        #expect(set.status == .failed(.disconnected))
        #expect(set.keyframes.map(\.index) == [0, 1, 2])
        #expect(model.importError == CaptureCondition.message(for: SourcePlanningError.disconnected, origin: .photos))

        let relaunched = CaptureModel(appContainer: root.url, groupContainer: nil)
        await relaunched.refresh()
        #expect(relaunched.sources == model.sources)
        for (index, keyframe) in set.keyframes.enumerated() {
            #expect(await relaunched.sourceFrameThumbnail(set, at: index, maxPixelWidth: 60) != nil)
            #expect(keyframe.pixelWidth == 120)
        }
    }

    @Test func cancelBeforePlanningKeepsTheSourceImages() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let service = HeldStitchService(container: root.url)
        service.holdStitchSource()
        let model = CaptureModel(appContainer: root.url, groupContainer: nil, stitchService: service)
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let importing = Task { await model.importPhotos([images[1], images[2], images[0]]) }

        await service.checkpoint.waitForArrival()
        importing.cancel()
        service.checkpoint.release()
        await importing.value

        #expect(model.sources.map(\.status) == [.ready])
        #expect(model.captures.isEmpty)
        #expect(model.pendingResult == nil)
        #expect(model.importError == nil)
    }

    @Test func previewFailureKeepsTheSavedPhotoStitch() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)
        let images = Self.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        await model.importPhotos([images[1], images[2], images[0]])
        let stitch = try #require(model.captures.first)
        let keyframe = try #require(stitch.session.keyframes.first)
        let file = stitch.folder.appendingPathComponent(keyframe.filename)
        let bytes = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)

        let reopened = CaptureModel(appContainer: root.url, groupContainer: nil)
        await reopened.refresh()
        let failedStitch = try #require(reopened.captures.first)
        #expect(failedStitch.id == stitch.id)
        #expect(reopened.sources.isEmpty)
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
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let staging = PausedPhotoStaging()
        let model = CaptureModel(
            appContainer: root.url,
            groupContainer: nil,
            stageSource: { store, images, _ in try await staging.stage(store, images: images) }
        )
        let images = TestFrames.unrelated(count: 3)
        let first = Task { await model.importPhotos(images) }
        await staging.waitUntilPaused()
        first.cancel()
        await model.importPhotos(images)
        await staging.resume()
        await first.value

        let failure = try #require(model.sources.first { $0.status == .failed(.disconnected) })
        #expect(model.sources.count == 2)
        #expect(model.importedSourceID == failure.id)
    }

    // MARK: Rust writes every record

    /// Swift stages pixels; Rust writes the set's record and the Stitch's manifest. A Swift
    /// record anywhere in the app store means a second writer is back.
    @Test func importWritesNoRecordFromSwift() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let app = root.url.appendingPathComponent("app", isDirectory: true)
        let group = root.url.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        _ = try Self.seedBroadcast(in: group, images: TestFrames.unrelated(count: 3))
        let service = StagingInspector(container: app)
        let model = CaptureModel(appContainer: app, groupContainer: group, stitchService: service)

        await model.refresh()
        await model.importPhotos(Self.slices(count: 3, width: 120, sliceH: 360, dy: 140))
        await model.importPhotos(TestFrames.unrelated(count: 2))

        #expect(model.captures.count == 1)
        #expect(model.sources.count == 2)
        let staged = service.stagedFiles
        #expect(staged.count == 3, "every import handed Rust a staged folder")
        for files in staged {
            #expect(!files.isEmpty)
            #expect(files.allSatisfy { $0.hasSuffix(".bgra") }, "Swift staged \(files)")
        }
        // Every record in the store is one of Rust's two, in one of Rust's folders.
        let files = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var records: [String] = []
        for case let url as URL in files where !url.hasDirectoryPath && !url.lastPathComponent.hasSuffix(".bgra") {
            let relative = String(url.standardizedFileURL.path.dropFirst(app.standardizedFileURL.path.count + 1))
            records.append(relative)
        }
        let allowed = records.allSatisfy { path in
            let parts = path.split(separator: "/")
            return parts.count == 3
                && (parts[0] == "sessions" && ["manifest.json", "profile.icc"].contains(parts[2])
                    || parts[0] == "source-images" && ["record.json", "profile.icc"].contains(parts[2]))
        }
        #expect(allowed, "\(records)")
        #expect(records.filter { $0.hasSuffix("manifest.json") }.count == 1)
        #expect(records.filter { $0.hasSuffix("record.json") }.count == 2)
    }

    // MARK: Staging

    @Test func mixedColorSpacesBecomeOneSRGBSetWithConvertedPixels() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let store = SourceImageStore(containerURL: root.url, service: RustStitchService(appContainer: root.url))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let set = try await store.stage(try Self.flat([sRGB, displayP3, sRGB]), origin: .photos)

        #expect(set.colorSpaceName == CGColorSpace.sRGB as String)
        let p3Color = try #require(CGColor(colorSpace: displayP3, components: [0.3, 0.5, 0.7, 1]))
        let converted = try #require(p3Color.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        let pixels = try Data(contentsOf: store.keyframeURL(set.keyframes[1], sourceID: set.id))
        for (component, byte) in zip(converted.prefix(3).reversed(), pixels.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 2)
        }
        let folder = store.keyframeURL(set.keyframes[0], sourceID: set.id).deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!names.contains { $0.contains(".srgb.") }, "an sRGB set needs no matching copies")
    }

    /// A Display P3 set keeps its own pixels for drawing and gets an sRGB copy of each frame for
    /// planning, which only matches in sRGB.
    @Test func aDisplayP3SetKeepsItsPixelsAndGetsSRGBMatchingCopies() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let store = SourceImageStore(containerURL: root.url, service: RustStitchService(appContainer: root.url))
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let set = try await store.stage(try Self.flat([displayP3, displayP3]), origin: .photos)

        #expect(set.colorSpaceName == CGColorSpace.displayP3 as String)
        let folder = store.keyframeURL(set.keyframes[0], sourceID: set.id).deletingLastPathComponent()
        let own = try Data(contentsOf: folder.appendingPathComponent("kf-0000.bgra"))
        let matching = try Data(contentsOf: folder.appendingPathComponent("kf-0000.srgb.bgra"))
        // BGRA: the frame keeps its own P3 components, unconverted.
        for (component, byte) in zip([0.7, 0.5, 0.3], own.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 1)
        }
        let p3Color = try #require(CGColor(colorSpace: displayP3, components: [0.3, 0.5, 0.7, 1]))
        let converted = try #require(p3Color.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        for (component, byte) in zip(converted.prefix(3).reversed(), matching.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 2)
        }
        let profile = try Data(contentsOf: folder.appendingPathComponent("profile.icc"))
        #expect(profile == displayP3.copyICCData() as Data?)
    }

    @Test func uniformGrayscaleIsStoredAsRGBWithItsConvertedLuminance() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let store = SourceImageStore(containerURL: root.url, service: RustStitchService(appContainer: root.url))
        let gray = try #require(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let grayColor = try #require(CGColor(colorSpace: gray, components: [0.35, 1]))
        let context = try #require(CGContext(data: nil, width: 8, height: 16, bitsPerComponent: 8,
                                             bytesPerRow: 8, space: gray,
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(grayColor)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
        let image = try #require(context.makeImage())
        let source = try await store.stage([image, image], origin: .photos)

        #expect(source.colorSpaceName == CGColorSpace.sRGB as String)
        let bytes = try Data(contentsOf: store.keyframeURL(source.keyframes[0], sourceID: source.id))
        let converted = try #require(grayColor.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components)
        #expect(bytes.count == 8 * 16 * 4)
        for (component, byte) in zip(converted.prefix(3).reversed(), bytes.prefix(3)) {
            #expect(abs(Int((component * 255).rounded()) - Int(byte)) <= 2)
        }
    }

    @Test func aFailedStageLeavesNothingBehind() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let store = SourceImageStore(containerURL: root.url, service: RustStitchService(appContainer: root.url))
        let images = Self.slices(count: 2, width: 120, sliceH: 360, dy: 140)
        let id = UUID()
        _ = try await store.stage(images, origin: .photos, id: id)

        await #expect(throws: StitchServiceError.alreadyExists) {
            try await store.stage(images, origin: .photos, id: id)
        }
        let staging = root.url.appendingPathComponent("staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    // MARK: Every source becomes a Source image set first

    @Test func disconnectedVideoLeavesAFailedSourceSet() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)

        await model.importFrames(TestFrames.unrelated(count: 3), origin: .video)

        #expect(model.captures.isEmpty)
        let set = try #require(model.sources.first)
        #expect(model.sources.count == 1)
        #expect(set.origin == .video)
        #expect(set.status == .failed(.disconnected))
    }

    @Test func disconnectedBroadcastLeavesAFailedSourceSetAndIsNotReimported() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let app = root.url.appendingPathComponent("app", isDirectory: true)
        let group = root.url.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcast = try Self.seedBroadcast(in: group, images: TestFrames.unrelated(count: 3))

        let model = CaptureModel(appContainer: app, groupContainer: group)
        await model.refresh()
        await model.refresh()
        let relaunched = CaptureModel(appContainer: app, groupContainer: group)
        await relaunched.refresh()

        // The App Group folder is consumed exactly once: one set, never re-adopted.
        #expect(!FileManager.default.fileExists(atPath: SessionStore(containerURL: group).folder(for: broadcast.id).path))
        #expect(model.captures.isEmpty)
        for sources in [model.sources, relaunched.sources] {
            let set = try #require(sources.first)
            #expect(sources.count == 1)
            #expect(set.origin == .broadcast)
            #expect(set.status == .failed(.disconnected))
            #expect(set.id == broadcast.id)
            #expect(set.destinationID == broadcast.id)
            #expect(set.keyframes.map(\.id) == broadcast.keyframes.map(\.id))
        }
    }

    /// A broadcast the scan adopted but could not remove from the App Group (the app was killed
    /// in between) is dropped by the next scan, not adopted twice.
    @Test func aBroadcastAdoptedButNotRemovedIsDroppedNotDuplicated() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let app = root.url.appendingPathComponent("app", isDirectory: true)
        let group = root.url.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcast = try Self.seedBroadcast(in: group, images: TestFrames.unrelated(count: 3))
        let leftover = root.url.appendingPathComponent("leftover", isDirectory: true)
        let groupFolder = SessionStore(containerURL: group).folder(for: broadcast.id)
        try FileManager.default.copyItem(at: groupFolder, to: leftover)

        let model = CaptureModel(appContainer: app, groupContainer: group)
        await model.refresh()
        try FileManager.default.moveItem(at: leftover, to: groupFolder)
        await model.refresh()

        #expect(!FileManager.default.fileExists(atPath: groupFolder.path))
        #expect(model.sources.map(\.id) == [broadcast.id])
        #expect(model.lastPickupWasEmpty == false)
    }

    @Test func aBroadcastBecomesAStitchThatKeepsItsId() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let app = root.url.appendingPathComponent("app", isDirectory: true)
        let group = root.url.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcast = try Self.seedBroadcast(in: group, images: Self.slices(count: 3, width: 120, sliceH: 360, dy: 140))

        let model = CaptureModel(appContainer: app, groupContainer: group)
        await model.refresh()

        #expect(model.sources.isEmpty)
        #expect(model.captures.map(\.id) == [broadcast.id])
        let session = try #require(model.captures.first?.session)
        #expect(session.seams.map(\.provisionalDy) == [140, 140])
        #expect(session.keyframes.map(\.id) == broadcast.keyframes.map(\.id))
        #expect(model.pendingResult == broadcast.id)
    }

    @Test func successfulVideoReplacesItsSourceSetWithAStitch() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)

        await model.importFrames(Self.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .video)

        #expect(model.sources.isEmpty)
        let stitch = try #require(model.captures.first)
        #expect(model.captures.count == 1)
        #expect(stitch.session.seams.map(\.provisionalDy) == [140, 140])
        #expect(!stitch.session.orderAssumed)
        #expect(model.pendingResult == stitch.id)
    }

    /// A finished broadcast as the extension leaves it in the App Group: raw keyframes plus its
    /// manifest, and no geometry.
    static func seedBroadcast(in group: URL, images: [CGImage]) throws -> StitchSession {
        let store = SessionStore(containerURL: group)
        let id = UUID()
        let folder = try store.createFolder(for: id)
        var session = StitchSession(id: id, createdAt: Date(), status: .complete, deviceScale: 3,
                                    orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String)
        for (i, image) in images.enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i))
        }
        try store.writeManifest(session)
        return session
    }

    /// Flat frames of one colour, 80 px tall, each drawn in its own colour space.
    private static func flat(_ spaces: [CGColorSpace]) throws -> [CGImage] {
        try zip([42, 40, 41], spaces).map { width, space in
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

/// Records the files in every folder Swift hands Rust for adoption.
private final class StagingInspector: ForwardingStitchService, @unchecked Sendable {
    private let staged = Mutex<[[String]]>([])

    var stagedFiles: [[String]] { staged.withLock { $0 } }

    override func adoptSourceSet(staging: URL, set: NewSourceSet) async throws -> SavedSourceImages {
        let files = try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted()
        staged.withLock { $0.append(files) }
        return try await super.adoptSourceSet(staging: staging, set: set)
    }
}

private actor PausedPhotoStaging {
    private var first = true
    private var staging: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func stage(_ store: SourceImageStore, images: [CGImage]) async throws -> SavedSourceImages {
        let source = try await store.stage(images, origin: .photos)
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
