import Testing
import CoreGraphics
import Foundation
import ImageIO
import StitchKit
@testable import Seamly

/// The Rust planner over every real fixture set, through the app's own decode path, pinned to the
/// values the retired Swift `BatchStitcher` (+ `StitchAssembler.freezeGeometry`) produced.
///
/// Where Swift produced one continuous chain, these are its order, `orderAssumed`, frozen offsets
/// and bar extents, which Rust matched exactly. Where Swift had segment breaks, Rust refuses the
/// set as disconnected: gaps no longer exist, so a set that is not one chain is a failed Source
/// image set. The one intended difference is named in `Exception` and cites its log. The same
/// image-set literals live in `stitch-core/tests/source_planning.rs`; video sets live only here,
/// because decoding a recording needs AVFoundation and the app's keyframe selector.
@Suite(.serialized)
struct SourcePlanningParityTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("StitchKit/Tests/StitchKitTests/Fixtures", isDirectory: true)

    struct FixtureSet: CustomTestStringConvertible, Sendable {
        enum Source: Sendable { case images(folder: String, prefix: String), video(String) }
        let source: Source
        let strategy: SourceOrderStrategy
        let expected: Outcome
        var exception: Exception?

        var testDescription: String {
            switch source {
            case .images(let folder, let prefix): "\(folder)/\(prefix)*"
            case .video(let name): "Recordings/\(name)"
            }
        }
    }

    static let sets: [FixtureSet] = [
        .init(
            source: .images(folder: "Example", prefix: ""), strategy: .anyChain,
            expected: .chain(order: [2, 0, 1], orderAssumed: false, seams: [[1398, 0], [1714, 0]], bars: [[0, 242, 238], [1, 242, 238], [2, 242, 238]])
        ),
        .init(
            source: .images(folder: "Screenshots", prefix: ""), strategy: .anyChain,
            expected: .chain(order: [0, 1, 2, 3, 4, 5], orderAssumed: false, seams: [[1325, 0], [1636, 0], [1418, 0], [1534, 0], [1535, 0]], bars: [[0, 242, 238], [1, 242, 238], [2, 242, 238], [3, 242, 238], [4, 242, 238], [5, 242, 238]])
        ),
        .init(
            source: .images(folder: "Screenshots2", prefix: ""), strategy: .anyChain,
            expected: .chain(order: [0, 1, 2, 3, 4], orderAssumed: false, seams: [[1427, 0], [932, 0], [1530, 0], [1414, 0]], bars: [[0, 377, 238], [1, 377, 238], [2, 377, 238], [3, 377, 238], [4, 377, 238]])
        ),
        .init(
            source: .images(folder: "Screenshots3", prefix: ""), strategy: .anyChain,
            expected: .chain(order: [0, 1, 2, 3, 4], orderAssumed: false, seams: [[1873, 0], [1863, 0], [1635, 0], [1201, 0]], bars: [[0, 193, 431], [1, 202, 166], [2, 193, 166], [3, 193, 166], [4, 193, 166]])
        ),
        .init(
            source: .images(folder: "Screenshots4", prefix: ""), strategy: .anyChain,
            expected: .chain(order: [0, 1, 2, 3, 4], orderAssumed: false, seams: [[1666, 0], [2151, 0], [1835, 0], [1543, 0]], bars: [[0, 377, 238], [1, 377, 238], [2, 377, 238], [3, 377, 238], [4, 377, 238]])
        ),
        .init(
            source: .images(folder: "RealDevice", prefix: "baidu"), strategy: .recoverOrInputOrder,
            expected: .disconnected
        ),
        .init(
            source: .images(folder: "RealDevice", prefix: "wechat"), strategy: .recoverOrInputOrder,
            expected: .disconnected
        ),
        .init(
            source: .images(folder: "RealDevice", prefix: "youtube"), strategy: .recoverOrInputOrder,
            expected: .chain(order: [0, 1, 2, 3, 4, 5], orderAssumed: false, seams: [[744, 0], [717, 0], [726, 0], [755, 0], [721, 0]], bars: [[0, 97, 126], [1, 97, 126], [2, 97, 126], [3, 97, 126], [4, 97, 126], [5, 97, 126]])
        ),
        .init(
            source: .video("CKHQ1876.MP4"), strategy: .inputOrder,
            expected: .disconnected
        ),
        .init(
            source: .video("DSNN4777.MP4"), strategy: .inputOrder,
            expected: .chain(order: [0, 1, 2, 3, 4, 5, 6, 7, 8], orderAssumed: false, seams: [[844, 0], [1477, 0], [1468, 0], [1549, 0], [1532, 0], [1499, 0], [1487, 0], [867, 0]], bars: [[0, 377, 251], [1, 377, 238], [2, 377, 238], [3, 377, 238], [4, 377, 238], [5, 377, 238], [6, 377, 238], [7, 377, 238], [8, 377, 238]]),
            exception: .dsnnFirstJoin
        ),
        .init(
            source: .video("KMZK1521.MP4"), strategy: .inputOrder,
            expected: .chain(order: [0, 1, 2, 3, 4, 5], orderAssumed: false, seams: [[1435, 0], [1616, 0], [1476, 0], [1816, 0], [1439, 0]], bars: [[0, 462, 238], [1, 462, 238], [2, 462, 238], [3, 462, 238], [4, 462, 238], [5, 462, 238]])
        ),
    ]

    /// Where Rust deliberately differs from what `BatchStitcher` produced, and why.
    enum Exception: String, Sendable {
        /// `BatchStitcher` joined keyframes 0→1 at dy 2147, which repeats the Musk/Abbott card
        /// across the cut; Rust's 844 continues into the next card (measured by eye: the card's
        /// top sits at ≈1468 in frame 0 and ≈620 in frame 1). Rust also reads frame 0's bottom bar
        /// as 251, not 238: 13 more rows of uniform card margin, which frame 1 supplies anyway.
        /// docs/logs/2026-12-08-01-rust-one-core.md, "What Was Discovered".
        case dsnnFirstJoin
    }

    enum Outcome: Equatable, CustomStringConvertible, Sendable {
        case chain(order: [Int], orderAssumed: Bool, seams: [[Int]], bars: [[Int]])
        case disconnected

        var description: String {
            switch self {
            case .disconnected: "disconnected"
            case let .chain(order, assumed, seams, bars):
                "chain order=\(order) assumed=\(assumed) seams(dy,dx)=\(seams) bars(i,top,bottom)=\(bars)"
            }
        }
    }

    @Test(arguments: sets)
    func rustPlansTheSetAsBatchStitcherDid(_ set: FixtureSet) async throws {
        let images = try await Self.load(set.source)
        let folder = try Self.writeKeyframes(images)
        defer { try? FileManager.default.removeItem(at: folder.url) }

        let rust = try await Self.rustOutcome(folder, strategy: set.strategy)
        #expect(rust == set.expected, "\(set.testDescription)\(set.exception.map { " (exception: \($0.rawValue))" } ?? "")")
    }

    // MARK: - Planning

    struct Written {
        let url: URL
        let session: StitchSession
    }

    static func rustOutcome(_ written: Written, strategy: SourceOrderStrategy) async throws -> Outcome {
        let inputs = written.session.keyframes.map {
            SourcePlanInput(
                url: written.url.appendingPathComponent($0.filename),
                pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight,
                colorSpaceName: CGColorSpace.sRGB as String
            )
        }
        do {
            let plan = try await RustSourcePlanner().planSource(inputs, strategy: strategy)
            return .chain(
                order: plan.orderedInputIndices,
                orderAssumed: plan.orderAssumed,
                seams: plan.seams.sorted { $0.fromIndex < $1.fromIndex }.map { [$0.dy, $0.dx] },
                bars: plan.automaticBars.map { [$0.inputIndex, $0.top, $0.bottom] }.sorted { $0[0] < $1[0] }
            )
        } catch SourcePlanningError.disconnected {
            return .disconnected
        }
    }

    // MARK: - Fixtures

    static func load(_ source: FixtureSet.Source) async throws -> [CGImage] {
        switch source {
        case .images(let folder, let prefix):
            let directory = fixtures.appendingPathComponent(folder, isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasPrefix(prefix) && $0.lowercased().hasSuffix(".png") }
                .sorted()
            try #require(names.count >= 2, "fetch fixtures with scripts/fetch-fixtures.sh: \(folder)")
            return try names.map { try sRGB(decoding: directory.appendingPathComponent($0)) }
        case .video(let name):
            // The app's own path: `CaptureModel.importVideo` decodes at 30 fps through the driver.
            var driver = ScrollCaptureDriver()
            let result = try await VideoKeyframeSource.decodeCommittedKeyframes(
                url: fixtures.appendingPathComponent("Recordings/\(name)"), driver: &driver, targetFPS: 30
            )
            return result.keyframes.map(\.image)
        }
    }

    /// The Photos adapter's layout: sRGB, premultiplied BGRA, native resolution.
    static func sRGB(decoding url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try #require(context.makeImage())
    }

    static func writeKeyframes(_ images: [CGImage]) throws -> Written {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var session = StitchSession(
            id: UUID(), createdAt: Date(), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String
        )
        for (index, image) in images.enumerated() {
            let name = String(format: "kf-%04d.bgra", index)
            try KeyframeIO.writeRaw(image, to: url.appendingPathComponent(name))
            session.keyframes.append(Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: index))
        }
        return Written(url: url, session: session)
    }
}
