#if DEBUG
import CoreGraphics
import Foundation
import StitchKit

/// Writes one deliberately misaligned capture into app storage, so a UI test can reach the repair
/// screen without driving the system photo picker.
///
/// **Debug builds only, and only when asked.** Spec 1 deferred UI-test seeding rather than adding
/// test-only hooks; this reverses that for the repair screen specifically, because the picker's
/// cells carry no distinguishing labels — a test that taps them is exactly the test that keeps
/// passing while the screen is broken, which this project has already shipped once (an invisible
/// record button survived 42 unit tests, 4 UI tests and eleven reviews).
///
/// The frames are synthesized rather than bundled: no binary asset, deterministic, and the stored
/// offset can be made wrong on purpose so there is genuinely something to fix.
enum DebugSeed {
    static let launchArgument = "-SeamlySeedMisalignedCapture"

    /// Wipes every capture from app storage, independent of the seed above.
    ///
    /// Exists because the seed writes into the same on-disk store every other UI test reads,
    /// and nothing removed it once written — so `RepairUITests` (which alphabetizes before
    /// `SeamlyUITests`) left a capture behind that made `testHomeShowsRecordFirst` see a
    /// non-empty Home on a simulator that had already run the suite once. That produced the
    /// exact lie `CLAUDE.md` warns about: green on a freshly erased device, red on a dirty one,
    /// with an unwritten "erase between runs" ritual as the only thing keeping it green. A test
    /// that needs a known-empty store now asks for one explicitly instead of hoping nothing ran
    /// first.
    static let resetLaunchArgument = "-SeamlyResetCaptures"

    /// A fixed id, so repeated launches replace the seed instead of piling up captures.
    static let id = UUID(uuidString: "5EED0000-0000-0000-0000-00000000C0DE")!

    private static let frameWidth = 300
    private static let frameHeight = 700
    /// What the frames were actually cropped at.
    private static let trueDy = 360
    /// What the manifest claims, which is what the user has to drag away. 60 px past the truth —
    /// far enough to duplicate a visible band of rows, and far outside the ±16 px the old draw
    /// path would have quietly fixed.
    static let storedDy = 420

    /// `@MainActor` names the actual requirement (`CaptureModel.appContainerURL()` reads/creates a
    /// directory and is declared on a `@MainActor` type); it does not depend on this app target's
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` default holding for a debug-only file. Called
    /// from `SeamlyApp.init()`, which the same default (or this annotation, if that ever changes)
    /// makes MainActor too.
    ///
    /// Rust is the only writer of the app store, so the seed stages its frames like any import
    /// and asks Rust to save them with the wrong geometry. That is async and `SeamlyApp.init()` is
    /// not, so this starts the work and leaves it in `seeding`; `AppShell` awaits that before its
    /// first scan, so the seed is on disk before anything lists captures. A reset asked for on the
    /// same launch runs first, inside the same task.
    @MainActor
    static func seedIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        let reset = arguments.contains(resetLaunchArgument)
        let seed = arguments.contains(launchArgument)
        guard reset || seed else { return }
        let container = CaptureModel.appContainerURL()
        let service = RustStitchService(appContainer: container)
        seeding = Task {
            if reset {
                do {
                    try await resetAllCaptures(in: container, service: service)
                } catch {
                    // Loud: a test that assumed an empty store must not fail far from this cause.
                    print("Seamly: DebugSeed reset FAILED: \(error)")
                }
            }
            guard seed else { return }
            do {
                try await Self.seed(in: container, service: service)
            } catch {
                // A failed seed must be loud: the UI test that depends on it would otherwise fail
                // somewhere far away, looking like a bug in the repair screen.
                print("Seamly: DebugSeed FAILED: \(error)")
            }
        }
    }

    /// The reset and seed started by `seedIfRequested()`, if either was asked for.
    @MainActor
    private(set) static var seeding: Task<Void, Never>?

    /// Every Library item goes, through Rust: Stitches and Source image sets alike, since Home
    /// opens on either. Staged frames go too; nothing can be importing this early in a launch.
    private static func resetAllCaptures(in container: URL, service: RustStitchService) async throws {
        let listing = try service.listLibrary()
        var items = listing.stitches.map { LibraryItemID.stitch($0.session.id) }
            + listing.sources.map { LibraryItemID.source($0.id) }
            + listing.unreadable.map(\.item)
        // A seeded item Rust could not even list is still named by its fixed id.
        items += [.stitch(id), .source(id)]
        for item in items {
            try await service.delete(item)
        }
        try SourceImageStore(containerURL: container, service: service).removeAllStaging()
    }

    static func seed(in container: URL, service: RustStitchService) async throws {
        // Replace an earlier seed. A delete of an item that is not there succeeds.
        try await service.delete(.stitch(id))
        try await service.delete(.source(id))

        let source = makeSource(width: frameWidth, height: frameHeight + trueDy)
        let crops = try (0..<2).map { index in
            guard let crop = source.cropping(to: CGRect(x: 0, y: index * trueDy, width: frameWidth, height: frameHeight))
            else { throw SeedError.crop }
            return crop
        }
        let store = SourceImageStore(containerURL: container, service: service)
        _ = try await store.stage(crops, origin: .photos, id: id, stitchID: id,
                                  createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        // Wrong on purpose, and flagged — so the result screen shows the loud entry ("A join may
        // not line up") and the notice has something to stop saying once the join is lined up.
        // Rust gives every frame a confident zero bar measurement, so no bar question outranks
        // the join this seed exists to exercise.
        _ = try await service.debugPublishStitch(sourceID: id, seams: [
            Seam(fromIndex: 0, provisionalDy: storedDy, confidence: 0.2, isLowConfidence: true)
        ])
    }

    private enum SeedError: Error { case crop }

    /// A monotonic vertical ramp so vertical position is unambiguous, plus horizontal structure so
    /// a misalignment is visible to a human looking at the screen.
    private static func makeSource(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bpr = width * 4
        var buf = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let stripe = (y % 40 < 6) ? 90.0 : 0
                let v = 50.0 + Double(y) * (120.0 / Double(height)) + stripe
                    + 40 * sin(Double(x) * 0.3)
                let b = UInt8(max(0, min(255, v)))
                let o = y * bpr + x * 4
                buf[o] = b; buf[o + 1] = b; buf[o + 2] = b; buf[o + 3] = 255
            }
        }
        let ctx = CGContext(
            data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }
}
#endif
