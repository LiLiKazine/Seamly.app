# 2026-12-04-01: Rust migration and Photos milestone

**Status:** Implemented for the Photos and Stitch repair milestones

## Context

Seamly is moving application and image-processing logic into a portable Rust core. Swift will continue to own the iOS interface and Apple framework adapters. The first milestone needs an end-to-end migration that can be checked against the existing Swift stitcher.

## Options

| Decision | Chosen | Other approaches considered |
|---|---|---|
| Migration sequence | Port Photos planning directly into the Rust domain model and integrate it with the existing Swift app. | Reorganizing Swift first would move much of the same logic twice. An engine-wide cutover would tie the first release to changes in rendering, persistence, and live recording. |
| Bridge contract | Expose one typed, async method per native-facing use case. Rust schedules the work. | One Protobuf dispatcher would add a shared wire schema. Swift-owned scheduling would be simple for the first method and would leave scheduling policy with each future native client. |
| Binding generator | Use BoltFFI for Swift bindings and Apple packaging. Forward cancellation with a request token. | UniFFI supports typed async APIs and has a longer production track record. BoltFFI packages the Apple artifacts directly. |

## Decision

Ship Rust Photos planning alongside a Library flow that preserves source images for retry. A successful plan connects every selected image in one overlap chain. A low-confidence join can still be saved for review.

## Rationale

Photos import lets the team verify geometry against existing Swift behavior while the current renderer and storage format remain usable. Saving the inputs first gives disconnected selections and failed saves a recovery path. The typed bridge expresses each use case directly and gives future native clients a shared Rust execution policy.

## What changed

- Added the [domain glossary](../domain-glossary.md).
- Recorded the lifecycle and native boundary in the [migration design](../superpowers/specs/2026-12-03-rust-domain-core-design.md).
- Added the [Photos milestone plan](../superpowers/plans/2026-12-04-rust-photos-milestone.md) for the parallel Rust and Swift work.
- Added the portable `stitch-core` and the Apple-facing `stitch-bridge` crates. The Xcode app and broadcast extension link the generated Swift package.
- The Photos picker stages images in selection order. The Library offers retry for a saved source set and shows the resulting Stitch once its manifest is published. Swift uses the existing session format to render and repair the result.
- Drafted the [saved Stitch and join repair design](../superpowers/specs/2026-12-04-rust-stitch-repair-design.md) for the next cutover.
- Recorded the approved save-time version check and added the [Stitch repair implementation plan](../superpowers/plans/2026-12-06-rust-stitch-repair.md).
- Added the `stitch-core` saved-Stitch model and repair rules. A confirmed join keeps its stored offset exactly. An adjusted join is clamped to bounds taken from the chrome in force before the batch's bar answers. Bar answers apply top before bottom.
- Added the `stitch-store` crate. It reads and writes the same manifest fields as Swift's `StitchSession`. The revision is the SHA-256 of the exact manifest bytes. A save rereads the manifest under a process-wide per-Stitch lock, rejects a stale revision, and replaces the file atomically.
- `stitch-bridge` opens and repairs saved Stitches on its own Rust worker through BoltFFI. Swift's `RustStitchService` maps the result into the existing `StitchSession` projection, so the Swift renderer is unchanged.
- Added `StitchStoreCoordinator`, a process-wide per-Stitch gate for the app container. `CaptureModel.openStitch` and `applyRepair` run inside it. So do delete and every Swift initial publication: video and Photos import, the App Group broadcast import with its freeze, and `DebugSeed`.
- Review and the repair queue open the Stitch through Rust before they offer anything to act on. The queue resolves its start by `Finding.Target` and saves all answers as one batch at Done. A stale save shows "This Stitch changed in another window. Reopen it to review the latest version." and offers Reopen or Discard and close. `CaptureModel.update(_:)`, the Swift whole-manifest write, is gone.

## What was discovered

- The current planner can return disconnected layouts. The new rule rejects those layouts for new Photos stitches and preserves readability of existing stitches with gaps.
- The planned ReplayKit adapter borrows frame pixels within the callback. The Photos planner keeps its staged input files available while Rust runs the request.
- The Rust pixel layer matches the Swift harness on the full-resolution `IMG_1863` to `IMG_1864` pair. Both implementations produce a 640-by-64 profile, a coarse offset of +418 rows, and the same masked overlap accounting.
- Five full-resolution fixture sets covering 24 images and 19 seams matched Swift's frame order, bar extents, and frozen seam offsets. Seam confidence values differed by less than 0.000001.
- On an iOS 26.5 simulator, three paired release measurements with five 1320-by-2868 screenshots produced identical plans through BoltFFI. Median peak RSS was 106.30 MiB for staged image files and 248.53 MiB for owned bytes. The Photos bridge uses staged files. These figures compare the two routes for that fixture.
- Review found that the Swift code generated by BoltFFI 0.32.1 can free a canceled Rust future before a pending poll runs. Seamly keeps the generated await independent of Swift task cancellation and passes cancellation to Rust through a request token. This keeps the generated handle and input files alive until the binding completes.
- A disconnected Photos selection remained retryable in the Library after relaunch on iOS 26.5. A connected selection of three full-resolution screenshots produced a visible Stitch. Workflow tests also cover interruption after save, a retry after save failure, and concurrent saves from two windows.
- A Library retry sends its result to the source screen that initiated it. Leaving that screen cancels presentation. The Stitch stays saved if its manifest was already published.
- Converting a toolbar estimate from sampled rows to pixels can add padding that makes it exceed the permitted frame area. The planner omits that estimate when its fallback also exceeds the limit, so the connected Stitch can be saved.
- Seamly is pre-release, so the repair milestone can start with fresh app data. Swift and Rust still share a storage contract within the same build while Swift publishes new Stitches and Rust opens and repairs them.
- Each `WindowGroup` scene owns its own `CaptureModel`, so a per-model lock could not keep two windows apart. Same-Stitch coordination has to be process-wide, both in Rust (a lock registry keyed by container and Stitch ID) and in Swift (`StitchStoreCoordinator`).
- Swift publication writes the manifest twice: once on import and again when it freezes the seams. A Rust open between the two writes would see unfrozen geometry. Publication therefore holds the gate across both writes.
- A cancellation can arrive after the save is published. The bridge returns success in that case, and `applyRepair` returns the saved snapshot even when the Swift caller has already left. Reporting it as cancelled would hide a save that stands.
- Rust adds a chrome record only for the frame a bar answer targets. Swift's old path added an empty record for every frame. Both resolve to the same chrome, so only the record count differs. A golden manifest from Swift's encoder, together with a Swift test that decodes a Rust-written manifest, ties the two codecs to one build.
- Verification on 2026-12-06 at `3b56f44`: `cargo fmt --check` and `clippy -D warnings` were clean. `cargo test --release -- --include-ignored` passed 44 tests with the full-resolution fixtures installed. `swift test -c release` passed 158 StitchKit tests and 32 harness tests. The `Seamly` scheme passed 164 tests on an iPhone 17 simulator running iOS 26.5. The unsigned `generic/platform=iOS` build embedded and linked `SeamlyBroadcast.appex`.
- The known issue remains: `RealDeviceStitchTests.cleanDownwardScrollStitchesIntoOneSegment` still records one `withKnownIssue`, because the `RealDevice/baidu-*` capture has fast-flick gaps. It needs a clean real capture to pass.
- Manual acceptance used fresh iPhone 17 and iPad Pro 11-inch (M5) simulators on iOS 26.5, with the seeded misaligned capture. Through Review, adjusting the join from 420 to 360 px saved `provisionalDy` 360 with `isLowConfidence` false. After relaunch the app showed 300 × 1060 px, and only `seams` had changed in the manifest. Through Home's margin marker, confirming the unchanged join kept 420 and cleared the flag. Both exported PNGs matched the composite predicted from the manifest pixel for pixel. In two iPad windows, the second save showed the conflict sentence and left the first window's save on disk. Reopen showed the current Stitch with nothing to fix.
- Photos retry, video import and broadcast pickup were checked with their regression suites, not by hand: `PhotoImportWorkflowTests` (11), `MediaImportTests` (11), `BroadcastImportTests` (2) and `CaptureModelRegressionTests` (6). The seed holds a single seam, so bar-only batches, mixed batches, gaps and injected write failures are covered only by `RepairQueueModelTests`, `StitchRepairCoordinationTests` and the Rust repository tests.
- The final branch review found that the manifest DTOs ignored unknown keys. A field added to `StitchSession`, with the golden regenerated, would have opened in Rust and been dropped from the file on the next repair save. Every DTO now denies unknown fields, so such a manifest is `Unreadable` until `manifest.rs` learns the field. A confirm-only repair on the golden is compared with the original as JSON values, with only the confirmed flag allowed to differ. The golden now has a regeneration switch (`SEAMLY_REGENERATE_MANIFEST_GOLDEN=1` on `SharedManifestContractTests`); before, the only route was copying bytes out of a failure message.
- The same review closed smaller gaps. Review's Export waits for the fresh open, as Repair already did. `RepairQueueModel.commit()` fails the whole batch when a held join is missing from its snapshot, instead of skipping it and reporting the save. A test reaches that path through a save whose returned snapshot lists no joins. The Swift `RepairableJoins` duplicate of Rust's `repairable_joins` is deleted. Rust failure sentences say "capture", the noun the rest of the UI uses, not "Stitch". The exception is the stale-revision sentence, which the plan mandates word for word and so keeps "This Stitch changed in another window." The test-only `RustStitchService` initializer is `#if DEBUG`.
- Verification on 2026-12-06 after the review fixes: cargo fmt, clippy and test were clean (43 passed, 2 ignored needing full-resolution fixtures). `SharedManifestContractTests` passed. The `Seamly` scheme passed 157 of 157 on an iPhone 17 simulator. Eight `RepairableJoinsTests` were removed and one queue test was added. The unsigned Release `generic/platform=iOS` build succeeded.
- Three minor items left open by the final review were then closed. A regenerating run of `SharedManifestContractTests` now writes the golden and fails on purpose, so a `SEAMLY_REGENERATE_MANIFEST_GOLDEN` left exported can no longer skip the comparison without anyone noticing. The documented procedure now says to extend `fixedSession()` first, because a field it leaves at its default never reaches the golden. The design-system `IconButton` gained the `disabled` state the Swift component already used for Review's Export, dimming to `--disabled-opacity` like `Button`, and both bundles were rebuilt. Regenerating reproduced the committed golden byte for byte.
- A hand test on the real `Screenshots*` and `Recordings` fixtures found that the first repair save of every capture rewrote untouched confidences by one ULP (`0.9827371808938629 → …627`, `0.9299999999999999 → 0.93`). serde_json's default float parser is not exact. The golden's short decimals happened to parse exactly, so neither the golden round-trip nor the confirm-only oracle could see it. `stitch-store` now enables `float_roundtrip`, and a test substitutes four measured confidences into the golden and requires their exact text back after a save. The same run found that Close and Skip all save unconfirmed drags, that a capture with no findings has no repair entry, and that no real capture produced a bars finding. These are UX gaps that predate the branch, not save-path bugs.
- Xcode Cloud's first archive after the Photos milestone failed to resolve packages: `stitch-bridge/dist/apple` is generated and gitignored, and the build image has no Rust. `Seamly/ci_scripts/ci_post_clone.sh` now installs a minimal toolchain with rustup and runs `scripts/build-rust-apple.sh` before resolution. Checked by running it with empty `CARGO_HOME`/`RUSTUP_HOME`, a system-only `PATH` and no `dist/`, followed by an unsigned Release `generic/platform=iOS` build, which succeeded. The cost is a cold `boltffi_cli` install and a three-target release build on every CI run.

## Commits

| Commit | Scope |
|---|---|
| `ab64dec` | Document the migration and Photos milestone. |
| `1422684` | Implement and verify the portable planner. |
| `feat(photos): route imports through the Rust planner` | Connect the typed bridge, durable source storage, and Library retry. |
| `docs(stitch): draft the Rust repair cutover` | Record the chosen follow-up approach and its draft compatibility contract. |
| `docs(stitch): plan the Rust repair milestone` | Record the same-build storage contract and plan the open-and-repair cutover. |
| `4153534` | Model the saved Stitch and apply join and bar repairs in `stitch-core`. |
| `04f7cae` | Read and atomically save app-owned manifests in `stitch-store`. |
| `47fab47` | Gate the store's fault hook behind a feature and report a delete during a save as not found. |
| `ab2deb3` | Open and repair saved Stitches through BoltFFI and map them in Swift. |
| `e597a80` | Test a completed save whose Swift caller has already left. |
| `8230694` | Gate Rust open and repair against Swift delete and publication across windows. |
| `cdf67f9` | Open Review and the repair queue through Rust and save one batch at Done. |
| `3b56f44` | Close a stale queue, match bars by frame, open once, and keep Review's preview. |
| `docs(stitch): record the Rust repair cutover` | Record verification, discoveries and known fixture issues for the repair milestone. |
| `fix(stitch): close the final review's gaps in the repair cutover` | Deny unknown manifest keys, gate Review's Export on the fresh open, fail a batch with a missing join, remove Swift `RepairableJoins`, and document the store rules. |
| `fix(repair): restore the mandated stale-revision sentence` | Put the conflict sentence back to its required wording. |
| `chore(stitch): close the final review's parked minors` | Make golden regeneration fail on purpose, document extending `fixedSession()`, and add `disabled` to the design-system `IconButton`. |
| `fix(stitch-store): keep untouched measurements exact across a repair save` | Parse floats exactly so a save rewrites only what was repaired. |
| `ci(xcode-cloud): generate the Rust binding package after clone` | Install Rust and run `build-rust-apple.sh` in an Xcode Cloud post-clone script. |
