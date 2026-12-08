import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

/// Hands a capture's PNG, which Rust has already written (`CaptureModel.exportPNG`), to Photos or
/// the clipboard. Photos write access is requested only here, at export time.
///
/// PNG, not JPEG. A long screenshot is text and sharp UI edges end to end — exactly what
/// JPEG's ringing artifacts damage most, and why iOS screenshots are PNG in the first place.
/// If long stitches ever produce PNGs too large to share, add a smaller-file option then,
/// with measured sizes behind the decision.
enum Exporter {
    enum ExportError: LocalizedError {
        case photosDenied
        var errorDescription: String? {
            switch self {
            case .photosDenied: "Seamly needs permission to add photos. Enable it in Settings."
            }
        }
    }

    /// Adds the file itself, so Photos keeps its colour profile and its bytes.
    static func saveToPhotos(pngAt url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ExportError.photosDenied }
        // A **`@Sendable`** change block. The module defaults to `@MainActor` isolation, so a
        // plain closure would inherit main-actor isolation — but `performChanges` runs the block on
        // its own private queue, and the injected main-actor executor check then traps
        // (EXC_BREAKPOINT on com.apple.PHPhotoLibrary.changes). A `@Sendable` closure is
        // non-isolated, so it runs safely off-main; it captures only the URL.
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: url, options: nil)
        }
    }

    /// The PNG's own bytes, so a paste gets the same pixels and profile as the file.
    static func copyToPasteboard(pngAt url: URL) throws {
        let data = try Data(contentsOf: url)
        UIPasteboard.general.setData(data, forPasteboardType: UTType.png.identifier)
    }
}
