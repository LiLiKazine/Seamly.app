import Testing
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import StitchKit
@testable import Seamly

/// Rust's preview, PNG and PDF of real fixture sets.
///
/// Each PNG's pixels are pinned by digest. The digests were taken from renders that were
/// byte-identical to the retired Swift `Compositor`'s (commit cf965d1, which compared the two
/// directly), so they carry that parity forward. A change to the planner that moves a join
/// changes a digest too: `SourcePlanningParityTests` says whether the geometry moved on purpose.
///
/// With `SEAMLY_DUMP_RENDERS` naming a folder (`TEST_RUNNER_SEAMLY_DUMP_RENDERS` through
/// `xcodebuild`), each PNG is also written there as `<fixture>.png`, to be looked at.
@Suite(.serialized)
struct RenderParityTests {

    struct Fixture: CustomTestStringConvertible, Sendable {
        let folder: String
        let prefix: String
        var displayP3 = false
        /// SHA-256 of the PNG drawn 1:1 into premultiplied BGRA in its own colour space.
        let digest: String

        var testDescription: String {
            "\(folder)\(prefix.isEmpty ? "" : "-\(prefix)")\(displayP3 ? "-p3" : "")"
        }
    }

    // wechat and baidu are disconnected under the Rust planner, so they have no Stitch to draw.
    static let fixtures: [Fixture] = [
        .init(folder: "Example", prefix: "", digest: "ec4ff5491c9c3a9e23cc077575dec773f7669d357c9bc92ed424158ab042a2fd"),
        .init(folder: "Screenshots", prefix: "", digest: "0b0806f4095a1319432038f931844fc28fc51f1d5674c86e61d5b4d234adc594"),
        .init(folder: "Screenshots2", prefix: "", digest: "a034274989b8435d6852b5210b11879e46841319cf4e2d7c1fa9f3575ad864d5"),
        .init(folder: "Screenshots3", prefix: "", digest: "1aa4894fd45fcc5c4b894cb6b6589c405a37756828df5869be4253773469cbdd"),
        .init(folder: "Screenshots4", prefix: "", digest: "3b7a474e8b93dec8e14d4c35b90a5306f6acc2f46e5842ad2d0fc51bb199f56d"),
        .init(folder: "RealDevice", prefix: "youtube", digest: "d62b9bbf2bf743a4ef76da021abf2a3fe4e8a9a5e12236a65a98288d1fda61d4"),
        .init(folder: "Screenshots", prefix: "", displayP3: true, digest: "64fa2f9db6dbd7c7cb3e26b696ef13a862dba84c991fa63897e4f38aa0a5501a"),
    ]

    @Test(arguments: fixtures)
    func rustDrawsTheFixtureAsPinned(_ fixture: Fixture) async throws {
        let container = try TemporaryDirectory()
        defer { container.remove() }
        let service = RustStitchService(appContainer: container.url)
        let store = SourceImageStore(containerURL: container.url, service: service)
        var images = try await SourcePlanningParityTests.load(.images(folder: fixture.folder, prefix: fixture.prefix))
        if fixture.displayP3 { images = try images.map(Self.displayP3) }
        let staged = try await store.stage(images, origin: .photos)
        let opened = try await service.stitchSource(id: staged.id)
        let session = opened.session
        let spaceName = (fixture.displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB) as String
        #expect(session.colorSpaceName == spaceName)
        let space = try #require(CGColorSpace(name: spaceName as CFString))

        let pngURL = container.url.appendingPathComponent("rust.png")
        try await service.exportPNG(id: session.id, to: pngURL)
        if let dump = RenderDump(environment: ProcessInfo.processInfo.environment) {
            try dump.write(pngURL, as: fixture.testDescription)
        }
        let png = try Self.decode(pngURL)
        #expect(png.width == opened.placement.width)
        #expect(png.height == opened.placement.totalHeight)
        #expect(png.colorSpace?.name as String? == spaceName)
        #expect(png.colorSpace?.copyICCData() == space.copyICCData())
        let pixels = try Self.pixels(png, in: space)
        let digest = SHA256.hash(data: Data(pixels)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == fixture.digest, "\(fixture.testDescription) digest: \(digest)")

        // The preview is the same image, no taller than 4096 px, in the same colour space.
        let preview = try await service.renderPreview(id: session.id)
        let height = min(4096, png.height)
        #expect(preview.height == height)
        #expect(preview.width == max(1, png.width * height / png.height))
        #expect(preview.colorSpace?.copyICCData() == space.copyICCData())

        // The PDF pages at 14 400 points, and its first page drawn back is the PNG's top, upright.
        let pdfURL = container.url.appendingPathComponent("rust.pdf")
        let pages = try await service.exportPDF(id: session.id, to: pdfURL)
        let document = try #require(CGPDFDocument(pdfURL as CFURL), "Rust's PDF must open")
        #expect(pages == document.numberOfPages)
        let limit = 14_400
        let expectedBoxes = stride(from: 0, to: png.height, by: limit).map {
            CGRect(x: 0, y: 0, width: png.width, height: min(limit, png.height - $0))
        }
        #expect(Self.mediaBoxes(document) == expectedBoxes)
        let page = try Self.drawFirstPage(document, in: space)
        #expect(Self.maxDifference(page, Array(pixels.prefix(page.count))) <= 1,
                "Rust's PDF page 1 against the PNG's top rows")
    }

    @Test func dumpRendersOnlyWhenAsked() throws {
        #expect(RenderDump(environment: [:]) == nil)
        #expect(RenderDump(environment: ["SEAMLY_DUMP_RENDERS": ""]) == nil)

        let folder = try TemporaryDirectory()
        defer { folder.remove() }
        let dumps = folder.url.appendingPathComponent("renders", isDirectory: true)
        let dump = try #require(RenderDump(environment: ["SEAMLY_DUMP_RENDERS": dumps.path]))
        let source = folder.url.appendingPathComponent("render.png")
        try Data([1, 2, 3]).write(to: source)

        try dump.write(source, as: "Example")
        try dump.write(source, as: "Example")

        #expect(try Data(contentsOf: dumps.appendingPathComponent("Example.png")) == Data([1, 2, 3]))
    }

    // MARK: - Helpers

    static func decode(_ url: URL) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// The same content re-encoded in Display P3, as a P3 screenshot would arrive.
    static func displayP3(_ image: CGImage) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try #require(context.makeImage())
    }

    /// `image` drawn 1:1 into premultiplied BGRA in `space`, top row first.
    static func pixels(_ image: CGImage, in space: CGColorSpace) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    static func drawFirstPage(_ document: CGPDFDocument, in space: CGColorSpace) throws -> [UInt8] {
        let page = try #require(document.page(at: 1))
        let box = page.getBoxRect(.mediaBox)
        let width = Int(box.width), height = Int(box.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            context.interpolationQuality = .none
            context.drawPDFPage(page)
        }
        return bytes
    }

    static func mediaBoxes(_ document: CGPDFDocument) -> [CGRect] {
        (0..<document.numberOfPages).compactMap { document.page(at: $0 + 1)?.getBoxRect(.mediaBox) }
    }

    static func maxDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return .max }
        return zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

}

/// Where the fixture renders go when someone asked to look at them.
struct RenderDump: Equatable {
    let folder: URL

    init?(environment: [String: String]) {
        guard let path = environment["SEAMLY_DUMP_RENDERS"], !path.isEmpty else { return nil }
        folder = URL(fileURLWithPath: path, isDirectory: true)
    }

    func write(_ file: URL, as name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent("\(name).png")
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: file, to: destination)
    }
}
