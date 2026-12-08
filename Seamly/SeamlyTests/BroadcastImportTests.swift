import Testing
import CoreGraphics
import Foundation
import StitchKit
@testable import Seamly

/// Regression coverage for the app-side half of the broadcast hand-off: a finished session the
/// extension left in the App Group must be imported into app storage on `refresh()`, even on a
/// fresh install where the app's `sessions/` directory does not exist yet.
@MainActor
struct BroadcastImportTests {
    /// A finished session whose frames cannot be read is never dropped: it stays in the App Group
    /// and the scan says so.
    @Test func finishedBroadcastSessionAppearsAfterRefresh() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let groupContainer = root.appendingPathComponent("group", isDirectory: true)
        let appContainer = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        // Fresh install: the app's base container exists, but nothing has created `sessions/` yet.
        try fm.createDirectory(at: appContainer, withIntermediateDirectories: true)

        // Extension side: a finished session with two keyframes (stitchable) sitting in the
        // group. No real pixel bytes behind the keyframe filenames, so it cannot become a set:
        // the broadcast is kept where it is and the person is told, never silently dropped.
        let sessionID = UUID()
        let groupStore = SessionStore(containerURL: groupContainer)
        var session = StitchSession(
            id: sessionID, createdAt: Date(), status: .complete, deviceScale: 2,
            orientation: .portrait
        )
        session.keyframes = [
            Keyframe(filename: "kf-0000.bgra", pixelWidth: 10, pixelHeight: 10, index: 0),
            Keyframe(filename: "kf-0001.bgra", pixelWidth: 10, pixelHeight: 10, index: 1)
        ]
        try groupStore.writeManifest(session)

        let model = CaptureModel(appContainer: appContainer, groupContainer: groupContainer)
        await model.refresh()

        #expect(model.importError == CaptureCondition.sourceMessage(for: .invalidInput, origin: .broadcast))
        #expect(fm.fileExists(atPath: groupStore.manifestURL(in: groupStore.folder(for: sessionID)).path))
        #expect(model.sources.isEmpty)
        #expect(model.captures.isEmpty)
    }

    /// The hero path this whole feature exists for: record a broadcast, background the app,
    /// come back. A session with *real* stitchable pixel bytes (not just a manifest) sitting in
    /// the group container is a genuine new arrival — `refresh()` must set `pendingResult` to
    /// its id once assembly succeeds, so the shell can navigate straight to it. A second
    /// `refresh()`, with nothing new left in the group, must leave `pendingResult` nil once
    /// consumed — the session is now already in app storage, not a fresh arrival.
    @Test func newlyArrivedBroadcastSessionAnnouncesButASecondRefreshStaysSilent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let groupContainer = root.appendingPathComponent("group", isDirectory: true)
        let appContainer = root.appendingPathComponent("app", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: appContainer, withIntermediateDirectories: true)

        // Extension side: a finished session with real, overlapping raw keyframes — genuinely
        // stitchable, so `assemble` succeeds rather than failing on a missing/corrupt file.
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
        await model.refresh()

        let capture = try #require(model.captures.first { $0.id == sessionID })
        #expect(capture.phase == .ready)   // real pixels: assembly actually succeeded
        #expect(model.pendingResult == sessionID)
        model.consumePendingResult()

        // Nothing left in the group this time — the session moved into app storage on the
        // first refresh — so this pass must not re-announce it.
        await model.refresh()
        #expect(model.pendingResult == nil)
    }

    /// Two windows scan the App Group together. When the other window drops the broadcast as
    /// already adopted while this one is still finishing, this window's adoption must stand —
    /// not turn into a read error with its set never stitched.
    @Test func anotherWindowDroppingTheBroadcastAfterThisAdoptionStillAdopts() async throws {
        let (root, broadcast, session) = try Self.groupBroadcast()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = DroppingBroadcastService(container: root.appendingPathComponent("app"), broadcast: broadcast)
        let store = SourceImageStore(containerURL: root.appendingPathComponent("app"), service: service)

        let adoption = try await store.adoptBroadcast(folder: broadcast, session: session)

        guard case .adopted(let saved) = adoption else {
            Issue.record("expected .adopted, got \(adoption)"); return
        }
        #expect(saved.id == session.id)
        #expect(!FileManager.default.fileExists(atPath: broadcast.path))
    }

    /// A broadcast whose folder another window has already taken is that window's, not a
    /// failure to read frames.
    @Test func aBroadcastAnotherWindowAlreadyTookIsAlreadyAdopted() async throws {
        let (root, broadcast, session) = try Self.groupBroadcast()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app")
        let store = SourceImageStore(containerURL: app, service: RustStitchService(appContainer: app))
        try FileManager.default.removeItem(at: broadcast)

        let adoption = try await store.adoptBroadcast(folder: broadcast, session: session)

        guard case .alreadyAdopted = adoption else {
            Issue.record("expected .alreadyAdopted, got \(adoption)"); return
        }
    }

    /// The App Group and the app's container are separate sandboxes. Whatever reason the system
    /// gives for refusing a hard link between them, the frames are copied instead — a refusal
    /// must never fail every broadcast.
    @Test func aRefusedLinkFallsBackToACopy() async throws {
        let (root, broadcast, session) = try Self.groupBroadcast()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("app")
        let store = SourceImageStore(containerURL: app, service: RustStitchService(appContainer: app),
                                     linkFrame: { _, _ in throw CocoaError(.fileWriteNoPermission,
                                                                           userInfo: [NSUnderlyingErrorKey: POSIXError(.EPERM)]) })

        let adoption = try await store.adoptBroadcast(folder: broadcast, session: session)

        guard case .adopted(let saved) = adoption else {
            Issue.record("expected .adopted, got \(adoption)"); return
        }
        #expect(saved.id == session.id)
    }

    /// A finished three-keyframe broadcast in an App Group under a fresh temporary root.
    private static func groupBroadcast() throws -> (root: URL, broadcast: URL, session: StitchSession) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        let groupStore = SessionStore(containerURL: root.appendingPathComponent("group", isDirectory: true))
        let id = UUID()
        let folder = try groupStore.createFolder(for: id)
        var session = StitchSession(id: id, createdAt: Date(), status: .complete, deviceScale: 1,
                                    orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String)
        for (i, image) in SourceImportTests.slices(count: 3, width: 120, sliceH: 360, dy: 140).enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width,
                                              pixelHeight: image.height, index: i))
        }
        try groupStore.writeManifest(session)
        return (root, folder, session)
    }
}

/// Window B, as seen from window A: right after Rust adopts A's set, B's scan finds the
/// broadcast already adopted and removes it from the App Group.
private final class DroppingBroadcastService: ForwardingStitchService, @unchecked Sendable {
    let broadcast: URL

    init(container: URL, broadcast: URL) {
        self.broadcast = broadcast
        super.init(container: container)
    }

    override func adoptSourceSet(staging: URL, set: NewSourceSet) async throws -> SavedSourceImages {
        let saved = try await super.adoptSourceSet(staging: staging, set: set)
        try FileManager.default.removeItem(at: broadcast)
        return saved
    }
}
