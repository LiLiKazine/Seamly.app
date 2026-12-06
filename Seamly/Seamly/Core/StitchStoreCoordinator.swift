import Foundation
import StitchKit
import Synchronization

/// Orders every operation that reads for repair, replaces, publishes or deletes one saved Stitch
/// in the app's own store, across every window of this process.
///
/// Rust serializes its own saves, but it cannot see Swift: a delete from one window, or a capture
/// Swift is still publishing, would otherwise interleave with a Rust repair from another. Every
/// `AppShell` scene owns its own `CaptureModel`, so window-level state cannot do this; one
/// coordinator per app store can. The extension never writes here — it hands sessions over through
/// the App Group — so this process is the only writer the gate has to order.
///
/// What runs inside the gate for a Stitch ID:
/// - Rust open-for-repair and Rust `applyRepair`, until the Rust request has ended.
/// - `CaptureModel.delete` and `CaptureModel.update(_:)`.
/// - Every initial Swift publication, from before its first write through its final frozen
///   manifest: `MediaImporter.write`, the App Group import, `PhotoImportWorkflow`'s publish, and
///   the DEBUG seed. These pass `publishing: true`, so `isPublishing(_:)` reports the Stitch as
///   not yet repairable from the moment they ask for the gate until they release it.
///
/// The gate is FIFO: waiters are resumed in arrival order, and ownership passes straight to the
/// next waiter rather than being re-contended. Waiting for it is deliberately **not** cancellable
/// — a cancelled caller still takes its turn and is expected to check cancellation in its body —
/// so a cancellation can never release a gate early or let a later operation overtake.
actor StitchStoreCoordinator {
    /// One coordinator per app store, keyed by its `sessions/` directory. Every caller in this app
    /// derives that path from `CaptureModel.appContainerURL()` (or a test's one temp URL), so one
    /// spelling per store is enough; symlinks are deliberately not resolved, because a path that
    /// does not exist yet would resolve differently once it does.
    nonisolated static func shared(for store: SessionStore) -> StitchStoreCoordinator {
        let key = store.sessionsDirectory.standardizedFileURL.path
        return registry.withLock { coordinators in
            if let existing = coordinators[key] { return existing }
            let created = StitchStoreCoordinator()
            coordinators[key] = created
            return created
        }
    }

    nonisolated static func shared(forAppContainer container: URL) -> StitchStoreCoordinator {
        shared(for: SessionStore(containerURL: container))
    }

    nonisolated private static let registry = Mutex<[String: StitchStoreCoordinator]>([:])

    private var held: Set<UUID> = []
    private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Read synchronously by the UI, so it lives outside actor isolation. A count, because two
    /// publications for one ID (a retried photo import) may overlap in their wait for the gate.
    nonisolated private let publishing = Mutex<[UUID: Int]>([:])

    private init() {}

    /// Runs `body` with exclusive access to the Stitch `id`, in the caller's own isolation.
    ///
    /// The gate is released only after `body` returns or throws, so an awaited Rust call inside it
    /// keeps the gate for as long as that call runs — including after the caller is cancelled.
    nonisolated(nonsending) func withExclusiveAccess<T, Failure: Error>(
        to id: UUID,
        publishing isPublication: Bool = false,
        _ body: () async throws(Failure) -> T
    ) async throws(Failure) -> T {
        // Marked before queuing, so a window that sees the first manifest of a publication can
        // never also see it as repairable.
        if isPublication { publishing.withLock { $0[id, default: 0] += 1 } }
        await acquire(id)
        do {
            let value = try await body()
            await release(id, publication: isPublication)
            return value
        } catch {
            await release(id, publication: isPublication)
            throw error
        }
    }

    /// True from the moment a Swift publication of `id` asks for the gate until it has written its
    /// final manifest. A point-in-time answer for the UI; correctness never rests on it, because a
    /// Rust open queues behind the publication on the gate anyway.
    nonisolated func isPublishing(_ id: UUID) -> Bool {
        publishing.withLock { $0[id] != nil }
    }

    /// How many callers are queued behind the current holder of `id`. For tests that need to know
    /// an operation has reached the gate before releasing whatever holds it.
    func waitingCount(for id: UUID) -> Int {
        waiters[id]?.count ?? 0
    }

    private func acquire(_ id: UUID) async {
        guard held.contains(id) else {
            held.insert(id)
            return
        }
        // Ownership is handed over by `release`; `held` still contains `id` when this resumes.
        await withCheckedContinuation { waiters[id, default: []].append($0) }
    }

    private func release(_ id: UUID, publication: Bool) {
        if publication {
            publishing.withLock { counts in
                let remaining = (counts[id] ?? 1) - 1
                counts[id] = remaining > 0 ? remaining : nil
            }
        }
        guard var queue = waiters[id], !queue.isEmpty else {
            held.remove(id)
            return
        }
        let next = queue.removeFirst()
        waiters[id] = queue.isEmpty ? nil : queue
        next.resume()
    }
}
