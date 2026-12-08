import Foundation
import StitchKit

nonisolated struct SourceImportWorkflow: Sendable {
    private let sourceStore: SourceImageStore
    private let planner: any SourcePlanning

    init(sourceStore: SourceImageStore, planner: any SourcePlanning) {
        self.sourceStore = sourceStore
        self.planner = planner
    }

    func stitch(sourceID: UUID) async throws -> UUID {
        try await SourceImportCoordinator.shared.stitch(sourceID: sourceID, in: sourceStore, with: planner)
    }

    /// Remove a set's frames, after any stitch attempt on it has finished — so a delete never
    /// pulls keyframes out from under a plan, and a set published meanwhile is already gone.
    func delete(sourceID: UUID) async throws {
        try await SourceImportCoordinator.shared.delete(sourceID: sourceID, in: sourceStore)
    }
}

private actor SourceImportCoordinator {
    static let shared = SourceImportCoordinator()

    private var waiters: [URL: [CheckedContinuation<Void, Never>]] = [:]
    private var publishedDestinations: [URL: UUID] = [:]

    func delete(sourceID: UUID, in sourceStore: SourceImageStore) async throws {
        let sourceFolder = sourceStore.folder(for: sourceID)
        while waiters[sourceFolder] != nil {
            await withCheckedContinuation { waiters[sourceFolder, default: []].append($0) }
        }
        try sourceStore.delete(sourceID: sourceID)
    }

    func stitch(sourceID: UUID, in sourceStore: SourceImageStore, with planner: any SourcePlanning) async throws -> UUID {
        let sourceFolder = sourceStore.folder(for: sourceID)
        // While planning suspends the actor, further attempts for this source wait for its result.
        while waiters[sourceFolder] != nil {
            try Task.checkCancellation()
            await withCheckedContinuation { waiters[sourceFolder, default: []].append($0) }
        }
        try Task.checkCancellation()
        if let destination = publishedDestinations[sourceFolder] {
            if sourceStore.isPublished(destinationID: destination) { return destination }
            publishedDestinations.removeValue(forKey: sourceFolder)
        }
        let source = try sourceStore.loadSource(id: sourceID)
        if sourceStore.isPublished(source) {
            return finishPublication(for: source, in: sourceStore)
        }

        waiters[sourceFolder] = []
        defer {
            waiters.removeValue(forKey: sourceFolder)?.forEach { $0.resume() }
        }

        var failure: SourceFailure = .planning
        do {
            let plan = try await planner.planSource(sourceStore.planningInputs(for: source), strategy: source.origin.strategy)
            try Task.checkCancellation()
            let session = try makeSession(for: source, plan: plan)
            failure = .saving
            // The gate orders this publication against a Rust repair or a delete of the same
            // Stitch from any window; see `StitchStoreCoordinator`.
            try await StitchStoreCoordinator.shared(for: sourceStore.sessions)
                .withExclusiveAccess(to: session.id, publishing: true) {
                    try publish(session, for: source, in: sourceStore)
                }
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            if failure == .planning {
                switch error as? SourcePlanningError {
                case .insufficientInput: failure = .insufficientInput
                case .invalidInput: failure = .invalidInput
                case .disconnected: failure = .disconnected
                case .unexpected, nil: break
                }
            }
            sourceStore.recordFailure(failure, for: source)
            throw error
        }
        return finishPublication(for: source, in: sourceStore)
    }

    private func publish(_ session: StitchSession, for source: SavedSourceImages, in sourceStore: SourceImageStore) throws {
        // Check inside the shared, synchronous publication turn before touching keyframes.
        guard !sourceStore.isPublished(source) else { return }
        let sessions = sourceStore.sessions
        let folder = try sessions.createFolder(for: session.id)
        let files = FileManager.default
        // Both folders are in the same app container. Link the immutable bytes so an interrupted
        // save retains its staged inputs without doubling their storage.
        for keyframe in session.keyframes {
            let from = sourceStore.keyframeURL(keyframe, sourceID: source.id)
            let to = sessions.keyframeURL(keyframe, in: folder)
            if files.fileExists(atPath: to.path) { try files.removeItem(at: to) }
            try files.linkItem(at: from, to: to)
        }

        try Task.checkCancellation()
        // The atomic manifest write publishes the Stitch. Cancellation after this point cannot
        // undo the save and can only suppress presentation of its result.
        try sessions.writeManifest(session)
    }

    private func finishPublication(for source: SavedSourceImages, in sourceStore: SourceImageStore) -> UUID {
        publishedDestinations[sourceStore.folder(for: source.id)] = source.destinationID
        sourceStore.removeStaging(for: source.id)
        return source.destinationID
    }

    private func makeSession(for source: SavedSourceImages, plan: FrozenSourcePlan) throws -> StitchSession {
        let inputs = source.keyframes
        let sortedSeams = plan.seams.sorted { $0.fromIndex < $1.fromIndex }
        guard inputs.count >= 2,
              plan.orderedInputIndices.sorted() == Array(inputs.indices),
              sortedSeams.map(\.fromIndex) == Array(0..<(inputs.count - 1)),
              sortedSeams.allSatisfy({ seam in
                  let preceding = inputs[plan.orderedInputIndices[seam.fromIndex]]
                  return seam.dy > 0 && seam.dy < preceding.pixelHeight &&
                      ChromeMeasurement.isValidConfidence(seam.confidence)
              }) else {
            throw SourcePlanningError.unexpected
        }

        var measurements: [Int: ChromeMeasurement] = [:]
        for bar in plan.automaticBars {
            guard inputs.indices.contains(bar.inputIndex),
                  measurements[bar.inputIndex] == nil,
                  bar.top >= 0, bar.bottom >= 0,
                  bar.top <= inputs[bar.inputIndex].pixelHeight / 2,
                  bar.bottom <= inputs[bar.inputIndex].pixelHeight / 2 - bar.top,
                  ChromeMeasurement.isValidConfidence(bar.topConfidence),
                  ChromeMeasurement.isValidConfidence(bar.bottomConfidence) else {
                throw SourcePlanningError.unexpected
            }
            measurements[bar.inputIndex] = ChromeMeasurement(
                insets: ChromeInsets(top: bar.top, bottom: bar.bottom),
                topConfidence: bar.topConfidence,
                bottomConfidence: bar.bottomConfidence
            )
        }

        let keyframes = plan.orderedInputIndices.enumerated().map { slot, inputIndex in
            var keyframe = inputs[inputIndex]
            keyframe.index = slot
            return keyframe
        }
        let chrome = plan.orderedInputIndices.map { inputIndex in
            let measurement = measurements[inputIndex]
            let automatic = measurement.flatMap { $0.topConfidence == 0 && $0.bottomConfidence == 0 ? nil : $0 }
            return KeyframeChrome(keyframeID: inputs[inputIndex].id, automatic: automatic)
        }
        return StitchSession(
            id: source.destinationID,
            createdAt: source.createdAt,
            status: source.endedEarly ? .recording : .complete,
            deviceScale: 1,
            orientation: inputs[0].pixelWidth > inputs[0].pixelHeight ? .landscape : .portrait,
            colorSpaceName: source.colorSpaceNames[0],
            keyframes: keyframes,
            seams: sortedSeams.map {
                Seam(fromIndex: $0.fromIndex, provisionalDy: $0.dy, provisionalDx: $0.dx,
                     confidence: $0.confidence, isLowConfidence: $0.isLowConfidence)
            },
            keyframeChrome: chrome,
            orderAssumed: plan.orderAssumed
        )
    }
}
