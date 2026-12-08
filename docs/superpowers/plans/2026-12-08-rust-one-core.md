# One Rust Core Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal** · Plan every import, write every saved record, and draw every preview and export in Rust, leaving Swift with only the Apple adapters and presentation.

**Architecture** · `stitch-core` gains one source planner (generalised from `plan_photos`) and a renderer. `stitch-store` becomes the only writer of records: Source image sets, Stitches, repairs and deletion. `stitch-bridge` exposes each use case as one typed async BoltFFI method. Swift decodes images, writes pixel files, and shows typed snapshots. The design system changes first, and the Swift UI follows it.

**Tech stack** · Rust, Cargo, BoltFFI 0.32.1, SwiftUI, Swift Testing, XCUITest, the design system's JSX UI kit, and the downloaded fixtures.

**Spec** · [One Rust core: planning, saving and drawing](../specs/2026-12-08-rust-one-core-design.md)

## Global constraints

- Target iOS 26.0. Swift 6 for the app and StitchKit. Simulator and device builds link artifacts from the same Rust source. Xcode Cloud builds through `Seamly/ci_scripts/ci_post_clone.sh`.
- Every new Stitch is one continuous chain, for every source. Photos and broadcast recover order and fall back to input order (`order_assumed`). Video uses input order. Apply the chain check after any fallback.
- Import refines seams once. Preview, PNG and PDF draw saved geometry verbatim. Never refine on the draw path (`[GR-1]`).
- Swift writes pixel files only. Rust writes every record and performs every delete. After Task 9, Swift never reads or writes a record file in the app store. The App Group hand-off from the extension is not the app store and stays Swift.
- Colour conversion stays in Swift (CoreGraphics). Each Source image set and Stitch has one colour space. Rust copies pixel bytes and tags output with the set's ICC profile.
- The broadcast extension's code is unchanged. It stays under its ~50 MB ceiling.
- Errors: Rust returns typed errors. Swift logs the raw error to `Diagnostics` and shows only `CaptureCondition`'s sentence. No `try?`, empty `catch`, or masking fallback.
- The known issue keeps its assertion. A clean downward scroll plans as one chain. `RealDevice/baidu-*` stays tracked as a known issue.
- Pre-release data is disposable. Do not write migrations.
- Republishing `design-system/` to claude.ai/design waits for the user's go-ahead.
- Commit with the structured-commit skill. Add one decision log under `docs/logs/` for the milestone, and update it at each phase.

## Review focus

- A broadcast of more than 20 frames that `BatchStitcher` split. Rust's `alternative_chain` search does not run for it, so it must fail as disconnected, consistently, rather than depend on the frame count. Task 2.
- A Display P3 Photos selection. The PNG and PDF must carry P3 and match `Compositor`'s bytes, not an sRGB conversion. Task 11.
- A broadcast stopped while the app is closed, where planning fails. On the next launch, Home opens on the failed set, not on an older Stitch, and the set is not imported twice. Tasks 4 and 5.
- Delete while a stitch-and-save of the same set is running, from a second window. Exactly one wins, and no deleted item reappears. Task 9.
- A Stitch taller than 14 400 px. The PDF paginates at the same page heights as `Compositor`, and the preview stays at or below 4096 px. Task 11.

## Phase 0 · Design

### Task 1 · Remove gaps from the design system and add Source images states

**Files** · `design-system/components/marks/SeamMark.{jsx,d.ts,prompt.md}`, the `StatusNote` component, `design-system/ui_kits/seamly-ios/{HomeScreen,LibraryScreen,ReviewScreen,Sheets,App,CaptureView}.jsx`, `design-system/readme.md`, and the affected guideline cards.

**Produces** · The UI copy that Task 5 ports verbatim: the failed-set line on Home, the Library status labels "Ready to stitch" and "Stitching failed", and the actions Delete and Record again (or Choose again for Photos).

- [ ] Remove the gap mark variant, gap findings, the `gap` status note and any "Joined from N pieces" copy. Keep CSS `gap:` layout properties.
- [ ] Add a Source image set state to the kit: Home opened on a failed set (one line saying the frames do not form one continuous scroll, plus actions), and Library rows for Source images with their status, in both size classes.
- [ ] Open the click-through kit, screenshot Home (failed set) and Library at compact and regular width, and look at them. Check new colours against the ground (4.5:1).
- [ ] Commit. Ask the user before republishing to claude.ai/design.

## Phase 1 · One planner

### Task 2 · Generalise the Rust planner to any source

**Files** · Rename `Seamly/Rust/crates/stitch-core/src/photos.rs` to `src/planning.rs`, and `tests/photos_planning.rs` to `tests/source_planning.rs`. Update `src/lib.rs`.

**Produces** · `pub enum OrderStrategy { RecoverOrInputOrder, InputOrder }`, `pub fn plan_source(frames: &[FrameView<'_>], strategy: OrderStrategy) -> Result<FrozenPlan, PlanError>`, `FrozenPlan` (renamed `FrozenPhotoPlan`, same fields), and `PlanError` (renamed `PhotoPlanError`).

- [ ] Add `input_order_keeps_decode_order_even_when_recovery_would_reorder`, `input_order_fails_when_any_adjacent_pair_is_disconnected` (never reorders to rescue), and `chain_rescue_is_consistent_across_the_twenty_frame_limit`. The last builds the same disconnected strip at 19 and at 25 frames and asserts both return `PlanError::Disconnected`, or both succeed.
- [ ] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-core --test source_planning` and see the new tests fail.
- [ ] Implement `plan_source`. `RecoverOrInputOrder` is the existing Photos behaviour. `InputOrder` skips recovery and `alternative_chain`. Where the 20-frame limit makes results inconsistent, bound the search so the outcome does not depend on frame count, and record the choice in the log.
- [ ] Rerun the whole crate, including the existing Photos cases unchanged. Commit.

### Task 3 · Bridge and Swift adapter for source planning

**Files** · `Seamly/Rust/crates/stitch-bridge/src/lib.rs`. Rename `Seamly/Seamly/Core/{PhotoPlanning,RustPhotoPlanner}.swift` to `SourcePlanning.swift` and `RustSourcePlanner.swift`. Update `SeamlyTests/RustPhotoPlannerTests.swift` and rename it to `RustSourcePlannerTests.swift`. Rerun `scripts/build-rust-apple.sh`.

**Consumes** · Task 2. **Produces** · Bridge `SourcePlanRequest::plan_source(&self, inputs: Vec<SourceFile>, strategy: BridgeOrderStrategy) -> Result<PlannedSource, BridgePlanningError>`. Swift `protocol SourcePlanning { func planSource(_ inputs: [SourcePlanInput], strategy: SourceOrderStrategy) async throws -> FrozenSourcePlan }`, `enum SourceOrderStrategy { case recoverOrInputOrder, inputOrder }`, and `SourcePlanningError`, with the same cases as `PhotoPlanningError`. Keep the explicit cancellation token.

- [ ] Extend the simulator tests: `inputOrderStrategyCrossesTheBridge` and `cancellationStillReachesRust`.
- [ ] Run the new tests against the missing API and see them fail. Implement them, then rerun `RustSourcePlannerTests`. Commit.

### Task 4 · Source image sets for every import, planned through Rust

**Files** · Rename `Seamly/Seamly/Core/PhotoSourceStore.swift` to `SourceImageStore.swift`, and `PhotoImportWorkflow.swift` to `SourceImportWorkflow.swift`. Modify `CaptureModel.swift` (`importVideo`, `importFromGroup`, `retryPhotos` → `retrySource`), `Features/Library/SourceImagesScreen.swift` and `LibraryScreen.swift`, and `CaptureCondition.swift`. Tests go in `SeamlyTests/SourceImportWorkflowTests.swift` (extend the existing Photos workflow tests).

**Consumes** · Task 3. **Produces** · `enum SourceOrigin: String, Codable { case photos, video, broadcast }` and `SavedSourceImages` (renamed `SavedPhotoSource`, plus `origin`). `SourceImageStore.stage(_ images: [CGImage], origin: SourceOrigin) throws -> SavedSourceImages`. `SourceImageStore.adoptBroadcast(folder: URL, session: StitchSession) throws -> SavedSourceImages` moves the extension's keyframes in. `SourceFailure` (renamed `PhotoSourceFailure`). `CaptureModel.sources: [SavedSourceImages]` (renamed `photoSources`). The strategy follows from origin: `.video` → `.inputOrder`, and the others → `.recoverOrInputOrder`.

- [ ] Write `disconnectedVideoLeavesAFailedSourceSet`, `disconnectedBroadcastLeavesAFailedSourceSetAndIsNotReimported`, `broadcastPlansWithRecoverThenFallback`, and `successfulVideoReplacesItsSourceSetWithAStitch`. Use small synthetic frames and a stub `SourcePlanning`. Assert the status, the origin, and that the App Group folder is consumed exactly once.
- [ ] Run them and see them fail.
- [ ] Route video and broadcast through `SourceImportWorkflow`. Swift still writes the Stitch from the plan, as Photos does today. Delete the broadcast path's "keep extension manifest on failure" fallback. Show the origin and the status in the Library rows, using Task 1's copy through `CaptureCondition`.
- [ ] Rerun the app tests. Commit.

### Task 5 · Home opens on the newest item

**Files** · `Seamly/Seamly/Features/Home/HomeScreen.swift`, `CaptureModel.swift`, `CaptureCondition.swift`, and `SeamlyTests/CaptureModelRegressionTests.swift`.

**Consumes** · Task 4 and Task 1's copy. **Produces** · `enum LibraryItem: Identifiable { case stitch(Capture), source(SavedSourceImages) }` and `CaptureModel.newestItem: LibraryItem?`, ordered by `createdAt` across both kinds.

- [ ] Write `newestItemIsAFailedSourceSetWhenItIsNewer` and `newestItemIsTheStitchOnceTheSetIsStitched`.
- [ ] Run them and see them fail. Implement `newestItem`. Render the failed-set state on Home to match Task 1: one line, plus Delete and Record again (Choose again for Photos).
- [ ] Rerun. Launch on the iPhone 17 simulator, stage a disconnected Photos selection, screenshot Home and compare it with the kit. Commit.

### Task 6 · Planning parity, then retire `BatchStitcher`

**Files** · Add `SeamlyTests/SourcePlanningParityTests.swift`. Port `RealDeviceStitchTests.cleanDownwardScrollStitchesIntoOneSegment` to `stitch-core/tests/source_planning.rs`. Then delete `StitchKit/Sources/StitchKit/BatchStitcher.swift`, `Sources/stitch-cli`, `Sources/stitch-harness`, `Sources/StitchHarness`, their `Package.swift` products, and any StitchKit type or test whose only consumer was these. Keep everything `SeamlyBroadcast` imports.

- [ ] Write the parity tests while `BatchStitcher` still exists. For `Recordings/*.MP4`, decode with `VideoKeyframeSource` and the app's selector. For `RealDevice/*`, use each set's prefix. For `Screenshots*/`, plan with both planners. Wherever `BatchStitcher` is continuous, assert equal order, `orderAssumed`, frozen `dy`/`dx` (after `freezeGeometry`) and bar extents. Wherever it has breaks, assert that Rust returns `.disconnected`. For any intended difference, use a named exception that cites the log, and look at a render of it.
- [ ] Run the suite. Fix Rust or record the difference until it passes.
- [ ] Copy each continuous result's values into the Rust tests as literals, following `collapsing_toolbar_and_low_confidence_join_match_swift_at_full_resolution`. In the Swift parity tests, replace the `BatchStitcher` side with the same literals.
- [ ] Port the known issue as `#[should_panic]` on the unchanged one-chain assertion over `baidu-*`, with a comment linking `docs/logs/2026-07-05-03-real-frame-orientation-and-signal-fix.md`. Add `SEAMLY_DUMP_RENDERS` handling to the Rust fixture tests in Task 11, not here.
- [ ] Delete the retired code. Run `swift test --package-path Seamly/StitchKit`, the cargo suite and the app build. Commit.

### Task 7 · Remove gaps from the saved Stitch

**Files** · `stitch-core/src/saved_stitch.rs` and `repair.rs`. `stitch-store/src/manifest.rs`. `stitch-bridge/src/stitch_service.rs`. `StitchKit/Sources/StitchKit/StitchSession.swift`, and `Compositor.swift` (pagination now has one segment). `Seamly/Seamly/Core/RustStitchService.swift`. `DesignSystem/CaptureFinding.swift` and `CaptureCondition.swift`. `Features/Repair/RepairQueueModel.swift` and `RepairQueueView.swift`. Regenerate the golden with `SEAMLY_REGENERATE_MANIFEST_GOLDEN=1 swift test --package-path Seamly/StitchKit --filter SharedManifestContractTests`.

- [ ] Delete the gap tests, and add `manifestWithSegmentBreaksIsUnreadable` (Rust denies the unknown key).
- [ ] Remove `SegmentBreak`, `SegmentBreakReason`, `segmentBreaks`, `has_segment_break_after`, the `.gap` finding kind, target and condition, and the gap branches in the Repair queue. Update `StitchSession`'s Codable, `manifest.rs` and the golden in this one change.
- [ ] Regenerate the golden (that run fails on purpose), rerun without the variable, and run the cargo, StitchKit and app suites. Commit.

## Phase 2 · One writer

### Task 8 · Rust owns the app store's records

**Files** · `stitch-store/src/repository.rs`, `manifest.rs`, and a new `src/source_set.rs` and `src/library.rs`. `stitch-store/tests/repository.rs`, and a new `tests/library.rs`.

**Consumes** · Tasks 2 and 7. **Produces** · On `StitchRepository`:
- `adopt_source_set(&self, staging: PathBuf, origin: Origin, frames: Vec<SourceFrame>) -> Result<SourceSetRecord, StoreError>`. Swift has written the pixel files into `staging`, inside the container. Rust moves the folder into place atomically and writes the record. `SourceFrame { filename, width, height, icc_profile: Vec<u8> }`.
- `stitch_source(&self, id: SourceSetId, is_cancelled: impl Fn() -> bool) -> Result<StitchSnapshot, StoreError>`. Reads the set, plans it with the strategy for its origin, saves the Stitch atomically, and removes the set. A disconnected plan records `Failed(Disconnected)` on the set and returns `StoreError::Planning(PlanError)`.
- `list_library(&self) -> Result<Vec<LibraryEntry>, StoreError>`, where `LibraryEntry` is either a Stitch or a source set, each with `created_at` and status.
- `delete(&self, item: ItemId) -> Result<(), StoreError>`.

The on-disk layout and record format are the builder's call. Every save and delete of one item is serialised inside Rust, across every repository instance in the process.

- [ ] Write `adopt_is_atomic_and_rejects_staging_outside_the_container`, `stitch_source_saves_once_and_removes_the_set`, `disconnected_set_records_failure_and_keeps_its_frames`, `stitching_twice_does_not_create_two_stitches`, `delete_racing_stitch_source_has_one_winner` (with deterministic synchronisation), `cancel_before_replace_leaves_the_set`, and `library_lists_both_kinds_newest_first`.
- [ ] Run `cargo test --manifest-path Seamly/Rust/Cargo.toml -p stitch-store` and see them fail. Implement them, rerun, and commit.

### Task 9 · Swift publishes, lists and deletes through Rust

**Files** · `stitch-bridge/src/stitch_service.rs`. `Seamly/Seamly/Core/RustStitchService.swift`, `SourceImageStore.swift` (it writes pixel files and calls adopt), `SourceImportWorkflow.swift`, `CaptureModel.swift` (`reload`, `delete`, the imports) and `DebugSeed.swift`. Delete `MediaImporter.swift`, `StitchStoreCoordinator.swift`, `SharedManifestContractTests`, `Seamly/Rust/crates/stitch-store/tests/fixtures/swift-manifest.json` and the regeneration variable. Remove the app's use of `SessionStore`, keeping the extension's.

**Consumes** · Task 8. **Produces** · Swift `StitchServicing` gains `adoptSourceSet(staging: URL, origin: SourceOrigin, frames: [SourceFrameFile]) async throws -> SavedSourceImages`, `stitchSource(id: UUID) async throws -> OpenedStitch`, `listLibrary() async throws -> [LibraryItemRecord]` and `delete(_ item: LibraryItem.ID) async throws`. Behind `#if DEBUG`, a bridge method `debug_publish_stitch(source: SourceSetId, seams: Vec<BridgeSeam>)` saves the given geometry through the same writer, and `DebugSeed` uses it. It is compiled only into debug builds and is still reached by the single `-SeamlySeedMisalignedCapture` argument.

- [ ] Extend `StitchRepairCoordinationTests` and `MediaImportTests`, renamed `SourceImportTests`: `importWritesNoRecordFromSwift` (scan the container for record files written by Swift; there must be none), `deleteFromSecondWindowWaitsForStitchSource`, and `seededMisalignedCaptureStillReachesRepair`.
- [ ] Run them and see them fail. Implement them. Remove the deleted code and update `CLAUDE.md` ("Rust owns saved-Stitch repair" becomes "Rust owns the app store", and drop the shared-contract paragraph).
- [ ] Run the cargo suite, the StitchKit suite, the app tests and the UI tests (`-SeamlySeedMisalignedCapture` still reaches the Repair queue). Commit.

## Phase 3 · One renderer

### Task 10 · Rust renders saved geometry

**Files** · Add `stitch-core/src/render.rs` and `tests/render.rs`.

**Produces** · `pub struct Layout { width: u32, height: u32, pieces: Vec<Piece> }`. `pub fn layout(stitch: &SavedStitch) -> Result<Layout, RenderError>` applies hard cuts, resolved bars and trim, with no refinement. `pub fn render_rows(layout: &Layout, frames: &impl FrameSource, rows: Range<u32>, out: &mut [u8])` writes BGRA rows for a band. `pub fn render_preview(layout: &Layout, frames: &impl FrameSource, max_height: u32) -> Result<Bitmap, RenderError>`, where `max_height` = 4096. `RenderError` has a variant for each failure, with no fallback to full resolution.

- [ ] Write `layout_uses_saved_dy_verbatim` (a hand-set `dy` is drawn exactly), `bars_and_trim_crop_like_compositor`, `bands_concatenate_to_the_full_image`, and `preview_never_exceeds_4096_rows`.
- [ ] Run them and see them fail. Implement them, rerun, and commit.

### Task 11 · PNG and PDF files, with parity against `Compositor`

**Files** · `stitch-core/src/render.rs`, a new `src/export.rs`, `Cargo.toml` (PNG and PDF crates chosen for ICC support, streaming and licence), and `tests/render.rs`. Add `SeamlyTests/RenderParityTests.swift`. Remove `StitchBridge` from `SeamlyBroadcast`'s Frameworks in `Seamly.xcodeproj/project.pbxproj`.

**Produces** · `pub fn write_png(layout, frames, icc: &[u8], to: &Path) -> Result<(), RenderError>` streams bands. `pub fn write_pdf(layout, frames, icc: &[u8], to: &Path, page_height_limit: u32) -> Result<u32 /* pages */, RenderError>`, with `page_height_limit` = 14 400, as in `Compositor`. When `SEAMLY_DUMP_RENDERS` names a folder, the fixture tests write each render there as `<fixture>.png`. Otherwise they write nothing.

- [ ] Write `png_carries_the_icc_profile`, `pdf_pages_split_at_14400`, and `dump_renders_only_when_asked`. In `RenderParityTests`, decode Rust's PNG and `StitchAssembler.composite` for the `Screenshots*` and `RealDevice` youtube/wechat fixtures, plus one Display P3 set. Assert equal width, height, colour-space name and bytes. Assert equal PDF page count and page sizes.
- [ ] Run them and see them fail. Implement them. Rerun with `SEAMLY_DUMP_RENDERS=/tmp/renders` and look at every PNG.
- [ ] Build the extension and confirm `StitchBridge` is no longer linked. Commit.

### Task 12 · Swift shows and exports Rust's renders, then retire `Compositor`

**Files** · `stitch-bridge/src/stitch_service.rs`. `RustStitchService.swift`, `CaptureModel.swift` (`assemble`, `fullComposite` → `exportPNG`, `exportPDF`), `Features/Export/ExportSheet.swift`, and Review/Home preview binding. Delete `StitchKit/Sources/StitchKit/Compositor.swift` and the drawing in `StitchAssembler.swift`, and the file itself if nothing remains. The Repair queue's join crops keep reading pixel files in Swift (my call: they are pixels, not records).

**Consumes** · Tasks 10 and 11. **Produces** · The bridge has `render_preview(id) -> BridgeBitmap { width, height, bytes_per_row, bytes, icc_profile }`, `export_png(id, path) -> ()` and `export_pdf(id, path) -> u32`. Swift makes a `CGImage` from `BridgeBitmap` with its ICC profile. Save to Photos goes through `PHAssetCreationRequest` from the PNG file, and the clipboard gets the PNG data.

- [ ] Extend `CaptureModelRegressionTests`: `previewFailureLeavesTheStitchSavedAndRetryable` and `exportPNGWritesATaggedFile`. Then run them and see them fail.
- [ ] Implement them and delete the retired Swift code. Run the cargo, StitchKit, app and UI suites, and the simulator build.
- [ ] By hand on the iPhone 17 and iPad Pro 11-inch (M5) simulators: import a Photos set, check Review against the kit, export the PNG and PDF and open them, save to Photos, and copy. Commit.

### Task 13 · Close the milestone

- [ ] Update `README.md` (architecture and roadmap), `CLAUDE.md` (key locations, commands, stitch-cli section → the `SEAMLY_DUMP_RENDERS` note, and the extension no longer linking the bridge) and `docs/domain-glossary.md` if any term changed. Finish the decision log.
- [ ] Run `cargo fmt --check`, `clippy -D warnings`, the cargo tests, `swift test --package-path Seamly/StitchKit`, the app and UI tests, and a device-target build. Request a whole-branch review. Commit.
