import Testing
import CoreGraphics
import Foundation
import StitchKit
import Synchronization
@testable import Seamly

/// The queue opens the Stitch fresh through Rust, holds answers, and saves them as one batch.
/// What matters is that every kind of answer reaches the manifest, that an answered finding stops
/// being a finding — otherwise the queue would re-raise a question the user just answered — and
/// that a save which did not happen is never reported as one.
///
/// Every capture is real: written to a throwaway app container, opened and saved by the real
/// `RustStitchService`. `CountingStitchService` wraps it only to count calls and inject a failure.
@MainActor
struct RepairQueueModelTests {

    /// A three-frame capture on disk, so `CaptureModel` can load, assemble and re-assemble it.
    @MainActor
    private struct Fixture {
        let container: URL
        let id: UUID
        let model: CaptureModel
        let service: CountingStitchService
        let keyframes: [Keyframe]

        func manifest() throws -> StitchSession {
            try SessionStore(containerURL: container).readManifest(for: id)
        }

        var capture: Capture? { model.captures.first { $0.id == id } }

        /// Another window on the same app store.
        func secondWindow() async -> (CaptureModel, CountingStitchService) {
            let service = CountingStitchService(container: container)
            let model = CaptureModel(appContainer: container, groupContainer: nil, stitchService: service)
            await model.refresh()
            return (model, service)
        }
    }

    private func makeCapture(
        chromeUncertainOn: Set<Int> = [], flagged: Set<Int> = [],
        chromeMeasurements: [Int: ChromeMeasurement] = [:],
        storedDy: [Int: Int] = [:], storedDx: [Int: Int] = [:]
    ) async throws -> Fixture {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let store = SessionStore(containerURL: container)

        let id = UUID()
        let folder = try store.createFolder(for: id)
        let width = 120, height = 300, dy = 180, count = 3
        let source = ramp(width: width, height: height + dy * count)

        var session = StitchSession(
            id: id, createdAt: Date(timeIntervalSince1970: 0), status: .complete,
            deviceScale: 1, orientation: .portrait,
            colorSpaceName: source.colorSpace?.name as String?
        )
        for index in 0..<count {
            let name = String(format: "kf-%04d.bgra", index)
            let crop = source.cropping(to: CGRect(x: 0, y: index * dy, width: width, height: height))!
            try KeyframeIO.writeRaw(crop, to: folder.appendingPathComponent(name))
            session.keyframes.append(
                Keyframe(filename: name, pixelWidth: width, pixelHeight: height, index: index)
            )
        }
        session.seams = (0..<(count - 1)).map {
            Seam(fromIndex: $0, provisionalDy: storedDy[$0] ?? dy, provisionalDx: storedDx[$0] ?? 0,
                 confidence: flagged.contains($0) ? 0.2 : 0.9,
                 isLowConfidence: flagged.contains($0))
        }
        session.keyframeChrome = session.keyframes.map { kf in
            if let measurement = chromeMeasurements[kf.index] {
                return KeyframeChrome(keyframeID: kf.id, automatic: measurement)
            }
            return chromeUncertainOn.contains(kf.index)
                ? KeyframeChrome(keyframeID: kf.id)
                : KeyframeChrome(keyframeID: kf.id,
                                 automatic: ChromeMeasurement(insets: .zero, confidence: 0.9))
        }
        try store.writeManifest(session)

        let service = CountingStitchService(container: container)
        let model = CaptureModel(appContainer: container, groupContainer: nil, stitchService: service)
        await model.refresh()
        return Fixture(container: container, id: id, model: model, service: service, keyframes: session.keyframes)
    }

    private func ramp(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bpr = width * 4
        var buf = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let v = 40.0 + Double(y) * (150.0 / Double(height)) + 40 * sin(Double(x) * 0.4)
                let b = UInt8(max(0, min(255, v)))
                let o = y * bpr + x * 4
                buf[o] = b; buf[o + 1] = b; buf[o + 2] = b; buf[o + 3] = 255
            }
        }
        let ctx = CGContext(
            data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }

    /// Opens a queue the way the screen does: construct, then the first `load()`.
    private func openQueue(_ fixture: Fixture, at target: Finding.Target?) async -> RepairQueueModel {
        let queue = RepairQueueModel(captureID: fixture.id, model: fixture.model, start: target)
        await queue.load()
        return queue
    }

    private func finding(_ fixture: Fixture, _ kind: Finding.Kind) throws -> Finding {
        try #require(fixture.capture?.findings.first { $0.kind == kind })
    }

    // MARK: - Entry

    /// Review's entry: the queue shows nothing actionable until Rust has opened the Stitch, then
    /// starts on the finding that was asked for — by identity, not by its number.
    @Test func reviewEntryOpensThroughRustAndStartsAtTheRequestedTarget() async throws {
        let fixture = try await makeCapture(flagged: [0, 1])
        let wanted = try #require(fixture.capture?.findings.first { $0.target == .join(1) })
        #expect(fixture.service.opens == 0)

        let queue = RepairQueueModel(captureID: fixture.id, model: fixture.model, start: wanted.target)
        #expect(!queue.isOpen, "nothing is actionable before Rust has opened the Stitch")
        #expect(queue.current == nil)

        await queue.load()
        #expect(fixture.service.opens == 1)
        #expect(queue.isOpen)
        #expect(queue.current?.target == .join(1))
        #expect(queue.alignment?.dy == 180)
        #expect(queue.frames != nil)

        // Paging between findings loads frames; it never reopens.
        queue.position = 0
        await queue.load()
        #expect(queue.current?.target == .join(0))
        #expect(queue.frames != nil)
        #expect(fixture.service.opens == 1, "paging must not reopen the Stitch")
    }

    /// Home's entry: the margin marker sends its finding's target straight to the queue.
    @Test func homeEntryOpensThroughRustAndStartsAtTheTappedMarker() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [2], flagged: [0])
        let bars = try finding(fixture, .bars)
        #expect(fixture.capture?.findings.first?.kind == .bars, "bars outrank a seam")

        let queue = await openQueue(fixture, at: bars.target)
        #expect(fixture.service.opens == 1)
        #expect(queue.current?.target == bars.target)
        #expect(queue.loadError == nil)
    }

    /// The marker was tapped on a capture another window has since repaired: the join it named
    /// is no longer flagged. The queue must not act on that stale selection.
    @Test func aTargetRepairedAwayElsewhereStartsAtTheFirstRefreshedFinding() async throws {
        let fixture = try await makeCapture(flagged: [0, 1])
        let stale = try #require(fixture.capture?.findings.first { $0.target == .join(0) })

        let (other, _) = await fixture.secondWindow()
        let opened = try await other.openStitch(fixture.id)
        let join0 = try #require(opened.joins.first { $0.fromIndex == 0 })
        _ = try await other.applyRepair(fixture.id, revision: opened.revision, batch: StitchRepairBatch(
            joins: [StitchRepairBatch.JoinKey(upper: join0.upper, lower: join0.lower): .confirm]
        ))

        let queue = await openQueue(fixture, at: stale.target)
        #expect(queue.findings.map(\.target) == [.join(1)], "findings come from the fresh snapshot")
        #expect(queue.position == 0)
        #expect(queue.current?.target == .join(1))
        #expect(queue.current?.n == 1)
    }

    @Test func aTargetRepairedAwayWithNothingLeftSaysThereIsNothingToLineUp() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let stale = try finding(fixture, .seam)

        let (other, _) = await fixture.secondWindow()
        let opened = try await other.openStitch(fixture.id)
        let join0 = try #require(opened.joins.first { $0.fromIndex == 0 })
        _ = try await other.applyRepair(fixture.id, revision: opened.revision, batch: StitchRepairBatch(
            joins: [StitchRepairBatch.JoinKey(upper: join0.upper, lower: join0.lower): .adjust(170)]
        ))

        let queue = await openQueue(fixture, at: stale.target)
        #expect(queue.isOpen)
        #expect(queue.findings.isEmpty)
        #expect(queue.current == nil)
        #expect(queue.loadError == CaptureCondition.nothingToLineUpMessage)
    }

    @Test func aFailedOpenSaysSoInPlainEnglish() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let target = try finding(fixture, .seam).target
        let (other, _) = await fixture.secondWindow()
        await other.delete(fixture.id)

        let queue = await openQueue(fixture, at: target)
        #expect(!queue.isOpen)
        #expect(queue.loadError == CaptureCondition.message(for: StitchServiceError.notFound))
    }

    // MARK: - Seams

    /// "Looks right" without a drag is a real answer: the exact stored offset is kept, the flag
    /// clears, and nothing else about the join moves.
    @Test func confirmingAnUntouchedFlaggedJoinKeepsItsOffsetAndClearsTheFlag() async throws {
        let fixture = try await makeCapture(flagged: [1], storedDx: [1: 3])
        let before = try #require(try fixture.manifest().seams.first { $0.fromIndex == 1 })

        let queue = await openQueue(fixture, at: .join(1))
        #expect(await queue.answer(), "the last answer commits and tells the caller to close")
        #expect(fixture.service.applies == 1)

        let reopened = try await RustStitchService(appContainer: fixture.container).openStitch(id: fixture.id)
        let seam = try #require(reopened.session.seams.first { $0.fromIndex == 1 })
        #expect(seam.provisionalDy == before.provisionalDy)
        #expect(seam.provisionalDx == 3)
        #expect(seam.confidence == before.confidence)
        #expect(!seam.isLowConfidence)
        #expect(try fixture.manifest() == reopened.session)
        #expect(fixture.capture?.findings.isEmpty == true)
    }

    /// The initial offset is the stored one, unclamped: confirming a join stored outside Rust's
    /// bounds keeps exactly what was stored rather than quietly moving it to the edge.
    @Test func confirmingKeepsAStoredOffsetOutsideTheDragBounds() async throws {
        let fixture = try await makeCapture(flagged: [0], storedDy: [0: 340])
        let queue = await openQueue(fixture, at: .join(0))
        let alignment = try #require(queue.alignment)
        #expect(alignment.dy == 340)
        #expect(!alignment.dyRange.contains(340))

        #expect(await queue.answer())
        let saved = try fixture.manifest().seams[0]
        #expect(saved.provisionalDy == 340)
        #expect(!saved.isLowConfidence)
    }

    @Test func answeringTheLastFindingCommitsAndFinishes() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let queue = await openQueue(fixture, at: .join(0))
        queue.setDy(150)
        #expect(await queue.answer(), "the last answer commits and tells the caller to close")

        let after = try #require(fixture.capture)
        let seam = try #require(after.session.seams.first { $0.fromIndex == 0 })
        #expect(seam.provisionalDy == 150)
        #expect(!seam.isLowConfidence, "a join the user has looked at must stop being flagged")
        #expect(try fixture.manifest() == after.session)
    }

    @Test func draggingIsClampedToRustsBounds() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let queue = await openQueue(fixture, at: .join(0))
        let range = try #require(queue.alignment?.dyRange)
        queue.setDy(range.upperBound + 500)
        #expect(queue.alignment?.dy == range.upperBound)
        queue.setDy(range.lowerBound - 500)
        #expect(queue.alignment?.dy == range.lowerBound)
    }

    // MARK: - One batch

    /// Bars and a join in one queue save once. Rust applies the join first — against the bounds
    /// before the new crop — then each bar top before bottom.
    @Test func aMixedBatchSavesOnceJoinsFirstThenTopThenBottom() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1], flagged: [0])
        let bars = try finding(fixture, .bars)
        let queue = await openQueue(fixture, at: bars.target)
        #expect(queue.current?.kind == .bars)

        // 100 + 150 is past this 300 px frame's combined ceiling of 150: applied top first, the
        // bottom is what gets clamped.
        queue.setChrome(100, edge: .top, for: bars)
        queue.setChrome(150, edge: .bottom, for: bars)
        queue.acceptNoBars(for: bars)
        #expect(await queue.answer() == false)
        #expect(fixture.service.applies == 0, "nothing saves until the queue is done")

        await queue.load()
        #expect(queue.current?.kind == .seam)
        let range = try #require(queue.alignment?.dyRange)
        #expect(range.upperBound == 300, "the bounds before the new top bar")
        queue.setDy(300)
        #expect(await queue.answer())
        #expect(fixture.service.applies == 1, "one save for the whole queue")

        let saved = try fixture.manifest()
        #expect(saved.seams[0].provisionalDy == 300, "the join was applied before the bar narrowed it")
        #expect(!saved.seams[0].isLowConfidence)
        let kf1 = fixture.keyframes[1].id
        #expect(saved.chromeValueForEditing(.top, keyframeID: kf1) == 100)
        #expect(saved.chromeValueForEditing(.bottom, keyframeID: kf1) == 50)
        #expect(fixture.capture?.session == saved)
    }

    @Test func answeringNoBarsClearsTheFinding() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1])
        let bars = try finding(fixture, .bars)

        let queue = await openQueue(fixture, at: bars.target)
        queue.acceptNoBars(for: bars)
        #expect(await queue.commit())
        #expect(fixture.service.applies == 1)

        let after = try #require(fixture.capture)
        #expect(after.findings.filter { $0.kind == .bars }.isEmpty,
                "an answered finding must stop being a finding, or the queue re-asks it")
        let kf1 = fixture.keyframes[1].id
        #expect(after.session.hasChromeOverride(.top, keyframeID: kf1), "an explicit zero, not nothing")
        #expect(after.session.hasChromeOverride(.bottom, keyframeID: kf1))
    }

    /// A finding's `edges` can name one edge alone — the other may already carry a confident
    /// automatic measurement. "No bars here" must answer only the edge actually in doubt: a
    /// blanket zero on both would un-crop a bar the pipeline had measured correctly, which is
    /// the precise regression this feature exists to prevent.
    @Test func acceptNoBarsPreservesTheConfidentEdge() async throws {
        let fixture = try await makeCapture(chromeMeasurements: [
            1: ChromeMeasurement(insets: ChromeInsets(top: 0, bottom: 34), topConfidence: 0, bottomConfidence: 0.9)
        ])
        let bars = try finding(fixture, .bars)
        guard case .chrome(let keyframeID, let edges) = bars.target else {
            Issue.record("expected a chrome target")
            return
        }
        #expect(edges == [.top], "the bottom edge already has a confident measurement")

        let queue = await openQueue(fixture, at: bars.target)
        queue.acceptNoBars(for: bars)
        #expect(await queue.commit())

        let after = try #require(fixture.capture)
        #expect(after.session.chromeValueForEditing(.bottom, keyframeID: keyframeID) == 34,
                "the pipeline's confident bottom measurement must survive an answer about the top")
        #expect(after.session.chromeValueForEditing(.top, keyframeID: keyframeID) == 0)
    }

    @Test func aBarsAnswerReachesTheManifest() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1])
        let bars = try finding(fixture, .bars)
        guard case .chrome(let keyframeID, _) = bars.target else {
            Issue.record("expected a chrome target")
            return
        }

        let queue = await openQueue(fixture, at: bars.target)
        queue.setChrome(44, edge: .top, for: bars)
        #expect(await queue.commit())

        let saved = try fixture.manifest()
        #expect(saved.chromeValueForEditing(.top, keyframeID: keyframeID) == 44)
        #expect(saved.hasChromeOverride(.top, keyframeID: keyframeID))
        #expect(fixture.capture?.session == saved)
    }

    /// Chrome moves every position below it, so the composite must actually change height.
    ///
    /// A crop on an interior keyframe only shifts which of two overlapping frames supplies the
    /// boundary rows — the compositor's overlap math cancels a modest crop exactly, so the
    /// total height is provably invariant until the crop is large enough to push the seam
    /// search past its clamp. 150 is `chromeRange(for:)`'s own ceiling for this fixture (half of
    /// a 300 px frame), so it is guaranteed to cross that point without exceeding what the
    /// stepper itself would ever let the user dial in.
    @Test func aBarsAnswerChangesTheCompositesHeight() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1])
        let before = try #require(fixture.capture).pixelSize.height
        let bars = try finding(fixture, .bars)

        let queue = await openQueue(fixture, at: bars.target)
        #expect(queue.chromeRange(.bottom, for: bars).upperBound == 150)
        queue.setChrome(150, edge: .bottom, for: bars)
        #expect(await queue.commit())

        let after = try #require(fixture.capture).pixelSize.height
        #expect(after != before)
    }

    /// The gap that let two versions of the same bug through: the suite tested `setChrome` →
    /// `commit` and `acceptNoBars` → `commit`, but never `setChrome` → **accept**, which is the
    /// only route a user actually has. The affirmative is the sole way to advance a bars finding.
    @Test func acceptKeepsTheCropTheUserTypedAndZeroesOnlyTheRest() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1])
        let bars = try finding(fixture, .bars)
        guard case .chrome(let keyframeID, let edges) = bars.target else {
            Issue.record("expected a chrome target")
            return
        }
        #expect(edges.contains(.top) && edges.contains(.bottom), "both edges start in doubt")

        let queue = await openQueue(fixture, at: bars.target)
        queue.setChrome(44, edge: .top, for: bars)
        queue.acceptNoBars(for: bars)
        #expect(await queue.commit())

        let after = try #require(fixture.capture)
        #expect(after.session.chromeValueForEditing(.top, keyframeID: keyframeID) == 44,
                "the tap that submits an answer must not destroy it")
        #expect(after.session.chromeValueForEditing(.bottom, keyframeID: keyframeID) == 0,
                "the edge the user did not answer is still answered 'none'")
        #expect(after.findings.filter { $0.kind == .bars }.isEmpty,
                "and the finding is done being asked")
    }

    /// A queue the user walked without changing anything must close cleanly. Committing
    /// nothing is a success, not a failure — otherwise "Skip all" would raise a save error.
    @Test func committingNothingSucceeds() async throws {
        let fixture = try await makeCapture()
        let queue = await openQueue(fixture, at: nil)
        #expect(!queue.hasPendingEdits)
        #expect(await queue.commit())
        #expect(fixture.service.applies == 0)
    }

    /// A bars finding is the same frame's question even when its uncertain edges changed since
    /// the marker was tapped; it is matched by keyframe before falling back to the first finding.
    @Test func aBarsTargetWhoseEdgesChangedStillStartsOnItsFrame() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [0, 1])
        let kf1 = fixture.keyframes[1].id
        let tapped = try #require(fixture.capture?.findings.first {
            if case .chrome(kf1, _) = $0.target { return true }
            return false
        })
        #expect(tapped.target == .chrome(keyframeID: kf1, edges: [.top, .bottom]))

        // Elsewhere, kf1's bottom edge gets a value; the window's cached capture does not know.
        var changed = try fixture.manifest()
        changed.setChromeOverride(0, for: .bottom, keyframeID: kf1)
        try SessionStore(containerURL: fixture.container).writeManifest(changed)

        let queue = await openQueue(fixture, at: tapped.target)
        #expect(queue.findings.count == 2)
        #expect(queue.position == 1)
        #expect(queue.current?.target == .chrome(keyframeID: kf1, edges: [.top]))
    }

    // MARK: - Failures

    /// A failed write keeps every pending answer, says so, and a retry saves them.
    @Test func aFailedWriteKeepsTheAnswersForARetry() async throws {
        let fixture = try await makeCapture(chromeUncertainOn: [1], flagged: [0])
        let original = try fixture.manifest()
        let bars = try finding(fixture, .bars)
        let queue = await openQueue(fixture, at: bars.target)
        queue.setChrome(44, edge: .top, for: bars)
        queue.acceptNoBars(for: bars)
        _ = await queue.answer()
        await queue.load()
        queue.setDy(150)

        fixture.service.failNextApply(with: .writeFailed(detail: "disk full"))
        #expect(await queue.answer() == false, "a save that did not happen must not close the queue")
        #expect(queue.saveError == CaptureCondition.message(for: StitchServiceError.writeFailed(detail: "")))
        #expect(queue.hasPendingEdits)
        #expect(try fixture.manifest() == original)
        #expect(fixture.capture?.session == original)

        queue.clearSaveError()
        #expect(await queue.commit())
        #expect(fixture.service.applies == 2)
        #expect(queue.saveError == nil)
        #expect(!queue.hasPendingEdits)
        let saved = try fixture.manifest()
        #expect(saved.seams[0].provisionalDy == 150)
        #expect(saved.chromeValueForEditing(.top, keyframeID: fixture.keyframes[1].id) == 44)
    }

    /// A held join answer the queue's snapshot does not list must fail the whole save rather than
    /// be skipped — skipping it would report success without that answer. Reached here by a save
    /// whose returned snapshot lists no joins, leaving the on-screen alignment for a join the
    /// queue's version no longer describes.
    @Test func aHeldJoinMissingFromTheSnapshotFailsTheSaveInsteadOfDroppingIt() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let queue = await openQueue(fixture, at: .join(0))
        queue.setDy(150)
        fixture.service.stripJoinsFromNextApply()
        #expect(await queue.commit())
        #expect(fixture.service.applies == 1)

        queue.setDy(160)
        #expect(queue.hasPendingEdits)
        #expect(await queue.commit() == false, "a batch missing an answer must not report saved")
        #expect(queue.saveError == CaptureCondition.message(for: StitchServiceError.invalidRepair(detail: "")))
        #expect(queue.hasPendingEdits, "the answer stays held")
        #expect(fixture.service.applies == 1, "nothing is sent to Rust")
        #expect(try fixture.manifest().seams[0].provisionalDy == 150)
    }

    /// Two windows, one Stitch. B opened before A saved: B's save is refused with the conflict
    /// sentence, A's save stands, and B cannot submit again until it reopens.
    @Test func aStaleQueueInAnotherWindowCannotOverwriteOrResubmit() async throws {
        let fixture = try await makeCapture(flagged: [0, 1])
        let (windowB, serviceB) = await fixture.secondWindow()

        let queueB = RepairQueueModel(captureID: fixture.id, model: windowB, start: .join(0))
        await queueB.load()
        queueB.setDy(170)

        let queueA = await openQueue(fixture, at: .join(0))
        queueA.setDy(150)
        #expect(await queueA.commit())
        let savedByA = try fixture.manifest()
        #expect(savedByA.seams[0].provisionalDy == 150)

        #expect(await queueB.commit() == false)
        #expect(queueB.saveError == "This capture changed in another window. Reopen it to review the latest version.")
        #expect(queueB.isStale)
        #expect(queueB.hasPendingEdits)
        #expect(try fixture.manifest() == savedByA, "the first save must stand")
        #expect(serviceB.applies == 1)

        queueB.clearSaveError()
        #expect(await queueB.commit() == false)
        #expect(serviceB.applies == 1, "a stale queue must not submit again without reopening")
        #expect(queueB.saveError == "This capture changed in another window. Reopen it to review the latest version.")
        #expect(try fixture.manifest() == savedByA)

        await queueB.reopen()
        #expect(serviceB.opens == 2, "reopening opens the Stitch once")
        #expect(!queueB.isStale)
        #expect(!queueB.hasPendingEdits, "reopening discards the answers made on the old version")
        #expect(queueB.saveError == nil)
        #expect(queueB.findings.map(\.target) == [.join(1)], "A's answer cleared join 0")
        #expect(queueB.current?.target == .join(1))
        #expect(queueB.alignment?.dy == 180)
        queueB.setDy(175)
        #expect(await queueB.answer())
        #expect(serviceB.applies == 2)
        let final = try fixture.manifest()
        #expect(final.seams.map(\.provisionalDy) == [150, 175])
        let flags = final.seams.map(\.isLowConfidence)
        #expect(flags == [false, false])
    }

    /// A stale queue cannot save, so leaving it must not be blocked behind the conflict alert:
    /// `close()` drops the answers and lets the screen go, without a Rust call.
    @Test func aStaleQueueCanBeClosedWithoutSaving() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let (windowB, serviceB) = await fixture.secondWindow()
        let queueB = RepairQueueModel(captureID: fixture.id, model: windowB, start: .join(0))
        await queueB.load()
        queueB.setDy(170)

        let queueA = await openQueue(fixture, at: .join(0))
        queueA.setDy(150)
        #expect(await queueA.commit())
        let savedByA = try fixture.manifest()

        #expect(await queueB.commit() == false)
        #expect(queueB.isStale)
        #expect(serviceB.applies == 1)

        #expect(await queueB.close(), "a stale queue may always be left")
        #expect(serviceB.applies == 1, "closing a stale queue makes no Rust call")
        #expect(!queueB.hasPendingEdits)
        #expect(try fixture.manifest() == savedByA)
    }

    /// An I/O failure is not stale: closing still tries to save, and keeps the answers if it fails.
    @Test func closingAfterAFailedWriteStillTriesToSave() async throws {
        let fixture = try await makeCapture(flagged: [0])
        let queue = await openQueue(fixture, at: .join(0))
        queue.setDy(150)
        fixture.service.failNextApply(with: .writeFailed(detail: "disk full"))
        #expect(await queue.close() == false)
        #expect(queue.hasPendingEdits)
        #expect(await queue.close())
        #expect(fixture.service.applies == 2)
        #expect(try fixture.manifest().seams[0].provisionalDy == 150)
    }

    /// The view's `.task(id: position)` can fire a `load()` while a reopen is still opening; it
    /// must join that open rather than start a second one.
    @Test func aLoadDuringReopenJoinsTheOpenInFlight() async throws {
        let fixture = try await makeCapture(flagged: [0, 1])
        let queue = await openQueue(fixture, at: .join(1))
        #expect(fixture.service.opens == 1)

        let reopening = Task { await queue.reopen() }
        while queue.isOpen { await Task.yield() }
        await queue.load()
        await reopening.value

        #expect(fixture.service.opens == 2, "one open for the reopen, none for the load that joined it")
        #expect(queue.current?.target == .join(1))
        #expect(queue.alignment != nil)
    }
}

/// The real Rust service, counting calls, with one optional injected `applyRepair` failure.
private final class CountingStitchService: StitchServicing {
    private struct State {
        var opens = 0
        var applies = 0
        var nextApplyFailure: StitchServiceError?
        var stripJoinsFromNextApply = false
    }

    let real: RustStitchService
    private let state = Mutex(State())

    init(container: URL) {
        real = RustStitchService(appContainer: container)
    }

    var opens: Int { state.withLock { $0.opens } }
    var applies: Int { state.withLock { $0.applies } }

    func failNextApply(with error: StitchServiceError) {
        state.withLock { $0.nextApplyFailure = error }
    }

    /// The next successful save returns its snapshot with no joins listed.
    func stripJoinsFromNextApply() {
        state.withLock { $0.stripJoinsFromNextApply = true }
    }

    func openStitch(id: UUID) async throws -> OpenedStitch {
        state.withLock { $0.opens += 1 }
        return try await real.openStitch(id: id)
    }

    func applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch {
        let failure = state.withLock { state -> StitchServiceError? in
            state.applies += 1
            defer { state.nextApplyFailure = nil }
            return state.nextApplyFailure
        }
        if let failure { throw failure }
        let saved = try await real.applyRepair(id: id, revision: revision, batch: batch)
        let strip = state.withLock { state -> Bool in
            defer { state.stripJoinsFromNextApply = false }
            return state.stripJoinsFromNextApply
        }
        return strip ? OpenedStitch(session: saved.session, joins: [], revision: saved.revision) : saved
    }
}
