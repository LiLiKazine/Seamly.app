import SwiftUI

struct SourceImagesScreen: View {
    let sourceID: UUID
    let model: CaptureModel
    let onBack: () -> Void
    let onStitched: (UUID) -> Void

    @State private var retry: Task<Void, Never>?

    private var source: SavedPhotoSource? {
        model.photoSources.first { $0.id == sourceID }
    }

    private var isStitching: Bool {
        model.activePhotoSourceIDs.contains(sourceID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavBar(
                title: "Source images",
                subtitle: source.map { SeamlyNumber.counted($0.keyframes.count, "image", "images") },
                onBack: {
                    retry?.cancel()
                    onBack()
                }
            )
            VStack(alignment: .leading, spacing: SeamlySpace.s5) {
                if isStitching {
                    ProgressNote(label: "Stitching…", value: nil)
                } else if let source {
                    if case .failed(let failure) = source.status {
                        Text(CaptureCondition.photoSourceMessage(for: failure))
                            .font(SeamlyFont.body)
                            .foregroundStyle(SeamlyColor.markError)
                    }
                    SeamlyButton(retryButtonTitle(for: source)) {
                        retry = Task {
                            guard let stitchID = await model.retryPhotos(sourceID: sourceID),
                                  !Task.isCancelled else { return }
                            onStitched(stitchID)
                        }
                    }
                    .accessibilityIdentifier("retry-source-images")
                }
            }
            .padding(SeamlySpace.gutterCompact)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SeamlyColor.paper)
        .onDisappear { retry?.cancel() }
    }

    private func retryButtonTitle(for source: SavedPhotoSource) -> String {
        if case .failed = source.status { return "Retry stitching" }
        return "Stitch images"
    }
}
