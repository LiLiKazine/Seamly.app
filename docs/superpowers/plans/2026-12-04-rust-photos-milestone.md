# Rust Photos Milestone Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Route iOS Photos imports through the Rust planner and let users reopen saved Source images and retry stitching from the Library.

**Architecture:** The Rust track owns the portable planner and the typed async BoltFFI bridge. The Photos workflow track owns source-image persistence and Library presentation in Swift. They join at an awaitable planner interface. Swift saves and renders the existing stitch manifest.

**Tech Stack:** Rust and Cargo, BoltFFI, Swift and SwiftUI, Xcode, Swift Testing, and the existing StitchKit fixtures.

**Spec:** [Rust migration and domain-driven design](../specs/2026-12-03-rust-domain-core-design.md) and [domain glossary](../../domain-glossary.md).

## Global constraints

- Target the existing iOS deployment floor of 26.0. Verify the app and broadcast extension on device and simulator targets.
- Preserve the `stitch-session.keyframe-chrome.v1` format, `sessions/<UUID>/` layout, and existing keyframe codecs. Existing stitches with gaps remain readable and renderable.
- A new Photos stitch requires one continuous overlap chain containing every source image. A low-confidence join may qualify. Candidate planning can fall back to picker order.
- Freeze geometry once when planning. Swift uses the stored geometry for preview, repair, and export.
- Keep ReplayKit and video import on their current paths. This milestone covers Photos planning and Library retry. Source image editing, the standalone CLI, and additional platforms are later work.
- Use the repository's structured-commit skill for each implementation commit.

## Review focus

- Odd row strides or malformed image descriptors must return a typed error or produce the same plan as the equivalent packed input. Task 1.
- Shuffled and disconnected selections must preserve every source image in storage and produce the agreed success or failure. Tasks 2 and 4.
- An interrupted save or a retry arriving twice must expose one consistent Library entry. Task 4.
- Cancellation before saving must keep the source images available and suppress stale results. Completion of a save already in progress must still leave a consistent Library on restart. Tasks 3–5.
- Preview failure and existing saved repairs must preserve authoritative geometry. Tasks 5 and 6.

## Work tracks and interfaces

| Track | Owns | Dependency |
|---|---|---|
| Rust engine | `Seamly/Rust/crates/stitch-core/` | Tasks 1 and 2 run in order. |
| Rust bridge and Apple packaging | `Seamly/Rust/crates/stitch-bridge/`, `scripts/build-rust-apple.sh`, the Xcode package reference, and `Core/RustPhotoPlanner.swift` | Task 3 runs alongside the engine by using a test computation. It connects to Task 2 when the engine is ready. |
| Photos workflow | `Core/PhotoPlanning.swift`, `Core/PhotoSourceStore.swift`, `Core/PhotoImportWorkflow.swift`, and Library UI | Task 4 runs alongside the engine and bridge with an injected planner. Task 5 connects the production entry point. |

Initialize `Seamly/Rust/Cargo.toml` in Task 1. Coordinate that manifest change before the bridge track adds its workspace member. The Swift contract below is the shared boundary. Task 4 owns its definition and Task 3 implements the adapter.

~~~swift
protocol PhotoPlanning: Sendable {
    func planPhotos(_ inputs: [PhotoPlanInput]) async throws -> FrozenPhotoPlan
}
~~~

`PhotoPlanInput` carries the internal URL of a staged keyframe, its pixel width and height, and the color space used to interpret its raw pixels. Inputs are supplied in picker order. The Swift adapter can use those files or read their bytes for the generated BoltFFI call. `FrozenPhotoPlan` contains `orderedInputIndices`, `seams`, `automaticBars`, and `orderAssumed`. `orderedInputIndices` is a permutation of picker positions. Seams carry their stitch slot, original horizontal offset, frozen vertical offset, confidence, and low-confidence flag. Automatic bar measurements carry their input position, top/bottom pixel extents, and confidence per edge. Planning errors distinguish insufficient or invalid inputs, a disconnected set, and an unexpected failure.

## Task 1: Establish the portable pixel and matching layer

**Files:** Create `Seamly/Rust/Cargo.toml` and `crates/stitch-core/Cargo.toml` beneath it. In the core crate, add `src/pixels.rs`, `src/profile.rs`, `src/matching.rs`, and `tests/pixel_matching.rs`.

**Interface:** `FrameView::new(bytes: &[u8], width: u32, height: u32, row_stride: usize) -> Result<FrameView<'_>, InputError>` describes top-down BGRA pixels. `profile(frame: FrameView<'_>) -> FrameProfile` and `match_profiles(a: &FrameProfile, b: &FrameProfile, options: MatchOptions) -> Match` feed Task 2.

- [x] Add tests for padded rows, incomplete buffers, zero dimensions, and offset sign. Assert that padded and packed versions yield the same profile, invalid layouts return `InputError`, and the known downward fixture has the same positive offset as Swift.
- [x] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-core --test pixel_matching` and observe the missing implementation failure.
- [x] Port the behavior exercised by `VerticalProfile.swift`, `FrameProfile.swift`, `OffsetMatcher.swift`, and `ChromeStaticRowDetector.swift`. Match the Swift normalization and sampling rules. Keep raw persisted images and display color tagging compatible with the existing Swift path. Use the existing Swift harness output as the oracle for the profiling and matching stages.
- [x] Re-run the Rust test. Compare profile dimensions, row scale, match direction, and row masking on a real fixture against the Swift harness. Commit with the structured-commit skill.

## Task 2: Produce a frozen Photos stitch plan

**Files:** In `Seamly/Rust/crates/stitch-core/`, add `src/photos.rs`, `src/refinement.rs`, and `tests/photos_planning.rs`.

**Interface:** `plan_photos(frames: &[FrameView<'_>]) -> Result<FrozenPhotoPlan, PhotoPlanError>`. The Rust plan has the fields described above. Its success path contains no broken joins.

- [x] Add tests for shuffled input, a continuous three-image chain, a continuous low-confidence join, and an isolated third image. Assert the first three return an order containing all input positions and that the isolated case returns a disconnected-set error. Add a known-seam fixture whose frozen vertical offset matches Swift.
- [x] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-core --test photos_planning` and observe the missing implementation failure.
- [x] Port the order recovery, fallback, edge qualification, and per-image automatic bar measurements from `BatchStitcher.swift`. Validate the final candidate after fallback. Use the vertical refinement in `Compositor.swift` and `StitchAssembler.freezeGeometry` as the oracle. Refine the vertical offset while preserving the planned horizontal offset and confidence markers.
- [x] Re-run the Rust tests. Compare frame order, fallback flag, offsets, low-confidence flags, and per-image bar extents with the Swift harness and assembler on full-resolution fixtures. Treat previously accepted disconnected layouts as the intentional Photos behavior change. Commit with the structured-commit skill.

## Task 3: Generate and verify the async Apple bridge

**Files:** Create `Seamly/Rust/crates/stitch-bridge/` with `src/lib.rs`, `src/planning_worker.rs`, and `boltffi.toml`. Add `scripts/build-rust-apple.sh`, `Seamly/Seamly/Core/RustPhotoPlanner.swift`, and `Seamly/SeamlyTests/RustPhotoPlannerTests.swift`. Modify `Seamly/Seamly.xcodeproj/project.pbxproj` and the appropriate ignore rules for generated artifacts.

**Interface:** `RustPhotoPlanner: PhotoPlanning`. Swift awaits the generated async method `planPhotos`. Keep the concrete file-or-owned-bytes transport inside this adapter.

- [x] Add a smoke test that awaits a typed result and a typed error through the generated Swift binding. Add a Rust execution test with an injected computation that records its thread, and assert it runs on a Rust worker rather than on the thread that polls the exported future.
- [x] Generate the Apple XCFramework and Swift package with `boltffi pack apple --release`. Pin the CLI and library to compatible versions. Add the generated package to the app and extension, using the same pinned Rust source and artifacts for device and simulator. Record the clean-checkout generation command. Use the test computation while Task 2 is in progress.
- [x] Compare two routes on the same full-resolution images and build configuration. In the first, Rust reads staged image files. In the second, Swift submits owned bytes. Check geometry and color-normalization parity against the existing Swift flow, then measure peak process memory during planning. Choose the lower-peak route when both pass parity and record the result and when the underlying files or bytes can be released. The production adapter exposes one route.
- [x] Call Task 2 from an explicitly scheduled Rust worker and return its typed result. Start with one running planning operation per app instance. Check cancellation before starting queued work and before handing a result to the caller. Define whether active CPU work stops cooperatively or finishes with its result discarded. Keep inputs valid until the active work ends.
- [x] Run the Rust workspace tests and `xcodebuild` smoke tests on the simulator. Build the app and extension for a generic iOS device with signing disabled for the build check. Commit with the structured-commit skill.

## Task 4: Persist the Source images entry and the save transition

**Files:** Create `Seamly/Seamly/Core/PhotoPlanning.swift`, `PhotoSourceStore.swift`, `PhotoImportWorkflow.swift`, and `Seamly/SeamlyTests/PhotoImportWorkflowTests.swift`. Reuse `StitchKit.KeyframeIO` and `SessionStore` for the existing image and stitch formats.

**Interfaces:** `PhotoSourceStore.stagePhotos(_ images: [CGImage]) throws -> SavedPhotoSource`, `PhotoSourceStore.loadSources() throws -> [SavedPhotoSource]`, and `PhotoImportWorkflow.stitch(sourceID: UUID) async throws -> UUID`. `SavedPhotoSource` has its own ID, a stable destination Stitch ID, ordered staged inputs, and a retry status.

- [x] Add tests with an injected `PhotoPlanning` implementation and a temporary store. Assert that a failed plan leaves the original image identities and picker order after reopening the store. Inject a save failure before publishing the manifest and assert the source entry remains retryable. Simulate restart after the manifest is published and before staging cleanup, and assert the Library projection contains only the Stitch. Exercise two attempts for the same source ID and assert a single saved Stitch.
- [x] Run the new app tests and observe failures against the missing store and workflow.
- [x] Save source images and their metadata under a separate app-owned `source-images/<UUID>/` directory using the existing raw keyframe encoder. Publish the source metadata only after its images are available. Retain the staged files while the planner runs. On success, map the plan back to original frame identities, make the keyframes available in the destination session folder, and persist the Stitch under its stable destination ID. Make the existing atomic manifest write the publication point. Filter out a source entry when its destination has a readable manifest, including after a restart. Clean up staged data after publication and after any active file readers have finished.
- [x] Re-run the new tests. Confirm the Swift session decoder loads the published Stitch and that the stored seam offsets survive a reload. Commit with the structured-commit skill.

## Task 5: Wire Photos import and Library retry

**Files:** Modify `Seamly/Seamly/Core/CaptureModel.swift`, `Seamly/Seamly/AppShell.swift`, and `Seamly/Seamly/Features/Library/LibraryScreen.swift`. Add a small `SourceImagesScreen.swift` in the Library feature and add tests to `Seamly/SeamlyTests/MediaImportTests.swift`. Use the existing Photos picker path in `ImportSheet.swift`.

**Interfaces:** `CaptureModel.importPhotos(_ images: [CGImage]) async` remains the picker entry point. Add `retryPhotos(sourceID: UUID) async` for a Library item. Both call Task 4 with Task 3's production adapter.

- [x] Add tests that a failed planning attempt appears as Source images, reopening and retrying uses the saved order, and successful publication navigates to the Stitch once. Add tests that explicit cancellation before saving leaves the source available, that stale screen results do not navigate, and that a preview failure keeps the saved Stitch identifiable and reopenable.
- [x] Run the new model tests and observe the missing integration failures.
- [x] Connect Photos import to source staging and Rust planning. Add the Library route for Source images with one retry action. Present its type and status using the glossary. Update Library results at save time and reuse the existing preview and Review navigation. Keep the existing video and broadcast import entry points.
- [x] Re-run the model tests and existing import, regression, repair, and frozen-geometry tests. Exercise the normal picker and Library retry on the simulator, with one connected and one disconnected selection. Commit with the structured-commit skill.

## Task 6: Verify the integrated milestone

- [x] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace` and `swift test --package-path Seamly/StitchKit`. The Swift package suite was verified in release configuration with the fixtures provisioned by `scripts/fetch-fixtures.sh`.
- [x] Run `xcodebuild -project Seamly/Seamly.xcodeproj -scheme Seamly -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' test`. Build the same scheme with `-destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build` and verify the broadcast extension target is linked as part of the app build. Use the corresponding installed simulator destination when the local version differs.
- [x] Verify restart recovery after a disconnected result, replacement after a successful save, pixel output for representative full-resolution stitches, and a pre-existing stitch with gaps and repaired geometry. Record the results and the chosen Photos input representation alongside the implementation commits.
