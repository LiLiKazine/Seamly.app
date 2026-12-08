import SwiftUI
import StitchKit

/// A Source image set at length: its frames, what state it is in, and what can be done with it.
/// Home shows this when the newest item is a set; `SourceImagesScreen` shows it under its own bar.
///
/// A failed set says why in one line and offers the way to make a new one — Record again for a
/// broadcast, Choose again for a picker. A set that has not been tried offers to stitch.
struct SourceSetBody: View {
    let source: SavedSourceImages
    let model: CaptureModel
    var liveCapture: LiveCaptureAvailability = .available
    let onDelete: () -> Void
    /// Choose again, for a set that came from a picker.
    let onChooseAgain: (SourceOrigin) -> Void
    let onStitch: () -> Void

    @Environment(\.horizontalSizeClass) private var hSize

    private var isStitching: Bool { model.activeSourceIDs.contains(source.id) }
    private var failure: SourceFailure? {
        if case .failed(let failure) = source.status { return failure }
        return nil
    }

    private var columns: [GridItem] {
        hSize == .regular
            ? [GridItem(.adaptive(minimum: 88), spacing: SeamlySpace.s3)]
            : Array(repeating: GridItem(.flexible(), spacing: SeamlySpace.s3), count: 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SeamlySpace.s5) {
            ScrollView {
                LazyVGrid(columns: columns, spacing: SeamlySpace.s3) {
                    ForEach(source.keyframes.indices, id: \.self) { index in
                        SourceFrameCell(source: source, index: index, model: model)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("source-frames")

            if isStitching {
                ProgressNote(label: "Stitching…", value: nil)
            } else {
                VStack(alignment: .leading, spacing: SeamlySpace.s3) {
                    StatusNote(kind: failure == nil ? .sourceReady : .sourceFailed)
                    if let failure {
                        Text(CaptureCondition.sourceMessage(for: failure, origin: source.origin))
                            .font(SeamlyFont.body)
                            .foregroundStyle(SeamlyColor.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: SeamlySpace.columnMax, alignment: .leading)
                            .accessibilityIdentifier("source-failure")
                    }
                }
                actions
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: SeamlySpace.s4) {
            // Each half of the row, as the design's `flex: 1`: the label widens the slab.
            SeamlyButton(variant: .outline, symbol: "trash", action: onDelete) {
                Text("Delete").frame(maxWidth: .infinity)
            }
                .accessibilityIdentifier("delete-source-images")
            if failure == nil {
                SeamlyButton(action: onStitch) {
                    Text("Stitch \(CaptureCondition.sourceUnit(source.origin))").frame(maxWidth: .infinity)
                }
                    .accessibilityIdentifier("retry-source-images")
            } else if source.origin == .broadcast {
                // The system picker is the only way to start a broadcast, so "Record again" is
                // the picker under a slab — never a button that only hints at the dock.
                if liveCapture.explanation == nil {
                    RecordSlab(
                        title: CaptureCondition.againLabel(.broadcast), symbol: nil,
                        height: SeamlySpace.hitMin, identifier: "record-again-button"
                    )
                }
            } else {
                SeamlyButton(action: { onChooseAgain(source.origin) }) {
                    Text(CaptureCondition.againLabel(source.origin)).frame(maxWidth: .infinity)
                }
                    .accessibilityIdentifier("choose-again")
            }
        }
    }
}

/// One saved frame, scaled down off the main actor. Plain sheet, no ribbon: a frame is not yet
/// part of a capture.
private struct SourceFrameCell: View {
    let source: SavedSourceImages
    let index: Int
    let model: CaptureModel

    @State private var image: CGImage?

    private var aspect: CGFloat {
        let frame = source.keyframes[index]
        return CGFloat(frame.pixelWidth) / CGFloat(max(1, frame.pixelHeight))
    }

    var body: some View {
        CaptureThumbnail(proxy: image, ribbon: false)
            .aspectRatio(aspect, contentMode: .fit)
            .clipped()
            .accessibilityHidden(true)
            .task(id: source.id) {
                image = await model.sourceFrameThumbnail(source, at: index, maxPixelWidth: 240)
            }
    }
}
