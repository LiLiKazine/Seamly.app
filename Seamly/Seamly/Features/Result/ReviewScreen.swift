import SwiftUI
import StitchKit

/// The capture at length, and the one screen where regular width is a different design rather
/// than a bigger one.
struct ReviewScreen: View {
    let captureID: UUID
    let model: CaptureModel
    var onBack: () -> Void
    /// The finding to start the repair queue on, by identity.
    var onRepair: (Finding.Target) -> Void
    var onExport: () -> Void

    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    @State private var selected: Int?
    /// `ZoomState`, not a bare `CGFloat`. `MagnifyGesture.magnification` is cumulative from the
    /// START of the current gesture, so multiplying it into an already-updated scale on every
    /// tick compounds superlinearly and slams into the clamp instead of tracking the finger.
    /// `ZoomState` exists in this codebase precisely to bank the committed scale separately —
    /// see its doc comment, which records the bug it was written for.
    @State private var zoom = ZoomState()
    @State private var jump: CaptureJump?
    @State private var jumpToken = 0

    /// Where the fresh Rust open of this capture stands. Repair and Export are offered only once
    /// it has succeeded: until then the cached capture may be older than what another window
    /// saved, and exporting it would hand out a version that is no longer the saved one.
    private enum Freshness: Equatable {
        case opening
        case open
        case failed(String)
    }
    @State private var freshness: Freshness = .opening
    /// Bumped by every open; a result only lands if it is still the latest, so an open started
    /// for a capture this screen no longer shows can never overwrite the newer one's state.
    @State private var openToken = 0

    private var layout: SeamlyLayout { SeamlyLayout(horizontal: hSize, vertical: vSize) }
    private var capture: Capture? { model.captures.first { $0.id == captureID } }

    var body: some View {
        Group {
            // Any proxy that is not a failure is shown — including the previous one while a newer
            // saved version re-assembles (`.processing`), so a fresh open that found another
            // window's repair does not blank the screen. A failed render has no honest picture.
            if let capture, let proxy = capture.proxy, !Self.isFailed(capture.phase) {
                if layout.isRegular {
                    regular(capture, proxy)
                } else {
                    compact(capture, proxy)
                }
            } else {
                // Deleted out from under this screen, still stitching with no picture yet, or
                // failed. Either way there is nothing to review; Home is where the state of a
                // capture is reported.
                VStack(spacing: 0) {
                    NavBar(title: "Review", backLabel: "Home", onBack: onBack)
                    EmptyState(
                        symbol: "photo.badge.exclamationmark",
                        title: "Nothing to show yet",
                        message: "This capture isn't ready. Go back and Seamly will tell you where it got to."
                    )
                    .frame(maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SeamlyColor.paper)
        .task(id: captureID) { await openFresh() }
    }

    private static func isFailed(_ phase: Capture.Phase) -> Bool {
        if case .failed = phase { return true }
        return false
    }

    /// Load the capture fresh through Rust. `CaptureModel.openStitch` adopts the saved version
    /// into the capture this screen renders (and re-assembles its preview if it changed), so
    /// render and export follow; this screen only tracks whether repair may be offered.
    private func openFresh() async {
        openToken += 1
        let token = openToken
        freshness = .opening
        do {
            _ = try await model.openStitch(captureID)
            guard token == openToken else { return }
            freshness = .open
        } catch is CancellationError {
            // The screen left or moved to another capture; that task's own open owns the state.
            return
        } catch {
            guard token == openToken else { return }
            // The model logged the raw error; this is the sentence a person can read.
            freshness = .failed(CaptureCondition.message(for: error))
        }
    }

    /// Repair needs the fresh open to have succeeded and Swift's initial publication to be over.
    private var canRepair: Bool {
        freshness == .open && model.isRepairable(captureID)
    }

    /// Export reads the capture this screen renders, so it waits for the same fresh open. A failed
    /// open keeps it off, with `openFailure` saying why.
    private var canExport: Bool { freshness == .open }

    /// The first finding to repair, or `nil` when there is nothing to offer yet.
    private func repairStart(_ capture: Capture) -> Finding? {
        canRepair ? capture.findings.first : nil
    }

    /// Why repair and export are not on offer, when the fresh open failed.
    @ViewBuilder
    private var openFailure: some View {
        if case .failed(let message) = freshness {
            Text(message)
                .font(SeamlyFont.footnote)
                .foregroundStyle(SeamlyColor.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("review-open-error")
        }
    }

    // MARK: - Shared pieces

    private func head(_ capture: Capture) -> some View {
        NavBar(
            title: capture.title,
            subtitle: SeamlyNumber.dimensions(
                width: Int(capture.pixelSize.width),
                height: Int(capture.pixelSize.height)
            ) + " · " + SeamlyNumber.counted(capture.session.keyframes.count, "frame", "frames"),
            backLabel: layout.isRegular ? "Library" : "",
            onBack: onBack
        ) {
            if let first = repairStart(capture) {
                IconButton(symbol: "slider.horizontal.3", label: "Repair") { onRepair(first.target) }
            }
            IconButton(symbol: "square.and.arrow.up", label: "Export", action: onExport)
                .disabled(!canExport)
        }
    }

    private func stage(_ capture: Capture, _ proxy: CGImage) -> some View {
        CaptureView(
            content: .proxy(proxy),
            captureSize: capture.pixelSize,
            marks: capture.displayMarks,
            findings: capture.findings,
            zoom: zoom.scale,
            selected: selected,
            jump: jump,
            onSelect: { jumpTo($0, in: capture) }
        )
        .padding(.horizontal, layout.gutter)
        .padding(.top, SeamlySpace.s4)
        .padding(.bottom, SeamlySpace.s5)
        .gesture(
            MagnifyGesture()
                .onChanged { zoom.update(magnification: $0.magnification) }
                .onEnded { _ in withAnimation(SeamlyMotion.base) { zoom.end() } }
        )
    }

    /// Select, zoom in, and pan the mark to 40 % down. Never a screen transition — the user is
    /// already looking at this capture, and pushing would throw away the place they had.
    private func jumpTo(_ n: Int, in capture: Capture) {
        guard let finding = capture.findings.first(where: { $0.n == n }) else { return }
        selected = n
        zoom.set(3)
        jumpToken += 1
        jump = CaptureJump(atPct: finding.atPct, token: jumpToken)
    }

    // MARK: - Compact

    private func compact(_ capture: Capture, _ proxy: CGImage) -> some View {
        VStack(spacing: 0) {
            head(capture)
            stage(capture, proxy)
            HStack(spacing: SeamlySpace.s4) {
                summary(capture)
                Spacer(minLength: SeamlySpace.s4)
                if let first = repairStart(capture) {
                    SeamlyButton("Review them", symbol: "arrow.right") { onRepair(first.target) }
                        .accessibilityIdentifier("open-repair")
                }
            }
            .padding(.horizontal, SeamlySpace.gutterCompact)
            .frame(minHeight: 52)
            openFailure
                .padding(.horizontal, SeamlySpace.gutterCompact)
                .padding(.bottom, SeamlySpace.s3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Regular

    private func regular(_ capture: Capture, _ proxy: CGImage) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                head(capture)
                stage(capture, proxy)
            }
            rail(capture)
                .frame(width: SeamlySpace.sidebarWidth)
                .background(SeamlyColor.paperRaised)
                .overlay(alignment: .leading) {
                    Rectangle().fill(SeamlyColor.rule).frame(width: 1)
                }
        }
    }

    private func rail(_ capture: Capture) -> some View {
        let findings = capture.findings
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(findings.isEmpty ? "Nothing to fix" : "\(findings.count) to look at")
                    .font(SeamlyFont.title3)
                    .foregroundStyle(SeamlyColor.ink)
                    .seamlyDisplayTracking()
                Text(findings.isEmpty
                     ? "Every seam matched confidently."
                     : "Select one to jump there.")
                    .font(SeamlyFont.footnote)
                    .foregroundStyle(SeamlyColor.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                openFailure
            }
            .padding(.horizontal, SeamlySpace.s5)
            .padding(.top, SeamlySpace.s5)
            .padding(.bottom, SeamlySpace.s4)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(findings) { finding in
                        FindingLine(finding: finding, selected: selected == finding.n) {
                            jumpTo(finding.n, in: capture)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: SeamlySpace.s4) {
                SeamlyButton("Repair", variant: .outline) {
                    repairStart(capture).map { onRepair($0.target) }
                }
                .disabled(repairStart(capture) == nil)
                .frame(maxWidth: .infinity)
                SeamlyButton("Export", symbol: "square.and.arrow.up", action: onExport)
                    .disabled(!canExport)
                    .frame(maxWidth: .infinity)
            }
            .padding(SeamlySpace.s5)
            .overlay(alignment: .top) {
                Rectangle().fill(SeamlyColor.ruleFaint).frame(height: 1)
            }
        }
    }

    // MARK: - Summary

    @ViewBuilder
    private func summary(_ capture: Capture) -> some View {
        let findings = capture.findings
        let flagged = capture.flaggedCount
        let gaps = capture.gapCount
        HStack(spacing: SeamlySpace.s3) {
            if flagged > 0 { StatusNote(kind: .flagged, count: flagged) }
            if gaps > 0 { StatusNote(kind: .gap, count: gaps) }
            if findings.isEmpty { StatusNote(kind: .ready, label: "Every seam matched confidently") }
        }
    }
}

/// One row in the regular-width rail. Its number is the number on the margin marker, which is
/// the number the repair queue counts by.
private struct FindingLine: View {
    let finding: Finding
    let selected: Bool
    let action: () -> Void

    private var color: Color {
        switch finding.kind {
        case .gap: SeamlyColor.markGap
        case .bars, .seam: SeamlyColor.markFlag
        }
    }

    /// Numbers carry their unit and don't reflow. `dy` is the offset under the finger;
    /// a gap has none, because nothing overlaps across a break.
    private var measurement: String {
        var parts: [String] = []
        if let dy = finding.dy {
            // Through `SeamlyNumber`, not hand-formatted: a real scroll step runs to four
            // figures, and an ungrouped "dy +1420 px" beside a grouped "884 × 15 402 px" is
            // exactly the inconsistency the thin-space rule exists to prevent.
            parts.append("dy \(dy > 0 ? "+" : "")" + SeamlyNumber.px(dy))
        } else if finding.kind == .gap {
            parts.append("never revealed")
        }
        if let confidence = finding.confidence {
            parts.append("conf \(String(format: "%.2f", confidence))")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: SeamlySpace.s4) {
                Text("\(finding.n)")
                    .font(SeamlyFont.caps)
                    .monospacedDigit()
                    // Capped for the reason `MarginMarker` documents: a 22 pt ring cannot hold a
                    // growing digit, and at accessibility sizes it renders as a clipped crescent.
                    // The row's own title and detail beside it still scale.
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .foregroundStyle(color)
                    .frame(width: 22, height: 22)
                    .overlay { Circle().strokeBorder(color, lineWidth: 1.5) }
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(finding.title)
                        .font(SeamlyFont.subheadline)
                        .foregroundStyle(SeamlyColor.ink)
                        .multilineTextAlignment(.leading)
                    if !measurement.isEmpty {
                        Text(measurement)
                            .font(SeamlyFont.mono)
                            .monospacedDigit()
                            .foregroundStyle(SeamlyColor.inkFaint)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(SeamlySpace.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? SeamlyColor.accentWash : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SeamlyColor.ruleFaint).frame(height: 1)
        }
        .accessibilityIdentifier("finding-\(finding.n)")
    }
}
