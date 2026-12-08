import Testing
import CoreGraphics
import Foundation
import StitchKit
@testable import Seamly

/// "From Photos" with the screenshots picked out of order — the reported failure: a set that
/// stitches perfectly when tapped top-to-bottom shatters when tapped in a random order.
///
/// Order recovery was not at fault. The Swift planner of the time recovered this set exactly from
/// any permutation. The loss happened one layer up: its `.recoverOrInputOrder` gate treated a
/// low-confidence *seam*
/// as evidence that the recovered *order* was untrustworthy. At the time, this set's seam 2→3
/// measured 0.368 — under the 0.4 floor — so the correct recovered order was discarded in favour
/// of pick order on every import. It now measures about 0.726; the policy test injects a 0.8 flag
/// threshold to reproduce the historical condition without relying on stale matcher output.
///
/// Seam confidence is a statement about one seam's *offset*, not whether ordering succeeded. Only
/// a segment break engages fallback: separate components have no measured relation to each other,
/// so their relative order comes from input index, i.e. a guess, and there the caller's guess is
/// the better one. The assumed-order pass still measures neighbours and keeps genuine breaks.
///
/// Real pixels, not synthetic: no synthetic ramp lands a seam in (0, 0.4) while still chaining
/// correctly, and a set that *doesn't* reproduce the trap cannot pin this fix. The fixtures are
/// shared with `StitchKitTests` by source-relative path rather than duplicating 9 MB of PNGs into
/// the app test bundle; they are still deterministic, checked-in files, never a library lookup.
@MainActor
struct PhotoPickOrderTests {

    /// Three consecutive screenshots of the same scroll, in true scroll order. This subset is the
    /// minimal reproduction: it chains into one segment and contains the seam that historically
    /// scored 0.368 (about 0.726 now, flagged by the injected 0.8 threshold).
    static let scrollOrder = ["IMG_1758.PNG", "IMG_1759.PNG", "IMG_1760.PNG"]

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()        // SeamlyTests/
        .deletingLastPathComponent()        // Seamly/
        .appendingPathComponent("StitchKit/Tests/StitchKitTests/Fixtures/Screenshots")

    /// Decode `names` into a fresh folder as raw sRGB keyframes — the Photos adapter's layout —
    /// indexed in the order given (the pick order), and return the manifest.
    private func writePickedSession(_ names: [String], root: URL) throws -> (StitchSession, URL) {
        let store = SessionStore(containerURL: root)
        let id = UUID()
        let folder = try store.createFolder(for: id)
        var session = StitchSession(id: id, createdAt: Date(), status: .complete, deviceScale: 1,
                                    orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String)
        for (i, name) in names.enumerated() {
            let image = try SourcePlanningParityTests.sRGB(decoding: Self.fixtures.appendingPathComponent(name))
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width,
                                              pixelHeight: image.height, index: i))
        }
        try store.writeAppStitch(session)
        return (session, folder)
    }

    /// The regression. Screenshots handed over in a scrambled pick order must come back in scroll
    /// order — recovery already knows it, and one fuzzy seam is no reason to unlearn it.
    @Test func shuffledPickOrderIsReorderedIntoScrollOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let picked = [Self.scrollOrder[2], Self.scrollOrder[0], Self.scrollOrder[1]]
        let (session, folder) = try writePickedSession(picked, root: root)

        let inputs = session.keyframes.map {
            SourcePlanInput(url: folder.appendingPathComponent($0.filename), pixelWidth: $0.pixelWidth,
                            pixelHeight: $0.pixelHeight, colorSpaceName: CGColorSpace.sRGB as String)
        }
        let plan = try await RustSourcePlanner().planSource(inputs, strategy: .anyChain)

        #expect(plan.orderedInputIndices.map { picked[$0] } == Self.scrollOrder,
                "kept the pick order instead of the recovered scroll order")
        // A complete recovered chain is not a guess, however fuzzy one of its seams is.
        #expect(!plan.orderAssumed)
    }

}
