import CoreGraphics
import Foundation
import StitchKit
import Synchronization
import Testing
@testable import Seamly

/// Polls an async condition for up to ten seconds — generous, so a loaded simulator does not
/// flake, and still a recorded failure when it runs out.
@MainActor
func waitUntil(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<2_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition never became true", sourceLocation: sourceLocation)
}

/// A one-shot rendezvous: one side `arrive()`s and suspends until the other `release()`s.
final class Checkpoint: Sendable {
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

/// The real Rust service, every call forwarded. Test doubles subclass it and override only the
/// call they watch or hold, so each stays a thin layer over what the app really does.
/// `@unchecked`: subclasses keep their own state in a `Mutex`.
class ForwardingStitchService: StitchServicing, @unchecked Sendable {
    let real: RustStitchService

    init(container: URL) {
        real = RustStitchService(appContainer: container)
    }

    func adoptSourceSet(staging: URL, set: NewSourceSet) async throws -> SavedSourceImages {
        try await real.adoptSourceSet(staging: staging, set: set)
    }

    func stitchSource(id: UUID) async throws -> OpenedStitch { try await real.stitchSource(id: id) }

    func listLibrary() throws -> LibraryListing { try real.listLibrary() }

    func delete(_ item: LibraryItemID) async throws { try await real.delete(item) }

    func debugPublishStitch(sourceID: UUID, seams: [Seam]) async throws -> OpenedStitch {
        try await real.debugPublishStitch(sourceID: sourceID, seams: seams)
    }

    func openStitch(id: UUID) async throws -> OpenedStitch { try await real.openStitch(id: id) }

    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        try await real.applyRepair(id: id, revision: revision, batch: batch)
    }

    func renderPreview(id: UUID) async throws -> CGImage {
        try await real.renderPreview(id: id)
    }

    func exportPNG(id: UUID, to url: URL) async throws {
        try await real.exportPNG(id: id, to: url)
    }

    func exportPDF(id: UUID, to url: URL) async throws -> Int {
        try await real.exportPDF(id: id, to: url)
    }
}

/// While `holdStitchSource()` is on, the next `stitchSource` suspends at `checkpoint` before it
/// reaches Rust, so a test can act while an import is "planning". `failNextStitchSource` makes
/// the next call throw instead of reaching Rust, leaving the set as it was.
final class HeldStitchService: ForwardingStitchService, @unchecked Sendable {
    let checkpoint = Checkpoint()
    private let state = Mutex<(hold: Bool, fail: (any Error)?)>((false, nil))

    func holdStitchSource() { state.withLock { $0.hold = true } }

    func failNextStitchSource(with error: any Error) { state.withLock { $0.fail = error } }

    override func stitchSource(id: UUID) async throws -> OpenedStitch {
        let (hold, failure) = state.withLock { state in
            defer { state = (false, nil) }
            return state
        }
        if hold { await checkpoint.arrive() }
        if let failure { throw failure }
        return try await super.stitchSource(id: id)
    }
}

enum TestFrames {
    /// Frames that share no rows: each is its own seeded noise field, so no order joins them and
    /// planning fails as disconnected.
    static func unrelated(count: Int, width: Int = 120, height: Int = 360) -> [CGImage] {
        (0..<count).map { index in
            var generator = SplitMix(seed: UInt64(index + 1) &* 0x9E37_79B9)
            let bpr = width * 4
            var buf = [UInt8](repeating: 255, count: bpr * height)
            for offset in stride(from: 0, to: buf.count, by: 4) {
                let value = UInt8(truncatingIfNeeded: generator.next())
                buf[offset] = value; buf[offset + 1] = value; buf[offset + 2] = value
            }
            let context = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: bpr, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return context.makeImage()!
        }
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

/// A throwaway directory, removed by `remove()`.
struct TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        // Best-effort temp cleanup; a leftover directory cannot affect another test.
        try? FileManager.default.removeItem(at: url)
    }
}

extension SessionStore {
    /// Test-only seeding of the app container in the layout Rust's store reads: the manifest, plus
    /// the `profile.icc` every Rust render is tagged with (named by the session's colour space).
    func writeAppStitch(_ session: StitchSession) throws {
        try writeManifest(session)
        let name = session.colorSpaceName ?? CGColorSpace.sRGB as String
        let icc = try #require(CGColorSpace(name: name as CFString)?.copyICCData(), "no ICC for \(name)")
        try (icc as Data).write(to: folder(for: session.id).appendingPathComponent("profile.icc"))
    }
}
