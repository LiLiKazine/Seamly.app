# Rust Stitch Repair Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal** · Open and repair Stitches created by the current build through Rust while preserving the guided repair experience.

**Architecture** · `stitch-core` owns saved geometry and validates repair answers. A `stitch-store` crate reads the manifest shared with the current Swift build and handles atomic publication. The app uses the existing BoltFFI package to open a Stitch and submit one pending repair batch, then renders the returned snapshot with Swift.

**Tech stack** · Rust, Cargo, BoltFFI 0.32.1, SwiftUI, Swift Testing, and the existing StitchKit fixtures.

**Spec** · [Saved Stitch and join repair in Rust](../specs/2026-12-04-rust-stitch-repair-design.md)

## Global constraints

- Target iOS 26.0. The app and the broadcast extension must build with the generated Swift package.
- Pre-release data is disposable. Use fresh data for acceptance. Keep one on-disk contract between the current build's Swift producers, Library scan, and Rust repository. Reuse the current format where convenient. Update current producers and consumers together if the format or layout changes.
- Preserve saved gaps, trims, bars, overrides, and frozen geometry. Opening must leave the manifest and pixels untouched.
- Keep rendering, export, acquisition, and initial publication in Swift. The existing Swift Library scan can still list Stitches. Review and repair open the current Rust snapshot.
- Keep each repair batch atomic. Check the opened revision at save time and report a typed conflict if it changed. Preserve existing guided repair behavior, including bar-only repair and a queue containing both join and bar answers.
- Use the structured-commit skill for implementation commits.

## Review focus

- A user confirms a join without adjusting it. Preserve its exact position. Task 1.
- A mixed batch adjusts a join and changes a bar that affects its bounds. Preserve join-first, top-before-bottom ordering. Task 1.
- An old window saves after another window, or a delete races the save. Preserve the first save and prevent a deleted Stitch from reappearing. Tasks 2 and 4.
- A process stops during a save or a request is canceled around publication. Reopen a complete old or new manifest as appropriate. Tasks 2 and 3.
- Home's direct repair action passes a finding selected before refresh. Resolve it by target identity after opening. Task 4.

## Task 1 · Model the saved Stitch and apply repairs in memory

**Files** · Add `Seamly/Rust/crates/stitch-core/src/saved_stitch.rs`, `src/repair.rs`, and `tests/saved_stitch_repair.rs`. Export the modules from `src/lib.rs`. Use `StitchSession.swift`, `JoinAlignment.swift`, `RepairableJoins.swift`, and `RepairQueueModel.swift` as the behavior references.

**Interfaces** · `SavedStitch::repairable_joins(&self) -> Vec<RepairableJoin>` and `SavedStitch::apply_repair(&self, batch: &RepairBatch) -> Result<SavedStitch, RepairError>`. `RepairableJoin` describes the two frame UUIDs, current offset and inclusive bounds, and enough content-row geometry for the existing repair preview. `RepairBatch` carries join answers keyed by adjacent saved frame UUIDs and bar answers keyed by frame UUID. `JoinAnswer` distinguishes confirmation from adjustment by a signed source-pixel offset. `BarAnswer` carries the top and bottom values.

- [ ] Add `confirms_unchanged_offset`, `adjusts_to_both_bounds`, `rejects_gap_or_invalid_pair_without_applying_batch`, and `applies_joins_before_top_and_bottom_overrides`. Assert exact saved offsets, cleared flags, preserved `dx` and measured confidence, effective crop limits, and explicit zero. Include a bar-only answer and preservation of unrelated fields.
- [ ] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-core --test saved_stitch_repair` and observe failure against the missing API.
- [ ] Implement the model and methods. Derive bounds from the same effective crop as Swift. Confirm the existing offset exactly. Clamp requested offsets. Validate targets for the whole batch before returning the edited Stitch and apply each bar pair top then bottom.
- [ ] Rerun the tests. Commit the model and its tests.

## Task 2 · Read and atomically update the app-owned manifest

**Files** · Add `Seamly/Rust/crates/stitch-store/Cargo.toml`, `src/lib.rs`, `src/manifest.rs`, and `tests/repository.rs`. Update `Seamly/Rust/Cargo.lock`.

**Interfaces** · `StitchRepository::new(app_container: PathBuf) -> Self`, `open_stitch(&self, id: StitchId) -> Result<StitchSnapshot, StoreError>`, and `apply_repair(&self, id: StitchId, expected: &StitchRevision, batch: &RepairBatch, is_cancelled: impl Fn() -> bool) -> Result<StitchSnapshot, StoreError>`. `StitchSnapshot` carries the `SavedStitch`, its repairable joins, and its opaque revision. Map `StitchId` to the UUID form used by Swift's folder lookup.

- [ ] Add a round-trip test using a freshly created manifest from the current Swift publisher. Assert Rust opens it without changing bytes and a repair preserves its other fields and image references.
- [ ] Add `stale_revision_keeps_the_first_save`, `failed_replace_keeps_previous_manifest`, and `missing_stitch_is_not_recreated`. Use deterministic synchronization for overlapping saves and inject failure just before the atomic replacement. Assert cancellation before publication leaves the manifest unchanged.
- [ ] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-store` and observe failure against the missing API.
- [ ] Implement the shared manifest codec and repository for the current build. Derive the revision from a stable digest of the exact manifest bytes. Hold the same-Stitch lock from reread through revision comparison, validation, and replacement. Write a same-directory temporary manifest, check cancellation before replacement, and clean up temporary files on recovery paths. Return success from the repository once replacement succeeds. Never create a missing session directory on repair.
- [ ] Rerun repository tests. Commit the storage crate and tests.

## Task 3 · Expose typed async operations through BoltFFI

**Files** · Add `Seamly/Rust/crates/stitch-bridge/src/stitch_service.rs` and `Seamly/Seamly/Core/RustStitchService.swift`. Update the bridge `Cargo.toml`, `src/lib.rs`, and workspace `Cargo.lock`. Add `Seamly/SeamlyTests/RustStitchServiceTests.swift`.

**Interfaces** · Swift `StitchServicing` exposes `openStitch(id: UUID) async throws -> OpenedStitch` and `applyRepair(id: UUID, revision: StitchRevision, batch: StitchRepairBatch) async throws -> OpenedStitch`. `OpenedStitch` holds the existing Swift rendering projection, Rust's join bounds, and the opaque revision. The bridge receives the app container from the native adapter. The domain and store types stay independent of BoltFFI.

- [ ] Write simulator tests that await a successful open and repair, receive typed stale and missing errors, and exercise cancellation before and after the manifest replacement. After a completed write, reopen and assert the new snapshot is on disk even when the caller leaves.
- [ ] Run the new simulator suite against the missing API and observe failure.
- [ ] Map repository results and errors into typed binding records and enums. Run blocking storage work on Rust workers. Use the existing independent generated await and explicit Rust cancellation token. Preserve the distinction between cancellation before replacement and a completed save whose presentation the caller no longer needs.
- [ ] Run `scripts/build-rust-apple.sh` and the `SeamlyTests/RustStitchServiceTests` simulator suite. Commit the bridge and Swift adapter.

## Task 4 · Use Rust snapshots in Review and guided repair

**Files** · Update `Seamly/Seamly/{AppShell.swift,Core/CaptureModel.swift,Core/MediaImporter.swift,Core/PhotoImportWorkflow.swift,DesignSystem/CaptureCondition.swift,Features/Result/ReviewScreen.swift,Features/Repair/RepairQueueModel.swift,Features/Repair/JoinAlignment.swift}` and `Seamly/SeamlyTests/{RepairQueueModelTests,CaptureModelRegressionTests,FrozenGeometryTests}.swift`. Add a shared app-store coordinator in `Seamly/Seamly/Core` if needed to coordinate Rust and Swift operations.

**Interfaces** · Use `StitchServicing` from Task 3. Store the revision from the snapshot used to populate the queue. Repair entry from Home and Review carries a finding target identity. Use saved frame UUIDs when building a `StitchRepairBatch`.

- [ ] Add tests for fresh Review and direct Home entry, out-of-date finding selection, confirmation, mixed and bar-only saves, I/O failure with retry, and a stale queue in another `CaptureModel` sharing the same store. Assert the older queue cannot overwrite or submit again without reopening. Exercise delete racing repair and a Swift import still in initial publication. Check that the current Swift Library and renderer can use a Rust-saved Stitch and that saved state survives preview failure.
- [ ] Run the `SeamlyTests/RepairQueueModelTests` and `SeamlyTests/CaptureModelRegressionTests` simulator suites and observe failures in the old workflow.
- [ ] Load fresh state through Rust before displaying an actionable Review or repair queue. Render and export from the current saved snapshot. Render pending gestures locally using Rust-provided bounds. Submit one batch at Done and only clear pending answers after a successful save. Show “This Stitch changed in another window. Reopen it to review the latest version.” for a conflict. Stop stale route results from replacing newer UI or previews.
- [ ] Coordinate Rust repairs with Swift deletion and initial publication for the same app store across windows. Ensure the Rust request has ended before releasing a gate protecting a concurrent delete. Keep new entries unavailable to repair until Swift completes finalization. Remove the active Swift whole-manifest edit path once the queue uses Rust.
- [ ] Rerun the two suites and `SeamlyTests/FrozenGeometryTests`. Commit the app cutover.

## Task 5 · Verify the complete cutover

- [ ] Run `cargo fmt --manifest-path Seamly/Rust/Cargo.toml --all --check`, `cargo clippy --manifest-path Seamly/Rust/Cargo.toml --workspace --all-targets -- -D warnings`, and `cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace --release -- --include-ignored` with the existing full-resolution fixtures installed.
- [ ] Run `swift test --package-path Seamly/StitchKit -c release`. Build the generated package and run the `Seamly` scheme on an iOS 26 simulator. Run the same scheme for `generic/platform=iOS` with `CODE_SIGNING_ALLOWED=NO` and verify the embedded broadcast extension builds.
- [ ] On a fresh simulator install, create a Stitch, open it through Review, repair a join, relaunch, and compare preview and export placement to the saved manifest. Check the direct Home route and the conflict message with two editors. Verify Photos retry, video import, and broadcast app-side pickup through their normal paths or existing regression tests. Record the results and any known fixture issues in the migration log.
