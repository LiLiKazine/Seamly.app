# One Rust core: planning, saving and drawing

## Intent

Finish moving stitching out of Swift. After this milestone, every import (Photos, video and
broadcast) is planned by Rust. Rust writes every saved record and draws every preview and export.
Swift keeps only the Apple adapters: decoding, the pickers, ReplayKit, Photos and clipboard
destinations, the share sheet, and presentation.

Three reasons drive this, and all of them count:

1. **One planner.** Photos plans through Rust while video and broadcast still plan through Swift's
   `BatchStitcher`, so the same frames can stitch differently depending on how they arrived.
2. **One writer.** Swift writes a Stitch's file when it is first published and Rust rewrites it on
   every repair. Keeping the two writers in step needs the shared-file contract test, its golden
   file and the publication half of `StitchStoreCoordinator`.
3. **A portable core.** A standalone Rust CLI and other platforms come next. They need planning,
   saving and drawing in Rust, not only planning and repair.

This continues `2026-12-03-rust-domain-core-design.md` ("Remaining cutovers") and follows its
glossary (`docs/domain-glossary.md`).

## Goals

- Video and broadcast imports plan through the same Rust planner as Photos. `BatchStitcher` is
  retired.
- Every import first saves a **Source image set**. A plan that cannot form one continuous chain
  leaves that set in the Library as "Stitching failed", whatever its source. A successful plan saves
  the Stitch in its place, as Photos does today.
- Rust writes every record in the app store: the Source image set's record, the Stitch at its first
  save, every repair, and deletion. Swift writes only pixel files.
- Rust draws the display preview, the PNG and the PDF from the saved geometry. `Compositor` and
  `StitchAssembler` are retired.
- Superseded Swift code is deleted once its replacement passes parity, with no long-lived dual path.

## Non-goals

- **The live Record workflow.** The broadcast extension is unchanged: it still selects keyframes in
  Swift, writes raw BGRA and its own App Group manifest, and keeps its interrupted-session pickup.
  Saving a playable Recording and discarding interrupted broadcasts remain a later milestone.
- **Choosing frames from a video.** `VideoKeyframeSource` and `KeyframeSelector` stay in Swift. The
  same selector runs live in the extension and moves with the Record milestone.
- **The Rust CLI.** That is the next project. This milestone retires the Swift `stitch-cli` and
  `stitch-harness` without a replacement CLI.
- **Recording entries in the Library**, re-extraction from a kept video, and editing a saved
  selection.
- **Migrating data from earlier builds.** Seamly is pre-release, so the store's format and layout
  may change and older data may be discarded.

## Anti-goals

These would make the milestone a failure even if everything else works:

- **A capture dimmed or colour-shifted by the move.** Rust's PNG and PDF must carry the source
  colour space (Display P3 screenshots stay P3), and its output must match Swift's at the pixel.
- **Re-refining on the draw path.** Import refines seams once. The preview, PNG and PDF draw the
  saved geometry verbatim, including the user's repairs (`[GR-1]`, frozen geometry).
- **A green suite over a wrong stitch.** Parity is checked on full-resolution real fixtures, and
  stitches are looked at, not only asserted.
- **A relaxed known issue.** `cleanDownwardScrollStitchesIntoOneSegment` moves to Rust with the same
  assertion: a clean downward scroll plans as one chain. The `RealDevice/baidu-*` capture now fails
  to plan outright. It stays a tracked known issue linked to its log until a clean real capture
  replaces it.

## Decisions

- **Every new Stitch is one continuous chain, for every source.** This was decided in the migration
  spec and confirmed for broadcast and video: a recording with a fast-flick gap fails to stitch
  rather than saving a Stitch with a segment break. Retrying the same set fails the same way. The
  user can delete it and record again.
- **Gaps leave the saved Stitch** (my call). No new Stitch can contain one and older data is
  disposable, so the segment-break types in `stitch-core`, `stitch-store` and `stitch-bridge`, the
  Repair queue's gap findings, and their wording in `CaptureCondition` and `CaptureFinding` are
  removed.
- **Order strategy by source**, as in the migration spec: Photos and broadcast recover order from
  overlap and fall back to input order (marking the order as assumed). Video trusts decode order.
  The chain check applies after any fallback.
- **One delivery, three steps that each leave the app working**, reviewed as one design.
  Saving depends on planning: step 2's single plan-and-save call needs step 1's planner. Drawing
  depends on neither and can be built alongside them.
- **The Rust planner is the authority** (my call). Parity with `BatchStitcher` is evidence, not a
  gate that keeps `BatchStitcher` alive. A fixture that differs is investigated and either fixed in
  Rust or recorded as an intended difference. No source keeps a Swift planner.
- **Colour stays an Apple adapter job** (my call, keeping today's behaviour). Swift converts with
  CoreGraphics when it stages a set, so every Source image set and Stitch has one colour space, and
  Swift supplies the sRGB matching input Rust plans from, as `RustPhotoPlanner` does today. Rust does
  no colour management: it copies pixel bytes and tags the output with the set's ICC profile.
- **Home opens on the newest item, whatever it is.** After a failed broadcast or import, Home shows
  that Source image set rather than an older Stitch. It shows one line saying the frames do not form
  one continuous scroll, with Delete and Record again. The return-home promise ("what did I get?")
  then holds for failures too.
- **The design system changes with the code.** `design-system/` loses the gap mark, gap findings and
  the `gap` status note, and gains the Source images states (on Home, in the Library and in the UI
  kit). It is the source of truth, so it is edited first and the Swift UI follows it. Republishing to
  claude.ai/design waits for the user's go-ahead.
- **Swift writes pixels, Rust writes records** (my call). Swift decodes images (ImageIO,
  AVFoundation, ReplayKit hand-off) and writes them as raw pixel files with their ICC profile. Rust
  writes the Source image set's record, the Stitch and every later change, and performs deletion.
  Swift never reads or writes a store record file. It receives typed snapshots across the bridge.
- **A visual check without a CLI** (my call). Until the Rust CLI exists, the Rust fixture tests save
  each rendered PNG when an environment variable names a folder (for example
  `SEAMLY_DUMP_RENDERS=/tmp/renders`), and save nothing otherwise. This is a test feature, not a
  command-line interface.

## The three steps

### 1. One planner

- Generalise Rust's Photos planning into one planning use case that takes a saved Source image set
  and its order strategy. Video and broadcast imports call it. `planPhotos` becomes that use case
  with the Photos strategy.
- Generalise Swift's `PhotoSourceStore` and the Source images Library entry (`SourceImagesScreen`)
  to video and broadcast sets. A broadcast import moves the extension's keyframes into a Source
  image set and plans it. A video import does the same with the frames Swift selected.
- For this step only, Swift still writes the Stitch from the returned plan, as Photos does today.
- **Parity before retirement.** On the `Recordings/`, `RealDevice/` and `Screenshots*/` fixtures,
  wherever `BatchStitcher` produces one continuous chain, Rust must match its frame order, fallback
  flag, frozen seam offsets and bar extents. Where `BatchStitcher` produces segment breaks, Rust
  either returns a disconnected failure or finds a continuous chain `BatchStitcher` missed. The
  Photos planner's `alternative_chain` search can do this, and only for sets of 20 frames or fewer.
  A chain found that way must be looked at before it is accepted. Broadcast and video sets often
  exceed 20 frames, so check that planning stays consistent across that limit. Record every intended
  difference in the decision log, with the fixture that shows it.
- Then delete `BatchStitcher`, `stitch-cli`, `stitch-harness`, and any StitchKit type whose only
  consumers were these. Keep what the extension still uses.

### 2. One writer

- Rust saves the Source image set's record after Swift has written its pixel files. A single Rust
  call plans the set, refines seams once, and saves the Stitch atomically, then returns the
  snapshot.
- Rust deletes Stitches and Source image sets. All saves and deletes of one item are serialised
  inside Rust, across windows in the process.
- `MediaImporter`'s publication, the App Group import's resolve-and-freeze, and `DebugSeed` all
  publish through Rust. `DebugSeed` stays a single `#if DEBUG` launch argument that produces a
  deliberately misaligned two-keyframe Stitch. It must reach that through Rust, not by writing a
  file.
- Retire `StitchStoreCoordinator`'s publication gate, `SharedManifestContractTests`, the golden
  `swift-manifest.json` and its regeneration variable, and the "manifest is a shared contract"
  section of `CLAUDE.md`. `StitchSession` keeps only what the App Group hand-off from the extension
  and the in-memory projection of a snapshot need.

### 3. One renderer

- Rust draws from the saved geometry: a display preview no taller than 4096 px, a full-resolution
  PNG written to a file, and a paginated PDF written to a file. All of them use hard cuts, the
  bars and trim as saved, and the source colour space.
- Swift shows the preview and hands the files to the share sheet, Photos and the clipboard.
- **Parity before retirement.** On the same fixtures, Rust's full composite must equal Swift's
  `Compositor` output pixel for pixel (same width, height, colour space and bytes), and the PDF must
  have the same page count and page sizes. Look at the rendered PNGs before trusting the result.
- Then delete `Compositor` and `StitchAssembler`'s drawing.

## Constraints

- **The broadcast extension's ~50 MB ceiling and its code are untouched.** It links `StitchBridge`
  today without importing it. Remove that link (my call), so the PNG and PDF crates never reach the
  extension's binary.
- **Drawing must not hold the full composite in memory twice.** The PDF is drawn strip by strip, as
  `Compositor.writePDF` does today, and the PNG should stream rows rather than build one huge
  buffer where the encoder allows it.
- **Errors keep the existing rules.** Every Rust failure reaches Swift as a typed error. Swift logs
  the raw error to `Diagnostics` and shows only `CaptureCondition`'s sentence. No silent fallbacks:
  `makeProxy`'s fall-back-to-full-res behaviour does not carry over, and a preview that cannot be
  drawn is an error.
- **The async bridge rules carry over**: one typed method per use case, Rust owns scheduling, and
  cancellation goes through an explicit token (BoltFFI 0.32.1's cancel/poll race).
- **Xcode Cloud** must still build from a bare clone through `ci_post_clone.sh`.
- Both iOS simulator and device builds link artifacts produced from the same Rust source.

## Left to the builder

- The store's on-disk layout and record format, now that Rust is the only writer of records.
- The pixel file format, provided it keeps frame identity, the ICC profile and dimensions.
- The PNG and PDF crates, chosen for colour-profile support and streaming. Check licences.
- How the Repair UI's join crops (two full-resolution frames either side of a join) are loaded:
  read by Swift from the pixel files, or drawn by Rust.
- Exactly which StitchKit files are deleted, by tracing their remaining consumers.
- How `DebugSeed` reaches its misaligned geometry through Rust.

## Approaches considered

- **Planning, then saving, each as its own milestone, with drawing after** (originally
  recommended). Smallest reviews, but two planners and two writers would survive longer.
- **Planning and saving together, drawing later.** One fewer pass, but leaves Swift's drawing in
  place, which the CLI would need first.
- **All three in one milestone, built in three working steps** (chosen). The user wants every
  reason addressed at once. The steps keep each parity check separate.
- **Drawing first.** Rejected: the two planners and two writers stay, and drawing alone does the
  least to simplify the code.
