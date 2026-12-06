import CoreGraphics
import Foundation
import Observation
import StitchKit

/// One stored capture — a session on disk plus its derived display state.
@MainActor
struct Capture: Identifiable {
    enum Phase: Equatable {
        case processing
        case ready
        case failed(String)
    }

    let session: StitchSession
    let folder: URL
    var phase: Phase = .processing
    /// Downscaled proxy for on-screen display (never the full-res stitch).
    var proxy: CGImage?

    /// The composite's layout, walked ONCE per capture value rather than per property read.
    ///
    /// `placement` was computed, and `pixelSize`, `findings`, `flaggedCount`, `gapCount` and
    /// `displayMarks` each re-derived it — so one `ReviewScreen` body pass walked the manifest
    /// about nine times, on the main actor, and a pinch did that on every gesture tick because
    /// `zoom` is `@State`. Each walk sorts the keyframes and resolves chrome per frame.
    ///
    /// Storing it is safe precisely because `session` is a `let`: a capture value's geometry
    /// cannot change under it, and any real change builds a new `Capture`. There is nothing to
    /// invalidate.
    let placement: Placement

    init(session: StitchSession, folder: URL, phase: Phase = .processing, proxy: CGImage? = nil) {
        self.session = session
        self.folder = folder
        self.phase = phase
        self.proxy = proxy
        self.placement = Compositor(refinementDelta: 0).placement(session)
    }

    var id: UUID { session.id }
    /// Scroll order used the input-order fallback for Photos or broadcast rather than recovery.
    var orderAssumed: Bool { session.orderAssumed }
}

/// The source of truth for captures. Scans the App Group on launch and foreground, imports
/// finished sessions into app storage, drives assembly, and composites for export.
///
/// Publishes saved stitches and retryable source image sets for the SwiftUI screens.
/// Heavy work runs off the main actor.
@MainActor
@Observable
final class CaptureModel {
    private(set) var captures: [Capture] = []
    private(set) var photoSources: [SavedPhotoSource] = []
    private(set) var activePhotoSourceIDs: Set<UUID> = []
    private(set) var importedPhotoSourceID: UUID?
    /// Set when the most recent pickup produced nothing stitchable, for a friendly nudge.
    private(set) var lastPickupWasEmpty = false
    /// 0…1 while a video import decodes; nil when idle. Drives a determinate progress view.
    private(set) var importProgress: Double?
    /// Set when the most recent import failed, for a user-visible message.
    private(set) var importError: String?
    /// Set when a capture that just **arrived** — a fresh App Group pickup, a photo import, or
    /// a video import — finishes assembling (successfully or not), so the shell can navigate
    /// straight to it. Deliberately *not* set by launch/foreground re-assembly of captures
    /// already on disk (`refresh()`'s re-assemble loop) or by post-edit re-assembly
    /// (`update(_:)`) — either would re-push a screen the user already dismissed or is
    /// already looking at. **Must** be cleared via `consumePendingResult()` once consumed —
    /// otherwise navigating back re-pushes the same destination and the user is trapped.
    private(set) var pendingResult: UUID?

    /// True while a **new arrival** is being assembled — a fresh App Group pickup, a photo
    /// import, or a decoded video import. This is deliberately *not* "any capture whose phase
    /// is `.processing`": `reload()` (called from every import) picks up every session sitting
    /// on disk, including ones nothing is going to assemble on this pass — such a capture isn't
    /// being worked on, so counting it would leave a caller's "stitching…" overlay stuck open
    /// indefinitely, and counting the ordinary launch/foreground re-assembly of already-known
    /// captures would show that overlay for work the user never asked for. A counter, not a
    /// `Bool`, so an import racing a Group refresh's own announced assembly doesn't have one's
    /// completion clear a flag the other still needs set.
    private var arrivalAssemblyCount = 0
    var isAssemblingNewArrival: Bool { arrivalAssemblyCount > 0 }

    private let appStore: SessionStore
    private let photoSourceStore: PhotoSourceStore
    private let photoImportWorkflow: PhotoImportWorkflow
    private let stagePhotoSource: @Sendable (PhotoSourceStore, [CGImage]) async throws -> SavedPhotoSource
    private var photoImportAttemptID: UUID?
    private let groupStore: SessionStore?
    private let groupContainer: URL?
    private let diag: Diagnostics
    /// Rust's saved-Stitch use cases. Every call goes through `coordinator`'s gate.
    private let stitchService: any StitchServicing
    /// Shared with every other `CaptureModel` (window) on this app store; see
    /// `StitchStoreCoordinator`.
    private let coordinator: StitchStoreCoordinator
    /// Guards `refresh()` against overlapping scans — see `refresh()`.
    private var isRefreshing = false
    private var refreshQueued = false

    init(
        appContainer: URL = CaptureModel.appContainerURL(),
        groupContainer: URL? = AppGroup.containerURL,
        photoPlanner: any PhotoPlanning = RustPhotoPlanner(),
        stagePhotoSource: @escaping @Sendable (PhotoSourceStore, [CGImage]) async throws -> SavedPhotoSource = { store, images in
            try await Task.detached { try store.stagePhotos(images) }.value
        },
        stitchService: (any StitchServicing)? = nil
    ) {
        let diagnostics = Diagnostics(containerURL: groupContainer, category: .app)
        let sourceStore = PhotoSourceStore(containerURL: appContainer, diagnostics: diagnostics)
        self.appStore = SessionStore(containerURL: appContainer)
        self.photoSourceStore = sourceStore
        self.photoImportWorkflow = PhotoImportWorkflow(sourceStore: sourceStore, planner: photoPlanner)
        self.stagePhotoSource = stagePhotoSource
        self.groupStore = groupContainer.map { SessionStore(containerURL: $0) }
        self.groupContainer = groupContainer
        self.diag = diagnostics
        self.stitchService = stitchService ?? RustStitchService(appContainer: appContainer)
        self.coordinator = StitchStoreCoordinator.shared(forAppContainer: appContainer)
    }

    /// App-owned storage under Application Support.
    static func appContainerURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seamly", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        } catch {
            // Non-fatal: SessionStore recreates this lazily on the first write. Log so a
            // genuinely unwritable Application Support (rare) is diagnosable, not silent.
            print("Seamly: could not create app container: \(error)")
        }
        return base
    }

    /// Import finished captures from the App Group, then reload and assemble. Called on launch
    /// and every foreground — the scan, not the Darwin notification, is the source of truth.
    ///
    /// Both the `scenePhase` transition and the Darwin "broadcast finished" notification call
    /// this, deliberately (a Control Center stop doesn't fire `scenePhase`) — so a Control
    /// Center stop can fire both within milliseconds of each other. Two unserialized scans
    /// would race `importFromGroup()`'s `moveItem` (the loser just logs and moves on) and could
    /// double-assemble a capture, so a scan already in flight makes a second call queue one
    /// more pass right behind it instead of running concurrently — the request is coalesced,
    /// never silently dropped, and neither trigger goes away.
    func refresh() async {
        guard !isRefreshing else {
            refreshQueued = true
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            refreshQueued = false
            await performRefresh()
        } while refreshQueued
    }

    private func performRefresh() async {
        diag.log("refresh: begin (group=\(groupContainer != nil ? "resolved" : "NIL"))")
        let imported = await importFromGroup()
        // Only ever *raise* this — never clear it. `consumeLastPickupWasEmpty()` is the only
        // place that clears it now. The coalescing loop in `refresh()` guarantees a second pass
        // runs immediately behind the first on the Control Center path (one call discards an
        // empty session and sets this `true`; the very next call sees an already-emptied group
        // and would otherwise compute `false`), so an unconditional assignment here would
        // deterministically overwrite a still-unconsumed `true` before the shell ever saw it.
        if imported.sawEmpty { lastPickupWasEmpty = true }
        reload()
        let pending = captures.filter { $0.proxy == nil && $0.phase != .ready }
        diag.log("refresh: \(captures.count) capture(s) after import; \(pending.count) to assemble")
        // Oldest first. `captures` is newest-first and `pendingResult` is last-write-wins, so
        // walking it in stored order would hand the navigation to the *oldest* of two captures
        // that arrived in the same pass — the user wants the one they just made. Also covers a
        // capture left `.failed` by an earlier pass: a failure is retried on the next scan
        // (launch or foreground), it just isn't silently re-labelled as work in progress in
        // between — see `reload()`.
        for capture in pending.reversed() {
            // Only a session moved out of the App Group *this call* is a new arrival; a
            // capture that was already sitting in app storage (e.g. re-assembling after a
            // relaunch) must assemble silently, or launch would navigate straight into
            // whatever the user last had open.
            await assemble(capture.id, announce: imported.newArrivals.contains(capture.id))
        }
    }

    /// Clear a previously surfaced import error (e.g. once the user has seen/dismissed it).
    func clearImportError() {
        importError = nil
    }

    func consumePendingResult() {
        pendingResult = nil
    }

    /// Clear a previously surfaced "nothing to stitch" signal once the shell has reacted to it.
    /// `lastPickupWasEmpty` is an *event* ("a pickup was just empty"), not a level — the same
    /// trap `consumePendingResult()` guards against: left unconsumed, a second consecutive
    /// empty pickup overwrites `true` with `true`, and since a view's `.onChange` only fires on
    /// an actual change, the nudge silently never appears the second time. (`ImportSheet`
    /// documents the identical `.onChange` pitfall on the picker-selection side.)
    func consumeLastPickupWasEmpty() {
        lastPickupWasEmpty = false
    }

    /// Publish the source images before starting the planner, so they can be retried from Library.
    func importPhotos(_ images: [CGImage]) async {
        let attemptID = UUID()
        photoImportAttemptID = attemptID
        importedPhotoSourceID = nil
        importError = nil
        do {
            try Task.checkCancellation()
            let source = try await stagePhotoSource(photoSourceStore, images)
            reloadPhotoSources()
            try Task.checkCancellation()
            guard photoImportAttemptID == attemptID else { return }
            importedPhotoSourceID = source.id
            _ = try await stitchPhotoSource(source.id, photoAttempt: attemptID)
        } catch {
            guard photoImportAttemptID == attemptID, !Task.isCancelled, !(error is CancellationError) else { return }
            if case PhotoPlanningError.insufficientInput = error, importedPhotoSourceID == nil {
                lastPickupWasEmpty = true
            } else {
                importError = CaptureCondition.message(for: error)
            }
            diag.log("import[photos]: FAILED: \(error)")
        }
    }

    func retryPhotos(sourceID: UUID) async -> UUID? {
        do {
            return try await stitchPhotoSource(sourceID)
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                diag.log("retry[photos]: FAILED: \(error)")
            }
            return nil
        }
    }

    private func stitchPhotoSource(_ id: UUID, photoAttempt: UUID? = nil) async throws -> UUID? {
        guard activePhotoSourceIDs.insert(id).inserted else { return nil }
        defer {
            activePhotoSourceIDs.remove(id)
            reloadPhotoSources()
        }
        let stitchID = try await photoImportWorkflow.stitch(sourceID: id)
        reload()
        await assemble(stitchID, announce: photoAttempt != nil && !Task.isCancelled, photoAttempt: photoAttempt)
        try Task.checkCancellation()
        return stitchID
    }

    /// Import one screen recording as a new capture: decode it into keyframes through the real
    /// capture driver (sampled 30 fps — the validated cadence from Task 3), then stitch in capture order.
    func importVideo(_ url: URL) async {
        importProgress = 0
        let diag = self.diag
        defer {
            // `PickedMovie` copied the recording into tmp/ purely so AVAssetReader could open it;
            // decoding is done by the time this returns, so the copy is ours to drop. These are
            // large, and while tmp/ is OS-purgeable they otherwise accumulate for the whole session.
            do { try FileManager.default.removeItem(at: url) }
            catch { diag.log("importVideo: temp cleanup failed: \(error.localizedDescription)") }
        }
        // A `@Sendable` sink that hops each fraction back to the main actor to update UI state.
        let sink: @Sendable (Double) -> Void = { [weak self] frac in
            Task { @MainActor in self?.importProgress = frac }
        }
        let decoded: Result<[CGImage], Error> = await Task.detached {
            do {
                var driver = ScrollCaptureDriver()
                let r = try await VideoKeyframeSource.decodeCommittedKeyframes(
                    url: url, driver: &driver, targetFPS: 30, progress: sink
                )
                diag.log("importVideo: \(r.frames) frames, \(r.decodeFailures) decode failures, \(r.keyframes.count) keyframes")
                return .success(r.keyframes.map { $0.image })
            } catch {
                return .failure(error)
            }
        }.value
        importProgress = nil
        switch decoded {
        case .failure(let error):
            importError = CaptureCondition.message(for: error)
            diag.log("importVideo: decode FAILED: \(error) (\(error.localizedDescription))")
        case .success(let images):
            await runImport { store, diag in
                try await MediaImporter.write(images: images, into: store, strategy: .inputOrder, source: .video, diag: diag)
            }
        }
    }

    /// Run video import off-main, then reload and assemble the new capture, or
    /// record a user-visible error. `.notEnoughContent` maps to the friendly empty nudge.
    private func runImport(_ body: @escaping @Sendable (SessionStore, Diagnostics) async throws -> UUID) async {
        let store = appStore
        let diag = self.diag
        let result: Result<UUID, Error> = await Task.detached {
            do { return .success(try await body(store, diag)) }
            catch { return .failure(error) }
        }.value
        switch result {
        case .success(let id):
            reload()
            await assemble(id, announce: true)
        case .failure(let error):
            if case MediaImporter.ImportError.notEnoughContent = error {
                lastPickupWasEmpty = true
            } else {
                importError = CaptureCondition.message(for: error)
            }
            diag.log("import: FAILED: \(error) (\(error.localizedDescription))")
        }
    }

    /// Outcome of one `importFromGroup()` pass. `newArrivals` is the whole reason this isn't
    /// just `Bool`: it's the only place that knows which sessions were *just* moved out of the
    /// App Group this call, as opposed to ones already sitting in app storage from a prior
    /// pass — `refresh()` needs that distinction to decide which captures may set
    /// `pendingResult`.
    private struct GroupImportOutcome: Sendable {
        /// At least one imported session had nothing to stitch.
        var sawEmpty = false
        var newArrivals: Set<UUID> = []
    }

    /// Move stitchable sessions out of the shared container into app storage; discard the
    /// empty/no-scroll ones.
    private func importFromGroup() async -> GroupImportOutcome {
        guard let groupStore else {
            diag.log("import: no group store (App Group unavailable)")
            return GroupImportOutcome()
        }
        let appStore = self.appStore
        let diag = self.diag
        let coordinator = self.coordinator
        return await Task.detached {
            let fm = FileManager.default
            var outcome = GroupImportOutcome()
            do {
                // The destination's `sessions/` parent must exist or the `moveItem` below fails and
                // nothing ever imports — on a fresh install nothing else has created it yet.
                try fm.createDirectory(at: appStore.sessionsDirectory, withIntermediateDirectories: true)
            } catch {
                // Without this directory no import can succeed; there's no per-session recovery, so
                // log and bail rather than silently loop doing nothing.
                diag.log("import: FAILED to create app sessions dir: \(error.localizedDescription)")
                return GroupImportOutcome()
            }
            let sessions = groupStore.loadAll()
            diag.log("import: \(sessions.count) readable session(s) in group")
            for session in sessions {
                let source = groupStore.folder(for: session.id)
                // Never touch a session the extension may still be writing. Import when it's
                // cleanly finished, or when a `.recording` folder is stale enough that the
                // broadcast clearly crashed (so partial captures are still recovered).
                let manifest = groupStore.manifestURL(in: source)
                let finalized = session.status == .complete || Self.isStale(manifest)
                let shortID = session.id.uuidString.prefix(8)
                diag.log("import: \(shortID) status=\(session.status.rawValue) keyframes=\(session.keyframes.count) finalized=\(finalized) stitchable=\(session.hasStitchableContent)")
                guard finalized else {
                    diag.log("import: \(shortID) SKIPPED (not finalized — still recording and not yet stale)")
                    continue
                }

                // Held from before the move until the frozen manifest is written: the moved folder
                // is visible to any window's scan at once, but a Rust repair must not open it until
                // its geometry is final. See `StitchStoreCoordinator`.
                await coordinator.withExclusiveAccess(to: session.id, publishing: true) {
                    do {
                        if session.hasStitchableContent {
                            let dest = appStore.folder(for: session.id)
                            if fm.fileExists(atPath: dest.path) {
                                try fm.removeItem(at: source)   // already imported; drop the duplicate
                                diag.log("import: \(shortID) duplicate dropped (already in app storage)")
                            } else {
                                try fm.moveItem(at: source, to: dest)
                                outcome.newArrivals.insert(session.id)
                                diag.log("import: \(shortID) IMPORTED into app storage")
                                // Resolve scroll order + geometry once, now, so the manifest the app
                                // composites (and the user edits) is correct. The extension's live
                                // seams/bands are unreliable; re-derive them from the keyframes.
                                //
                                // Its *order*, however, is trustworthy: `ScrollCaptureDriver` numbers
                                // keyframes monotonically as it banks them, so a broadcast's stored
                                // order is capture order — the same temporal ordering that justifies
                                // `.inputOrder` for video. So recovery gets first refusal, and only
                                // when it leaves segment breaks do we fall back to capture order and
                                // badge `orderAssumed`. Fallback preserves those genuine breaks; seam
                                // confidence alone never changes the ordering policy.
                                do {
                                    let resolved = try StitchAssembler.resolveGeometry(session, in: dest, strategy: .recoverOrInputOrder)
                                    // Freeze beside resolution, once. See StitchAssembler.freezeGeometry:
                                    // the draw path must never re-derive geometry, or a repaired join
                                    // is silently un-repaired on the next launch.
                                    let frozen = try StitchAssembler.freezeGeometry(resolved, in: dest)
                                    try appStore.writeManifest(frozen)
                                    diag.log("import: \(shortID) geometry resolved + frozen (\(frozen.keyframes.count) kf, \(frozen.seams.count) seams, \(frozen.segmentBreaks.count) breaks, orderAssumed=\(frozen.orderAssumed))")
                                } catch {
                                    // Non-fatal: keep the extension's manifest so the capture still
                                    // imports (it may stitch imperfectly) rather than being lost.
                                    diag.log("import: \(shortID) geometry resolve/freeze FAILED, keeping extension manifest: \(error.localizedDescription)")
                                }
                            }
                        } else {
                            outcome.sawEmpty = true
                            try fm.removeItem(at: source)   // nothing to stitch; discard
                            diag.log("import: \(shortID) discarded (no stitchable content)")
                        }
                    } catch {
                        // Skip this one session but keep importing the rest; a stuck session that
                        // silently disappears is exactly the failure we're guarding against.
                        diag.log("import: \(shortID) FAILED to import: \(error.localizedDescription)")
                    }
                }
            }
            return outcome
        }.value
    }

    /// A `.recording` manifest untouched for a while means the broadcast ended without a clean
    /// `broadcastFinished` (the extension is often killed under its ~50 MB memory ceiling before
    /// it can finalize), so such partial sessions are imported anyway and badged incomplete.
    ///
    /// The window is a trade-off: too long and a killed capture sits invisible (the 90 s we used
    /// to have meant an 11-minute wait in practice); too short and we could move a folder out from
    /// under an extension that's merely paused mid-scroll. The extension checkpoints its manifest
    /// on every keyframe, and the app only ever scans while *foregrounded* (i.e. after the user has
    /// left the recorded app), so ~20 s of no writes is a confident "the broadcast is over" signal.
    nonisolated private static func isStale(_ manifest: URL, olderThan seconds: TimeInterval = 20) -> Bool {
        // A missing or unreadable manifest can't be judged stale — treat it as not-stale so we
        // never import a folder that isn't a crashed recording. The throw here is expected
        // (e.g. the folder vanished mid-scan), so swallowing it is intentional.
        guard let modified = try? FileManager.default.attributesOfItem(atPath: manifest.path)[.modificationDate] as? Date else {
            return false
        }
        return Date().timeIntervalSince(modified) > seconds
    }

    /// Rebuild `captures` from what is on disk, carrying already-known captures over unchanged.
    ///
    /// **A capture's phase is never rewritten here.** This used to demote every not-yet-`.ready`
    /// capture back to `.processing`, which silently relabelled a capture that had already
    /// *failed* as work in progress — while nothing re-assembled it, because `runImport` only
    /// assembles its own new id. The result screen derives what it shows from the phase, so
    /// opening that capture sat on "Putting it together…" forever: no image, no export bar, no
    /// error, and no way out but backgrounding the app. Only `assemble(_:)` sets `.processing`,
    /// immediately before it actually does the work.
    private func reload() {
        let existing = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, $0) })
        captures = appStore.loadAll().map { session in
            existing[session.id] ?? Capture(session: session, folder: appStore.folder(for: session.id))
        }
        reloadPhotoSources()
    }

    private func reloadPhotoSources() {
        do {
            photoSources = try photoSourceStore.loadSources()
        } catch {
            diag.log("source images reload FAILED: \(error)")
        }
    }

    /// Assemble (or re-assemble) one capture's proxy off the main actor. Pass `announce: true`
    /// only when this capture just **arrived** (see `pendingResult`) — the default `false`
    /// keeps launch/foreground re-assembly of already-stored captures and `update(_:)`'s
    /// post-edit re-assembly silent.
    func assemble(_ id: UUID, announce: Bool = false, photoAttempt: UUID? = nil) async {
        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        let session = captures[index].session
        let folder = captures[index].folder
        captures[index].phase = .processing
        if announce { arrivalAssemblyCount += 1 }
        defer { if announce { arrivalAssemblyCount -= 1 } }

        let result: Result<CGImage, Error> = await Task.detached {
            do {
                let full = try StitchAssembler.composite(session, in: folder)
                return .success(StitchAssembler.makeProxy(full))
            } catch {
                return .failure(error)
            }
        }.value

        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        // A newer session replaced this one while it rendered (a repair, or a reopen that found
        // another window's save). Its own assembly will set the phase; this proxy is of a version
        // the capture no longer holds, and must not overwrite that.
        guard captures[index].session == session else {
            diag.log("assemble: \(id.uuidString.prefix(8)) result dropped — the session changed while it rendered")
            return
        }
        switch result {
        case .success(let proxy):
            captures[index].proxy = proxy
            captures[index].phase = .ready
        case .failure(let error):
            // The log keeps the raw error (a bare Swift enum prints its case name here, which
            // `localizedDescription` would throw away); the phase carries only what a person
            // can read. See `CaptureCondition.message(for:)`.
            diag.log("assemble: \(id.uuidString.prefix(8)) FAILED: \(error) (\(error.localizedDescription))")
            captures[index].phase = .failed(CaptureCondition.message(for: error))
            // Navigate on failure too, but only for a capture that just arrived. Setting this
            // only on success is how "coming back from a broadcast does nothing" ships: the
            // capture fails, nothing is pushed, and the user is left on home with no
            // indication anything happened. See DECISIONS.md [B4].
        }
        if announce && !Task.isCancelled && (photoAttempt == nil || photoAttempt == photoImportAttemptID) {
            pendingResult = id
        }
    }

    enum CaptureError: LocalizedError {
        case notFound
        var errorDescription: String? {
            switch self {
            case .notFound: "That capture is no longer available."
            }
        }
    }

    /// Composite the full-resolution image on demand (for export, not display).
    func fullComposite(_ id: UUID) async throws -> CGImage {
        guard let capture = captures.first(where: { $0.id == id }) else { throw CaptureError.notFound }
        let session = capture.session, folder = capture.folder
        let diag = self.diag
        let result: Result<CGImage, Error> = await Task.detached {
            do { return .success(try StitchAssembler.composite(session, in: folder)) }
            catch { return .failure(error) }
        }.value
        // Log *and* rethrow: Diagnostics is the only window into a device failure, but the
        // user must still be told what actually went wrong. The log keeps the raw error — a
        // bare Swift enum prints its case name here, which `localizedDescription` would throw
        // away for a bridged placeholder.
        if case .failure(let error) = result {
            diag.log("fullComposite: \(session.id.uuidString.prefix(8)) FAILED: \(error) (\(error.localizedDescription))")
        }
        return try result.get()
    }

    /// Load the two full-resolution keyframes either side of a join, off the main actor.
    ///
    /// Full resolution deliberately, and never the display proxy: the repair surface is where a
    /// user judges single-pixel alignment, so a downscaled image would have them lining up
    /// something the export does not draw. One pair at a time — never the whole set.
    func joinFrames(_ id: UUID, joinIndex: Int) async throws -> (upper: CGImage, lower: CGImage) {
        guard let capture = captures.first(where: { $0.id == id }) else { throw CaptureError.notFound }
        let session = capture.session, folder = capture.folder
        guard let upper = session.keyframes.first(where: { $0.index == joinIndex }),
              let lower = session.keyframes.first(where: { $0.index == joinIndex + 1 })
        else { throw CaptureError.notFound }
        let diag = self.diag
        let result: Result<(upper: CGImage, lower: CGImage), Error> = await Task.detached {
            do {
                let cs = StitchAssembler.colorSpace(for: session)
                return .success((
                    upper: try StitchAssembler.loadKeyframe(upper, in: folder, colorSpace: cs),
                    lower: try StitchAssembler.loadKeyframe(lower, in: folder, colorSpace: cs)
                ))
            } catch {
                return .failure(error)
            }
        }.value
        // Log the raw error and rethrow: `Diagnostics` is the only window into a device failure,
        // and the caller still has to tell the user what went wrong in their own language.
        if case .failure(let error) = result {
            diag.log("joinFrames: \(session.id.uuidString.prefix(8)) join \(joinIndex) FAILED: \(error) (\(error.localizedDescription))")
        }
        return try result.get()
    }

    /// Render the capture to a PDF in a temp file for sharing.
    func exportPDF(_ id: UUID) async throws -> URL {
        guard let capture = captures.first(where: { $0.id == id }) else { throw CaptureError.notFound }
        let session = capture.session, folder = capture.folder
        let diag = self.diag
        let result: Result<URL, Error> = await Task.detached {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Seamly-\(session.id.uuidString).pdf")
            do {
                try StitchAssembler.writePDF(session, in: folder, to: url)
                return .success(url)
            } catch {
                return .failure(error)
            }
        }.value
        // Raw error first, for the same reason as `fullComposite`.
        if case .failure(let error) = result {
            diag.log("exportPDF: \(session.id.uuidString.prefix(8)) FAILED: \(error) (\(error.localizedDescription))")
        }
        return try result.get()
    }

    /// Delete a capture from disk and the list. Waits for any repair or publication of the same
    /// Stitch in any window to end first, so a delete and a repair always have one winner: a
    /// repair already under way completes and is then deleted, and a repair that arrives after
    /// gets `.notFound` — Rust never recreates a deleted Stitch.
    func delete(_ id: UUID) async {
        await coordinator.withExclusiveAccess(to: id) {
            do {
                try appStore.delete(id)
            } catch {
                // Still drop it from the UI, but log: an undeletable folder would otherwise
                // reappear on the next scan as a silent ghost.
                diag.log("delete: \(id.uuidString.prefix(8)) FAILED: \(error.localizedDescription)")
            }
            captures.removeAll { $0.id == id }
        }
    }

    /// Whether a repair may be opened on `id` now: false while Swift is still publishing it (in
    /// any window), from before its first manifest write until its frozen one. A point-in-time
    /// answer for the UI — `openStitch` waits for publication to finish regardless.
    func isRepairable(_ id: UUID) -> Bool {
        !coordinator.isPublishing(id)
    }

    /// Load the Stitch fresh through Rust, for Review or a repair queue to act on.
    ///
    /// Runs inside the app-store gate, so it never sees a manifest Swift is still publishing or
    /// one a save is replacing. When the saved session differs from the cached capture (another
    /// window repaired it), the capture is replaced and its preview re-assembled silently. A
    /// Stitch that is gone is dropped from `captures` and rethrown as `.notFound`.
    ///
    /// **Ordering.** Results are adopted into `captures` while the gate is still held, so opens and
    /// repairs of one Stitch adopt in exactly the order they read or wrote the manifest; no result
    /// can be older than one already adopted. Previews render after the gate is released and can
    /// finish out of order; `assemble` drops a proxy whose session is no longer the capture's.
    func openStitch(_ id: UUID) async throws -> OpenedStitch {
        let service = stitchService
        let (opened, changed): (OpenedStitch, Bool)
        do {
            (opened, changed) = try await coordinator.withExclusiveAccess(to: id) {
                let opened = try await service.openStitch(id: id)
                return (opened, adopt(opened.session))
            }
        } catch {
            handleStitchServiceFailure(error, id: id, operation: "openStitch")
            throw error
        }
        if changed { await assemble(id) }
        return opened
    }

    /// Save one batch of repair answers through Rust, against the revision they were made on.
    ///
    /// On success the capture holds the saved session and its preview is re-assembled silently.
    /// The save stands even if that preview fails: the capture then keeps the saved session with a
    /// `.failed` phase, and this still returns the saved snapshot. On failure `captures` is left
    /// unchanged — except `.notFound`, which drops the capture — and the typed error
    /// (`StitchServiceError` or `CancellationError`) is rethrown for the caller to present via
    /// `CaptureCondition.message(for:)`.
    ///
    /// The gate is held across the whole Rust call, even if this task is cancelled: the service
    /// returns only once the Rust request has ended, so a delete queued behind it can never run
    /// while a save might still land. See `openStitch` for how results are ordered.
    func applyRepair(_ id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        let service = stitchService
        let (saved, changed): (OpenedStitch, Bool)
        do {
            (saved, changed) = try await coordinator.withExclusiveAccess(to: id) {
                let saved = try await service.applyRepair(id: id, revision: revision, batch: batch)
                return (saved, adopt(saved.session))
            }
        } catch {
            handleStitchServiceFailure(error, id: id, operation: "applyRepair")
            throw error
        }
        if changed { await assemble(id) }
        return saved
    }

    /// Replace the cached capture with `session` when they differ, keeping the old proxy on screen
    /// until the new one is ready. A Stitch this window has not listed yet is picked up by a
    /// reload. Returns whether the capture now needs (silent) re-assembly.
    private func adopt(_ session: StitchSession) -> Bool {
        guard let index = captures.firstIndex(where: { $0.id == session.id }) else {
            reload()
            return captures.contains { $0.id == session.id }
        }
        guard captures[index].session != session else { return false }
        captures[index] = Capture(session: session, folder: captures[index].folder,
                                  phase: .processing, proxy: captures[index].proxy)
        return true
    }

    /// Log a Rust failure raw, and drop a capture whose Stitch is gone. Cancellation is the
    /// caller leaving, not a failure, so it is not logged.
    private func handleStitchServiceFailure(_ error: any Error, id: UUID, operation: String) {
        if error is CancellationError { return }
        diag.log("\(operation): \(id.uuidString.prefix(8)) FAILED: \(error)")
        if case StitchServiceError.notFound = error {
            captures.removeAll { $0.id == id }
        }
    }

    /// Persist an edited manifest and re-assemble the proxy.
    ///
    /// Throws — and leaves the in-memory capture untouched — on a lookup miss or a failed
    /// manifest write, rather than quietly returning as if the edit had survived. `RepairQueueModel`
    /// is this method's caller, and the first time either failure could reach a user: a
    /// silently-swallowed write here is exactly the "coming back does nothing" class of bug
    /// recorded in `DECISIONS.md [B4]`, just on the save path instead of the import path. The
    /// caller is expected to surface the failure and keep the user's edits around for a retry
    /// rather than dismissing as though they were saved.
    ///
    /// `EditView` was removed with the harness UI, which left this method with no caller at all for
    /// a while; guided repair (Spec 2,
    /// `docs/superpowers/specs/2026-08-17-guided-repair-design.md`) is what reconnected to it.
    ///
    /// The write runs inside the app-store gate, so it cannot interleave with a Rust save, a
    /// delete or a publication of the same Stitch. (Removed once the repair queue saves through
    /// `applyRepair`.)
    func update(_ session: StitchSession) async throws {
        try await coordinator.withExclusiveAccess(to: session.id) {
            guard let index = captures.firstIndex(where: { $0.id == session.id }) else {
                throw CaptureError.notFound
            }
            let folder = captures[index].folder
            do {
                let store = SessionStore(containerURL: folder.deletingLastPathComponent().deletingLastPathComponent())
                try store.writeManifest(session)
            } catch {
                // Log the raw error and rethrow rather than continuing on: an edit that didn't
                // survive to disk must not be reported as saved, and the in-memory capture below
                // must not silently drift out of sync with what's actually on disk.
                diag.log("update: \(session.id.uuidString.prefix(8)) manifest persist FAILED: \(error) (\(error.localizedDescription))")
                throw error
            }
            captures[index] = Capture(session: session, folder: folder, phase: .processing, proxy: captures[index].proxy)
        }
        await assemble(session.id)
    }
}
