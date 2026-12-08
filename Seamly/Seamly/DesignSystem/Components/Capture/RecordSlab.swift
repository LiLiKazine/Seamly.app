import SwiftUI

/// The one way to start a broadcast: the system picker, under an opaque slab that says what it
/// does. Shared by the dock's hero and by "Record again" on a failed broadcast set, so the
/// picker's hit-testing rule lives in exactly one place.
///
/// The picker is at the BOTTOM of the stack at full opacity, and our own slab is painted opaque
/// on top of it. It must NOT be faded to hide it: SwiftUI declines to route touches into a
/// near-transparent `UIViewRepresentable` host, so the `.opacity(0.02)` this used to carry
/// silently ate every tap — UIKit's own `hitTest` still returned the picker's private
/// `UIButton` (0.02 clears UIKit's documented 0.01 alpha floor), so the view looked correct from
/// every angle except the only one that mattered. Occlusion costs nothing: z-order does not
/// affect hit-testing, `allowsHitTesting(false)` on the covers lets the touch fall through, and
/// there is no undocumented threshold left to sit near.
///
/// The picker must fill the slab. `RPSystemBroadcastPickerView` reports a small intrinsic size,
/// and a ZStack child without its own flexible frame is laid out at that size and centred —
/// which would leave the button tappable only in a circle at its middle.
///
/// We present the picker as-is; reaching into its private subviews to restyle or auto-tap it is
/// the fragility we refuse.
struct RecordSlab: View {
    var title: String = "Record"
    var symbol: String? = "record.circle"
    var recording: Bool = false
    var height: CGFloat = 52
    var identifier: String = "record-button"

    var body: some View {
        ZStack {
            BroadcastPickerButton()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(recording ? "Recording" : title)
                .accessibilityIdentifier(identifier)
            RoundedRectangle(cornerRadius: SeamlyRadius.sm, style: .continuous)
                .fill(recording ? SeamlyColor.markRec : SeamlyColor.accent)
                .allowsHitTesting(false)
            HStack(spacing: SeamlySpace.s3) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 20, weight: .light))
                }
                Text(recording ? "Recording" : title).font(SeamlyFont.headline)
            }
            .foregroundStyle(SeamlyColor.inkInverse)
            .allowsHitTesting(false)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
    }
}
