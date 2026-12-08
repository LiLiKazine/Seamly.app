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

/// Why a set has no Stitch. Rust records the first, second, third and fifth; `planning` is the
/// wording kept for a planner that fails in a way it does not name.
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

/// A saved Source image set, as Rust's record describes it.
nonisolated struct SavedSourceImages: Equatable, Identifiable, Sendable {
    let id: UUID
    /// The Stitch this set becomes. A broadcast's set and Stitch both keep the broadcast's id.
    let destinationID: UUID
    let createdAt: Date
    let origin: SourceOrigin
    /// A broadcast that stopped before the extension finalized it. Its Stitch keeps saying so.
    let endedEarly: Bool
    /// In source order (picker, decode or capture); `index` is the position. They keep their ids
    /// when stitched.
    let keyframes: [Keyframe]
    /// Every frame of a set is encoded in this one colour space.
    let colorSpaceName: String?
    var status: SourceStatus
}

/// Writes a set's pixel files and hands them to Rust, which writes the record.
///
/// Swift owns decoding and colour conversion, so it writes the frames — raw BGRA in the set's one
/// colour space, plus an sRGB copy of each for planning when that space is not sRGB — into a
/// staging folder inside the app container. `StitchServicing.adoptSourceSet` moves the folder into
/// place. Nothing here writes a record.
nonisolated struct SourceImageStore: Sendable {
    let service: any StitchServicing
    private let directory: URL
    private let stagingDirectory: URL
    private let diagnostics: Diagnostics
    /// Links one broadcast frame into staging. Only a test replaces it, to refuse the link.
    private let linkFrame: @Sendable (URL, URL) throws -> Void

    init(containerURL: URL, service: any StitchServicing,
         diagnostics: Diagnostics = Diagnostics(containerURL: nil, category: .app),
         linkFrame: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.linkItem(at: $0, to: $1) }) {
        let containerURL = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        self.service = service
        self.directory = containerURL.appendingPathComponent("source-images", isDirectory: true)
        self.stagingDirectory = containerURL.appendingPathComponent("staging", isDirectory: true)
        self.diagnostics = diagnostics
        self.linkFrame = linkFrame
    }

    /// Writes `images` as a new set and adopts it. The default ids and date are a fresh import's;
    /// the debug seed passes fixed ones.
    @concurrent
    func stage(_ images: [CGImage], origin: SourceOrigin, id: UUID = UUID(), stitchID: UUID = UUID(),
               createdAt: Date = Date()) async throws -> SavedSourceImages {
        guard images.count >= 2 else { throw SourcePlanningError.insufficientInput }
        let staging = try makeStagingFolder()
        do {
            // A set has one colour space. Keep the original encoding only when one name can
            // reconstruct the same RGB profile for every frame; otherwise convert to sRGB.
            let sharedName = Self.sharedRGBProfileName(for: images)
            let space = try Self.colorSpace(named: sharedName ?? CGColorSpace.sRGB as String)
            var frames: [SourceFrameFile] = []
            for (index, image) in images.enumerated() {
                try Task.checkCancellation()
                let filename = String(format: "kf-%04d.bgra", index)
                try KeyframeIO.writeRaw(image, to: staging.appendingPathComponent(filename),
                                        colorSpace: sharedName == nil ? space : nil)
                let matching = try writeMatchingCopy(of: image, named: filename, in: staging, space: space)
                frames.append(SourceFrameFile(id: UUID(), filename: filename, width: image.width,
                                              height: image.height, matchingFilename: matching))
            }
            let set = NewSourceSet(id: id, stitchID: stitchID, createdAt: createdAt, origin: origin,
                                   endedEarly: false, colorSpaceName: space.name as String?,
                                   iccProfile: try Self.iccProfile(of: space), frames: frames)
            return try await service.adoptSourceSet(staging: staging, set: set)
        } catch {
            removeStaging(staging)
            throw error
        }
    }

    nonisolated enum BroadcastAdoption: Sendable {
        case adopted(SavedSourceImages)
        /// This broadcast is already a set or a Stitch here.
        case alreadyAdopted
    }

    /// Takes a finished broadcast out of the App Group as a Source image set. Its keyframes, ids,
    /// date and capture order are kept, and the set and its Stitch keep the broadcast's id.
    ///
    /// The frames are linked into a staging folder, never moved, so the App Group copy is removed
    /// only once Rust has adopted the set. Rust refusing the id as already saved is what makes
    /// that safe to repeat: an interruption between adopting and removing is finished by the next
    /// scan, which drops the leftover broadcast.
    ///
    /// Every window scans the App Group, so another one may take the same broadcast first. Its
    /// folder vanishing under the link means that window has it; vanishing after this window's
    /// adoption means that window dropped the leftover. Neither is a failure here.
    @concurrent
    func adoptBroadcast(folder broadcast: URL, session: StitchSession) async throws -> BroadcastAdoption {
        guard session.keyframes.count >= 2 else { throw SourcePlanningError.insufficientInput }
        let keyframes = session.keyframes.sorted { $0.index < $1.index }
        let space = try Self.colorSpace(named: session.colorSpaceName ?? CGColorSpace.sRGB as String)
        let staging = try makeStagingFolder()
        let adoption: BroadcastAdoption
        do {
            var frames: [SourceFrameFile] = []
            for keyframe in keyframes {
                try Task.checkCancellation()
                let from = broadcast.appendingPathComponent(keyframe.filename)
                do {
                    try link(from, to: staging.appendingPathComponent(keyframe.filename))
                } catch let error as CocoaError where Self.isMissingFile(error)
                            && !FileManager.default.fileExists(atPath: broadcast.path) {
                    throw TakenByAnotherWindow()
                }
                var matching: String?
                if !Self.isSRGB(space) {
                    let image = try KeyframeIO.readRaw(from: from, width: keyframe.pixelWidth,
                                                       height: keyframe.pixelHeight, colorSpace: space)
                    matching = try writeMatchingCopy(of: image, named: keyframe.filename, in: staging, space: space)
                }
                frames.append(SourceFrameFile(id: keyframe.id, filename: keyframe.filename,
                                              width: keyframe.pixelWidth, height: keyframe.pixelHeight,
                                              matchingFilename: matching))
            }
            let set = NewSourceSet(id: session.id, stitchID: session.id, createdAt: session.createdAt,
                                   origin: .broadcast, endedEarly: session.status == .recording,
                                   colorSpaceName: space.name as String?,
                                   iccProfile: try Self.iccProfile(of: space), frames: frames)
            adoption = .adopted(try await service.adoptSourceSet(staging: staging, set: set))
        } catch StitchServiceError.alreadyExists {
            removeStaging(staging)
            adoption = .alreadyAdopted
        } catch is TakenByAnotherWindow {
            removeStaging(staging)
            return .alreadyAdopted
        } catch {
            removeStaging(staging)
            throw error
        }
        do {
            try FileManager.default.removeItem(at: broadcast)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            // Another window dropped it as already adopted.
        } catch {
            // The set is saved either way; the next scan drops the leftover as already adopted.
            diagnostics.log("broadcast \(broadcast.lastPathComponent): removal after adoption FAILED: \(error)")
        }
        return adoption
    }

    private struct TakenByAnotherWindow: Error {}

    func keyframeURL(_ keyframe: Keyframe, sourceID: UUID) -> URL {
        directory.appendingPathComponent(sourceID.uuidString, isDirectory: true)
            .appendingPathComponent(keyframe.filename)
    }

    /// Removes staging folders an interrupted import left behind. Only old ones: another window
    /// may be filling a fresh one right now.
    func sweepStaging(olderThan age: TimeInterval = 3600) {
        let files = FileManager.default
        let entries: [URL]
        do {
            entries = try files.contentsOfDirectory(at: stagingDirectory,
                                                    includingPropertiesForKeys: [.contentModificationDateKey])
        } catch let error as CocoaError where Self.isMissingFile(error) {
            return   // Nothing has ever been staged.
        } catch {
            diagnostics.log("staging sweep: listing FAILED: \(error)")
            return
        }
        for entry in entries {
            do {
                let modified = try entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                guard let modified, Date().timeIntervalSince(modified) > age else { continue }
                try files.removeItem(at: entry)
            } catch {
                diagnostics.log("staging sweep: \(entry.lastPathComponent) FAILED: \(error)")
            }
        }
    }

    /// Removes every staging folder, whatever its age. Only the debug reset may, before any
    /// import can be running.
    func removeAllStaging() throws {
        do {
            try FileManager.default.removeItem(at: stagingDirectory)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            // Nothing has ever been staged.
        }
    }

    private func makeStagingFolder() throws -> URL {
        let folder = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func removeStaging(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch let error as CocoaError where Self.isMissingFile(error) {
            // Rust moved it into place before the failure, or it was never filled.
        } catch {
            diagnostics.log("staging \(folder.lastPathComponent): cleanup FAILED: \(error)")
        }
    }

    /// Writes the sRGB copy planning reads, or nothing when `space` is already sRGB.
    private func writeMatchingCopy(of image: CGImage, named filename: String, in folder: URL,
                                   space: CGColorSpace) throws -> String? {
        guard !Self.isSRGB(space) else { return nil }
        let name = filename.replacingOccurrences(of: ".bgra", with: ".srgb.bgra")
        try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name),
                                colorSpace: try Self.colorSpace(named: CGColorSpace.sRGB as String))
        return name
    }

    /// Both containers live on the data volume, so a frame is linked rather than copied. Copying
    /// the bytes is equivalent, so any refused link — across volumes, or between sandboxed
    /// containers — falls back to a copy; only the copy's own failure is an error.
    private func link(_ source: URL, to destination: URL) throws {
        do {
            try linkFrame(source, destination)
        } catch {
            let crossVolume = ((error as? CocoaError)?.underlying as? POSIXError)?.code == .EXDEV
            if !crossVolume {
                diagnostics.log("broadcast frame \(source.lastPathComponent): link refused, copying: \(error)")
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private static func isSRGB(_ space: CGColorSpace) -> Bool {
        space.name == CGColorSpace.sRGB
    }

    private static func colorSpace(named name: String) throws -> CGColorSpace {
        guard let space = CGColorSpace(name: name as CFString) else { throw SourcePlanningError.invalidInput }
        return space
    }

    private static func iccProfile(of space: CGColorSpace) throws -> Data {
        guard let data = space.copyICCData() as Data?, !data.isEmpty else { throw SourcePlanningError.invalidInput }
        return data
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
