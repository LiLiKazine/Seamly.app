import CoreGraphics
import Foundation

/// The geometry of one join, and what a finger does to it.
///
/// The bounds and the content rows come from Rust (`StitchJoin`), which derives them from the
/// compositor's own crop and offset rules and enforces them again on save — so the app no longer
/// keeps a copy of that layout maths. What stays here is the one rule the preview has to draw:
/// where Rust's `render::layout` starts the lower frame for a given offset (`lowerSourceStart`). A preview
/// that drifts from the export is how it starts promising something the exported image will not
/// honour, so `JoinAlignmentTests` asserts a Rust-opened join against a real composite.
///
/// Holds no images: this supplies the numbers, `RepairQueueView` supplies the pixels.
///
/// `nonisolated` because this target defaults new declarations to `@MainActor`
/// (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`), and drag arithmetic has no business being pinned
/// to an actor.
nonisolated struct JoinAlignment: Equatable {
    /// One past the upper frame's last content row — where the strip stops using it.
    let upperContentBottom: Int
    /// The lower frame's first content row.
    let lowerContentTop: Int
    /// One past the lower frame's last content row.
    let lowerContentBottom: Int
    /// The lower frame's full height, including any bottom chrome.
    ///
    /// Whether the strip *keeps* that chrome depends on where the join sits: Rust's `render::layout`
    /// appends the bottom chrome of a segment's **last** frame only, while every other frame stops
    /// at its content bottom. So for the final join in a segment this height is the finished
    /// image's own bottom edge; for an interior join the strip continues into the next frame
    /// instead and these rows are never drawn.
    let lowerPixelHeight: Int
    /// The offsets a gesture may ask for: exactly the span over which `lowerSourceStart` still
    /// moves. Past either edge the compositor's own clamp pins the picture while the finger keeps
    /// going, which reads as a broken control, so the drag stops at the edge instead. No
    /// rubber-banding — a bounce would imply there is something past it.
    let dyRange: ClosedRange<Int>
    /// The offset being edited, in source pixels.
    ///
    /// Starts at the saved offset **unclamped**, even when it lies outside `dyRange`: confirming a
    /// join must keep exactly what was stored. Only a gesture is clamped.
    private(set) var dy: Int

    init(join: StitchJoin) {
        upperContentBottom = join.upperContentBottom
        lowerContentTop = join.lowerContentTop
        lowerContentBottom = join.lowerContentBottom
        lowerPixelHeight = join.lowerPixelHeight
        dyRange = join.dyRange
        dy = join.dy
    }

    /// The lower frame's first drawn row — Rust's `render::layout`'s `sourceStart`, clamp included.
    var lowerSourceStart: Int {
        min(max(upperContentBottom - dy, lowerContentTop), lowerContentBottom)
    }

    /// The offset for a drag of `translation` points that began with the join at `start`.
    ///
    /// `translation` is SwiftUI's cumulative gesture translation, positive downward, so this is
    /// computed fresh from the gesture's origin on every update rather than accumulated — there is
    /// no running total to drift, and a slow drag cannot judder.
    ///
    /// `sourcePixelsPerPoint` is the 1× ratio of source pixels to points across the frame's width;
    /// dividing by `zoom` is what makes magnification the precision mechanism.
    ///
    /// Dragging **down** raises `dy`, which starts repeating rows the upper frame already showed;
    /// dragging **up** lowers it and starts dropping rows. Lined up is where neither happens.
    func dy(draggedBy translation: CGFloat, from start: Int, sourcePixelsPerPoint: CGFloat, zoom: CGFloat) -> Int {
        let pixels = Double(translation) * Double(sourcePixelsPerPoint) / Double(max(zoom, 0.001))
        return Self.clamp(start + Int(pixels.rounded()), to: dyRange)
    }

    mutating func setDy(_ value: Int) {
        dy = Self.clamp(value, to: dyRange)
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
