import Testing
import CoreGraphics
import Foundation
import StitchKit
@testable import Seamly

/// The manifest is the authority on geometry: the Rust planner freezes every offset at import, and
/// the draw path must use the stored number verbatim. That is what lets a user's hand-made
/// alignment survive.
struct FrozenGeometryTests {

    // MARK: - Helpers

    /// A tall source with a monotonic vertical ramp (so scroll position is unambiguous) plus
    /// horizontal structure that survives downscaling. Same shape as `BatchAssemblyTests`.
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

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("frozen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Write `images` as raw keyframes into `folder` and return a manifest referencing them.
    private func stage(_ images: [CGImage], in folder: URL) throws -> StitchSession {
        var session = StitchSession(
            createdAt: Date(timeIntervalSince1970: 0),
            status: .complete,
            deviceScale: 1,
            orientation: .portrait,
            colorSpaceName: images[0].colorSpace?.name as String?
        )
        for (i, image) in images.enumerated() {
            let name = String(format: "kf-%04d.bgra", i)
            try KeyframeIO.writeRaw(image, to: folder.appendingPathComponent(name))
            session.keyframes.append(
                Keyframe(filename: name, pixelWidth: image.width, pixelHeight: image.height, index: i)
            )
        }
        return session
    }

    // MARK: - Tests

    /// The property repair depends on: once frozen, the draw path uses the stored number verbatim.
    /// Output height is a direct read-out of the offset used — with no chrome, a two-frame strip is
    /// `upperHeight + dy` tall — so a re-derived offset would change it.
    @Test func theDrawPathUsesTheStoredOffsetVerbatim() throws {
        let folder = try temporaryFolder()
        let source = makeSource(width: 240, height: 1200)
        var session = try stage([crop(source, y: 0, height: 600), crop(source, y: 300, height: 600)], in: folder)
        // Deliberately not the right answer, and deliberately inside the ±16 window that the old
        // draw path would have "corrected".
        session.seams = [Seam(fromIndex: 0, provisionalDy: 291, confidence: 0.5)]

        let image = try StitchAssembler.composite(session, in: folder)

        #expect(image.height == 600 + 291)
    }

}
