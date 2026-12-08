import CoreGraphics
import Foundation
import StitchKit

/// What a stored capture looks like to the interface.
///
/// Everything here is derived from the capture's session and Rust's `placement` of it, which
/// arrive together from one opened manifest, so nothing can go stale after a repair.
extension Capture {
    /// The finished image in source pixels, as Rust draws it.
    var pixelSize: CGSize {
        CGSize(width: placement.width, height: placement.totalHeight)
    }

    var findings: [Finding] {
        CaptureFindings.all(in: session, placement: placement)
    }

    /// How many findings each badge speaks for. On `Capture` rather than in a view, because
    /// three screens show these counts and "which kinds read as flagged" must be answered once —
    /// a capture that says "1 flagged" on Home and "2 flagged" in Library is the same state
    /// reading two ways, which is the thing the badges exist to prevent.
    var flaggedCount: Int { findings.filter { $0.kind == .seam || $0.kind == .bars }.count }

    var displayMarks: [CaptureMark] {
        CaptureMarks.all(in: session, placement: placement, findings: findings)
    }

    /// "Today" / "Yesterday" / "16 August" — a capture is named by when it was made.
    var title: String { SavedSourceImages.title(for: session.createdAt) }
}

extension SavedSourceImages {
    /// Named like a capture, by when it was made.
    var title: String { Self.title(for: createdAt) }

    static func title(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.wide))
    }
}
