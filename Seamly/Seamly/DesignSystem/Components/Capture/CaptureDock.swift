import SwiftUI

/// Return-home IA: the capture affordance is PERMANENTLY present, never a toolbar icon.
/// Docked at the bottom, in thumb reach, with the two import paths flanking it so the hero is
/// unmistakable but the alternatives cost one tap.
///
/// The centre is `RecordSlab` — a `BroadcastPickerButton` rather than a `Button`, because
/// `RPSystemBroadcastPickerView` has no SwiftUI equivalent and is the project's one sanctioned
/// UIKit exception. It draws a fixed **black** glyph in both appearances and does not adapt, so
/// the accent slab behind it carries the contrast on its own, exactly as `HomeView`'s disc did.
///
/// Width is capped: a 1024 pt-wide capture button on iPad is absurd.
///
/// When live capture cannot work on this device (`LiveCaptureAvailability`), the hero's slot
/// carries the sentence saying so instead of the picker. A Record button with nothing behind it
/// swallows the tap in silence, and App Review read that silence as functionality hidden from
/// them (guideline 5.6). The two import paths stay either side of the sentence, because they are
/// exactly what it tells the user to use.
struct CaptureDock: View {
    var liveCapture: LiveCaptureAvailability = .available
    var recording: Bool = false
    let onVideo: () -> Void
    let onPhotos: () -> Void

    var body: some View {
        HStack(spacing: SeamlySpace.s4) {
            side(symbol: "film", label: "From a screen recording", action: onVideo)
            if let explanation = liveCapture.explanation {
                Text(explanation)
                    .font(SeamlyFont.footnote)
                    .foregroundStyle(SeamlyColor.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 52)
                    .accessibilityIdentifier("record-unavailable")
            } else {
                recordSlab
            }
            side(symbol: "photo.on.rectangle", label: "From screenshots", action: onPhotos)
        }
        .frame(maxWidth: SeamlySpace.columnMax)
        .frame(maxWidth: .infinity)
    }

    private var recordSlab: some View {
        RecordSlab(recording: recording)
    }

    private func side(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(SeamlyColor.ink)
                .frame(width: 52, height: 52)
                .background(SeamlyColor.paperRaised)
                .overlay {
                    RoundedRectangle(cornerRadius: SeamlyRadius.sm, style: .continuous)
                        .strokeBorder(SeamlyColor.rule, lineWidth: 1)
                }
                .seamlyCorners(SeamlyRadius.sm)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
