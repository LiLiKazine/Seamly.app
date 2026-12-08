import Testing
import CoreGraphics
import Foundation
import ImageIO
import StitchKit
@testable import Seamly

/// Rust's PNG and PDF of a saved Stitch against what `StitchAssembler` drew from the same saved
/// Stitch, over real fixture sets: the same size, the same colour space and the same bytes.
///
/// With `SEAMLY_DUMP_RENDERS` naming a folder (`TEST_RUNNER_SEAMLY_DUMP_RENDERS` through
/// `xcodebuild`), each Rust PNG is also written there as `<fixture>.png`, to be looked at.
@Suite(.serialized)
struct RenderParityTests {

    struct Fixture: CustomTestStringConvertible, Sendable {
        let folder: String
        let prefix: String
        var displayP3 = false

        var testDescription: String {
            "\(folder)\(prefix.isEmpty ? "" : "-\(prefix)")\(displayP3 ? "-p3" : "")"
        }
    }

    // wechat and baidu are disconnected under the Rust planner, so they have no Stitch to draw.
    static let fixtures: [Fixture] = [
        .init(folder: "Example", prefix: ""),
        .init(folder: "Screenshots", prefix: ""),
        .init(folder: "Screenshots2", prefix: ""),
        .init(folder: "Screenshots3", prefix: ""),
        .init(folder: "Screenshots4", prefix: ""),
        .init(folder: "RealDevice", prefix: "youtube"),
        .init(folder: "Screenshots", prefix: "", displayP3: true),
    ]

    @Test(arguments: fixtures)
    func rustDrawsWhatStitchAssemblerDrew(_ fixture: Fixture) async throws {
        let container = try TemporaryDirectory()
        defer { container.remove() }
        let service = RustStitchService(appContainer: container.url)
        let store = SourceImageStore(containerURL: container.url, service: service)
        var images = try await SourcePlanningParityTests.load(.images(folder: fixture.folder, prefix: fixture.prefix))
        if fixture.displayP3 { images = try images.map(Self.displayP3) }
        let staged = try await store.stage(images, origin: .photos)
        let opened = try await service.stitchSource(id: staged.id)
        let session = opened.session
        let folder = container.url.appendingPathComponent("sessions/\(session.id.uuidString)", isDirectory: true)
        #expect(session.colorSpaceName == (fixture.displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB) as String)

        let pngURL = container.url.appendingPathComponent("rust.png")
        try await service.exportPNG(id: session.id, to: pngURL)
        let rust = try Self.decode(pngURL)
        let swift = try StitchAssembler.composite(session, in: folder)
        if let dump = RenderDump(environment: ProcessInfo.processInfo.environment) {
            try dump.write(pngURL, as: fixture.testDescription)
        }

        #expect(rust.width == swift.width)
        #expect(rust.height == swift.height)
        let rustSpace = try #require(rust.colorSpace)
        let swiftSpace = try #require(swift.colorSpace)
        #expect(rustSpace.name == swiftSpace.name, "\(String(describing: rustSpace.name)) vs \(String(describing: swiftSpace.name))")
        #expect(rustSpace.copyICCData() == swiftSpace.copyICCData())
        let rustBytes = try Self.pixels(rust, in: swiftSpace)
        let swiftBytes = try Self.pixels(swift, in: swiftSpace)
        #expect(rustBytes == swiftBytes, "\(Self.firstDifference(rustBytes, swiftBytes, width: swift.width))")

        let rustPDF = container.url.appendingPathComponent("rust.pdf")
        let swiftPDF = container.url.appendingPathComponent("swift.pdf")
        let pages = try await service.exportPDF(id: session.id, to: rustPDF)
        try StitchAssembler.writePDF(session, in: folder, to: swiftPDF)
        let rustDocument = try #require(CGPDFDocument(rustPDF as CFURL), "Rust's PDF must open")
        let swiftDocument = try #require(CGPDFDocument(swiftPDF as CFURL))
        #expect(pages == rustDocument.numberOfPages)
        #expect(rustDocument.numberOfPages == swiftDocument.numberOfPages)
        #expect(Self.mediaBoxes(rustDocument) == Self.mediaBoxes(swiftDocument))
        // The first page, drawn back, is the top of the image and upright.
        let page = try Self.drawFirstPage(rustDocument, in: swiftSpace)
        let top = Array(swiftBytes.prefix(page.count))
        #expect(Self.maxDifference(page, top) <= 1, "Rust's PDF page 1 against the PNG's top rows")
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

    static func firstDifference(_ a: [UInt8], _ b: [UInt8], width: Int) -> String {
        guard a.count == b.count else { return "sizes \(a.count) vs \(b.count)" }
        guard let i = zip(a, b).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset else { return "equal" }
        return "first difference at row \(i / 4 / width), column \(i / 4 % width): \(a[i]) vs \(b[i])"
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
