import Foundation
import StitchBridge
import StitchKit

/// Opens saved Stitches and applies guided-repair batches to them. Rust owns the manifest:
/// it reads, validates, repairs and atomically replaces it, and hands back what it saved.
nonisolated protocol StitchServicing: Sendable {
    func openStitch(id: UUID) async throws -> OpenedStitch

    /// Saves `batch` against the Stitch at `revision`. Throws `CancellationError` only when the
    /// save was stopped before the manifest was replaced. A save that completed is returned even
    /// if the calling task was cancelled meanwhile; whether to present it is the caller's call.
    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch
}

/// A saved Stitch as of one exact manifest: the session the renderer draws, the joins a
/// repair can answer, and the revision a repair must be made against.
nonisolated struct OpenedStitch: Sendable, Equatable {
    let session: StitchSession
    /// Repairable joins, top to bottom. A join across a segment break is never listed.
    let joins: [StitchJoin]
    let revision: StitchRevision
}

/// Which saved bytes an `OpenedStitch` came from. Opaque: only hand it back to `applyRepair`.
nonisolated struct StitchRevision: Sendable, Hashable {
    fileprivate let digest: String
}

/// One join between keyframes `fromIndex` and `fromIndex + 1`, with Rust's bounds for it.
nonisolated struct StitchJoin: Sendable, Equatable {
    let fromIndex: Int
    let upper: UUID
    let lower: UUID
    let dy: Int
    let dx: Int
    let confidence: Double
    let isLowConfidence: Bool
    /// Inclusive range an adjusted `dy` is clamped to.
    let dyRange: ClosedRange<Int>
    let upperContentBottom: Int
    let lowerContentTop: Int
    let lowerContentBottom: Int
    let lowerPixelHeight: Int
}

/// One batch of answers, saved together or not at all. Joins are applied before bars.
nonisolated struct StitchRepairBatch: Sendable, Equatable {
    nonisolated struct JoinKey: Sendable, Hashable {
        let upper: UUID
        let lower: UUID
    }

    nonisolated enum JoinAnswer: Sendable, Equatable {
        /// Keep the saved offset exactly, and clear the review flag.
        case confirm
        /// Save this offset, clamped to the join's `dyRange`, and clear the review flag.
        case adjust(Int)
    }

    /// Both edges' values in source pixels, clamped by the combined-crop ceiling, top first.
    nonisolated struct BarAnswer: Sendable, Equatable {
        var top: Int
        var bottom: Int
    }

    var joins: [JoinKey: JoinAnswer] = [:]
    /// Keyed by keyframe id.
    var bars: [UUID: BarAnswer] = [:]
}

/// `detail` is diagnostic text for `Diagnostics`, never for display; user-visible wording
/// belongs to `CaptureCondition`.
nonisolated enum StitchServiceError: Error, Equatable, Sendable {
    /// The Stitch is gone, including one deleted while a save was in progress.
    case notFound
    /// The Stitch changed since the revision the repair was made against. Nothing was saved.
    case staleRevision
    /// The manifest exists but the file could not be read (permissions, not a file).
    case readFailed(detail: String)
    /// The manifest was read but is not a valid saved Stitch, or Rust returned something
    /// that does not map onto `StitchSession`.
    case unreadable(detail: String)
    /// The batch does not fit this Stitch. Nothing was saved.
    case invalidRepair(detail: String)
    /// Writing the repaired manifest failed. The previous manifest is untouched.
    case writeFailed(detail: String)
    case unexpected(detail: String)
}

nonisolated struct RustStitchService: StitchServicing {
    /// The app's own container; Stitches live under `sessions/<id>/`.
    let appContainer: URL
    /// Test seam: runs inside the independent call task after Rust has returned successfully
    /// and before the caller resumes. Only the `#if DEBUG` initializer sets it; otherwise a no-op.
    private let afterBridgeReturns: @Sendable () -> Void

    init(appContainer: URL) {
        self.appContainer = appContainer
        self.afterBridgeReturns = {}
    }

    #if DEBUG
    /// For tests only: lets a test cancel the calling task after a real save has completed.
    /// Debug-only so release code cannot reach it.
    init(appContainer: URL, afterBridgeReturns: @escaping @Sendable () -> Void) {
        self.appContainer = appContainer
        self.afterBridgeReturns = afterBridgeReturns
    }
    #endif

    @concurrent
    func openStitch(id: UUID) async throws -> OpenedStitch {
        try Task.checkCancellation()
        let snapshot = try await perform { try await $0.openStitch(id: id.uuidString) }
        // Opening has no side effects, so a caller that left has nothing to miss.
        try Task.checkCancellation()
        return try Self.opened(snapshot)
    }

    /// If Rust's saved records then fail to map onto `StitchSession`, this throws `.unreadable`
    /// even though the save stands on disk.
    @concurrent
    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        let bridgeBatch = try Self.bridgeBatch(batch)
        // Nothing has started yet, so a caller that already left gets no save at all.
        try Task.checkCancellation()
        let snapshot = try await perform {
            try await $0.applyRepair(id: id.uuidString, revision: revision.digest, batch: bridgeBatch)
        }
        // Deliberately no cancellation check: the save is on disk and must be reported.
        return try Self.opened(snapshot)
    }

    /// Runs one generated await on its own request, forwarding Swift cancellation to Rust.
    private func perform(
        _ operation: @escaping @concurrent @Sendable (StitchStoreRequest) async throws -> BridgeStitchSnapshot
    ) async throws -> BridgeStitchSnapshot {
        let request = StitchStoreRequest(appContainer: appContainer.path)
        let cancellation = Cancellation(request: request)
        // BoltFFI 0.32.1 can release a cancelled future before its next poll. The independent
        // task owns the generated await through normal completion; Rust decides whether a
        // cancellation still stops the work.
        let afterBridgeReturns = afterBridgeReturns
        let call = Task.detached(priority: Task.currentPriority) {
            let snapshot = try await operation(request)
            afterBridgeReturns()
            return snapshot
        }
        do {
            return try await withTaskCancellationHandler {
                try await call.value
            } onCancel: {
                cancellation.handle.cancel()
            }
        } catch let error as BridgeStitchError {
            throw Self.serviceError(error)
        } catch {
            throw StitchServiceError.unexpected(detail: String(describing: error))
        }
    }

    // BoltFFI does not annotate generated classes as Sendable. This distinct handle is
    // owned only by the cancellation handler and only sets an atomic flag in Rust.
    private struct Cancellation: @unchecked Sendable {
        let handle: StitchStoreCancellation

        init(request: StitchStoreRequest) {
            handle = request.cancellation()
        }
    }

    private static func serviceError(_ error: BridgeStitchError) -> any Error {
        switch error {
        case .notFound: StitchServiceError.notFound
        case .staleRevision: StitchServiceError.staleRevision
        case .cancelled: CancellationError()
        case .readFailed(let detail): StitchServiceError.readFailed(detail: detail)
        case .unreadable(let detail): StitchServiceError.unreadable(detail: detail)
        case .invalidRepair(let detail): StitchServiceError.invalidRepair(detail: detail)
        case .writeFailed(let detail): StitchServiceError.writeFailed(detail: detail)
        // Swift only ever sends `UUID.uuidString`, so Rust rejecting an id is a defect here.
        case .invalidArgument(let detail): StitchServiceError.unexpected(detail: "invalid argument: \(detail)")
        case .unexpected(let detail): StitchServiceError.unexpected(detail: detail)
        }
    }

    // MARK: - Swift → Rust

    private static func bridgeBatch(_ batch: StitchRepairBatch) throws -> BridgeRepairBatch {
        // Sorted so the same batch always crosses in the same order.
        let joins = try batch.joins
            .sorted { ($0.key.upper.uuidString, $0.key.lower.uuidString) < ($1.key.upper.uuidString, $1.key.lower.uuidString) }
            .map { key, answer in
                let bridgeAnswer: BridgeJoinAnswer = switch answer {
                case .confirm: .confirm
                case .adjust(let dy): .adjust(dy: try int64(dy, "join dy"))
                }
                return BridgeJoinRepair(upper: key.upper.uuidString, lower: key.lower.uuidString, answer: bridgeAnswer)
            }
        let bars = try batch.bars
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { frame, answer in
                BridgeBarRepair(frame: frame.uuidString, top: try int64(answer.top, "bar top"),
                                bottom: try int64(answer.bottom, "bar bottom"))
            }
        return BridgeRepairBatch(joins: joins, bars: bars)
    }

    private static func int64(_ value: Int, _ field: String) throws -> Int64 {
        guard let exact = Int64(exactly: value) else {
            throw StitchServiceError.invalidRepair(detail: "\(field) \(value) does not fit Int64")
        }
        return exact
    }

    // MARK: - Rust → Swift

    private static func opened(_ snapshot: BridgeStitchSnapshot) throws -> OpenedStitch {
        OpenedStitch(session: try session(snapshot.stitch),
                     joins: try snapshot.joins.map(join),
                     revision: StitchRevision(digest: snapshot.revision))
    }

    private static func session(_ stitch: BridgeSavedStitch) throws -> StitchSession {
        let session = StitchSession(
            id: try uuid(stitch.id, "stitch id"),
            createdAt: try date(stitch.createdAt),
            status: status(stitch.status),
            deviceScale: stitch.deviceScale,
            orientation: orientation(stitch.orientation),
            colorSpaceName: stitch.colorSpaceName,
            keyframes: try stitch.keyframes.map { keyframe in
                Keyframe(id: try uuid(keyframe.id, "keyframe id"), filename: keyframe.filename,
                         pixelWidth: try int(keyframe.pixelWidth, "pixelWidth"),
                         pixelHeight: try int(keyframe.pixelHeight, "pixelHeight"),
                         index: try int(keyframe.index, "keyframe index"))
            },
            seams: try stitch.seams.map { seam in
                Seam(fromIndex: try int(seam.fromIndex, "seam fromIndex"),
                     provisionalDy: try int(seam.provisionalDy, "provisionalDy"),
                     provisionalDx: try int(seam.provisionalDx, "provisionalDx"),
                     confidence: seam.confidence, isLowConfidence: seam.isLowConfidence)
            },
            segmentBreaks: try stitch.segmentBreaks.map { segmentBreak in
                SegmentBreak(afterKeyframeIndex: try int(segmentBreak.afterKeyframeIndex, "afterKeyframeIndex"),
                             reason: reason(segmentBreak.reason))
            },
            keyframeChrome: try stitch.keyframeChrome.map { record in
                KeyframeChrome(
                    keyframeID: try uuid(record.keyframeId, "chrome keyframe id"),
                    automatic: try record.automatic.map { automatic in
                        ChromeMeasurement(insets: ChromeInsets(top: try int(automatic.top, "automatic top"),
                                                               bottom: try int(automatic.bottom, "automatic bottom")),
                                          topConfidence: automatic.topConfidence,
                                          bottomConfidence: automatic.bottomConfidence)
                    },
                    userOverride: try record.userOverride.map { user in
                        ChromeOverride(top: try user.top.map { try int($0, "override top") },
                                       bottom: try user.bottom.map { try int($0, "override bottom") })
                    }
                )
            },
            topTrim: try int(stitch.topTrim, "topTrim"),
            bottomTrim: try int(stitch.bottomTrim, "bottomTrim"),
            orderAssumed: stitch.orderAssumed
        )
        do {
            try session.validateKeyframeChrome()
        } catch {
            throw StitchServiceError.unreadable(detail: String(describing: error))
        }
        return session
    }

    private static func status(_ status: BridgeStitchStatus) -> SessionStatus {
        switch status {
        case .recording: .recording
        case .complete: .complete
        }
    }

    private static func orientation(_ orientation: BridgeCaptureOrientation) -> CaptureOrientation {
        switch orientation {
        case .portrait: .portrait
        case .landscape: .landscape
        }
    }

    private static func reason(_ reason: BridgeSegmentBreakReason) -> SegmentBreakReason {
        switch reason {
        case .lostLock: .lostLock
        case .rotation: .rotation
        }
    }

    private static func join(_ join: BridgeRepairableJoin) throws -> StitchJoin {
        let minDy = try int(join.minDy, "minDy"), maxDy = try int(join.maxDy, "maxDy")
        guard minDy <= maxDy else {
            throw StitchServiceError.unreadable(detail: "join \(join.fromIndex) bounds \(minDy)...\(maxDy)")
        }
        return StitchJoin(
            fromIndex: try int(join.fromIndex, "join fromIndex"),
            upper: try uuid(join.upper, "join upper"),
            lower: try uuid(join.lower, "join lower"),
            dy: try int(join.dy, "join dy"),
            dx: try int(join.dx, "join dx"),
            confidence: join.confidence,
            isLowConfidence: join.isLowConfidence,
            dyRange: minDy...maxDy,
            upperContentBottom: try int(join.upperContentBottom, "upperContentBottom"),
            lowerContentTop: try int(join.lowerContentTop, "lowerContentTop"),
            lowerContentBottom: try int(join.lowerContentBottom, "lowerContentBottom"),
            lowerPixelHeight: try int(join.lowerPixelHeight, "lowerPixelHeight")
        )
    }

    private static func uuid(_ text: String, _ field: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else {
            throw StitchServiceError.unreadable(detail: "\(field) \(text) is not a UUID")
        }
        return id
    }

    private static func int(_ value: Int64, _ field: String) throws -> Int {
        guard let exact = Int(exactly: value) else {
            throw StitchServiceError.unreadable(detail: "\(field) \(value) does not fit Int")
        }
        return exact
    }

    /// The same strategy `SessionStore`'s decoder uses (`JSONDecoder.DateDecodingStrategy.iso8601`).
    private static func date(_ text: String) throws -> Date {
        do {
            return try Date.ISO8601FormatStyle().parse(text)
        } catch {
            throw StitchServiceError.unreadable(detail: "createdAt \(text): \(error)")
        }
    }
}
