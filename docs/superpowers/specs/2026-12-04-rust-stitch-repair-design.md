# Saved Stitch and join repair in Rust

**Status** · Draft for review

## Intent

Move ownership of the saved Stitch into Rust through one complete workflow. A user opens an existing Stitch, adjusts or confirms a join, saves, and sees the same geometry after relaunch. Keep the existing guided repair experience and stored files usable throughout the cutover.

## Approaches

| Approach | Trade-off |
|---|---|
| Storage first | Rust reads and writes the current format. Swift continues to decide how a repair changes a Stitch. This makes storage parity easier to isolate and leaves the repair rules split across the boundary for another slice. |
| Storage and guided join repair together | Rust opens the Stitch, validates and saves repair answers, and returns the updated snapshot. This needs compatibility and repair checks in the same slice and exercises the complete use case. **Chosen.** |

## Responsibilities

- The Rust Stitch model owns its identity, frozen seams, gaps, measured bars, overrides, and trim. Its storage adapter maps this model to the existing app-owned `sessions/<UUID>/manifest.json` and keyframe references. The model uses platform-neutral types.
- The application layer coordinates opening a saved Stitch and applying a submitted repair. SwiftUI owns the repair queue, gesture conversion from screen points to source pixels, pending answers, and navigation. Swift still loads image pixels for the editor and renders previews and exports using the returned geometry.
- Photos, video, and broadcast keep their current capture and initial publication paths in this slice. Swift still stages Photos source sets and initially publishes new Stitches. The Rust read and repair APIs take app-owned Stitches after that handoff, including previously imported broadcast Stitches with an incomplete status. Recording checkpoints in the App Group remain with the existing broadcast workflow.

## Open and repair

`openStitch` is a typed async use case. Given a Stitch ID in the app's session store, it returns a snapshot with the saved geometry, frame references, repairable joins and their current bounds, and an opaque revision for that saved version. Swift opens Review and starts repair from current Rust state, including the direct repair action from Home. Match a requested finding by its target identity after loading. If that finding disappeared, refresh the available findings before asking the user to act. Listing can continue through Swift's current Library scan.

`applyRepair` is a typed async use case. It takes the Stitch ID, the snapshot revision, and the pending answers for the queue. A join answer identifies the adjacent source frames by their saved IDs and either confirms the existing offset or requests a vertical offset in source pixels. Rust checks that the identified frames still have a repairable seam and that the join crosses no gap. Rust uses the compositor's existing crop and offset rules to derive the legal bounds. Confirmation preserves the exact stored offset and clears the review flag, even if an older offset falls outside the current editing range. Rust clamps an adjustment to that range and clears the flag. Both preserve horizontal offset and measured confidence. Swift uses the returned bounds for responsive local dragging. Rust enforces the rules again on save.

Guided repair can collect join and bar answers in one queue. Preserve its one-save behavior by carrying the existing per-keyframe top and bottom pair through the same command, including bar-only saves. In a mixed batch, apply joins first. For each bar pair, apply the top and then the bottom using the current crop limit and the other edge's effective value at that step. Preserve explicit zero overrides and manual answers. A gap stays visible and has no alignment action. Trim editing and additional repair actions are outside this slice.

Rust reads the current manifest, checks the revision, validates the whole batch, and atomically publishes one manifest. A stale revision or invalid target fails the entire batch. An I/O failure keeps the previous manifest available and Swift keeps the pending answers for retry. After a stale revision, Swift surfaces the conflict and requires a fresh snapshot and review before another save. A completed write returns the newly saved snapshot. Swift refreshes the preview from that snapshot and keeps the Stitch saved if preview rendering fails. If cancellation arrives after publication, the save still stands and the next open sees it.

## Compatibility and concurrent access

- Keep `stitch-session.keyframe-chrome.v1`, the existing session folders, UUID and date encoding, accepted optional values, color tags, keyframe file references, and supported raw and encoded keyframes. Preserve valid stored gaps, trim, bars, and unrelated seams. Opening a Stitch performs no write and runs no refinement. The existing Swift decoder must be able to open a Rust-saved manifest.
- Reading, comparing revisions, and publishing repairs must use one authoritative app-store path per Stitch. Serialize repair saves for the same ID across app windows. An app-side delete and a repair must have a consistent winner, and repair must never recreate a deleted Stitch. Initial Swift publication and any handoff finalization must finish before a new Stitch can accept Rust repairs. The implementation can choose the coordination mechanism across the Swift and Rust paths.
- Rust owns async scheduling and returns typed failures for missing Stitches, unreadable data, stale revisions, invalid repair targets, and failed writes. Use the existing BoltFFI lifetime and cancellation pattern. Keep storage dependencies, encoding internals, and binding types outside the Stitch model.

## Acceptance

- Open production-format fixtures through Rust and Swift. Include an existing repaired seam, a gap, trim, bar overrides, tagged raw frames, and an encoded keyframe. Check that a Rust save changes only the intended fields and that the existing Swift renderer uses the saved result.
- Open repair from Review and directly from Home. Confirm an unchanged flagged join, adjust a different join, and reopen after relaunch. Verify the same Stitch ID, persisted offsets, and cleared flags. Check a mixed join-and-bar batch, a bar-only batch, and the bounds at both extremes.
- Exercise a stale editor in a second window, deletion during save, and injected write failure. Check that the saved state stays consistent and that the UI retains retryable unsaved answers when appropriate.
- Confirm that opening a legacy Stitch with gaps works, rendering uses its frozen geometry, and the existing Photos retry, video import, and broadcast app-side pickup still work through their normal paths.

The broader migration and glossary remain the references for [workflow ownership](2026-12-03-rust-domain-core-design.md) and [domain language](../../domain-glossary.md).
