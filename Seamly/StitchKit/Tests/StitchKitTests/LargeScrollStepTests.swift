import Testing
import CoreGraphics
import Foundation
@testable import StitchKit

/// Screenshot sets whose **scroll step is large** — the user swiped hard between shots, so each
/// pair overlaps only a quarter to a half of the page instead of the comfortable two-thirds every
/// earlier fixture happens to have.
///
/// `Fixtures/Screenshots3` (Chrome for iOS, light, a Chinese subsidy article — bottom omnibox that
/// collapses after the first shot) and `Fixtures/Screenshots4` (Chrome for iOS, dark, a Discover
/// feed) are both 1320×2868, ascending filename order is scroll order. Ground truth, measured on
/// the raw pixels at full vertical resolution — no `VerticalProfile` — is in each set's README:
///
/// | set | true dy, px | content overlap |
/// |-----|-------------|-----------------|
/// | `Screenshots3` | 1873 / 1863 / 1635 / 1201 | 28% / 28% / 37% / 54% |
/// | `Screenshots4` | 1666 / 2159 / 1835 / 1543 | 26% / 4.6% / 19% / 32% |
///
/// These pin the ceiling that the masked overlap floor puts on **how far a match can measure**.
/// `docs/logs/2026-08-08-02` moved that floor's reference from the frame's rows to the rows the
/// mask left, which raised the ceiling from `content − 160` to `0.75 · content` — but a ceiling
/// proportional to the countable rows is still a ceiling, and a capture only has to scroll further
/// to cross it. Every set here does, and the failure is the same one that log describes: the
/// masked match discards the true offset, returns the best surviving one, and — because masking
/// usually scores *better* — wins `downwardMatch`'s confidence tie-break over a plain match that
/// had the right answer all along.
///
/// See `docs/logs/2026-08-09-03-geometric-overlap-floor.md`.
@Suite struct LargeScrollStepTests {

    struct Fixture: Sendable {
        let directory: String
        let names: [String]
        /// Consecutive offsets in source pixels, measured on raw pixels (see the set's README).
        let trueDy: [Int]
        /// True chrome in source pixels, measured on raw pixels.
        let topChrome: Int
        let bottomChrome: Int
    }

    static let screenshots3 = Fixture(
        directory: "Screenshots3",
        names: ["IMG_1863", "IMG_1864", "IMG_1865", "IMG_1866", "IMG_1867"],
        trueDy: [1873, 1863, 1635, 1201],
        topChrome: 189, bottomChrome: 88
    )

    static let screenshots4 = Fixture(
        directory: "Screenshots4",
        names: ["IMG_1870", "IMG_1871", "IMG_1872", "IMG_1873", "IMG_1874"],
        trueDy: [1666, 2159, 1835, 1543],
        topChrome: 372, bottomChrome: 234
    )

    static let fixtures = [screenshots3, screenshots4]

    /// Provisional offsets are quantized to profile rows (`rowScale` ≈ 4.5 px at 1320×2868), so a
    /// correct match can sit a row or two off the raw-pixel truth before planning's full-resolution seam search refines it.
    static let rowTolerance = 10

    static let frameHeight = 2868

    private func load(_ fixture: Fixture) throws -> [CGImage] {
        try fixture.names.map { name in
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "PNG", subdirectory: fixture.directory),
                                   "missing fixture \(fixture.directory)/\(name)")
            return try KeyframeIO.read(from: url)
        }
    }

    // MARK: - The matcher, pair by pair

    /// A masked match must be admissible wherever a plain one is. Masking decides how an offset is
    /// *scored*; it must not decide which offsets can be *considered*, or the mask silently caps
    /// the largest scroll the matcher can see — which is the whole defect this suite exists for.
    @Test(arguments: fixtures)
    func maskingNeverRejectsAnOffsetPlainMatchingAccepts(_ fixture: Fixture) throws {
        let images = try load(fixture)
        let profiler = VerticalProfile()
        let profiles = images.map { profiler.profile($0) }
        let matcher = OffsetMatcher()
        let detector = ChromeStaticRowDetector(meanTolerance: 0.02, varianceTolerance: 0.02)

        for i in 0..<(profiles.count - 1) {
            let a = profiles[i], b = profiles[i + 1]
            let mask = detector.staticMask(a, b)
            let trueRows = Int((Double(fixture.trueDy[i]) / a.rowScale).rounded())
            let plain = matcher.match(a, b, searchRange: trueRows...trueRows)
            let masked = matcher.match(a, b, searchRange: trueRows...trueRows, rowMasks: RowMaskPair(shared: mask))
            guard plain.cost < .greatestFiniteMagnitude else { continue }   // plain can't reach it either
            let detail = "\(fixture.directory) pair \(i): plain scores the true offset dy=\(trueRows) rows but masked rejects it — the mask is capping how far a match can measure"
            #expect(masked.cost < .greatestFiniteMagnitude, "\(detail)")
        }
    }

    // MARK: - Order and segmentation

    // MARK: - Chrome

    /// How many times a reference row from `frames[0]` at `sourceRow` survives into `image`.
    /// The technique `DynamicChromeTests` uses, factored out because the two tests below need
    /// opposite answers from it.
    private func barOccurrences(of sourceRow: Int, from frames: [CGImage], in image: CGImage) -> Int {
        let profiler = VerticalProfile()
        let reference = profiler.profile(frames[0], forcingHeight: Self.frameHeight).rows[sourceRow]
        let output = profiler.profile(image, forcingHeight: image.height)
        var runs = 0
        var inRun = false
        for row in output.rows {
            var sum: Float = 0
            for c in 0..<min(row.count, reference.count) { sum += abs(row[c] - reference[c]) }
            let hit = row.count == reference.count && sum / Float(row.count) <= 0.01
            if hit && !inRun { runs += 1 }
            inRun = hit
        }
        return runs
    }

}
