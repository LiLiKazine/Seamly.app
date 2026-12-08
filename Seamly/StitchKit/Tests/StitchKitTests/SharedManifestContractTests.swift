import Testing
import Foundation
@testable import StitchKit

/// Rust's `stitch-store` reads and rewrites the manifests Swift publishes. Its round-trip test
/// opens a golden manifest, and that golden must be real output of Swift's current publisher —
/// so this test asserts `SessionStore.writeManifest` still produces exactly those bytes for a
/// fixed session. If the format changes on purpose, first extend `fixedSession()` so it sets any
/// new field (a field it leaves at its default never reaches the golden), then regenerate the
/// golden by running this suite with `SEAMLY_REGENERATE_MANIFEST_GOLDEN=1` — that run writes the
/// file and fails on purpose — rerun it without the variable, update `stitch-store`'s `manifest.rs` to match (it
/// rejects unknown keys, so the new golden will not open until it does), and rerun
/// `cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace`. If it changes by accident,
/// the two sides have drifted.
@Suite struct SharedManifestContractTests {
    /// `Seamly/Rust/crates/stitch-store/tests/fixtures/swift-manifest.json`, from this file.
    private static let goldenURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // StitchKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // StitchKit
        .deletingLastPathComponent()  // Seamly
        .appendingPathComponent("Rust/crates/stitch-store/tests/fixtures/swift-manifest.json")

    /// Every shape Rust must preserve: five frames, a confident seam, a seam flagged for its
    /// nonzero dx, a seam flagged for low confidence, one continuous chain, and chrome records that are
    /// automatic only, override only (with an explicit zero), and both. Frame ids are chosen so
    /// the sorted chrome records do not follow frame order.
    static func fixedSession() -> StitchSession {
        let frameIDs = [
            "C3D4E5F6-0718-4A29-8B3C-4D5E6F708192",
            "1A2B3C4D-5E6F-4071-8293-A4B5C6D7E8F9",
            "8F9EADBC-CBDA-4E1F-9A0B-1C2D3E4F5A6B",
            "E0F1A2B3-C4D5-46E7-88F9-0A1B2C3D4E5F",
            "4B5C6D7E-8F90-41A2-B3C4-D5E6F7081920",
        ].map { UUID(uuidString: $0)! }
        let keyframes = frameIDs.enumerated().map { index, id in
            Keyframe(
                id: id,
                filename: String(format: "kf-%04d.bgra", index),
                pixelWidth: 1179,
                pixelHeight: 2556,
                index: index
            )
        }
        return StitchSession(
            id: UUID(uuidString: "5A1C0E2D-3B4F-4A6B-8C7D-9E0F1A2B3C4D")!,
            createdAt: Date(timeIntervalSince1970: 1_796_000_000),
            status: .complete,
            deviceScale: 3,
            orientation: .portrait,
            colorSpaceName: "kCGColorSpaceSRGB",
            keyframes: keyframes,
            seams: [
                Seam(fromIndex: 0, provisionalDy: 1400, provisionalDx: 0, confidence: 0.97),
                Seam(fromIndex: 1, provisionalDy: 1210, provisionalDx: 4, confidence: 0.92, isLowConfidence: true),
                Seam(fromIndex: 2, provisionalDy: 905, provisionalDx: 0, confidence: 0.31, isLowConfidence: true),
                Seam(fromIndex: 3, provisionalDy: 1488, provisionalDx: 0, confidence: 0.88),
            ],
            keyframeChrome: [
                KeyframeChrome(
                    keyframeID: frameIDs[0],
                    automatic: ChromeMeasurement(
                        insets: ChromeInsets(top: 141, bottom: 102),
                        topConfidence: 0.95,
                        bottomConfidence: 0.8
                    )
                ),
                KeyframeChrome(
                    keyframeID: frameIDs[1],
                    userOverride: ChromeOverride(top: 0, bottom: 120)
                ),
                KeyframeChrome(
                    keyframeID: frameIDs[2],
                    automatic: ChromeMeasurement(
                        insets: ChromeInsets(top: 141, bottom: 102),
                        topConfidence: 1,
                        bottomConfidence: 0
                    ),
                    userOverride: ChromeOverride(bottom: 90)
                ),
            ],
            topTrim: 12,
            bottomTrim: 30,
            orderAssumed: true
        )
    }

    @Test func swiftPublisherStillWritesTheGoldenManifest() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("seamly-contract-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: container) }  // best-effort temp cleanup
        let store = SessionStore(containerURL: container)
        let session = Self.fixedSession()

        try store.writeManifest(session)
        let written = try Data(contentsOf: store.manifestURL(in: store.folder(for: session.id)))
        if ProcessInfo.processInfo.environment["SEAMLY_REGENERATE_MANIFEST_GOLDEN"] == "1" {
            // An intentional format change: the publisher's bytes become the new golden. The run
            // still fails, so a variable left exported cannot quietly turn this guard off.
            try written.write(to: Self.goldenURL, options: .atomic)
            Issue.record("Regenerated \(Self.goldenURL.lastPathComponent). Unset SEAMLY_REGENERATE_MANIFEST_GOLDEN and rerun to check it.")
            return
        }
        let golden = try Data(contentsOf: Self.goldenURL)

        #expect(
            written == golden,
            "Swift's manifest bytes drifted from the Rust golden:\n\(String(decoding: written, as: UTF8.self))"
        )
    }

    @Test func swiftDecodesTheGoldenBackToTheSameSession() throws {
        let decoded = try SessionStore(containerURL: FileManager.default.temporaryDirectory)
            .readManifest(at: Self.goldenURL)
        var expected = Self.fixedSession()
        // Swift encodes chrome records sorted by uppercase frame id, so they decode in that order.
        expected.keyframeChrome.sort { $0.keyframeID.uuidString < $1.keyframeID.uuidString }
        #expect(decoded == expected)
    }
}
