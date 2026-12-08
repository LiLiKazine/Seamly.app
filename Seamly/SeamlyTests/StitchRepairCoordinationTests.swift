import Testing
import CoreGraphics
import Foundation
import ImageIO
import StitchKit
import Synchronization
@testable import Seamly

/// `CaptureModel` opening, repairing, stitching and deleting through Rust, which orders every save
/// and delete of one item across windows.
///
/// Two `CaptureModel`s on one container stand in for two windows of the app: `AppShell` gives
/// every scene its own model, and they all share the one app container in one process.
@MainActor
struct StitchRepairCoordinationTests {

    // MARK: - Two windows

    @Test func olderRevisionFromAnotherWindowIsRefusedAndTheFirstSaveStands() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        let b = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        await b.refresh()

        let openedA = try await a.openStitch(fixture.id)
        let openedB = try await b.openStitch(fixture.id)
        #expect(openedA.revision == openedB.revision)

        let savedA = try await a.applyRepair(fixture.id, revision: openedA.revision,
                                             batch: fixture.adjustFirstJoin(to: 200))
        #expect(savedA.session.seams[0].provisionalDy == 200)
        #expect(try fixture.manifest() == savedA.session)
        let capturedA = try #require(a.captures.first { $0.id == fixture.id })
        #expect(capturedA.session == savedA.session)
        #expect(capturedA.phase == .ready)

        let beforeB = try #require(b.captures.first { $0.id == fixture.id })
        await #expect(throws: StitchServiceError.staleRevision) {
            try await b.applyRepair(fixture.id, revision: openedB.revision,
                                    batch: fixture.adjustFirstJoin(to: 170))
        }
        #expect(try fixture.manifest() == savedA.session, "the first save must stand")
        let afterB = try #require(b.captures.first { $0.id == fixture.id })
        #expect(afterB.session == beforeB.session, "a refused save must not change the capture")
        #expect(afterB.phase == beforeB.phase)

        // Reopening is how B catches up: the cached capture becomes the saved one.
        let reopenedB = try await b.openStitch(fixture.id)
        #expect(reopenedB == savedA)
        #expect(b.captures.first { $0.id == fixture.id }?.session == savedA.session)
    }

    @Test func staleRevisionAndEveryServiceErrorReadAsPlainEnglish() {
        #expect(CaptureCondition.message(for: StitchServiceError.staleRevision)
                == "This Stitch changed in another window. Reopen it to review the latest version.")
        let secret = "SECRET-DETAIL-\(UUID().uuidString)"
        let errors: [StitchServiceError] = [
            .notFound, .staleRevision, .readFailed(detail: secret), .unreadable(detail: secret),
            .invalidRepair(detail: secret), .writeFailed(detail: secret), .unexpected(detail: secret),
        ]
        for error in errors {
            let message = CaptureCondition.message(for: error)
            #expect(!message.isEmpty)
            #expect(!message.contains(secret), "\(error) leaks its diagnostic detail")
            #expect(!message.contains("Error"), "\(error) leaks a type name: \(message)")
            #expect(message != "Something went wrong and this couldn't be finished.",
                    "\(error) has no wording of its own")
        }
    }

    // MARK: - Delete racing repair

    /// Rust holds a Stitch's lock across a repair save and a delete, so the two have one winner
    /// whichever window issues them (`stitch_deleted_during_save_is_not_found_and_not_recreated`
    /// pins the order inside Rust). From the windows: the delete wins in the end, and nothing
    /// recreates the Stitch.
    @Test func aRepairRacingADeleteNeverRecreatesTheStitch() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let repairing = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        let deleting = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await repairing.refresh()
        await deleting.refresh()
        let opened = try await repairing.openStitch(fixture.id)
        let id = fixture.id, batch = fixture.adjustFirstJoin(to: 200)

        async let repair: StitchServiceError? = {
            do {
                let saved = try await repairing.applyRepair(id, revision: opened.revision, batch: batch)
                #expect(saved.session.seams[0].provisionalDy == 200)
                return nil
            } catch let error as StitchServiceError {
                return error
            } catch {
                Issue.record("unexpected \(error)")
                return nil
            }
        }()
        async let deletion: Void = deleting.delete(id)
        let (refusal, _) = await (repair, deletion)

        // Either the repair saved first and was then deleted, or it found the Stitch gone.
        #expect(refusal == nil || refusal == .notFound)
        #expect(!fixture.folderExists)
        #expect(!deleting.captures.contains { $0.id == id })
        await #expect(throws: StitchServiceError.notFound) { try await repairing.openStitch(id) }
        #expect(!repairing.captures.contains { $0.id == id }, "a vanished Stitch leaves the list")
        #expect(!fixture.folderExists, "opening must not recreate a deleted Stitch")
    }

    /// A set's delete in one window and a stitch of it in another are ordered by Rust's lock on
    /// the set, so they have one winner and never a half: either the delete waits for the stitch
    /// — the Stitch is saved whole and the delete finds the set already gone — or it runs first
    /// and the stitch finds nothing to plan. Never a Stitch missing frames, a set left behind, or a
    /// half-moved folder. Which one wins depends on when Rust's planning worker reaches the
    /// stitch; `delete_racing_stitch_source_has_one_winner` pins both orders inside Rust.
    @Test func deleteFromSecondWindowWaitsForStitchSource() async throws {
        for _ in 0..<4 {
            let root = try TemporaryDirectory()
            defer { root.remove() }
            let frames = SourceImportTests.slices(count: 12, width: 200, sliceH: 800, dy: 300)
            let set = try await SourceImageStore(containerURL: root.url, service: RustStitchService(appContainer: root.url))
                .stage(frames, origin: .broadcast)
            let stitching = CaptureModel(appContainer: root.url, groupContainer: nil)
            let deleting = CaptureModel(appContainer: root.url, groupContainer: nil)
            await stitching.refresh()
            await deleting.refresh()
            #expect(deleting.sources.map(\.id) == [set.id])

            async let stitched = stitching.retrySource(sourceID: set.id)
            async let deletion: Void = deleting.deleteSource(set.id)
            let (stitchID, _) = await (stitched, deletion)

            await deleting.refresh()
            #expect(deleting.sources.isEmpty, "the set is gone either way")
            if let stitchID {
                #expect(stitchID == set.destinationID)
                let saved = try #require(deleting.captures.first { $0.id == stitchID })
                #expect(saved.session.keyframes.map(\.id) == set.keyframes.map(\.id))
                #expect(saved.phase == .ready, "every frame was still there to draw")
            } else {
                #expect(deleting.captures.isEmpty, "a stitch that lost the race saved nothing")
            }
            for folder in ["sessions", "source-images"] {
                let url = root.url.appendingPathComponent(folder, isDirectory: true)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.path)
                #expect(!leftovers.contains { $0.hasPrefix(".") }, "\(folder): \(leftovers)")
            }
        }
    }

    @Test func repairAfterDeleteIsNotFoundAndDoesNotRecreateTheStitch() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        let b = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        await b.refresh()
        let opened = try await a.openStitch(fixture.id)

        await b.delete(fixture.id)
        #expect(!fixture.folderExists)

        await #expect(throws: StitchServiceError.notFound) {
            try await a.applyRepair(fixture.id, revision: opened.revision, batch: fixture.adjustFirstJoin(to: 200))
        }
        #expect(!fixture.folderExists, "repair must never recreate a deleted Stitch")
        #expect(!a.captures.contains { $0.id == fixture.id })
    }

    /// A delete queued in a second window, behind the first window's delete of the same Stitch,
    /// finds the folder already gone. That is the outcome it wanted, not a failure to report.
    @Test func deletingAStitchAnotherWindowAlreadyDeletedIsNotAFailure() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let group = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        defer {
            // Best-effort temp cleanup; a leftover directory cannot affect another test.
            try? FileManager.default.removeItem(at: group)
        }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: group)
        let b = CaptureModel(appContainer: fixture.container, groupContainer: group)
        await a.refresh()
        await b.refresh()

        async let first: Void = a.delete(fixture.id)
        async let second: Void = b.delete(fixture.id)
        _ = await (first, second)

        #expect(!fixture.folderExists)
        #expect(!a.captures.contains { $0.id == fixture.id })
        #expect(!b.captures.contains { $0.id == fixture.id })
        let log = Diagnostics.readAll(containerURL: group)
        #expect(log.contains("refresh: begin"), "the diagnostics file is being written")
        #expect(!log.contains("delete: \(fixture.id.uuidString.prefix(8)) FAILED"), "\(log)")
    }

    /// An arrival's announced render that finishes after a newer session replaced the capture
    /// drops its stale proxy — but the arrival still happened, and the shell must still be told
    /// (`DECISIONS.md [B4]`). The render is held at a checkpoint, so the newer session provably
    /// lands while it is still in flight.
    @Test func anAnnouncedArrivalStillNavigatesWhenItsRenderIsSuperseded() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let gate = RenderGate()
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil,
                             renderPreview: { [container = fixture.container] id in
                                 await gate.pass()
                                 return try await RustStitchService(appContainer: container).renderPreview(id: id)
                             })
        await a.refresh()
        #expect(a.pendingResult == nil, "re-assembly of a stored capture is silent")

        // Another window saves a repair, so A's next open adopts a newer session.
        let b = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await b.refresh()
        let openedB = try await b.openStitch(fixture.id)
        let saved = try await b.applyRepair(fixture.id, revision: openedB.revision,
                                            batch: fixture.adjustFirstJoin(to: 200))

        gate.hold()
        let returned = Flag()
        let id = fixture.id
        let rendering = Task {
            await a.assemble(id, announce: true)
            returned.value = true
        }
        await gate.waitForHeld()
        // The open adopts B's save, then re-assembles silently — that render is held too.
        let opening = Task { try await a.openStitch(id) }
        try await waitUntil { a.captures.first { $0.id == id }?.session == saved.session }
        #expect(!returned.value, "the announced render must still be in flight")
        #expect(a.pendingResult == nil)

        gate.open()
        await rendering.value
        let opened = try await opening.value

        #expect(opened.session == saved.session)
        let capture = try #require(a.captures.first { $0.id == id })
        #expect(capture.session == saved.session)
        #expect(capture.phase == .ready)
        #expect(a.pendingResult == id, "a superseded render still announces its arrival")
    }

    // MARK: - Initial publication

    /// Rust publishes a Stitch in one rename. While a broadcast's set is still being stitched,
    /// another window finds no Stitch at all — never a half-written one — and then the whole one.
    @Test func anOpenDuringAGroupImportSeesNoStitchUntilItIsWhole() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let app = root.url.appendingPathComponent("app", isDirectory: true)
        let group = root.url.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let broadcast = try SourceImportTests.seedBroadcast(
            in: group, images: SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140))
        #expect(broadcast.seams.isEmpty, "the extension computes no geometry")
        let id = broadcast.id

        let service = HeldStitchService(container: app)
        service.holdStitchSource()
        let importing = CaptureModel(appContainer: app, groupContainer: group, stitchService: service)
        let other = CaptureModel(appContainer: app, groupContainer: nil)
        let refresh = Task { await importing.refresh() }
        await service.checkpoint.waitForArrival()

        await other.refresh()
        #expect(other.sources.map(\.id) == [id], "the broadcast is a set until it is stitched")
        await #expect(throws: StitchServiceError.notFound) { try await other.openStitch(id) }

        service.checkpoint.release()
        await refresh.value
        let opened = try await other.openStitch(id)
        #expect(opened.session.seams.count == 2)
        #expect(opened.session.keyframes.map(\.id) == broadcast.keyframes.map(\.id))
        #expect(importing.captures.first { $0.id == id }?.session == opened.session)
        #expect(other.captures.first { $0.id == id }?.session == opened.session)
    }

    /// `-SeamlySeedMisalignedCapture` saves its capture through Rust's own writer, and that
    /// capture still opens on the join the UI test repairs.
    @Test func seededMisalignedCaptureStillReachesRepair() async throws {
        let root = try TemporaryDirectory()
        defer { root.remove() }
        let service = RustStitchService(appContainer: root.url)
        try await DebugSeed.seed(in: root.url, service: service)
        try await DebugSeed.seed(in: root.url, service: service)   // a relaunch replaces it

        let model = CaptureModel(appContainer: root.url, groupContainer: nil)
        await model.refresh()
        #expect(model.sources.isEmpty)
        let capture = try #require(model.captures.first)
        #expect(model.captures.count == 1)
        #expect(capture.id == DebugSeed.id)
        #expect(capture.phase == .ready)
        let opened = try await model.openStitch(capture.id)
        let join = try #require(opened.joins.first)
        #expect(opened.joins.count == 1)
        #expect(join.dy == DebugSeed.storedDy)
        #expect(join.isLowConfidence)
        let first = try #require(capture.findings.first)
        #expect(first.target == .join(join.fromIndex), "the join is the first question")
    }

    // MARK: - Swift readers of a Rust save

    @Test func libraryScanAndRendererUseTheRustSavedStitch() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        let opened = try await a.openStitch(fixture.id)
        let before = opened.placement.totalHeight
        let saved = try await a.applyRepair(fixture.id, revision: opened.revision,
                                            batch: fixture.adjustFirstJoin(to: 200))

        // A fresh window lists it through the current Swift scan.
        let fresh = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await fresh.refresh()
        let listed = try #require(fresh.captures.first { $0.id == fixture.id })
        #expect(listed.session == saved.session)
        #expect(listed.phase == .ready)
        #expect(SessionStore(containerURL: fixture.container).loadAll().first { $0.id == fixture.id } == saved.session)

        // …and Rust draws the saved offset: join 0 moved 20 px further apart, in the placement,
        // the preview and the exported file alike.
        #expect(saved.placement.totalHeight - before == 200 - CaptureFixture.dy)
        #expect(listed.proxy?.height == saved.placement.totalHeight)
        let png = try await fresh.exportPNG(fixture.id)
        defer { try? FileManager.default.removeItem(at: png) /* best-effort temp cleanup */ }
        let source = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let exported = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(exported.height == saved.placement.totalHeight)
    }

    @Test func savedStateSurvivesAPreviewFailure() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        let opened = try await a.openStitch(fixture.id)
        // The repair never reads pixels; the preview does, and now cannot.
        try FileManager.default.removeItem(at: fixture.folder.appendingPathComponent("kf-0002.bgra"))

        let saved = try await a.applyRepair(fixture.id, revision: opened.revision,
                                            batch: fixture.adjustFirstJoin(to: 200))

        #expect(try fixture.manifest() == saved.session, "the save stands on disk")
        let capture = try #require(a.captures.first { $0.id == fixture.id })
        #expect(capture.session == saved.session, "the capture holds the saved session")
        guard case .failed = capture.phase else {
            Issue.record("expected a failed preview, got \(capture.phase)")
            return
        }
    }

    @Test func refusedSaveLeavesTheCaptureUnchanged() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        let opened = try await a.openStitch(fixture.id)
        let before = try #require(a.captures.first { $0.id == fixture.id })
        let bogus = StitchRepairBatch(joins: [StitchRepairBatch.JoinKey(upper: UUID(), lower: UUID()): .confirm])

        do {
            _ = try await a.applyRepair(fixture.id, revision: opened.revision, batch: bogus)
            Issue.record("a batch naming unknown frames must be refused")
        } catch let error as StitchServiceError {
            guard case .invalidRepair = error else {
                Issue.record("expected invalidRepair, got \(error)")
                return
            }
        }
        let after = try #require(a.captures.first { $0.id == fixture.id })
        #expect(after.session == before.session)
        #expect(after.phase == before.phase)
        #expect(after.proxy === before.proxy)
        #expect(try fixture.manifest() == opened.session)
    }
}

// MARK: - Helpers

@MainActor
private final class Flag {
    var value = false
}

/// Holds every preview render at `pass()` while held; `waitForHeld()` returns once one is parked.
private final class RenderGate: Sendable {
    private struct State {
        var holding = false
        var parked: [CheckedContinuation<Void, Never>] = []
        var arrivals: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    func hold() { state.withLock { $0.holding = true } }

    func open() {
        let parked = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.holding = false
            defer { state.parked = [] }
            return state.parked
        }
        parked.forEach { $0.resume() }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let arrivals = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
                guard state.holding else { return nil }
                state.parked.append(continuation)
                defer { state.arrivals = [] }
                return state.arrivals
            }
            guard let arrivals else { return continuation.resume() }
            arrivals.forEach { $0.resume() }
        }
    }

    func waitForHeld() async {
        await withCheckedContinuation { continuation in
            let already = state.withLock { state -> Bool in
                if !state.parked.isEmpty { return true }
                state.arrivals.append(continuation)
                return false
            }
            if already { continuation.resume() }
        }
    }
}

/// A three-frame capture with real pixels in a throwaway app container: join 1 is flagged, and
/// every bar is a confident zero, so it assembles cleanly.
@MainActor
private struct CaptureFixture {
    static let width = 120, height = 300, dy = 180, count = 3

    let container: URL
    let id: UUID
    let folder: URL
    let keyframes: [Keyframe]

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let store = SessionStore(containerURL: container)
        let id = UUID()
        folder = try store.createFolder(for: id)
        let source = SourceImportTests.slices(count: Self.count, width: Self.width, sliceH: Self.height, dy: Self.dy)
        var session = StitchSession(
            id: id, createdAt: Date(timeIntervalSince1970: 0), status: .complete,
            deviceScale: 1, orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        for (index, image) in source.enumerated() {
            let name = String(format: "kf-%04d.bgra", index)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: Self.width, pixelHeight: Self.height, index: index))
        }
        session.seams = (0..<(Self.count - 1)).map {
            Seam(fromIndex: $0, provisionalDy: Self.dy, confidence: $0 == 1 ? 0.2 : 0.9, isLowConfidence: $0 == 1)
        }
        session.keyframeChrome = session.keyframes.map {
            KeyframeChrome(keyframeID: $0.id, automatic: ChromeMeasurement(insets: .zero, confidence: 0.9))
        }
        try store.writeAppStitch(session)
        self.id = id
        self.keyframes = session.keyframes
    }

    var folderExists: Bool { FileManager.default.fileExists(atPath: folder.path) }

    func manifest() throws -> StitchSession {
        try SessionStore(containerURL: container).readManifest(for: id)
    }

    func adjustFirstJoin(to dy: Int) -> StitchRepairBatch {
        StitchRepairBatch(joins: [StitchRepairBatch.JoinKey(upper: keyframes[0].id, lower: keyframes[1].id): .adjust(dy)])
    }

    func remove() {
        // Best-effort temp cleanup; a leftover directory cannot affect another test.
        try? FileManager.default.removeItem(at: container)
    }
}
