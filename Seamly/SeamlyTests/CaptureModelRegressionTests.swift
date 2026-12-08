import Testing
import CoreGraphics
import Foundation
import ImageIO
import StitchKit
import Synchronization
@testable import Seamly

/// Regression coverage for defects found across two rounds of review of the `HomeView` shell
/// (Task 7): the "stitching…" busy signal getting stuck (or never appearing at all), an
/// empty-pickup nudge silently dropped on a second occurrence (including the case where a
/// second `refresh()` pass sees an already-emptied group), and two triggers racing `refresh()`
/// concurrently.
@MainActor
struct CaptureModelRegressionTests {

    /// `isAssemblingNewArrival` must reflect *actual* in-flight work, not a scan of every
    /// capture's `phase`. `reload()` (invoked by every import, via `runImport`) picks up every
    /// session sitting on disk and marks each one it doesn't already know `.processing` —
    /// without assembling any of them, since only the importing call's own new id is assembled.
    /// A naive "any capture is `.processing`" signal reads busy from that point on, permanently
    /// covering home behind an overlay with no escape but backgrounding the app.
    ///
    /// This must constrain *both* directions: deleting the `arrivalAssemblyCount` increment/
    /// decrement pair entirely would leave the signal permanently `false` (an overlay that
    /// never appears at all) and still pass an assertion that only checks it eventually clears
    /// — so this also asserts it reports busy *while genuinely assembling*, not just that it
    /// settles back to `false` afterwards.
    @Test func arrivalAssemblyReportsBusyOnlyForGenuineWorkNotAStrayFailedCapture() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("app")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let model = CaptureModel(appContainer: app, groupContainer: nil)

        // Seed a capture that will fail to assemble: a manifest whose keyframe files don't
        // exist on disk (mirrors `BroadcastImportTests`' "no real pixel bytes" setup), so Rust's
        // preview fails and the capture lands at `.failed`.
        let store = SessionStore(containerURL: app)
        let failingID = UUID()
        _ = try store.createFolder(for: failingID)
        var failing = StitchSession(
            id: failingID, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        failing.keyframes = [
            Keyframe(filename: "missing-0.bgra", pixelWidth: 10, pixelHeight: 10, index: 0),
            Keyframe(filename: "missing-1.bgra", pixelWidth: 10, pixelHeight: 10, index: 1)
        ]
        failing.seams = [Seam(fromIndex: 0, provisionalDy: 5, confidence: 0.9)]
        try store.writeAppStitch(failing)

        await model.refresh()   // assembles the seeded session; it fails (files don't exist)
        let phaseAfterSeed = try #require(model.captures.first { $0.id == failingID }).phase
        guard case .failed = phaseAfterSeed else {
            Issue.record("expected the seeded capture to fail assembly, got \(phaseAfterSeed)")
            return
        }

        // Seed a second, real capture straight onto disk — not yet assembled. Writing it
        // directly (not through an import) keeps this test from also depending on planning, a
        // separate cost unrelated to what's under test here.
        let arrivingID = UUID()
        let arrivingFolder = try store.createFolder(for: arrivingID)
        var arriving = StitchSession(
            id: arrivingID, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        let bigImages = SourceImportTests.slices(count: 6, width: 600, sliceH: 2000, dy: 1400)
        for (i, image) in bigImages.enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: arrivingFolder.appendingPathComponent(name))
            arriving.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i))
        }
        arriving.seams = (0..<(bigImages.count - 1)).map { Seam(fromIndex: $0, provisionalDy: 1400, confidence: 0.9) }
        try store.writeAppStitch(arriving)

        // A real, unrelated photo import — a genuine new arrival. `reload()` (inside
        // `importPhotos`) picks up *both* stray sessions now sitting on disk — the failed one
        // and the large one just seeded above — marking each `.processing` without assembling
        // either; only this call's own new id gets `assemble(..., announce: true)`.
        await model.importPhotos(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140))

        // Confirm the premise this test guards against actually holds, so the assertions below
        // are meaningful and not vacuous: the second seeded session really is sitting there
        // `.processing` with nothing assembling it. (The failed one keeps its failure — see
        // `aFailedCaptureIsNotRelabelledProcessingByAnUnrelatedImport` — so it no longer
        // contributes to the naive signal, but it must still not be touched.)
        let strayCapture = try #require(model.captures.first { $0.id == failingID })
        #expect(strayCapture.phase == phaseAfterSeed)
        #expect(strayCapture.proxy == nil)
        let arrivingBeforeAssembly = try #require(model.captures.first { $0.id == arrivingID })
        #expect(arrivingBeforeAssembly.phase == .processing)
        #expect(arrivingBeforeAssembly.proxy == nil)
        let anyCaptureProcessing = model.captures.contains { $0.phase == .processing }
        #expect(anyCaptureProcessing)   // the naive "any .processing" signal reads busy here

        // Nothing is genuinely in flight yet — the small import above already finished, and
        // the large capture above has only been *seeded*, not assembled.
        #expect(model.isAssemblingNewArrival == false)

        // Now exercise the true direction: actually assemble the second capture as a new
        // arrival, and confirm the flag reports busy *while it's really working* — not just
        // that it eventually clears (deleting the increment/decrement pair entirely would leave
        // it permanently `false` and still pass a clears-eventually-only assertion).
        //
        // What makes that observable is *not* a slow composite — this session has no seams, so
        // `Compositor.refineSeams` maps over nothing and takes the cheap path. It is that
        // `assemble` is `@MainActor` and raises the counter **synchronously, before its first
        // suspension point** (the `await` on the detached composite). So the flag is already up
        // the moment the child task starts running, rather than being set somewhere inside the
        // pixel work where a poll could slip past it; the loop below only has to yield the main
        // actor once so the child can begin.
        async let arrivalAssembly: Void = model.assemble(arrivingID, announce: true)
        var observedBusy = false
        for _ in 0..<2000 {
            if model.isAssemblingNewArrival { observedBusy = true; break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(observedBusy)

        await arrivalAssembly
        #expect(model.isAssemblingNewArrival == false)   // and clear again once it's done
    }

    /// A capture that failed to assemble must **stay** failed when an unrelated import runs.
    ///
    /// `reload()` runs on every import and used to demote every not-yet-`.ready` capture to
    /// `.processing` — but `runImport` only assembles its own new id, so the failed capture was
    /// left labelled "working on it" with nothing working on it. `ResultView` derives what it
    /// shows from exactly this phase, so opening that capture from the recents strip showed
    /// "Putting it together…" forever: no image, no export bar, no error, and nothing to do but
    /// background the app.
    @Test func aFailedCaptureIsNotRelabelledProcessingByAnUnrelatedImport() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let model = CaptureModel(appContainer: app, groupContainer: nil)

        // A manifest whose keyframe files don't exist, so Rust's preview fails.
        let store = SessionStore(containerURL: app)
        let failingID = UUID()
        _ = try store.createFolder(for: failingID)
        var failing = StitchSession(
            id: failingID, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        failing.keyframes = [
            Keyframe(filename: "missing-0.bgra", pixelWidth: 10, pixelHeight: 10, index: 0),
            Keyframe(filename: "missing-1.bgra", pixelWidth: 10, pixelHeight: 10, index: 1)
        ]
        failing.seams = [Seam(fromIndex: 0, provisionalDy: 5, confidence: 0.9)]
        try store.writeAppStitch(failing)

        await model.refresh()
        let failedPhase = try #require(model.captures.first { $0.id == failingID }).phase
        guard case .failed = failedPhase else {
            Issue.record("expected the seeded capture to fail assembly, got \(failedPhase)")
            return
        }

        // An unrelated import: a different capture entirely, which never touches the failed one.
        await model.importPhotos(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140))

        let after = try #require(model.captures.first { $0.id == failingID })
        #expect(after.phase == failedPhase, "an unrelated import relabelled a failed capture")
    }

    /// When two captures arrive in the same pass, the **newest** must win the navigation.
    ///
    /// `captures` is newest-first and `pendingResult` is last-write-wins, so assembling them in
    /// stored order silently handed the result screen to the *older* one — and since
    /// `consumePendingResult()` clears the trigger, the capture the user just made was never
    /// pushed at all.
    @Test func theNewestOfTwoSimultaneousArrivalsWinsTheResultScreen() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let groupContainer = root.appendingPathComponent("group", isDirectory: true)
        let appContainer = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: appContainer, withIntermediateDirectories: true)

        let groupStore = SessionStore(containerURL: groupContainer)
        let images = SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)

        func seed(id: UUID, createdAt: Date) throws {
            let folder = try groupStore.createFolder(for: id)
            var session = StitchSession(
                id: id, createdAt: createdAt, status: .complete, deviceScale: 1,
                orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
            )
            for (i, image) in images.enumerated() {
                let name = String(format: "kf-%04d.bgra", i)
                try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
                session.keyframes.append(
                    Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i)
                )
            }
            try groupStore.writeManifest(session)
        }

        // Both finished while the app was backgrounded, so one scan picks up both.
        let newerID = UUID(), olderID = UUID()
        let now = Date()
        try seed(id: olderID, createdAt: now.addingTimeInterval(-600))
        try seed(id: newerID, createdAt: now)

        let model = CaptureModel(appContainer: appContainer, groupContainer: groupContainer)
        await model.refresh()

        #expect(model.captures.count == 2)
        #expect(model.pendingResult == newerID, "the older arrival won the result screen")
    }

    /// `lastPickupWasEmpty` is an event ("a pickup was just empty"), not a level. Two
    /// consecutive empty pickups must each be independently observable — a second `true`
    /// written over an unconsumed `true` is not a change, so a view driven by `.onChange`
    /// would silently drop the second nudge entirely. `consumeLastPickupWasEmpty()` (mirroring
    /// `consumePendingResult()`) re-arms it.
    @Test func emptyPickupReannouncesAfterConsumption() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("app")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let model = CaptureModel(appContainer: app, groupContainer: nil)
        // A single photo: staging rejects fewer than two as insufficient input.
        let single = SourceImportTests.slices(count: 1, width: 120, sliceH: 360, dy: 140)

        await model.importPhotos(single)
        #expect(model.lastPickupWasEmpty == true)

        model.consumeLastPickupWasEmpty()
        #expect(model.lastPickupWasEmpty == false)

        await model.importPhotos(single)   // a second, independent empty pickup
        #expect(model.lastPickupWasEmpty == true)   // must be observable again, not swallowed
    }

    /// `performRefresh` must only ever *raise* `lastPickupWasEmpty`, never clear it —
    /// `consumeLastPickupWasEmpty()` is the only place that may clear it. The coalescing loop
    /// added for the concurrent-`refresh()` fix guarantees a second pass runs immediately behind
    /// the first on the exact Control Center path: one pass discards an empty session and sets
    /// the flag `true`; the very next pass scans the now-emptied group and computes `sawEmpty
    /// == false`. An unconditional assignment in `performRefresh` would let that second, empty
    /// pass silently overwrite the first pass's still-unconsumed `true` before the shell ever
    /// observed it — this reproduces that exact two-pass sequence directly (no timing needed).
    @Test func emptyPickupSurvivesASecondRefreshPassThatSeesNothing() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let groupContainer = root.appendingPathComponent("group", isDirectory: true)
        let appContainer = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: appContainer, withIntermediateDirectories: true)

        // A finalized session with a single keyframe: `hasStitchableContent` is false, so the
        // first `refresh()` discards it and reports an empty pickup.
        let sessionID = UUID()
        let groupStore = SessionStore(containerURL: groupContainer)
        var session = StitchSession(
            id: sessionID, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        session.keyframes = [Keyframe(filename: "kf-0000.bgra", pixelWidth: 10, pixelHeight: 10, index: 0)]
        try groupStore.writeManifest(session)

        let model = CaptureModel(appContainer: appContainer, groupContainer: groupContainer)

        await model.refresh()   // pass 1: discards the single-keyframe session, sees it empty
        #expect(model.lastPickupWasEmpty == true)

        await model.refresh()   // pass 2: nothing left in the group — this pass's own sawEmpty is false
        #expect(model.lastPickupWasEmpty == true)   // must survive; only consume may clear it
    }

    /// Both the `scenePhase` transition and the Darwin "broadcast finished" notification call
    /// `refresh()`, deliberately — a Control Center stop doesn't fire `scenePhase`. A Control
    /// Center stop can fire both within milliseconds of each other, so two unserialized scans
    /// race `importFromGroup()`'s `moveItem` for the same session: the loser throws (its
    /// `moveItem` source is already gone) and that failure is only logged, not surfaced, so the
    /// capture still ends up imported exactly once regardless — but the spurious failure log
    /// for a session that in fact imported fine is real, avoidable damage. An in-flight guard
    /// means the second call never touches the group scan while the first still owns it.
    @Test func concurrentRefreshesDoNotRaceTheGroupImport() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let groupContainer = root.appendingPathComponent("group", isDirectory: true)
        let appContainer = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: appContainer, withIntermediateDirectories: true)

        let sessionID = UUID()
        let groupStore = SessionStore(containerURL: groupContainer)
        let folder = try groupStore.createFolder(for: sessionID)
        var session = StitchSession(
            id: sessionID, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        let images = SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        for (i, image) in images.enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i))
        }
        try groupStore.writeManifest(session)

        let model = CaptureModel(appContainer: appContainer, groupContainer: groupContainer)

        // The exact Control Center race: two triggers call `refresh()` within milliseconds of
        // each other. `async let` fires them concurrently rather than sequentially.
        async let first: Void = model.refresh()
        async let second: Void = model.refresh()
        _ = await (first, second)

        #expect(model.captures.count == 1)
        let capture = try #require(model.captures.first { $0.id == sessionID })
        #expect(capture.phase == .ready)

        let shortID = sessionID.uuidString.prefix(8)
        let log = Diagnostics.readAll(containerURL: groupContainer)
        #expect(!log.contains("\(shortID) FAILED to import"))
    }

    // MARK: Home opens on the newest item, of either kind

    @Test func newestItemIsAFailedSourceSetWhenItIsNewer() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        // Saved dates are whole seconds, so the later import is dated a moment on.
        let later = Date().addingTimeInterval(5)
        let model = CaptureModel(appContainer: root.url, groupContainer: nil, stageSource: { store, images, origin in
            try await store.stage(images, origin: origin, createdAt: origin == .photos ? later : Date())
        })

        await model.importFrames(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .video)
        let stitch = try #require(model.captures.first)
        await model.importFrames(TestFrames.unrelated(count: 3), origin: .photos)
        let set = try #require(model.sources.first)

        #expect(model.newestItem?.id == set.id)
        guard case .source(let newest) = model.newestItem else {
            Issue.record("newest item is not the failed set: \(String(describing: model.newestItem))")
            return
        }
        #expect(newest.status == .failed(.disconnected))
        #expect(model.newestItem?.id != stitch.id)
    }

    @Test func newestItemIsTheStitchOnceTheSetIsStitched() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let service = HeldStitchService(container: root.url)
        service.failNextStitchSource(with: StitchServiceError.unexpected(detail: "test"))
        let model = CaptureModel(appContainer: root.url, groupContainer: nil, stitchService: service)

        await model.importFrames(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .photos)
        let set = try #require(model.sources.first)
        #expect(model.newestItem?.id == set.id)

        let stitchID = try #require(await model.retrySource(sourceID: set.id))

        #expect(model.sources.isEmpty)
        #expect(model.newestItem?.id == stitchID)
        guard case .stitch = model.newestItem else {
            Issue.record("newest item is not the Stitch: \(String(describing: model.newestItem))")
            return
        }
    }

    @Test func deletingASourceSetRemovesItFromDiskAndHome() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)

        await model.importFrames(TestFrames.unrelated(count: 3), origin: .photos)
        let set = try #require(model.sources.first)
        await model.deleteSource(set.id)

        #expect(model.sources.isEmpty)
        #expect(model.newestItem == nil)
        let relaunched = CaptureModel(appContainer: root.url, groupContainer: nil)
        await relaunched.refresh()
        #expect(relaunched.sources.isEmpty)
        let folder = root.url.appendingPathComponent("source-images/\(set.id.uuidString)")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// A preview that fails is a display problem, not a lost capture: the Stitch stays saved and
    /// listed, and the next assembly draws it.
    @Test func previewFailureLeavesTheStitchSavedAndRetryable() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let service = RustStitchService(appContainer: root.url)
        let failing = Mutex(true)
        let model = CaptureModel(appContainer: root.url, groupContainer: nil, stitchService: service,
                                 renderPreview: { id in
                                     if failing.withLock({ $0 }) {
                                         throw StitchServiceError.renderFailed(detail: "test")
                                     }
                                     return try await service.renderPreview(id: id)
                                 })

        await model.importFrames(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .photos)
        let capture = try #require(model.captures.first)
        guard case .failed = capture.phase else {
            Issue.record("a failed preview must show as failed, not \(capture.phase)")
            return
        }
        #expect(capture.proxy == nil)
        #expect(try service.listLibrary().stitches.map(\.session.id) == [capture.id], "still saved")

        failing.withLock { $0 = false }
        await model.assemble(capture.id)

        let ready = try #require(model.captures.first { $0.id == capture.id })
        #expect(ready.phase == .ready)
        let proxy = try #require(ready.proxy)
        #expect(proxy.width == ready.placement.width)
        #expect(proxy.height == ready.placement.totalHeight)
    }

    @Test func exportPNGWritesATaggedFile() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let model = CaptureModel(appContainer: root.url, groupContainer: nil)
        await model.importFrames(SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140), origin: .photos)
        let capture = try #require(model.captures.first)

        let url = try await model.exportPNG(capture.id)
        defer { try? FileManager.default.removeItem(at: url) /* best-effort temp cleanup */ }

        #expect(url.pathExtension == "png")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == capture.placement.width)
        #expect(image.height == capture.placement.totalHeight)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData())
        #expect(image.colorSpace?.copyICCData() == sRGB, "tagged with the Stitch's own profile")
    }
}
