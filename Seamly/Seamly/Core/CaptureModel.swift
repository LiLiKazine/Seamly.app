import CoreGraphics
import Foundation
import Observation
import StitchKit

/// One stored capture — a session on disk plus its derived display state.
@MainActor
/// One entry in the Library: a Stitch, or the Source image set it has not yet become.
enum LibraryItem: Identifiable {
    case stitch(Capture)
    case source(SavedSourceImages)

    var id: UUID {
        switch self {
        case .stitch(let capture): capture.id
        case .source(let source): source.id
        }
    }

    var createdAt: Date {
        switch self {
        case .stitch(let capture): capture.session.createdAt
        case .source(let source): source.createdAt
        }
    }
}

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
    /// `placement` was computed, and `pixelSize`, `findings`, `flaggedCount` and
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
    private(set) var sources: [SavedSourceImages] = []

    /// What Home opens on: the newest Stitch or Source image set, whichever was made last. A set
    /// that could not be stitched is still the answer to "what did I get?". On a tie the Stitch
    /// wins, because a set and the Stitch published from it coexist only for a moment.
    var newestItem: LibraryItem? {
        let items = captures.map(LibraryItem.stitch) + sources.map(LibraryItem.source)
        return items.max { $0.createdAt < $1.createdAt }
    }
    private(set) var activeSourceIDs: Set<UUID> = []
    private(set) var importedSourceID: UUID?
    /// Set when the most recent pickup produced nothing stitchable, for a friendly nudge.
    private(set) var lastPickupWasEmpty = false
    /// 0…1 while a video import decodes; nil when idle. Drives a determinate progress view.
    private(set) var importProgress: Double?
    /// Set when the most recent import failed, for a user-visible message.
    private(set) var importError: String?
    /// Set when a capture that just **arrived** — a fresh App Group pickup, a photo import, or
    /// a video import — finishes assembling (successfully or not), so the shell can navigate
    /// straight to it. Deliberately *not* set by launch/foreground re-assembly of captures
    /// already on disk (`refresh()`'s re-assemble loop) or by re-assembly after an open or a
    /// repair (`openStitch`, `applyRepair`) — either would re-push a screen the user already
    /// dismissed or is already looking at. **Must** be cleared via `consumePendingResult()` once consumed —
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

    /// The app's own container. Rust owns everything in it: Stitches under `sessions/<id>/`,
    /// sets under `source-images/<id>/`. Swift only stages frames under `staging/`.
    private let appContainer: URL
    private let sourceStore: SourceImageStore
    private let stageSource: @Sendable (SourceImageStore, [CGImage], SourceOrigin) async throws -> SavedSourceImages
    private var importAttemptID: UUID?
    private let groupStore: SessionStore?
    private let groupContainer: URL?
    private let diag: Diagnostics
    /// The app store: Rust lists, saves, stitches, repairs and deletes every item, and serialises
    /// each item's saves and deletes across every window.
    private let stitchService: any StitchServicing
    /// Opens and repairs of one Stitch in this window, oldest first; see `inOrder(_:_:)`.
    private var stitchQueue: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Composites a session and downscales it to its display proxy, off the main actor.
    private let renderPreview: @Sendable (StitchSession, URL) async throws -> CGImage
    /// Guards `refresh()` against overlapping scans — see `refresh()`.
    private var isRefreshing = false
    private var refreshQueued = false

    init(
        appContainer: URL = CaptureModel.appContainerURL(),
        groupContainer: URL? = AppGroup.containerURL,
        stageSource: @escaping @Sendable (SourceImageStore, [CGImage], SourceOrigin) async throws -> SavedSourceImages = { store, images, origin in
            try await store.stage(images, origin: origin)
        },
        stitchService: (any StitchServicing)? = nil,
        renderPreview: @escaping @Sendable (StitchSession, URL) async throws -> CGImage = CaptureModel.renderPreview
    ) {
        let diagnostics = Diagnostics(containerURL: groupContainer, category: .app)
        let service = stitchService ?? RustStitchService(appContainer: appContainer)
        self.appContainer = appContainer
        self.sourceStore = SourceImageStore(containerURL: appContainer, service: service, diagnostics: diagnostics)
        self.stageSource = stageSource
        // The App Group is the extension's store, in its own format; the app only reads it and
        // removes what it has adopted.
        self.groupStore = groupContainer.map { SessionStore(containerURL: $0) }
        self.groupContainer = groupContainer
        self.diag = diagnostics
        self.stitchService = service
        self.renderPreview = renderPreview
    }

    /// The draw path's frozen-geometry composite, downscaled for display. The init parameter
    /// exists so a test can hold a render in flight; production always uses this.
    nonisolated static func renderPreview(_ session: StitchSession, in folder: URL) async throws -> CGImage {
        StitchAssembler.makeProxy(try StitchAssembler.composite(session, in: folder))
    }

    /// App-owned storage under Application Support.
    static func appContainerURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seamly", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        } catch {
            // Non-fatal: Rust and the staging writer create their folders on first write. Log so a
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
        sourceStore.sweepStaging()
        let imported = await importFromGroup()
        // Only ever *raise* this — never clear it. `consumeLastPickupWasEmpty()` is the only
        // place that clears it now. The coalescing loop in `refresh()` guarantees a second pass
        // runs immediately behind the first on the Control Center path (one call discards an
        // empty session and sets this `true`; the very next call sees an already-emptied group
        // and would otherwise compute `false`), so an unconditional assignment here would
        // deterministically overwrite a still-unconsumed `true` before the shell ever saw it.
        if imported.sawEmpty { lastPickupWasEmpty = true }
        if imported.sawUnadoptable {
            // The broadcast stays in the App Group, untouched, and the raw error is logged.
            importError = CaptureCondition.sourceMessage(for: .invalidInput, origin: .broadcast)
        }
        reload()
        // Oldest first, so the newest arrival is the last to claim `pendingResult`.
        for adopted in imported.newArrivals.sorted(by: { $0.createdAt < $1.createdAt }) {
            do {
                _ = try await stitchSource(adopted.id, announce: true)
            } catch {
                // The set stays in the Library with its failure recorded; Home shows it if newest.
                if error is CancellationError { return }
                diag.log("import[broadcast]: \(adopted.id.uuidString.prefix(8)) stitch FAILED: \(error)")
            }
        }
        let pending = captures.filter { $0.proxy == nil && $0.phase != .ready }
        diag.log("refresh: \(captures.count) capture(s) after import; \(pending.count) to assemble")
        // Arrivals were assembled (and announced) above. What is left was already in app storage
        // — re-assembling after a relaunch, or a capture left `.failed` by an earlier pass — and
        // assembles silently, or launch would navigate straight into whatever the user last had
        // open. A failure is retried on the next scan, never relabelled as work in progress in
        // between — see `reload()`.
        for capture in pending.reversed() {
            await assemble(capture.id)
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

    func importPhotos(_ images: [CGImage]) async {
        await importFrames(images, origin: .photos)
    }

    /// Save the frames as a Source image set before starting the planner, so a set that cannot be
    /// stitched stays in the Library. Photos and decoded video both arrive here.
    func importFrames(_ images: [CGImage], origin: SourceOrigin) async {
        let attemptID = UUID()
        importAttemptID = attemptID
        importedSourceID = nil
        importError = nil
        do {
            try Task.checkCancellation()
            let source = try await stageSource(sourceStore, images, origin)
            reload()
            try Task.checkCancellation()
            guard importAttemptID == attemptID else { return }
            importedSourceID = source.id
            _ = try await stitchSource(source.id, importAttempt: attemptID)
        } catch {
            guard importAttemptID == attemptID, !Task.isCancelled, !(error is CancellationError) else { return }
            if case SourcePlanningError.insufficientInput = error, importedSourceID == nil {
                lastPickupWasEmpty = true
            } else {
                importError = CaptureCondition.message(for: error, origin: origin)
            }
            diag.log("import[\(origin.rawValue)]: FAILED: \(error)")
        }
    }

    func retrySource(sourceID: UUID) async -> UUID? {
        do {
            return try await stitchSource(sourceID)
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                diag.log("retry[source]: FAILED: \(error)")
            }
            return nil
        }
    }

    private func stitchSource(_ id: UUID, announce: Bool = false, importAttempt: UUID? = nil) async throws -> UUID? {
        guard activeSourceIDs.insert(id).inserted else { return nil }
        defer {
            activeSourceIDs.remove(id)
            reload()
        }
        let destination = sources.first { $0.id == id }?.destinationID
        let stitchID: UUID
        do {
            stitchID = try await stitchService.stitchSource(id: id).session.id
        } catch StitchServiceError.notFound {
            // Another window stitched this set while this one waited for Rust's lock on it: the
            // set is gone because its Stitch was saved. That Stitch is this attempt's answer too.
            reload()
            guard let destination, captures.contains(where: { $0.id == destination }) else {
                throw StitchServiceError.notFound
            }
            stitchID = destination
        }
        reload()
        await assemble(stitchID, announce: (announce || importAttempt != nil) && !Task.isCancelled,
                       importAttempt: importAttempt)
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
            await importFrames(images, origin: .video)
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
        /// A finished broadcast could not become a set — Rust refused frames it could not read.
        var sawUnadoptable = false
        /// Broadcasts adopted as Source image sets this pass, to plan and announce.
        var newArrivals: [SavedSourceImages] = []
    }

    /// Move stitchable sessions out of the shared container into app storage; discard the
    /// empty/no-scroll ones.
    private func importFromGroup() async -> GroupImportOutcome {
        guard let groupStore else {
            diag.log("import: no group store (App Group unavailable)")
            return GroupImportOutcome()
        }
        let sourceStore = self.sourceStore
        let diag = self.diag
        return await Task.detached {
            let fm = FileManager.default
            var outcome = GroupImportOutcome()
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

                do {
                    if session.hasStitchableContent {
                        // The broadcast becomes a Source image set first, like every import;
                        // planning it is the caller's next step. The extension's seams and bands
                        // are never trusted — only its keyframes and capture order.
                        switch try await sourceStore.adoptBroadcast(folder: source, session: session) {
                        case .adopted(let adopted):
                            outcome.newArrivals.append(adopted)
                            diag.log("import: \(shortID) ADOPTED as source images \(adopted.id.uuidString.prefix(8))")
                        case .alreadyAdopted:
                            diag.log("import: \(shortID) duplicate dropped (already adopted)")
                        }
                    } else {
                        outcome.sawEmpty = true
                        try fm.removeItem(at: source)   // nothing to stitch; discard
                        diag.log("import: \(shortID) discarded (no stitchable content)")
                    }
                } catch {
                    // Skip this one session but keep importing the rest; a stuck session that
                    // silently disappears is exactly the failure we're guarding against.
                    diag.log("import: \(shortID) FAILED to import: \(error)")
                    outcome.sawUnadoptable = true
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
    ///
    /// Rust lists the store. An item it cannot read is logged and left out; a listing that fails
    /// outright leaves the Library as it was rather than emptying it.
    private func reload() {
        let listing: LibraryListing
        do {
            listing = try stitchService.listLibrary()
        } catch {
            diag.log("library reload FAILED: \(error)")
            return
        }
        for item in listing.unreadable {
            diag.log("library: \(item.item) unreadable: \(item.detail)")
        }
        let existing = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, $0) })
        captures = listing.stitches.map { opened in
            existing[opened.session.id] ?? Capture(session: opened.session, folder: stitchFolder(opened.session.id))
        }
        sources = listing.sources
    }

    private func stitchFolder(_ id: UUID) -> URL {
        appContainer.appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Assemble (or re-assemble) one capture's proxy off the main actor. Pass `announce: true`
    /// only when this capture just **arrived** (see `pendingResult`) — the default `false`
    /// keeps launch/foreground re-assembly of already-stored captures and the re-assembly after
    /// an open or a repair silent.
    func assemble(_ id: UUID, announce: Bool = false, importAttempt: UUID? = nil) async {
        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        let session = captures[index].session
        let folder = captures[index].folder
        captures[index].phase = .processing
        if announce { arrivalAssemblyCount += 1 }
        defer { if announce { arrivalAssemblyCount -= 1 } }

        let render = renderPreview
        let result: Result<CGImage, Error> = await Task.detached {
            do {
                return .success(try await render(session, folder))
            } catch {
                return .failure(error)
            }
        }.value

        guard let index = captures.firstIndex(where: { $0.id == id }) else { return }
        // Decided before the session check below: an arrival is still an arrival when its own
        // render is superseded, and the shell must still be told — DECISIONS.md [B4].
        let announces = announce && !Task.isCancelled
            && (importAttempt == nil || importAttempt == importAttemptID)
        // A newer session replaced this one while it rendered (a repair, or a reopen that found
        // another window's save). Its own assembly will set the phase; this proxy is of a version
        // the capture no longer holds, and must not overwrite that.
        guard captures[index].session == session else {
            diag.log("assemble: \(id.uuidString.prefix(8)) result dropped — the session changed while it rendered")
            if announces { pendingResult = id }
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
        if announces { pendingResult = id }
    }

    enum CaptureError: LocalizedError {
        case notFound
        var errorDescription: String? {
            switch self {
            case .notFound: "This capture is no longer available."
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

    /// One saved frame of a set, scaled to `maxPixelWidth`, for the set's grid. A frame that cannot
    /// be read is logged and drawn as an empty plate — the set itself says what went wrong.
    func sourceFrameThumbnail(_ source: SavedSourceImages, at index: Int, maxPixelWidth: Int) async -> CGImage? {
        let keyframe = source.keyframes[index]
        let url = sourceStore.keyframeURL(keyframe, sourceID: source.id)
        let colorSpaceName = source.colorSpaceName
        let result: Result<CGImage, Error> = await Task.detached {
            Result {
                // No name is KeyframeIO's own default; a name iOS does not know is a defect.
                let space: CGColorSpace? = try colorSpaceName.map { name in
                    guard let space = CGColorSpace(name: name as CFString) else { throw ThumbnailError.colorSpace(name) }
                    return space
                }
                let full = try KeyframeIO.readRaw(
                    from: url, width: keyframe.pixelWidth, height: keyframe.pixelHeight, colorSpace: space
                )
                return try Self.scaled(full, toWidth: maxPixelWidth)
            }
        }.value
        switch result {
        case .success(let image):
            return image
        case .failure(let error):
            diag.log("source frame \(source.id.uuidString.prefix(8))#\(index): thumbnail FAILED: \(error)")
            return nil
        }
    }

    private nonisolated static func scaled(_ image: CGImage, toWidth width: Int) throws -> CGImage {
        guard image.width > width else { return image }
        let height = max(1, image.height * width / image.width)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw ThumbnailError.context }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { throw ThumbnailError.context }
        return scaled
    }

    private enum ThumbnailError: Error { case context, colorSpace(String) }

    /// Delete a Source image set and its frames. Rust waits for a stitch of it, in any window,
    /// to end first, so a delete never pulls frames out from under a plan; a set stitched
    /// meanwhile is already gone, which is not a failure.
    func deleteSource(_ id: UUID) async {
        do {
            try await stitchService.delete(.source(id))
        } catch {
            // Still reload, but log: the set will reappear and the user can try again.
            diag.log("delete[source]: \(id.uuidString.prefix(8)) FAILED: \(error)")
        }
        reload()
    }

    /// Delete a capture from disk and the list. Rust waits for any repair or save of the same
    /// Stitch in any window to end first, so a delete and a repair always have one winner: a
    /// repair already under way completes and is then deleted, and a repair that arrives after
    /// gets `.notFound` — Rust never recreates a deleted Stitch. A Stitch already gone is the
    /// outcome this call wanted.
    func delete(_ id: UUID) async {
        do {
            try await stitchService.delete(.stitch(id))
        } catch {
            // Still drop it from the UI, but log: an undeletable folder would otherwise
            // reappear on the next scan as a silent ghost.
            diag.log("delete: \(id.uuidString.prefix(8)) FAILED: \(error)")
        }
        captures.removeAll { $0.id == id }
    }

    /// Log a defect a caller found and has already turned into a sentence for the screen.
    /// `Diagnostics` is the only window into a device failure.
    func logDiagnostic(_ message: String) {
        diag.log(message)
    }

    /// Load the Stitch fresh through Rust, for Review or a repair queue to act on.
    ///
    /// Rust publishes a Stitch in one rename and replaces its manifest atomically, so an open
    /// never sees one half-written. When the saved session differs from the cached capture
    /// (another window repaired it), the capture is replaced and its preview re-assembled
    /// silently. A Stitch that is gone is dropped from `captures` and rethrown as `.notFound`.
    ///
    /// **Ordering.** Opens and repairs of one Stitch run one at a time in this window, oldest
    /// first, and adopt their result before the next starts; no result can be older than one
    /// already adopted. Previews render afterwards and can finish out of order; `assemble` drops
    /// a proxy whose session is no longer the capture's.
    func openStitch(_ id: UUID) async throws -> OpenedStitch {
        let service = stitchService
        let (opened, changed): (OpenedStitch, Bool)
        do {
            (opened, changed) = try await inOrder(id) {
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
    /// The service returns only once the Rust request has ended, even if this task is cancelled,
    /// so the next open or repair in line never runs while this save might still land. See
    /// `openStitch` for how results are ordered.
    func applyRepair(_ id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        let service = stitchService
        let (saved, changed): (OpenedStitch, Bool)
        do {
            (saved, changed) = try await inOrder(id) {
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

    /// Runs `body` after every earlier open or repair of `id` in this window has adopted its
    /// result. FIFO, and the wait is deliberately not cancellable: a cancelled caller still takes
    /// its turn, so nothing overtakes. Other windows keep their own `captures`, so this ordering is
    /// per window; Rust orders the saves themselves.
    private func inOrder<T>(_ id: UUID, _ body: () async throws -> T) async throws -> T {
        if stitchQueue[id] != nil {
            await withCheckedContinuation { stitchQueue[id, default: []].append($0) }
        } else {
            stitchQueue[id] = []
        }
        defer {
            // Hand the turn straight to the next caller, or end the queue.
            if var waiting = stitchQueue[id], !waiting.isEmpty {
                let next = waiting.removeFirst()
                stitchQueue[id] = waiting
                next.resume()
            } else {
                stitchQueue[id] = nil
            }
        }
        return try await body()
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
}
