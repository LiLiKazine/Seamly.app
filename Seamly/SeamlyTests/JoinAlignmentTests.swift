import Testing
import CoreGraphics
import Foundation
import ImageIO
import StitchKit
@testable import Seamly

/// `JoinAlignment` takes its bounds and content rows from Rust (`StitchJoin`), and keeps one rule of
/// its own: `Compositor.plan`'s placement of the lower frame, which the preview has to draw. A
/// preview that drifts from the export is how it starts promising something the exported image
/// will not honour — so the join Rust opens is asserted against a real composite here, not trusted.
struct JoinAlignmentTests {

    // MARK: - Helpers

    private func makeSource(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bpr = width * 4
        var buf = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let v = 60.0 + Double(y) * (120.0 / Double(height))
                    + 50 * sin(Double(x) * 0.35) + 25 * sin(Double(y) * 0.2 + Double(x) * 0.15)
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

    private func crop(_ image: CGImage, y: Int, height: Int) -> CGImage {
        image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height))!
    }

    /// A join as Rust describes it: 600 px frames, no chrome unless given.
    private func join(
        dy: Int,
        upperContentBottom: Int = 600,
        lowerContentTop: Int = 0,
        lowerContentBottom: Int = 600,
        dyRange: ClosedRange<Int> = 1...600
    ) -> StitchJoin {
        StitchJoin(
            fromIndex: 0, upper: UUID(), lower: UUID(), dy: dy, dx: 0, confidence: 0.5,
            isLowConfidence: true, dyRange: dyRange, upperContentBottom: upperContentBottom,
            lowerContentTop: lowerContentTop, lowerContentBottom: lowerContentBottom, lowerPixelHeight: 600
        )
    }

    // MARK: - Geometry

    @Test func takesItsBoundsAndContentRowsFromRust() {
        let source = join(dy: 250, upperContentBottom: 570, lowerContentTop: 40, lowerContentBottom: 570,
                          dyRange: 1...530)
        let alignment = JoinAlignment(join: source)
        #expect(alignment.upperContentBottom == 570)
        #expect(alignment.lowerContentTop == 40)
        #expect(alignment.lowerContentBottom == 570)
        #expect(alignment.lowerPixelHeight == 600)
        #expect(alignment.dyRange == 1...530)
        #expect(alignment.dy == 250)
    }

    @Test func theLowerFrameStartsWhereTheUpperFrameStopsShowingContent() {
        let alignment = JoinAlignment(join: join(dy: 250))
        #expect(alignment.lowerSourceStart == 350)   // 600 - 250
    }

    /// `Compositor` clamps the lower frame's first row into its content band. The preview must
    /// clamp identically, or it would show rows the export does not draw.
    @Test func theLowerFramesFirstRowIsClampedIntoItsContentBand() {
        let wide = JoinAlignment(join: join(dy: 10_000, upperContentBottom: 570, lowerContentTop: 40,
                                            lowerContentBottom: 570, dyRange: 1...530))
        #expect(wide.lowerSourceStart == 40)           // clamped to the top of the content band

        let narrow = JoinAlignment(join: join(dy: -10_000, upperContentBottom: 570, lowerContentTop: 40,
                                              lowerContentBottom: 570, dyRange: 1...530))
        #expect(narrow.lowerSourceStart == 570)        // clamped to the bottom
    }

    /// The stored offset is where the user starts, even outside the drag bounds: confirming it
    /// must save exactly what was stored. Only a gesture is clamped.
    @Test func theStoredOffsetIsNotClampedUntilTheUserMovesIt() {
        var alignment = JoinAlignment(join: join(dy: 900, dyRange: 1...530))
        #expect(alignment.dy == 900)
        alignment.setDy(alignment.dy)
        #expect(alignment.dy == 530)
    }

    // MARK: - The drag

    /// The sign is the load-bearing part of the whole interaction. Dragging down must reveal
    /// earlier content — the lower half's pixels follow the finger.
    @Test func draggingDownRaisesTheOffsetAndDraggingUpLowersIt() {
        let alignment = JoinAlignment(join: join(dy: 300))

        let down = alignment.dy(draggedBy: 10, from: 300, sourcePixelsPerPoint: 3, zoom: 1)
        let up = alignment.dy(draggedBy: -10, from: 300, sourcePixelsPerPoint: 3, zoom: 1)

        #expect(down == 330)
        #expect(up == 270)
    }

    /// Zoom is the precision mechanism: magnifying divides how many source pixels a point covers,
    /// which is what makes single-pixel work possible without a separate fine-adjust control.
    @Test func zoomingDividesHowFarTheContentMovesPerPoint() {
        let alignment = JoinAlignment(join: join(dy: 300))

        #expect(alignment.dy(draggedBy: 10, from: 300, sourcePixelsPerPoint: 3.3, zoom: 3.3) == 310)
        #expect(alignment.dy(draggedBy: 10, from: 300, sourcePixelsPerPoint: 3.3, zoom: 1) == 333)
    }

    /// Outside Rust's range the compositor's own clamp pins the picture while the finger keeps
    /// going — a dead zone that reads as a broken control. It stops at the edge instead.
    @Test func theOffsetStopsAtTheEdgesOfRustsRange() {
        let alignment = JoinAlignment(join: join(dy: 300, upperContentBottom: 570, lowerContentTop: 40,
                                                 lowerContentBottom: 570, dyRange: 1...530))

        #expect(alignment.dy(draggedBy: 100_000, from: 300, sourcePixelsPerPoint: 3, zoom: 1) == 530)
        #expect(alignment.dy(draggedBy: -100_000, from: 300, sourcePixelsPerPoint: 3, zoom: 1) == 1)
    }

    @Test func settingTheOffsetDirectlyIsAlsoClamped() {
        var alignment = JoinAlignment(join: join(dy: 300))
        alignment.setDy(999_999)
        #expect(alignment.dy == alignment.dyRange.upperBound)
        alignment.setDy(-999_999)
        #expect(alignment.dy == alignment.dyRange.lowerBound)
    }

    // MARK: - Equivalence with the real renderer

    /// The test that keeps the preview honest. Rust opens a saved two-frame Stitch; Rust's own PNG
    /// of it must place the join exactly where `JoinAlignment(join:)` says — checked three ways:
    /// the placement Rust returns, the strip's height, and the pixels either side of the boundary.
    /// With and without chrome, because Rust derives the content rows.
    @Test(arguments: zip([0, 40], [0, 30]))
    func rustDrawsTheJoinWhereItsJoinSaysItWill(top: Int, bottom: Int) async throws {
        let chrome = (top: top, bottom: bottom)
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("align-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer {
            // Best-effort temp cleanup; a leftover directory cannot affect another test.
            try? FileManager.default.removeItem(at: container)
        }
        let store = SessionStore(containerURL: container)

        let keyframes = (0..<2).map {
            Keyframe(filename: "kf-\($0).bgra", pixelWidth: 240, pixelHeight: 600, index: $0)
        }
        var session = StitchSession(
            createdAt: Date(timeIntervalSince1970: 0), status: .complete, deviceScale: 1,
            orientation: .portrait, colorSpaceName: CGColorSpace.sRGB as String, keyframes: keyframes,
            seams: [Seam(fromIndex: 0, provisionalDy: 271, confidence: 0.5)]   // deliberately not the true offset
        )
        session.ensureChromeRecordsForKeyframes()
        for keyframe in keyframes {
            session.setChromeOverride(chrome.top, for: .top, keyframeID: keyframe.id)
            session.setChromeOverride(chrome.bottom, for: .bottom, keyframeID: keyframe.id)
        }
        let folder = try store.createFolder(for: session.id)
        let source = makeSource(width: 240, height: 1400)
        for (i, keyframe) in keyframes.enumerated() {
            try KeyframeIO.writeRaw(crop(source, y: i * 300, height: 600),
                                    to: folder.appendingPathComponent(keyframe.filename))
        }
        try store.writeAppStitch(session)

        let opened = try await RustStitchService(appContainer: container).openStitch(id: session.id)
        let rustJoin = try #require(opened.joins.first { $0.fromIndex == 0 })
        let alignment = JoinAlignment(join: rustJoin)
        #expect(alignment.upperContentBottom == 600 - chrome.bottom)
        #expect(alignment.lowerContentTop == chrome.top)

        #expect(opened.placement.destY(forJoin: 0) == alignment.upperContentBottom)
        let png = container.appendingPathComponent("join.png")
        try await RustStitchService(appContainer: container).exportPNG(id: session.id, to: png)
        let decoded = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))

        // The strip is: the upper frame down to its content's end, then the lower frame from
        // `lowerSourceStart` to its very bottom (content plus whatever bottom chrome it has).
        let expectedHeight = alignment.upperContentBottom
            + alignment.lowerPixelHeight - alignment.lowerSourceStart
        #expect(image.height == expectedHeight)

        // Height alone cannot catch a mirrored axis, so also check the pixels: the composite's
        // first row below the boundary must look far more like the lower frame's
        // `lowerSourceStart` row than like a row well away from it.
        let cs = StitchAssembler.colorSpace(for: opened.session)
        let lower = try StitchAssembler.loadKeyframe(opened.session.keyframes[1], in: folder, colorSpace: cs)
        let atBoundary = try rowDifference(image, row: alignment.upperContentBottom,
                                          lower, row: alignment.lowerSourceStart)
        let wellAway = try rowDifference(image, row: alignment.upperContentBottom,
                                        lower, row: alignment.lowerSourceStart + 40)
        #expect(atBoundary < wellAway / 2)
    }

    /// Mean absolute per-byte difference between one row of each image. Tolerant of colour-space
    /// and alpha handling, discriminating about which row was drawn.
    private func rowDifference(_ a: CGImage, row rowA: Int, _ b: CGImage, row rowB: Int) throws -> Double {
        func bytes(_ image: CGImage, _ row: Int) throws -> [UInt8] {
            let width = image.width
            let cs = CGColorSpaceCreateDeviceGray()
            let ctx = try #require(CGContext(
                data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width,
                space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            let crop = try #require(image.cropping(to: CGRect(x: 0, y: row, width: width, height: 1)))
            ctx.interpolationQuality = .none
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: 1))
            let data = try #require(ctx.data)
            return (0..<width).map { data.load(fromByteOffset: $0, as: UInt8.self) }
        }
        let left = try bytes(a, rowA), right = try bytes(b, rowB)
        let total = zip(left, right).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) }
        return total / Double(min(left.count, right.count))
    }
}
