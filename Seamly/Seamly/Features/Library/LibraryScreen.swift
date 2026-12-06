import SwiftUI

/// Every capture. Compact is a ruled list; regular is a grid of uniform 3:5 cells. The dock
/// stays, because the capture affordance is permanently present.
struct LibraryScreen: View {
    let model: CaptureModel
    var liveCapture: LiveCaptureAvailability = .available
    var onOpen: (UUID) -> Void
    var onOpenSourceImages: (UUID) -> Void
    var onBack: () -> Void
    var onVideo: () -> Void
    var onPhotos: () -> Void
    var onDiagnostics: () -> Void

    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    private var layout: SeamlyLayout { SeamlyLayout(horizontal: hSize, vertical: vSize) }

    var body: some View {
        VStack(spacing: 0) {
            NavBar(
                title: "Library",
                subtitle: SeamlyNumber.counted(model.captures.count + model.photoSources.count, "item", "items"),
                large: true,
                onBack: onBack
            ) {
                // Diagnostics is a developer surface, not a feature. It stays reachable
                // because the extension cannot draw UI and its container is not reliably
                // pullable over USB, so this log is the only window into a failed capture on a
                // device — but it lives behind an overflow, on the screen that already holds
                // everything else.
                Menu {
                    Button("Diagnostics", systemImage: "stethoscope", action: onDiagnostics)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(SeamlyColor.inkMuted)
                        .seamlyHitTarget()
                }
                .accessibilityLabel("More")
            }

            if model.captures.isEmpty && model.photoSources.isEmpty {
                EmptyState(
                    symbol: "tray",
                    title: "No saved items yet",
                    message: "Anything you record or import shows up here."
                )
                .frame(maxHeight: .infinity)
            } else if layout.isRegular {
                grid
            } else {
                list
            }

            CaptureDock(liveCapture: liveCapture, onVideo: onVideo, onPhotos: onPhotos)
                .padding(.horizontal, layout.gutter)
                .padding(.top, SeamlySpace.s5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SeamlyColor.paper)
    }

    private var list: some View {
        List {
            sourceImagesRows
                .listRowInsets(EdgeInsets(top: 0, leading: layout.gutter, bottom: 0, trailing: layout.gutter))
                .listRowSeparator(.hidden)
                .listRowBackground(SeamlyColor.paper)
            if !model.captures.isEmpty {
                Section {
                    ForEach(model.captures) { capture in
                        CaptureListRow(
                            capture: capture,
                            onOpen: { onOpen(capture.id) },
                            onDelete: { Task { await model.delete(capture.id) } }
                        )
                        .listRowInsets(EdgeInsets(top: 0, leading: layout.gutter, bottom: 0, trailing: layout.gutter))
                        .listRowSeparator(.hidden)
                        .listRowBackground(SeamlyColor.paper)
                    }
                } header: {
                    stitchesHeading
                }
            }
            Section {
                ImportRow(symbol: "film", title: "From Video",
                          detail: "Stitch an existing screen recording", action: onVideo)
                ImportRow(symbol: "photo.on.rectangle", title: "From Photos",
                          detail: "Pick overlapping screenshots", action: onPhotos)
            } header: {
                Text("Or start from something you already have".uppercased())
                    .font(SeamlyFont.caps)
                    .seamlyCapsTracking()
                    .foregroundStyle(SeamlyColor.inkFaint)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: layout.gutter, bottom: 0, trailing: layout.gutter))
            .listRowSeparator(.hidden)
            .listRowBackground(SeamlyColor.paper)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(SeamlyColor.paper)
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SeamlySpace.s5) {
                sourceImagesRows
                if !model.captures.isEmpty {
                    stitchesHeading
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 190), spacing: SeamlySpace.s7)],
                        spacing: SeamlySpace.s7
                    ) {
                        ForEach(model.captures) { capture in
                            CaptureGridCard(
                                capture: capture,
                                onOpen: { onOpen(capture.id) },
                                onDelete: { Task { await model.delete(capture.id) } }
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, layout.gutter)
            .padding(.top, SeamlySpace.s5)
            .padding(.bottom, SeamlySpace.s8)
        }
    }

    private var sourceImagesRows: some View {
        ForEach(model.photoSources) { source in
            Button {
                onOpenSourceImages(source.id)
            } label: {
                HStack(spacing: SeamlySpace.s4) {
                    Image(systemName: "photo.stack")
                        .foregroundStyle(SeamlyColor.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Source images")
                            .font(SeamlyFont.headline)
                            .foregroundStyle(SeamlyColor.ink)
                        Text(source.createdAt, format: .dateTime.month().day().hour().minute())
                            .font(SeamlyFont.caption)
                            .foregroundStyle(SeamlyColor.inkFaint)
                        Text(sourceStatus(source))
                            .font(SeamlyFont.caption)
                            .foregroundStyle(SeamlyColor.inkMuted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(SeamlyColor.inkFaint)
                }
                .padding(.vertical, SeamlySpace.s4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("source-images-row")
        }
    }

    private var stitchesHeading: some View {
        Text("Stitches")
            .font(SeamlyFont.caps)
            .seamlyCapsTracking()
            .foregroundStyle(SeamlyColor.inkFaint)
    }

    private func sourceStatus(_ source: SavedPhotoSource) -> LocalizedStringKey {
        if model.activePhotoSourceIDs.contains(source.id) { return "Stitching…" }
        if case .failed = source.status { return "Stitching failed" }
        return "Ready to stitch"
    }
}
