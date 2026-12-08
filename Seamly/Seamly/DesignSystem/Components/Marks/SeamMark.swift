import SwiftUI

/// How a join is drawn ON the sheet. Deliberately quiet: principle 1 says a good capture must
/// look like ONE IMAGE, so a confident join is nearly invisible and a flagged one is a thin
/// ruled line — not a glowing bar.
///
/// Findability is **not** this component's job. That belongs to `MarginMarker` and
/// `PositionScale`, which sit off the image where the ground is always paper and contrast is
/// guaranteed whatever was captured. That division is the whole reason a light ground works.
struct SeamMark: View {
    let kind: CaptureMark.Kind

    private var color: Color {
        switch kind {
        case .confident: SeamlyColor.seamConfident
        case .flagged: SeamlyColor.seamFlag
        }
    }

    private var width: CGFloat {
        kind == .confident ? SeamlySpace.seamWidth : SeamlySpace.seamWidthMark
    }

    var body: some View {
        Rectangle().fill(color).frame(height: width)
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
