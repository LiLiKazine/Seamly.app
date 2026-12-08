# 2026-12-08-01: One Rust core — planning, saving and drawing

**Status:** Implemented

Spec: `docs/superpowers/specs/2026-12-08-rust-one-core-design.md`.
Plan: `docs/superpowers/plans/2026-12-08-rust-one-core.md`.

## Context

Photos planning and saved-Stitch repair already run in Rust. Video and broadcast still plan
through Swift's `BatchStitcher`, Swift publishes and deletes records, and `Compositor` draws. Two
planners can stitch the same frames differently, two writers need the shared-manifest contract to
stay in step, and a future Rust CLI needs planning, saving and drawing in one portable core.

## Options

| Approach | Pros | Cons |
|----------|------|------|
| Planning, then saving, each its own milestone, drawing after | Smallest reviews | Two planners and two writers survive longer |
| Planning and saving together, drawing later | One fewer pass | Swift drawing stays, which the CLI needs first |
| All three in one milestone, three working steps (chosen) | Every reason addressed at once; each step leaves the app working | One long branch |
| Drawing first | — | Leaves both duplications; simplifies least |

## Decision

Move planning for every source, every record write and delete, and all drawing into Rust in one
milestone, with a working app after each phase. Every new Stitch is one continuous chain; segment
breaks (gaps) leave the saved Stitch and the UI.

## Rationale

The user wants one planner, one writer and a portable core, and all three reasons apply now.
Pre-release data is disposable, so gaps can be removed outright instead of migrated.

## What Changed

### Phase 0 — design system (Task 1)

- `design-system/tokens/colors.css`, `swiftui/SeamlyTokens.swift`: `--mark-gap`, `--wash-gap`,
  `--seam-gap` removed. No new colour was added, so no contrast re-check was needed.
- `SeamMark`, `MarginMarker`, `PositionScale`, `CaptureSheet`, `CaptureListRow`,
  `CaptureGridCard`, `IconButton`, `QueuePrompt`: the gap kind, `lostPx` and `gapCount` are gone.
  `QueuePrompt`'s second kind is now `bars` ("Bars uncertain"), matching the shipped Swift.
- `StatusNote`: `gap` removed; `sourceReady` ("Ready to stitch") and `sourceFailed`
  ("Stitching failed") added. `Icon` gains `photo.stack`.
- UI kit: Home opens on a failed Source image set when it is the newest item (the **Failed stitch**
  chip), showing the frames as unjoined prints, one line — "These frames don't form one continuous
  scroll." ("images" for Photos) — and Delete plus Record again (broadcast) or Choose again (Photos
  and video). Library lists Source images above Stitches in both size classes, as ruled rows even
  at regular width. A `SourceImagesScreen` opens a set from the Library. The sample capture lost
  its three "lost lock" gaps.
- Guideline cards (marks, palette, voice) and `readme.md` no longer describe gaps.

### Phase 1 — one planner

- Task 2: `stitch-core`'s `photos.rs` is now `planning.rs` with
  `plan_source(frames, OrderStrategy) -> Result<FrozenPlan, PlanError>`. Three strategies, not
  the plan's two: `AnyChain` (Photos), `RecoverOrInputOrder` (broadcast), `InputOrder` (video).
  `InputOrder` measures only adjacent pairs, so a long video costs O(n) matches, not O(n²).
- Task 5: `CaptureModel.newestItem: LibraryItem?` (`.stitch` or `.source`, by `createdAt`, the
  Stitch winning a tie) is what Home opens on. A set renders through `SourceSetBody` — frames,
  `StatusNote`, the one-line reason, Delete plus Record again / Choose again, or Stitch for an
  untried set — shared with `SourceImagesScreen`. `CaptureModel.deleteSource` waits for any stitch
  attempt on the set (`SourceImportCoordinator.delete`). The dock's picker slab is now
  `RecordSlab`, so "Record again" is a second real picker rather than a hint at the dock.
- Task 6: `SourcePlanningParityTests` ran Rust against `BatchStitcher` + `freezeGeometry` over all
  eleven real sets (five screenshot sets, three broadcast prefixes, three recordings). Ten matched
  exactly — order, `orderAssumed`, frozen dy/dx, bar extents — and both planners called `baidu`,
  `wechat` and `CKHQ1876` disconnected. The results are now literals: image sets in
  `stitch-core/tests/source_planning.rs` (`#[ignore]`, decoded through macOS ImageIO), recordings
  in the Swift test (decoding needs AVFoundation and the selector). The `baidu` known issue moved
  to Rust as `#[should_panic]` on the unchanged one-chain assertion. Retired: `BatchStitcher`,
  `stitch-cli`, `stitch-harness`/`StitchHarness`, `MediaImporter`, and `StitchAssembler`'s
  `resolveGeometry`/`freezeGeometry`/`remapKeyframeChrome`, with every test that only exercised them.

### Gaps removed (Task 7)

- A saved Stitch is one chain. `SegmentBreak`/`SegmentBreakReason`/`segmentBreaks` are gone from
  `StitchSession`, `manifest.rs` (which now refuses the key, pinned by
  `manifest_with_segment_breaks_is_unreadable`), `stitch-core`'s model and repair rules, and the
  bridge. Every join is repairable.
- The app lost the `.gap` finding kind and target, `Imperfection.Kind.gaps`, `CaptureMark.lostLabel`,
  the dashed `SeamMark`, `StatusNote(.gap)`, `Capture.gapCount`, the queue's gap branches, and the
  `markGap`/`washGap`/`seamGap` tokens (already absent from `design-system/`).
  `Placement.destY(forBreakAfter:)` went with them; `Compositor` itself retires in Task 12.

### Phase 2 — one writer

- Task 8: `stitch-store` writes every record. `adopt_source_set(staging, NewSourceSet)` checks the
  frames Swift staged inside the container, writes `record.json` (Rust's own `source-set.v1`) and
  `profile.icc` into the folder and renames it to `source-images/<UUID>/`. `stitch_source(id,
  is_cancelled)` plans with the origin's strategy, stages the Stitch in a hidden folder that
  hard-links the set's frames, checks cancellation, renames it to `sessions/<UUID>/` and removes
  the set; a planning failure is recorded on the set. `list_library()` returns both kinds newest
  first plus every item it could not read; `delete(ItemId)` hides the folder in one rename, then
  removes it. One process-wide lock per item serialises all of it; `stitch_source` holds the set,
  then its Stitch.
- Task 9: Swift publishes, lists and deletes through Rust. `StitchServicing` gains
  `adoptSourceSet`, `stitchSource`, `listLibrary` (synchronous, on the caller's thread), `delete`,
  and, for `DebugSeed` only, `debugPublishStitch`. `SourceImageStore` now only stages: frames, plus
  an sRGB matching copy when the set's colour space is not sRGB, into `<app>/staging/<uuid>/`, then
  hands the folder to Rust; an old staging folder is swept on refresh. A broadcast's frames are
  hard-linked out of the App Group, the set and its Stitch keep the broadcast's id, and Rust's
  `AlreadyExists` makes a repeated scan drop the leftover instead of adopting it twice. A broadcast
  whose frames Rust refuses stays in the App Group and the scan says so. `CaptureModel` lists
  through Rust and deletes, stitches, opens and repairs through it; opens and repairs of one Stitch
  run one at a time per window. `SourceImportWorkflow`, `StitchStoreCoordinator`,
  `SharedManifestContractTests` and the regeneration variable are gone; the golden is Rust's own
  `tests/fixtures/manifest.json`. `DebugSeed` stages its crops and saves them through
  `debug_publish_stitch`, the same writer as every Stitch, and resets the store through Rust.

### Phase 3 — one renderer

- Task 10: `stitch-core::render` draws a saved Stitch as saved. `layout` is `Compositor`'s rule at
  `refinementDelta: 0` — hard cuts at the stored `dy`, resolved (and plausibility-checked) bars,
  the global trim applied last and ignored when it would leave nothing. `render_rows` writes any
  band of BGRA rows; `render_preview` box-averages down to `PREVIEW_MAX_HEIGHT` (4096) in
  512-row bands, so the full image never exists at once. A missing seam is `MissingSeam`, not
  Compositor's median fallback: a saved Stitch is one validated chain.
- Task 11: `stitch-core::export` writes a saved Stitch as a file, in 512-row bands. `write_png` is
  8-bit RGBA tagged with the Stitch's own `profile.icc` (iCCP), via the `png` crate. `write_pdf` is
  hand-written over `flate2`, one Flate-compressed `ICCBased` image XObject per page of at most
  `PDF_PAGE_HEIGHT_LIMIT` (14 400) rows, so it streams too. A Stitch with no profile is refused
  (`MissingProfile`) rather than exported untagged. `stitch-store` exports from the Stitch's own
  folder (`export_png`/`export_pdf`, no lock — frames never change once saved), deletes a partial
  file on failure, and the bridge runs exports on their own `stitch-render` worker.
  `RenderParityTests` pins Rust's PNG and PDF to `StitchAssembler`'s over Example, Screenshots 1–4,
  RealDevice youtube and a Display P3 copy of Screenshots: same size, colour-space name, ICC data
  and bytes; same PDF page count and media boxes; Rust's PDF page 1 drawn back within 1 of the PNG.
  `SeamlyBroadcast` no longer links `StitchBridge`.
- Task 12: Swift shows and exports Rust's renders, and `Compositor` is gone. Every opened
  snapshot carries Rust's `layout` (`OpenedStitch.placement`), so the margin marks and findings
  are placed by the rule that draws the image; `Placement` moved into the app and `Capture` is
  built from an `OpenedStitch`. A Stitch Rust cannot lay out is not handed out, and a stitch or
  repair that could not be drawn is refused before anything is written. The preview is
  `render_preview` (`BridgeBitmap`, premultiplied BGRA plus its ICC), and Export, Save to Photos
  (`PHAssetCreationRequest` from the file) and Copy (the PNG's bytes) all use Rust's PNG; the PDF
  is Rust's. `Compositor.swift` and its tests, `FrozenGeometryTests`, and `StitchAssembler`'s
  drawing are deleted; `StitchAssembler` keeps only the frame reads the repair queue's join crops
  need. `RenderParityTests` now pins each fixture's pixels by digest, taken from renders that
  were byte-identical to `Compositor`'s.

### Closing (Task 13)

- `README.md` and `CLAUDE.md` describe the one core: Rust plans, saves and draws; `StitchKit` only
  picks frames and keeps the extension's store; the extension does not link the bridge. The
  `stitch-cli` and `stitch-harness` sections are gone; visual triage is `RenderParityTests` with
  `SEAMLY_DUMP_RENDERS` until the Rust CLI exists. The frozen-geometry gotcha now guards Rust's
  draw path, and two new gotchas record quadratic broadcast planning and unreadable pre-release
  manifests. The glossary's Source image set entry names the failed state.
- Comments that described current behaviour with a retired name now name `render::layout` or the
  planner's seam search; references that only explain where a number came from keep the retired
  name, marked retired.

### Final review fixes

A whole-branch review found no Critical issue and four Important ones, each fixed with a test
that failed first:

- **Two windows importing one broadcast.** Each window scans the App Group. If window B dropped
  the leftover broadcast while window A was finishing, A's removal threw "no such file", which
  discarded A's adoption: an error banner and a set never stitched. Removal after adoption now
  treats a missing folder as done and logs any other failure, and a broadcast whose folder
  vanishes while it is being linked is `alreadyAdopted` (another window has it)
  (`anotherWindowDroppingTheBroadcastAfterThisAdoptionStillAdopts`,
  `aBroadcastAnotherWindowAlreadyTookIsAlreadyAdopted`).
- **Any refused link now falls back to a copy.** Only a cross-volume link (`EXDEV`) used to; a
  sandbox refusal between the App Group and the app container would have failed every
  broadcast (`aRefusedLinkFallsBackToACopy`, via an injected `linkFrame`).
- **Frames are read by the rows a band draws.** `FrameSource::rows` replaces `frame`, and the
  folder source seeks and reads only those rows after checking the file's size. Whole-frame
  reads cost each frame once per 512-row band it touched — about 1.3 GB for a 30-frame preview
  that needs 360 MB (`a_tall_preview_reads_each_source_row_about_once`).
- **Pre-release items are removed when listed.** A manifest carrying `segmentBreaks` and a set
  folder with Swift's old `source.json` but no record could be neither opened nor deleted, and
  kept their frames' space forever. `list_library` deletes exactly those two shapes; anything
  else unreadable is still reported and kept
  (`listing_removes_pre_release_items_and_keeps_damaged_ones`).

Deferred, not fixed: a Delete that loses a race with a stitch is silently superseded;
`.removing-*` and `.stitch-*.tmp` crash leftovers are never swept; `RustSourcePlanner` is a
second planning path only the parity suite uses; real-fixture Rust tests are all `#[ignore]`;
store read errors map to `WriteFailed`; a set that failed on a transient save error offers no
retry; the PDF writer assumes an RGB profile (`/N 3`); `reload()` runs Rust's listing on the
main thread; a cancelled refresh leaves later arrivals unstitched until the next one; a stray
`@MainActor` splits `Capture`'s doc comment. **Not yet done: one signed run on a device** —
record, import, Review, export, repair — which no automated check here covers.

## What Was Discovered

- **The one parity difference is a Rust win.** On `DSNN4777.MP4`, `BatchStitcher` joined keyframes
  0→1 at dy 2147, which repeats a whole feed card across the cut; Rust's 844 continues into the next
  card (the card's top sits at ≈1468 in frame 0 and ≈620 in frame 1). Rust also reads frame 0's
  bottom bar as 251 rather than 238 — 13 more rows of uniform card margin that frame 1 supplies, so
  the render does not change. Pinned as the named exception `dsnnFirstJoin`.
- **Broadcast planning is quadratic.** `RecoverOrInputOrder` matches every ordered pair: about
  12 ms a pair in release on an M-series Mac, so 6 keyframes plan in 0.4 s, 24 in 7 s and 36 in
  15 s (worst case — a set that does not chain). A phone is slower. Not fixed here.

- "Record again" cannot be an ordinary button: no API starts a broadcast, only the system picker
  does. Extracting the dock's picker-under-an-opaque-slab into `RecordSlab` keeps the
  never-fade rule in one place while giving the failed broadcast set the kit's button.

- A failed set offers no "Retry": the same frames plan the same way, so retry would be a button
  that cannot help. "Choose again" covers video as well as Photos, since both start in a picker.
- At regular width a 3:5 plate would promise an image that does not exist, so Source image sets
  are rows above the grid rather than grid cells.
- **The 20-frame chain search made broadcast results depend on frame count.** The exhaustive
  `alternative_chain` rescue only fits 20 frames (O(n² 2ⁿ)). Shared by broadcast, a 19-frame set
  could be rescued into a chain that the same scroll at 25 frames could not, and the rescue
  reorders *temporal* frames, which can bridge a real fast-flick gap with a wrong chain. So the
  search is Photos-only (`AnyChain`, where picker order means nothing and the picker caps at 20),
  `AnyChain` refuses more than 20 frames as invalid input instead of silently skipping the search,
  and broadcast fails a set that only the search could chain at any size. Pinned by
  `chain_rescue_is_consistent_across_the_twenty_frame_limit` on the three repeated-strip
  shuffles that only the search rescues.
- **Old manifests are now unreadable for repair.** Every manifest written before this change
  carries `segmentBreaks` (usually empty), and `manifest.rs` rejects unknown keys. The spec treats
  pre-release data as disposable, so there is no migration.
- **A set's frames may need a second copy for planning.** Planning reads sRGB, and colour
  conversion stays in Swift, so a set that is not sRGB carries an sRGB `matching_filename` per
  frame. Only planning reads it; the Stitch links the original frames.
- **Returning the in-memory Stitch was subtly wrong.** The manifest writes chrome sorted by frame
  id, so the Stitch `stitch_source` built did not equal the one that opens. It now returns what it
  saved, decoded from the bytes it wrote.
- **Rust's planning worker is one thread, so "while it plans" is not observable from Swift.** A
  stitch queued behind another set's plan has not taken its set's lock yet, so a delete from a
  second window can legitimately win. The Swift test therefore pins the outcome — one winner,
  never a half — and `delete_racing_stitch_source_has_one_winner` pins both orders inside Rust.
- **Saved dates are whole seconds.** Rust's record and manifest both take Swift's `.iso8601`
  shape, which has no fractional seconds, so a set and a Stitch made in the same second tie, and
  the Stitch wins Home. Before, a set's own `source.json` kept sub-second dates.
- **A hand-written PDF is smaller than it sounds.** No PDF crate both streams pages and embeds an
  ICC-based image colour space without pulling in a layout engine; the format needed here is
  five object kinds and an xref table. `CGPDFDocument` opening it and drawing page 1 back to the
  PNG's bytes is the check that it is well-formed.
- **Rust's PDF applies the global trim; Swift's `writePDF` did not.** Every parity fixture has zero
  trim, so the two agree there; on a trimmed Stitch the PDF now matches the PNG.
- **wechat cannot be a render fixture any more.** It is disconnected under the Rust planner, so it
  has no Stitch to draw.
- **A manifest missing a seam no longer lists.** `Compositor` drew one with a median fallback;
  Rust refuses to lay it out, so the Library reports it unreadable. Three app tests had seeded
  such Stitches without noticing, and now give them their seams.
- **The iPad export sheet opens at a detent that hides "Export PDF".** Its row sits below the
  visible edge until the sheet is dragged up, and a tap there dismisses the sheet. Not changed
  here.

## Commits

| Commit | Change |
|---|---|
| `20b7033` | Design and plan |
| `5a041aa` | Design system: gaps removed, Source image set states added |
| `e372d7d` | `stitch-core` plans any source through one planner |
| `aa322ca` | Bridge: plan any source with an explicit order strategy |
| `65f2b85` | Every import saves a Source image set and plans through Rust |
| `36d6149` | Home opens on the newest item, including a failed set |
| `ed8a6c9` | UI tests reset Source image sets too |
| `258491b` | Rust pinned to `BatchStitcher`'s results; `BatchStitcher` retired |
| `aff98e0` | A saved Stitch is one chain — gaps removed |
| `83ac4f5` | Rust adopts, stitches, lists and deletes Source image sets |
| `6af90ad` | Swift publishes, lists and deletes through Rust |
| `33db811` | Rust lays out and draws a saved Stitch |
| `cf965d1` | Rust writes a saved Stitch as PNG and PDF |
| `f7e3ce9` | Swift shows and exports Rust's renders; `Compositor` retired |
| (closing) | Docs: README, CLAUDE.md, glossary, this log |
| (review) | Final review fixes: two-window broadcast import, link fallback, row reads, pre-release sweep |
