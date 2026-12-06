import Foundation
import StitchKit
import Testing
@testable import Seamly

/// The Rust saved-Stitch service, driven through the generated BoltFFI bindings against
/// manifests the current Swift publisher (`SessionStore.writeManifest`) writes.
@MainActor
struct RustStitchServiceTests {
    @Test func openMapsEverySavedFieldAndJoinBoundsFromTheSwiftPublisher() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try await fixture.service.openStitch(id: fixture.id)
        let expected = try fixture.store.readManifest(for: fixture.id)
        #expect(opened.session == expected)
        // Joins come from Rust; JoinAlignment is the Swift copy of the same bounds rule.
        #expect(opened.joins.map(\.fromIndex) == [0, 1])
        for join in opened.joins {
            let alignment = try #require(JoinAlignment(session: expected, joinIndex: join.fromIndex))
            let seam = try #require(expected.seams.first { $0.fromIndex == join.fromIndex })
            #expect(join.upper == expected.keyframes[join.fromIndex].id)
            #expect(join.lower == expected.keyframes[join.fromIndex + 1].id)
            #expect(join.dy == seam.provisionalDy)
            #expect(join.dx == seam.provisionalDx)
            #expect(join.confidence == seam.confidence)
            #expect(join.isLowConfidence == seam.isLowConfidence)
            #expect(join.dyRange == alignment.dyRange)
            #expect(join.upperContentBottom == alignment.upperContentBottom)
            #expect(join.lowerContentTop == alignment.lowerContentTop)
            #expect(join.lowerContentBottom == alignment.lowerContentBottom)
            #expect(join.lowerPixelHeight == alignment.lowerPixelHeight)
        }
        let reopened = try await fixture.service.openStitch(id: fixture.id)
        #expect(reopened.revision == opened.revision)
        #expect(try fixture.manifestBytes() == fixture.originalBytes)
    }

    @Test func repairIsSavedByRustAndDecodedBySwift() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try await fixture.service.openStitch(id: fixture.id)
        let first = try #require(opened.joins.first { $0.fromIndex == 0 })
        let adjusted = first.dyRange.upperBound - 7
        let batch = fixture.batch(adjustFirstJoinTo: adjusted)

        let repaired = try await fixture.service.applyRepair(id: fixture.id, revision: opened.revision, batch: batch)

        // Swift decodes exactly what Rust wrote, and it is the session Rust returned.
        #expect(try fixture.store.readManifest(for: fixture.id) == repaired.session)
        #expect(repaired.revision != opened.revision)
        let session = repaired.session
        #expect(session.seams.map(\.provisionalDy) == [adjusted, 1210, 905])
        #expect(session.seams.map(\.isLowConfidence) == [false, false, true])
        #expect(session.seams.map(\.provisionalDx) == opened.session.seams.map(\.provisionalDx))
        let bar = session.resolvedChrome(forKeyframeID: fixture.keyframes[3].id)
        #expect(bar.insets == ChromeInsets(top: 40, bottom: 50))
        #expect(bar.topSource == .userOverride)
        #expect(session.keyframes == opened.session.keyframes)
        #expect(session.segmentBreaks == opened.session.segmentBreaks)
        #expect(session.createdAt == opened.session.createdAt)
        #expect(session.colorSpaceName == opened.session.colorSpaceName)
        #expect(session.topTrim == 12)
        #expect(session.bottomTrim == 30)
        #expect(session.orderAssumed)
        for id in fixture.keyframes.prefix(3).map(\.id) {
            #expect(session.resolvedChrome(forKeyframeID: id) == opened.session.resolvedChrome(forKeyframeID: id))
        }
        #expect(repaired.joins.first { $0.fromIndex == 0 }?.dy == adjusted)
        let flagged = repaired.joins.filter(\.isLowConfidence)
        #expect(flagged.isEmpty)

        let reopened = try await fixture.service.openStitch(id: fixture.id)
        #expect(reopened == repaired)
    }

    @Test func staleRevisionKeepsTheFirstSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try await fixture.service.openStitch(id: fixture.id)
        let saved = try await fixture.service.applyRepair(id: fixture.id, revision: opened.revision,
                                                          batch: fixture.batch(adjustFirstJoinTo: 1300))
        let savedBytes = try fixture.manifestBytes()
        await #expect(throws: StitchServiceError.staleRevision) {
            try await fixture.service.applyRepair(id: fixture.id, revision: opened.revision,
                                                  batch: fixture.batch(adjustFirstJoinTo: 1350))
        }
        #expect(try fixture.manifestBytes() == savedBytes)
        #expect(try await fixture.service.openStitch(id: fixture.id) == saved)
    }

    @Test func missingStitchIsNotFoundAndNotRecreated() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try await fixture.service.openStitch(id: fixture.id)
        let missing = UUID()
        await #expect(throws: StitchServiceError.notFound) {
            try await fixture.service.openStitch(id: missing)
        }
        await #expect(throws: StitchServiceError.notFound) {
            try await fixture.service.applyRepair(id: missing, revision: opened.revision,
                                                  batch: fixture.batch(adjustFirstJoinTo: 1300))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.store.folder(for: missing).path))
    }

    @Test func cancellationBeforeTheCallLeavesTheManifestUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try await fixture.service.openStitch(id: fixture.id)
        let service = fixture.service, id = fixture.id, batch = fixture.batch(adjustFirstJoinTo: 1300)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.applyRepair(id: id, revision: opened.revision, batch: batch)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try fixture.manifestBytes() == fixture.originalBytes)
        #expect(try await fixture.service.openStitch(id: fixture.id) == opened)
    }

    @Test func callerLeavingMidRequestNeverLosesOrInventsASave() async throws {
        // The Swift task is cancelled immediately after starting. Rust either stops before
        // replacing (CancellationError, bytes unchanged) or completes the save and returns it.
        // The deterministic halves live in the bridge's unit tests; this proves both outcomes
        // reach Swift honestly through the generated await.
        for _ in 0..<8 {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let opened = try await fixture.service.openStitch(id: fixture.id)
            let service = fixture.service, id = fixture.id, batch = fixture.batch(adjustFirstJoinTo: 1300)
            let task = Task { try await service.applyRepair(id: id, revision: opened.revision, batch: batch) }
            task.cancel()
            let outcome = await task.result
            let reopened = try await fixture.service.openStitch(id: fixture.id)
            #expect(reopened.session == (try fixture.store.readManifest(for: fixture.id)))
            switch outcome {
            case .success(let saved):
                #expect(saved == reopened)
                #expect(saved.session.seams[0].provisionalDy == 1300)
            case .failure(let error):
                #expect(error is CancellationError)
                #expect(try fixture.manifestBytes() == fixture.originalBytes)
                #expect(reopened == opened)
            }
        }
    }
}

/// A Stitch written by the current Swift publisher into a throwaway app container.
private struct Fixture {
    let container: URL
    let store: SessionStore
    let service: RustStitchService
    let keyframes: [Keyframe]
    let id: UUID
    let originalBytes: Data

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        store = SessionStore(containerURL: container)
        service = RustStitchService(appContainer: container)
        keyframes = (0..<4).map { Keyframe(filename: "kf-\($0).bgra", pixelWidth: 1179, pixelHeight: 2556, index: $0) }
        let session = StitchSession(
            createdAt: Date(), status: .complete, deviceScale: 3, orientation: .portrait,
            colorSpaceName: "kCGColorSpaceSRGB", keyframes: keyframes,
            seams: [
                Seam(fromIndex: 0, provisionalDy: 1400, confidence: 0.97),
                Seam(fromIndex: 1, provisionalDy: 1210, provisionalDx: 4, confidence: 0.92, isLowConfidence: true),
                Seam(fromIndex: 2, provisionalDy: 905, confidence: 0.31, isLowConfidence: true),
            ],
            segmentBreaks: [SegmentBreak(afterKeyframeIndex: 2, reason: .lostLock)],
            keyframeChrome: [
                KeyframeChrome(keyframeID: keyframes[0].id,
                               automatic: ChromeMeasurement(insets: ChromeInsets(top: 141, bottom: 102),
                                                            topConfidence: 0.95, bottomConfidence: 0.8)),
                KeyframeChrome(keyframeID: keyframes[1].id, userOverride: ChromeOverride(top: 0, bottom: 120)),
                KeyframeChrome(keyframeID: keyframes[2].id,
                               automatic: ChromeMeasurement(insets: ChromeInsets(top: 141, bottom: 102),
                                                            topConfidence: 1, bottomConfidence: 0),
                               userOverride: ChromeOverride(bottom: 90)),
            ],
            topTrim: 12, bottomTrim: 30, orderAssumed: true
        )
        id = session.id
        try store.writeManifest(session)
        originalBytes = try Data(contentsOf: store.manifestURL(in: store.folder(for: session.id)))
    }

    /// Adjust join 0, confirm the flagged join 1, and answer the bars of frame 3 (no record yet).
    func batch(adjustFirstJoinTo dy: Int) -> StitchRepairBatch {
        StitchRepairBatch(
            joins: [
                StitchRepairBatch.JoinKey(upper: keyframes[0].id, lower: keyframes[1].id): .adjust(dy),
                StitchRepairBatch.JoinKey(upper: keyframes[1].id, lower: keyframes[2].id): .confirm,
            ],
            bars: [keyframes[3].id: StitchRepairBatch.BarAnswer(top: 40, bottom: 50)]
        )
    }

    func manifestBytes() throws -> Data {
        try Data(contentsOf: store.manifestURL(in: store.folder(for: id)))
    }

    func remove() {
        // Best-effort temp cleanup; a leftover directory cannot affect another test.
        try? FileManager.default.removeItem(at: container)
    }
}
