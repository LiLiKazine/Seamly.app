import CoreGraphics
import Foundation
import StitchKit

/// Reads a saved Stitch's frame files back as images, for the repair queue's join crops — pixels,
/// not records. Drawing a whole Stitch is Rust's (`StitchServicing.renderPreview`, `exportPNG`,
/// `exportPDF`).
enum StitchAssembler {
    /// Load a keyframe image, choosing raw vs. encoded by file extension.
    nonisolated static func loadKeyframe(_ keyframe: Keyframe, in folder: URL, colorSpace: CGColorSpace?) throws -> CGImage {
        let url = folder.appendingPathComponent(keyframe.filename)
        if url.pathExtension == "bgra" {
            return try KeyframeIO.readRaw(from: url, width: keyframe.pixelWidth, height: keyframe.pixelHeight, colorSpace: colorSpace)
        }
        return try KeyframeIO.read(from: url)
    }

    nonisolated static func colorSpace(for session: StitchSession) -> CGColorSpace? {
        session.colorSpaceName.flatMap { CGColorSpace(name: $0 as CFString) }
    }
}
