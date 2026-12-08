import CoreGraphics
import Foundation
import StitchKit

nonisolated enum PhotoSourceFailure: String, Codable, Sendable {
    case insufficientInput
    case invalidInput
    case disconnected
    case planning
    case saving
}

nonisolated enum PhotoSourceStatus: Codable, Equatable, Sendable {
    case ready
    case failed(PhotoSourceFailure)
}

nonisolated struct SavedPhotoSource: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let destinationID: UUID
    let createdAt: Date
    /// Keyframes stay in picker order and keep their identities when stitched.
    let keyframes: [Keyframe]
    let colorSpaceNames: [String?]
    var status: PhotoSourceStatus
}

nonisolated struct PhotoSourceStore: Sendable {
    let sessions: SessionStore
    private let directory: URL
    private let diagnostics: Diagnostics

    init(containerURL: URL, diagnostics: Diagnostics = Diagnostics(containerURL: nil, category: .app)) {
        let containerURL = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        self.sessions = SessionStore(containerURL: containerURL)
        self.directory = containerURL.appendingPathComponent("source-images", isDirectory: true)
        self.diagnostics = diagnostics
    }

    func stagePhotos(_ images: [CGImage]) throws -> SavedPhotoSource {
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
        let source = SavedPhotoSource(
            id: id,
            destinationID: UUID(),
            createdAt: Date(),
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

    func loadSources() throws -> [SavedPhotoSource] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            return []
        }
        return entries.compactMap { entry -> SavedPhotoSource? in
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

    func loadSource(id: UUID) throws -> SavedPhotoSource {
        let data = try Data(contentsOf: metadataURL(in: folder(for: id)))
        let source = try JSONDecoder().decode(SavedPhotoSource.self, from: data)
        guard source.id == id, source.destinationID != id,
              source.keyframes.count >= 2,
              source.keyframes.count == source.colorSpaceNames.count,
              Set(source.keyframes.map(\.id)).count == source.keyframes.count,
              source.keyframes.enumerated().allSatisfy({ index, frame in
                  frame.index == index && frame.filename == Self.filename(for: index) &&
                      frame.pixelWidth > 0 && frame.pixelHeight > 0
              }) else {
            throw SourcePlanningError.invalidInput
        }
        return source
    }

    func keyframeURL(_ keyframe: Keyframe, sourceID: UUID) -> URL {
        folder(for: sourceID).appendingPathComponent(keyframe.filename)
    }

    func planningInputs(for source: SavedPhotoSource) -> [SourcePlanInput] {
        zip(source.keyframes, source.colorSpaceNames).map { keyframe, colorSpaceName in
            SourcePlanInput(
                url: keyframeURL(keyframe, sourceID: source.id),
                pixelWidth: keyframe.pixelWidth,
                pixelHeight: keyframe.pixelHeight,
                colorSpaceName: colorSpaceName
            )
        }
    }

    func recordFailure(_ failure: PhotoSourceFailure, for source: SavedPhotoSource) {
        var updated = source
        updated.status = .failed(failure)
        do {
            try write(updated, in: folder(for: source.id))
        } catch {
            // If storage cannot write a status, the last metadata still exposes the images.
            diagnostics.log("source images \(source.id.uuidString): failure status write failed: \(error)")
        }
    }

    func isPublished(_ source: SavedPhotoSource) -> Bool {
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

    private func write(_ source: SavedPhotoSource, in folder: URL) throws {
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
