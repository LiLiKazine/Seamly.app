import Foundation

/// Where every strip of a saved Stitch is drawn: Rust's renderer layout, as `openStitch` returns
/// it with every snapshot. The margin marks, the findings' positions and the image all come from
/// the same rule, so a mark can never sit somewhere the image does not.
///
/// `nonisolated` because this app target defaults new declarations to `@MainActor`.
nonisolated struct Placement: Sendable, Equatable {
    /// Source rows `[srcY, srcY + height)` of the keyframe at `keyframeIndex`, drawn at `destY`.
    struct Span: Sendable, Equatable {
        let keyframeIndex: Int
        let srcY: Int
        let height: Int
        let destY: Int
    }

    let width: Int
    let totalHeight: Int
    /// Top to bottom; they tile `0..<totalHeight`.
    let spans: [Span]

    /// The first strip a keyframe contributes. The last frame contributes a second strip for its
    /// bottom bar; this is deliberately the first.
    func firstSpan(forKeyframeIndex index: Int) -> Span? {
        spans.first { $0.keyframeIndex == index }
    }

    /// Where the join between `joinIndex` and `joinIndex + 1` sits: the row at which the lower
    /// frame starts contributing. `nil` when there is no such join.
    func destY(forJoin joinIndex: Int) -> Int? {
        guard let i = spans.firstIndex(where: { $0.keyframeIndex == joinIndex + 1 }), i > spans.startIndex else {
            return nil
        }
        return spans[i].destY
    }
}
