import Testing
import CoreGraphics
import Foundation
import StitchKit
import Synchronization
@testable import Seamly

/// `CaptureModel` opening and repairing saved Stitches through Rust, and the app-store gate that
/// orders those calls against Swift deletion and initial publication.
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
                == "This capture changed in another window. Reopen it to review the latest version.")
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

    @Test func deleteWaitsForAnInFlightRepairAndNothingIsRecreated() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let checkpoint = Checkpoint()
        let repairing = CaptureModel(
            appContainer: fixture.container, groupContainer: nil,
            stitchService: SuspendingStitchService(real: RustStitchService(appContainer: fixture.container),
                                                   checkpoint: checkpoint)
        )
        let deleting = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await repairing.refresh()
        await deleting.refresh()
        let coordinator = StitchStoreCoordinator.shared(forAppContainer: fixture.container)

        let opened = try await repairing.openStitch(fixture.id)
        let id = fixture.id, batch = fixture.adjustFirstJoin(to: 200)
        let repair = Task { try await repairing.applyRepair(id, revision: opened.revision, batch: batch) }
        await checkpoint.waitForArrival()

        let deletion = Task { await deleting.delete(id) }
        try await waitUntil { await coordinator.waitingCount(for: id) == 1 }
        #expect(fixture.folderExists, "delete must wait for the repair holding the gate")
        #expect(deleting.captures.contains { $0.id == id })

        checkpoint.release()
        let saved = try await repair.value
        await deletion.value

        #expect(saved.session.seams[0].provisionalDy == 200, "the repair ran before the delete")
        #expect(!fixture.folderExists)
        #expect(!deleting.captures.contains { $0.id == id })
        await #expect(throws: StitchServiceError.notFound) { try await repairing.openStitch(id) }
        #expect(!repairing.captures.contains { $0.id == id }, "a vanished Stitch leaves the list")
        #expect(!fixture.folderExists, "opening must not recreate a deleted Stitch")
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
                             renderPreview: { session, folder in
                                 await gate.pass()
                                 return try await CaptureModel.renderPreview(session, in: folder)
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

    /// The group import moves a finished broadcast into app storage, then resolves, freezes and
    /// rewrites its manifest. An open that arrives meanwhile must wait for that last write.
    @Test func openDuringGroupImportWaitsForTheFrozenManifest() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let group = root.appendingPathComponent("group", isDirectory: true)
        let app = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)

        let id = UUID()
        let groupStore = SessionStore(containerURL: group)
        let groupFolder = try groupStore.createFolder(for: id)
        var broadcast = StitchSession(
            id: id, createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        for (i, image) in MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140).enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: groupFolder.appendingPathComponent(name))
            broadcast.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i))
        }
        try groupStore.writeManifest(broadcast)
        #expect(broadcast.seams.isEmpty, "the extension computes no geometry")

        let importing = CaptureModel(appContainer: app, groupContainer: group)
        let other = CaptureModel(appContainer: app, groupContainer: nil)
        let coordinator = StitchStoreCoordinator.shared(forAppContainer: app)

        // Hold the gate first, so the import and the open queue up behind it in a known order.
        let hold = Checkpoint()
        let holder = Task {
            await coordinator.withExclusiveAccess(to: id) { await hold.arrive() }
        }
        await hold.waitForArrival()
        let refresh = Task { await importing.refresh() }
        try await waitUntil { await coordinator.waitingCount(for: id) == 1 }
        #expect(!importing.isRepairable(id), "a Stitch still being published is not repairable")
        #expect(!other.isRepairable(id), "…in any window")

        let open = Task { try await other.openStitch(id) }
        try await waitUntil { await coordinator.waitingCount(for: id) == 2 }
        hold.release()
        await holder.value

        let opened = try await open.value
        await refresh.value
        let onDisk = try SessionStore(containerURL: app).readManifest(for: id)
        #expect(opened.session == onDisk, "the open saw the final, frozen manifest")
        #expect(opened.session.seams.count == 2)
        #expect(try await RustStitchService(appContainer: app).openStitch(id: id).revision == opened.revision)
        #expect(importing.isRepairable(id))
        #expect(other.captures.first { $0.id == id }?.session == onDisk)
    }

    @Test func videoAndPhotoPublicationHoldTheGateUntilTheFrozenWrite() async throws {
        let fm = FileManager.default
        let app = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: app) }
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let store = SessionStore(containerURL: app)
        let coordinator = StitchStoreCoordinator.shared(forAppContainer: app)
        let id = UUID()

        let hold = Checkpoint()
        let holder = Task { await coordinator.withExclusiveAccess(to: id) { await hold.arrive() } }
        await hold.waitForArrival()
        let images = MediaImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140)
        let write = Task {
            try await MediaImporter.write(images: images, into: store, id: id, strategy: .inputOrder,
                                          source: .video, diag: Diagnostics(containerURL: nil, category: .app))
        }
        try await waitUntil { await coordinator.waitingCount(for: id) == 1 }
        #expect(!fm.fileExists(atPath: store.folder(for: id).path), "nothing is written before the gate")
        let model = CaptureModel(appContainer: app, groupContainer: nil)
        #expect(!model.isRepairable(id))

        let open = Task { try await model.openStitch(id) }
        try await waitUntil { await coordinator.waitingCount(for: id) == 2 }
        hold.release()
        await holder.value

        #expect(try await write.value == id)
        let opened = try await open.value
        #expect(opened.session == (try store.readManifest(for: id)))
        #expect(opened.session.seams.count == 2)
        #expect(model.isRepairable(id))
    }

    // MARK: - Swift readers of a Rust save

    @Test func libraryScanAndRendererUseTheRustSavedStitch() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.remove() }
        let before = try StitchAssembler.composite(fixture.manifest(), in: fixture.folder)
        let a = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await a.refresh()
        let opened = try await a.openStitch(fixture.id)
        let saved = try await a.applyRepair(fixture.id, revision: opened.revision,
                                            batch: fixture.adjustFirstJoin(to: 200))

        // A fresh window lists it through the current Swift scan.
        let fresh = CaptureModel(appContainer: fixture.container, groupContainer: nil)
        await fresh.refresh()
        let listed = try #require(fresh.captures.first { $0.id == fixture.id })
        #expect(listed.session == saved.session)
        #expect(listed.phase == .ready)
        #expect(SessionStore(containerURL: fixture.container).loadAll().first { $0.id == fixture.id } == saved.session)

        // …and the Swift renderer draws the saved offset: join 0 moved 20 px further apart.
        let after = try StitchAssembler.composite(saved.session, in: fixture.folder)
        #expect(after.height - before.height == 200 - CaptureFixture.dy)
        let exported = try await fresh.fullComposite(fixture.id)
        #expect(exported.height == after.height)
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

/// Polls an async condition for up to ten seconds — generous, so a loaded simulator does not
/// flake, and still a recorded failure when it runs out.
@MainActor
private func waitUntil(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<2_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition never became true", sourceLocation: sourceLocation)
}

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

/// A one-shot rendezvous: one side `arrive()`s and suspends until the other `release()`s.
private final class Checkpoint: Sendable {
    private let arrivals = AsyncStream<Void>.makeStream()
    private let releases = AsyncStream<Void>.makeStream()

    func arrive() async {
        arrivals.continuation.yield()
        for await _ in releases.stream { return }
    }

    func waitForArrival() async {
        for await _ in arrivals.stream { return }
    }

    func release() {
        releases.continuation.yield()
    }
}

/// The real Rust service, but `applyRepair` suspends at a checkpoint before reaching Rust —
/// inside the app-store gate, since `CaptureModel` calls it there.
private struct SuspendingStitchService: StitchServicing {
    let real: RustStitchService
    let checkpoint: Checkpoint

    func openStitch(id: UUID) async throws -> OpenedStitch {
        try await real.openStitch(id: id)
    }

    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        await checkpoint.arrive()
        return try await real.applyRepair(id: id, revision: revision, batch: batch)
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
        let source = MediaImportTests.slices(count: Self.count, width: Self.width, sliceH: Self.height, dy: Self.dy)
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
        try store.writeManifest(session)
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
