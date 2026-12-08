import CoreGraphics
import Foundation
import StitchBridge
import StitchKit

/// The app store, through Rust. Rust writes every record: it adopts the frames Swift stages as a
/// Source image set, plans and saves the Stitch it becomes, lists and deletes items, opens a
/// Stitch and atomically applies a repair to it, and hands back what it saved. Every save and
/// delete of one item is serialised inside Rust, across every window.
nonisolated protocol StitchServicing: Sendable {
    /// Makes `staging` — a folder of frame files inside the app container — a Source image set.
    /// Throws `StitchServiceError.alreadyExists` when the set or its Stitch is already saved.
    func adoptSourceSet(staging: URL, set: NewSourceSet) async throws -> SavedSourceImages

    /// Plans a set, saves its Stitch and removes the set. A planning failure is recorded on the
    /// set and thrown as `SourcePlanningError`.
    func stitchSource(id: UUID) async throws -> OpenedStitch

    /// Every Stitch and set, newest first, read on the calling thread.
    func listLibrary() throws -> LibraryListing

    /// Deletes after any save or stitch of the item ends. An item already gone is not an error.
    func delete(_ item: LibraryItemID) async throws

    #if DEBUG
    /// The debug seed's only way to save a Stitch with chosen geometry.
    func debugPublishStitch(sourceID: UUID, seams: [Seam]) async throws -> OpenedStitch
    #endif

    func openStitch(id: UUID) async throws -> OpenedStitch

    /// Saves `batch` against the Stitch at `revision`. Throws `CancellationError` only when the
    /// save was stopped before the manifest was replaced. A save that completed is returned even
    /// if the calling task was cancelled meanwhile; whether to present it is the caller's call.
    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch

    /// The saved Stitch drawn no taller than 4096 px, in its own colour space, for display.
    func renderPreview(id: UUID) async throws -> CGImage

    /// Writes the saved Stitch to `url` as a PNG tagged with its own colour profile. A failure
    /// leaves no file.
    func exportPNG(id: UUID, to url: URL) async throws

    /// Writes the saved Stitch to `url` as a PDF of pages at most 14 400 points tall and returns
    /// the page count. A failure leaves no file.
    func exportPDF(id: UUID, to url: URL) async throws -> Int
}

nonisolated enum LibraryItemID: Sendable, Hashable, CustomStringConvertible {
    case stitch(UUID)
    case source(UUID)

    var description: String {
        switch self {
        case .stitch(let id): "stitch \(id.uuidString.prefix(8))"
        case .source(let id): "source images \(id.uuidString.prefix(8))"
        }
    }
}

/// One frame file in a staged set, in source order. `id` is the keyframe id it keeps.
nonisolated struct SourceFrameFile: Sendable, Equatable {
    let id: UUID
    let filename: String
    let width: Int
    let height: Int
    /// An sRGB copy only planning reads, written when the set's own colour space is not sRGB.
    let matchingFilename: String?
}

/// What Swift hands over with a staged folder of frames.
nonisolated struct NewSourceSet: Sendable, Equatable {
    let id: UUID
    let stitchID: UUID
    let createdAt: Date
    let origin: SourceOrigin
    let endedEarly: Bool
    let colorSpaceName: String?
    /// The profile every frame is encoded in, which the Stitch's renders carry.
    let iccProfile: Data
    let frames: [SourceFrameFile]
}

nonisolated struct LibraryListing: Sendable {
    nonisolated struct Unreadable: Sendable {
        let item: LibraryItemID
        /// For `Diagnostics`, never for display.
        let detail: String
    }

    /// Newest first.
    let stitches: [OpenedStitch]
    /// Newest first.
    let sources: [SavedSourceImages]
    let unreadable: [Unreadable]
}

/// A saved Stitch as of one exact manifest: the session the renderer draws, the joins a
/// repair can answer, where the renderer draws every strip, and the revision a repair must be
/// made against.
nonisolated struct OpenedStitch: Sendable, Equatable {
    let session: StitchSession
    /// Repairable joins, top to bottom: every join in the chain.
    let joins: [StitchJoin]
    let placement: Placement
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
    /// The set, or the Stitch it becomes, is already saved.
    case alreadyExists
    /// The Stitch could not be drawn or its file written. No file is left.
    case renderFailed(detail: String)
    case unexpected(detail: String)
}

nonisolated struct RustStitchService: StitchServicing {
    /// The app's own container; Stitches live under `sessions/<id>/`, sets under
    /// `source-images/<id>/`.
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
    func adoptSourceSet(staging: URL, set: NewSourceSet) async throws -> SavedSourceImages {
        let bridgeSet = try Self.bridgeSet(set)
        try Task.checkCancellation()
        let adopted = try await perform {
            try await $0.adoptSourceSet(staging: staging.path, set: bridgeSet)
        }
        return try Self.source(adopted)
    }

    /// If the saved Stitch then fails to map onto `StitchSession`, this throws `.unreadable`
    /// even though the Stitch stands on disk.
    @concurrent
    func stitchSource(id: UUID) async throws -> OpenedStitch {
        try Task.checkCancellation()
        let snapshot = try await perform { try await $0.stitchSource(id: id.uuidString) }
        // Deliberately no cancellation check: a saved Stitch must be reported.
        return try Self.opened(snapshot)
    }

    func listLibrary() throws -> LibraryListing {
        let library: BridgeLibrary
        do {
            library = try StitchStoreRequest(appContainer: appContainer.path).listLibrary()
        } catch let error as BridgeStitchError {
            throw Self.serviceError(error)
        }
        var stitches: [OpenedStitch] = []
        var sources: [SavedSourceImages] = []
        var unreadable = try library.unreadable.map {
            LibraryListing.Unreadable(item: try Self.item($0.item), detail: $0.detail)
        }
        for entry in library.entries {
            // An entry Swift cannot map is reported like one Rust could not read: never dropped.
            switch entry {
            case .stitch(let snapshot):
                do { stitches.append(try Self.opened(snapshot)) } catch {
                    unreadable.append(.init(item: .stitch(try Self.uuid(snapshot.stitch.id, "stitch id")),
                                            detail: String(describing: error)))
                }
            case .sourceSet(let set):
                do { sources.append(try Self.source(set)) } catch {
                    unreadable.append(.init(item: .source(try Self.uuid(set.id, "set id")),
                                            detail: String(describing: error)))
                }
            }
        }
        return LibraryListing(stitches: stitches, sources: sources, unreadable: unreadable)
    }

    @concurrent
    func delete(_ item: LibraryItemID) async throws {
        let bridgeItem: BridgeItemId = switch item {
        case .stitch(let id): .stitch(id: id.uuidString)
        case .source(let id): .sourceSet(id: id.uuidString)
        }
        try await perform { try await $0.delete(item: bridgeItem) }
    }

    #if DEBUG
    @concurrent
    func debugPublishStitch(sourceID: UUID, seams: [Seam]) async throws -> OpenedStitch {
        let bridgeSeams = try seams.map {
            BridgeSeam(fromIndex: try Self.int64($0.fromIndex, "seam fromIndex"),
                       provisionalDy: try Self.int64($0.provisionalDy, "seam dy"),
                       provisionalDx: try Self.int64($0.provisionalDx, "seam dx"),
                       confidence: $0.confidence, isLowConfidence: $0.isLowConfidence)
        }
        let snapshot = try await perform {
            try await $0.debugPublishStitch(source: sourceID.uuidString, seams: bridgeSeams)
        }
        return try Self.opened(snapshot)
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

    @concurrent
    func renderPreview(id: UUID) async throws -> CGImage {
        try Task.checkCancellation()
        let bitmap = try await perform { try await $0.renderPreview(id: id.uuidString) }
        return try Self.image(bitmap)
    }

    @concurrent
    func exportPNG(id: UUID, to url: URL) async throws {
        try Task.checkCancellation()
        try await perform { try await $0.exportPng(id: id.uuidString, to: url.path) }
    }

    @concurrent
    func exportPDF(id: UUID, to url: URL) async throws -> Int {
        try Task.checkCancellation()
        let pages = try await perform { try await $0.exportPdf(id: id.uuidString, to: url.path) }
        return Int(pages)
    }

    /// Runs one generated await on its own request, forwarding Swift cancellation to Rust.
    private func perform<Value: Sendable>(
        _ operation: @escaping @concurrent @Sendable (StitchStoreRequest) async throws -> Value
    ) async throws -> Value {
        let request = StitchStoreRequest(appContainer: appContainer.path)
        let cancellation = Cancellation(request: request)
        // BoltFFI 0.32.1 can release a cancelled future before its next poll. The independent
        // task owns the generated await through normal completion; Rust decides whether a
        // cancellation still stops the work.
        let afterBridgeReturns = afterBridgeReturns
        let call = Task.detached(priority: Task.currentPriority) {
            let value = try await operation(request)
            afterBridgeReturns()
            return value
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
        case .alreadyExists: StitchServiceError.alreadyExists
        case .renderFailed(let detail): StitchServiceError.renderFailed(detail: detail)
        case .planning(let failure):
            switch failure {
            case .insufficientInput: SourcePlanningError.insufficientInput
            case .invalidInput: SourcePlanningError.invalidInput
            case .disconnected: SourcePlanningError.disconnected
            // Rust never reports a save failure as planning; if it does, it is a defect.
            case .saving: StitchServiceError.unexpected(detail: "planning failed with saving")
            }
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

    private static func bridgeSet(_ set: NewSourceSet) throws -> BridgeNewSourceSet {
        BridgeNewSourceSet(
            id: set.id.uuidString, stitchId: set.stitchID.uuidString,
            createdAt: set.createdAt.formatted(Date.ISO8601FormatStyle()),
            origin: bridged(set.origin), endedEarly: set.endedEarly,
            colorSpaceName: set.colorSpaceName, iccProfile: set.iccProfile,
            frames: try set.frames.map { frame in
                guard let width = UInt32(exactly: frame.width), let height = UInt32(exactly: frame.height) else {
                    throw SourcePlanningError.invalidInput
                }
                return BridgeSourceFrame(id: frame.id.uuidString, filename: frame.filename, width: width,
                                         height: height, matchingFilename: frame.matchingFilename)
            }
        )
    }

    private static func bridged(_ origin: SourceOrigin) -> BridgeOrigin {
        switch origin {
        case .photos: .photos
        case .video: .video
        case .broadcast: .broadcast
        }
    }

    // MARK: - Rust → Swift

    private static func source(_ set: BridgeSourceSet) throws -> SavedSourceImages {
        let origin: SourceOrigin = switch set.origin {
        case .photos: .photos
        case .video: .video
        case .broadcast: .broadcast
        }
        let status: SourceStatus = switch set.status {
        case .ready: .ready
        case .failed(let failure):
            switch failure {
            case .insufficientInput: .failed(.insufficientInput)
            case .invalidInput: .failed(.invalidInput)
            case .disconnected: .failed(.disconnected)
            case .saving: .failed(.saving)
            }
        }
        return SavedSourceImages(
            id: try uuid(set.id, "set id"),
            destinationID: try uuid(set.stitchId, "set stitch id"),
            createdAt: try date(set.createdAt),
            origin: origin,
            endedEarly: set.endedEarly,
            keyframes: try set.frames.enumerated().map { index, frame in
                Keyframe(id: try uuid(frame.id, "frame id"), filename: frame.filename,
                         pixelWidth: Int(frame.width), pixelHeight: Int(frame.height), index: index)
            },
            colorSpaceName: set.colorSpaceName,
            status: status
        )
    }

    private static func item(_ item: BridgeItemId) throws -> LibraryItemID {
        switch item {
        case .stitch(let id): .stitch(try uuid(id, "stitch id"))
        case .sourceSet(let id): .source(try uuid(id, "set id"))
        }
    }

    private static func opened(_ snapshot: BridgeStitchSnapshot) throws -> OpenedStitch {
        OpenedStitch(session: try session(snapshot.stitch),
                     joins: try snapshot.joins.map(join),
                     placement: try placement(snapshot.layout),
                     revision: StitchRevision(digest: snapshot.revision))
    }

    private static func placement(_ layout: BridgeLayout) throws -> Placement {
        Placement(
            width: Int(layout.width),
            totalHeight: Int(layout.height),
            spans: try layout.pieces.map { piece in
                Placement.Span(keyframeIndex: try int(piece.keyframeIndex, "piece keyframe index"),
                               srcY: Int(piece.srcY), height: Int(piece.height), destY: Int(piece.destY))
            }
        )
    }

    /// Rust's premultiplied BGRA as an image in the Stitch's own colour space.
    private static func image(_ bitmap: BridgeBitmap) throws -> CGImage {
        guard let space = CGColorSpace(iccData: Data(bitmap.iccProfile) as CFData) else {
            throw StitchServiceError.renderFailed(detail: "the preview's colour profile is not one CoreGraphics reads")
        }
        guard let provider = CGDataProvider(data: Data(bitmap.bytes) as CFData),
              let image = CGImage(
                  width: Int(bitmap.width), height: Int(bitmap.height),
                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(bitmap.bytesPerRow),
                  space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            throw StitchServiceError.renderFailed(detail: "the preview is not a valid \(bitmap.width)×\(bitmap.height) bitmap")
        }
        return image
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
