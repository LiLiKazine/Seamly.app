import CoreGraphics
import Foundation
import StitchKit

/// Where a Source image set's frames came from. It decides how their order is planned.
nonisolated enum SourceOrigin: String, Codable, Sendable {
    case photos, video, broadcast

    var strategy: SourceOrderStrategy {
        switch self {
        case .photos: .anyChain
        case .broadcast: .recoverOrInputOrder
        case .video: .inputOrder
        }
    }
}

nonisolated enum SourceFailure: String, Codable, Sendable {
    case insufficientInput
    case invalidInput
    case disconnected
    case planning
    case saving
}

nonisolated enum SourceStatus: Codable, Equatable, Sendable {
    case ready
    case failed(SourceFailure)
}

nonisolated struct SavedSourceImages: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let destinationID: UUID
    let createdAt: Date
    let origin: SourceOrigin
    /// A broadcast that stopped before the extension finalized it. Its Stitch keeps saying so.
    let endedEarly: Bool
    /// Keyframes stay in source order (picker, decode or capture) and keep their identities when
    /// stitched.
    let keyframes: [Keyframe]
    let colorSpaceNames: [String?]
    var status: SourceStatus
}

nonisolated struct SourceImageStore: Sendable {
    let sessions: SessionStore
    private let directory: URL
    private let diagnostics: Diagnostics

    init(containerURL: URL, diagnostics: Diagnostics = Diagnostics(containerURL: nil, category: .app)) {
        let containerURL = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        self.sessions = SessionStore(containerURL: containerURL)
        self.directory = containerURL.appendingPathComponent("source-images", isDirectory: true)
        self.diagnostics = diagnostics
    }

    func stage(_ images: [CGImage], origin: SourceOrigin) throws -> SavedSourceImages {
        guard images.count >= 2 else { throw SourcePlanningError.insufficientInput }

        let id = UUID()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: directory, create: true)
        defer { removeFolder(at: temporary) }
        // The Stitch manifest has one tag. Keep the original encoding only when that tag can
        // reconstruct the same RGB profile for every frame.
        let sharedProfileName = Self.sharedRGBProfileName(for: images)
        let outputColorSpace = sharedProfileName == nil ? CGColorSpace(name: CGColorSpace.sRGB)! : nil
        let keyframes = try images.enumerated().map { index, image in
            let filename = Self.filename(for: index)
            try KeyframeIO.writeRaw(image, to: temporary.appendingPathComponent(filename), colorSpace: outputColorSpace)
            return Keyframe(filename: filename, pixelWidth: image.width, pixelHeight: image.height, index: index)
        }
        let source = SavedSourceImages(
            id: id,
            destinationID: UUID(),
            createdAt: Date(),
            origin: origin,
            endedEarly: false,
            keyframes: keyframes,
            colorSpaceNames: Array(repeating: sharedProfileName ?? CGColorSpace.sRGB as String, count: images.count),
            status: .ready
        )
        try write(source, in: temporary)
        // The scratch directory is on the destination volume. This move publishes its complete
        // contents at once, and the OS can purge temporary files left behind by an interruption.
        try files.moveItem(at: temporary, to: folder(for: id))
        return source
    }

    /// Take a finished broadcast out of the App Group as a Source image set. Its keyframes, ids
    /// and capture order are kept; only the record is new. The set's record is written into the
    /// broadcast's own folder first and the folder then moves in ONE rename, so the App Group copy
    /// is consumed exactly once: an interruption before the rename leaves the broadcast where it
    /// was, to be adopted on the next scan, and nothing after it can import it again. The Stitch
    /// it becomes keeps the broadcast's id.
    func adoptBroadcast(folder broadcast: URL, session: StitchSession) throws -> SavedSourceImages {
        guard session.keyframes.count >= 2 else { throw SourcePlanningError.insufficientInput }
        let keyframes = session.keyframes.sorted { $0.index < $1.index }.enumerated().map { slot, keyframe in
            var keyframe = keyframe
            keyframe.index = slot
            return keyframe
        }
        let source = SavedSourceImages(
            id: UUID(),
            destinationID: session.id,
            createdAt: session.createdAt,
            origin: .broadcast,
            endedEarly: session.status == .recording,
            keyframes: keyframes,
            colorSpaceNames: Array(repeating: session.colorSpaceName, count: keyframes.count),
            status: .ready
        )
        try Self.validate(source)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(source, in: broadcast)
        try FileManager.default.moveItem(at: broadcast, to: folder(for: source.id))
        return source
    }

    /// Whether a broadcast with this id already became a set or a Stitch here.
    func hasAdopted(broadcastID: UUID) throws -> Bool {
        try isPublished(destinationID: broadcastID) || loadSources().contains { $0.destinationID == broadcastID }
    }

    func loadSources() throws -> [SavedSourceImages] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            return []
        }
        return entries.compactMap { entry -> SavedSourceImages? in
            guard let id = UUID(uuidString: entry.lastPathComponent) else { return nil }
            do {
                let source = try loadSource(id: id)
                if isPublished(source) {
                    // A readable manifest also reconciles a restart between publication and cleanup.
                    removeStaging(for: source.id)
                    return nil
                }
                return source
            } catch let error as CocoaError where Self.isMissingFile(error) {
                // A live writer only installs a complete directory. A folder missing metadata
                // can only be an abandoned partial source or a cleanup already underway.
                removeStaging(for: id)
                return nil
            } catch {
                diagnostics.log("source images \(id.uuidString): metadata read failed: \(error)")
                return nil
            }
        }.sorted { $0.createdAt > $1.createdAt }
    }

    func loadSource(id: UUID) throws -> SavedSourceImages {
        let data = try Data(contentsOf: metadataURL(in: folder(for: id)))
        let source = try JSONDecoder().decode(SavedSourceImages.self, from: data)
        guard source.id == id else { throw SourcePlanningError.invalidInput }
        try Self.validate(source)
        return source
    }

    /// A broadcast keeps the extension's file names, so a name is checked for shape, not spelling.
    private static func validate(_ source: SavedSourceImages) throws {
        let names = source.keyframes.map(\.filename)
        guard source.destinationID != source.id,
              source.keyframes.count >= 2,
              source.keyframes.count == source.colorSpaceNames.count,
              Set(source.keyframes.map(\.id)).count == source.keyframes.count,
              Set(names).count == names.count,
              source.keyframes.enumerated().allSatisfy({ index, frame in
                  frame.index == index && isPlainKeyframeName(frame.filename) &&
                      frame.pixelWidth > 0 && frame.pixelHeight > 0
              }) else {
            throw SourcePlanningError.invalidInput
        }
    }

    private static func isPlainKeyframeName(_ name: String) -> Bool {
        name.hasSuffix(".bgra") && !name.hasPrefix(".") && !name.contains("/")
    }

    func keyframeURL(_ keyframe: Keyframe, sourceID: UUID) -> URL {
        folder(for: sourceID).appendingPathComponent(keyframe.filename)
    }

    func planningInputs(for source: SavedSourceImages) -> [SourcePlanInput] {
        zip(source.keyframes, source.colorSpaceNames).map { keyframe, colorSpaceName in
            SourcePlanInput(
                url: keyframeURL(keyframe, sourceID: source.id),
                pixelWidth: keyframe.pixelWidth,
                pixelHeight: keyframe.pixelHeight,
                colorSpaceName: colorSpaceName
            )
        }
    }

    func recordFailure(_ failure: SourceFailure, for source: SavedSourceImages) {
        var updated = source
        updated.status = .failed(failure)
        do {
            try write(updated, in: folder(for: source.id))
        } catch {
            // If storage cannot write a status, the last metadata still exposes the images.
            diagnostics.log("source images \(source.id.uuidString): failure status write failed: \(error)")
        }
    }

    func isPublished(_ source: SavedSourceImages) -> Bool {
        isPublished(destinationID: source.destinationID)
    }

    func isPublished(destinationID: UUID) -> Bool {
        do {
            let session = try sessions.readManifest(for: destinationID)
            guard session.id == destinationID else {
                diagnostics.log("session \(destinationID.uuidString): unexpected manifest ID \(session.id.uuidString)")
                return false
            }
            return true
        } catch let error as CocoaError where Self.isMissingFile(error) {
            return false
        } catch {
            diagnostics.log("session \(destinationID.uuidString): manifest read failed: \(error)")
            return false
        }
    }

    /// Delete a saved set. A set already gone is the outcome asked for, not a failure.
    func delete(sourceID: UUID) throws {
        do {
            try FileManager.default.removeItem(at: folder(for: sourceID))
        } catch let error as CocoaError where Self.isMissingFile(error) {
            // Already removed — by its own publication, or another window's delete.
        }
    }

    func removeStaging(for id: UUID) {
        removeFolder(at: folder(for: id))
    }

    private func removeFolder(at folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            // A successful move or another cleanup already removed the temporary directory.
        } catch {
            diagnostics.log("source images \(folder.lastPathComponent): staging cleanup failed: \(error)")
        }
    }

    private func write(_ source: SavedSourceImages, in folder: URL) throws {
        let data = try JSONEncoder().encode(source)
        try data.write(to: metadataURL(in: folder), options: .atomic)
    }

    func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func metadataURL(in folder: URL) -> URL {
        folder.appendingPathComponent("source.json")
    }

    private static func filename(for index: Int) -> String {
        String(format: "kf-%04d.bgra", index)
    }

    private static func sharedRGBProfileName(for images: [CGImage]) -> String? {
        guard let name = images.first?.colorSpace?.name,
              let reconstructed = CGColorSpace(name: name), reconstructed.model == .rgb,
              images.allSatisfy({ image in
                  guard let space = image.colorSpace else { return false }
                  return CFEqual(space, reconstructed)
              }) else { return nil }
        return name as String
    }

    private static func isMissingFile(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }
}
