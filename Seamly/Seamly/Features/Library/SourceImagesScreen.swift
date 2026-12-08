import SwiftUI

/// A Source image set opened from the Library: the same body as Home's, under its own bar.
struct SourceImagesScreen: View {
    let sourceID: UUID
    let model: CaptureModel
    var liveCapture: LiveCaptureAvailability = .available
    let onBack: () -> Void
    let onStitched: (UUID) -> Void
    let onChooseAgain: (SourceOrigin) -> Void

    @Environment(\.horizontalSizeClass) private var hSize
    @State private var work: Task<Void, Never>?

    private var source: SavedSourceImages? {
        model.sources.first { $0.id == sourceID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavBar(
                title: "Source images",
                subtitle: source.map(CaptureCondition.sourceCount),
                onBack: {
                    work?.cancel()
                    onBack()
                }
            )
            if let source {
                SourceSetBody(
                    source: source,
                    model: model,
                    liveCapture: liveCapture,
                    onDelete: {
                        work = Task {
                            await model.deleteSource(sourceID)
                            guard !Task.isCancelled else { return }
                            onBack()
                        }
                    },
                    onChooseAgain: onChooseAgain,
                    onStitch: {
                        work = Task {
                            guard let stitchID = await model.retrySource(sourceID: sourceID),
                                  !Task.isCancelled else { return }
                            onStitched(stitchID)
                        }
                    }
                )
                .padding(.horizontal, hSize == .regular ? SeamlySpace.gutterRegular : SeamlySpace.gutterCompact)
                .padding(.top, SeamlySpace.s4)
                .padding(.bottom, SeamlySpace.s5)
                .frame(maxWidth: hSize == .regular ? 720 : .infinity)
                .frame(maxWidth: .infinity)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SeamlyColor.paper)
        .onDisappear { work?.cancel() }
    }
}
