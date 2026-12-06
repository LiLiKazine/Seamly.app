# Rust migration and domain-driven design

## Intent

Move Seamly's product and image-processing logic from Swift to Rust and organize it around recording and stitching. The iOS app comes first. The same core should eventually serve other platforms and a standalone CLI. Normal iOS workflows carry forward. Seamly is pre-release, so data from earlier builds is disposable in future milestones.

## Approaches

1. **Incremental port directly into Rust domain modules.** Define the shared contract, then build and compare one end-to-end import path before switching the rest. The Rust and DDD tracks can proceed in parallel against that contract. This is the proposed approach.
2. **Reorganize Swift first, then port.** This lets the existing Swift app validate the domain structure end to end. It requires touching the same logic twice and delays testing the platform boundary.
3. **Replace the engine in one cutover.** This shortens the period with two implementations in the tree. It couples the first release to changes in planning, rendering, persistence, repairs, and ReplayKit capture.

## Domain model

Start with one Cargo workspace. Put the portable domain and application use cases in one core crate with clear modules. The iOS bridge is its first consumer.

### Recording and stitching lifecycle

1. **Recording.** A completed live recording is saved as a playable video. Imported video can enter the workflow at the recording stage. The video remains available for frame extraction and re-extraction until the first stitch from it is saved.
2. **Source images.** Frames extracted from a recording and images selected from Photos converge here. A Photos-only import starts at this stage. A saved source image set appears in the Library as Source images before a stitch exists. The set survives a failed stitch attempt and an app restart, so users can reopen it and retry without selecting or extracting the images again. The initial workflow retries the saved selection as-is. Editing the selection is a later capability.
3. **Stitch.** A new stitch can be saved when all source images form one continuous overlap chain. Uncertain joins can be flagged for review. Once saved, the stitch replaces the corresponding Source images entry in the Library. It keeps access to the source images for repair and export.

Library entries use their item type, such as Recording, Source images, or Stitch, and a status when it explains what happened or what the user can do next. For example, a Source images entry can show Ready to stitch or Stitching failed.

Before the first stitch is saved, re-extracting frames produces a new source image set. A failed stitch attempt leaves the recording available for another extraction. After the first stitch is durably saved, discard Seamly's copy of the source video and remove its Recording entry from the Library. The stitch retains access to the source images it needs for editing, rendering, and export. For imported videos, cleanup applies only to Seamly's copy.

If a live broadcast ends unexpectedly before finalizing, discard the partial video and any staged frames. That attempt creates no saved recording or Source images entry. An imported video starts from an existing file. An unreadable or corrupt file is an import failure.

Today the live extension checkpoints selected keyframes and can recover them after an interruption. Saving playable videos and discarding interrupted broadcasts describe the target live Record workflow for a later milestone.

### Shared language

The [Seamly domain glossary](../../domain-glossary.md) is the source of truth for the terms used in this design.

### Candidate domain boundaries

| Area | Owns |
|---|---|
| **Acquisition** | Broadcast lifecycle, saved recordings, and source image sets in selection or extraction order. It owns frame selection, safety cue decisions, checkpointing and finalization, and source video cleanup after an interruption or the first saved stitch. |
| **Stitching** | Takes a saved source image set and determines stitch order and geometry. A saved stitch owns its ID, frozen seams, measured bars, user overrides, and trim. It also preserves any gaps recorded in the saved geometry. It validates changes to its own geometry and keeps access to the input images. |
| **Application workflows** | Coordinate imports, retrying a stitch with the saved images, saving stitches, guided repair, and export through storage and media interfaces. Library presents item types and statuses drawn from those workflows. Review presents a stitch. |

SwiftUI owns presentation state, navigation, zoom, gesture handling, accessibility, and localized wording. Thin Swift adapters remain responsible for Apple capabilities after the migration. They handle ReplayKit callbacks and buffer access, Photos selection and permissions, decoding via ImageIO and AVFoundation, Photos and clipboard destinations, the share sheet, system feedback, and App Group directory lookup and notification delivery.

Rust owns frame sampling and selection, capture and recovery policy, stitch planning and rendering, repair rules, persistence, and the contents of export artifacts. For repair, Swift converts a drag in screen points into a requested change in source pixels. Rust determines the legal range and applies and saves the edit. Rust returns stitch snapshots and typed outcomes for Swift to present. The Rust core uses platform-neutral pixel buffers, metadata, paths, and errors so another platform can supply its own adapters.

### Photos import use case

1. **Save source images.** The Photos adapter supplies the selected images in picker order. Acquisition saves that ordered set for the user to reopen and retry.
2. **Plan the stitch.** Stitching reads the saved set, attempts overlap-based ordering, and freezes the geometry for a successful plan. Every source image must belong to one chain in which each adjacent pair has usable overlap. An uncertain join can still count if it meets the overlap criteria. Evaluate the resulting chain after any fallback to picker order. Picker order remains a fact of the source image set.
3. **Save the stitch.** The application workflow persists the stitch with access to its input images. Once the save succeeds, the Library presents the Stitch in place of the Source images entry. A plan or save failure leaves the Source images entry available for retry.
4. **Show the result.** Preview rendering reads the saved geometry. A preview failure leaves the stitch saved and available to reopen.

For the Photos milestone, `planPhotos` moves planning and geometry into Rust while Swift performs the surrounding storage and rendering work. The lifecycle above describes the target workflow across those layers. Rejecting disconnected layouts is an intentional change from the current planner, which can return a layout with gaps.

#### Working model for Photos

| Concept | Responsibility |
|---|---|
| **Source image set** | Identifies the saved selection, its images, and their picker order. A retry reads that same selection. |
| **Stitch plan** | Describes how those same image identities are ordered and joined. It is the output of planning. A planning failure returns a reason the Library can present with the source image set. |
| **Stitch** | Identifies the saved result and owns its current geometry. It keeps access to its source images. Repair changes the geometry of this stitch, and preview and export read that geometry. |

The application workflow coordinates saving and publishing the Library entry. The source image set is visible while it is ready to stitch or a failure is retryable. A successful save publishes the Stitch in its place. The Library derives its display from that outcome.

Acceptance examples:

- If A overlaps B and B overlaps C in stitch order, the plan succeeds even when A and C share no pixels.
- If A and B overlap but C is isolated, the attempt fails and the complete source image set remains available. The same applies when the images form multiple disconnected chains.
- A continuous plan with a low-confidence join can be saved. The user can review that join on the saved Stitch.
- If the plan succeeds but saving the Stitch fails, reopening the Library still shows the source image set and lets the user retry.
- If the Stitch is saved and preview rendering fails, reopening the Library shows the saved Stitch. Rendering can be retried using the saved geometry.

## Native bridge

Use **BoltFFI-generated Swift bindings** for a small API with one typed method per use case. The first method is `planPhotos`. Later methods such as `openStitch`, `applyRepair`, and `exportStitch` return their own typed results and errors. Each method represents a complete operation. For example, `applyRepair` will validate and save the edit and return the updated stitch snapshot in one call. The bridge translates these boundary types to the portable core's types. A single Protobuf dispatcher was considered for sharing a serialized command contract across clients. The typed API keeps the operation and its result paired in the language bindings and avoids maintaining a separate command schema for this migration.

Expose each native-facing business use case as an async Rust method through BoltFFI. The native caller supplies inputs and awaits the result. Rust owns scheduling and cancellation behavior, including for separately scheduled CPU work. Photos planning uses an explicit Rust cancellation token because BoltFFI 0.32.1 can race cancellation with a pending poll in its generated Swift bindings. Swift awaits the binding in an independent task and forwards cancellation through the token. Rust skips canceled queued work and discards the result of canceled work that was already running. CPU-heavy planning runs on a Rust background thread. Swift presents the result if the import is still current.

An async job uses owned bytes or references to saved inputs kept available until the job finishes. Photos planning uses saved image files. This route matched the plan of the owned-bytes route and used less peak memory on the measured full-resolution fixture.

Live frame transfer is a synchronous adapter call scoped to the ReplayKit buffer loan. When live frame processing moves to Rust, Swift locks the pixel buffer, calls Rust, and unlocks it on return. The call supplies byte length, dimensions, row stride, pixel format, and the agreed alpha, color, and orientation conventions. Rust validates the layout, reads the borrowed pixels during the call, and owns any pixel data it retains. Measure the time spent in the callback and peak memory on a physical device before cutting over. ReplayKit remains responsible for the native recording lifecycle callbacks. Each process has its own bridge instance, and the existing App Group files carry the handoff.

Use BoltFFI's Apple packaging command to generate the XCFramework and Swift package. Device and simulator builds link artifacts produced from the same Rust source.

## Shared contract

- The completed Photos milestone kept the `stitch-session.keyframe-chrome.v1` format and `sessions/<UUID>/` layout. Future slices may change the format or layout without migrating data from earlier builds. In each build, Swift and Rust must agree on their shared files and preserve frame identity, color information, and atomic saves. Recording checkpoints and editable Stitches have separate domain types.
- Broadcast and Photos try to recover order from overlap and fall back to input order if recovery cannot form one chain. Successful fallback plans mark the order as assumed. Video trusts decode order. New stitches require a continuous chain regardless of the order strategy. A finalized recording imports at most once, and a failed import of a finalized recording can be retried. A recording still in progress stays available to the extension. While the existing keyframe-only broadcast path is in use, preserve its interrupted-session pickup behavior.
- Preserve stored seams, gaps, and bar edits. Import refines geometry once. Preview and export render the saved result, including any subsequent repair, without running seam refinement again.

## First milestone

The Rust track establishes the workspace, bridge and build integration, then ports Photos planning and seam refinement. The DDD track defines the acquisition and stitching contracts and adds any characterization cases missing from the Swift behavior baseline. The tracks converge when the iOS Photos picker routes to Rust. On success, `planPhotos` returns the stitch order, frozen seams, bar measurements, and the fallback flag. A disconnected source set produces a typed failure. Input indices identify frames so Swift can map the result back to its existing manifest, storage, and renderer. Both app and extension must build with the bridge available. ReplayKit frames continue through their existing path in this milestone.

This milestone includes saving Photos selections before planning, showing saved source image sets in the Library, and retrying stitching with the same selection. Swift handles the surrounding persistence and Library presentation during this milestone. The Library replaces the Source images entry once the Stitch is saved. Source selection editing comes later.

Check the bridge with an iOS simulator build and a device-target build. Exercise the app import through its normal entry point. Verify that a failed planning or save attempt leaves a Source images entry, that the entry can be reopened and retried after an app restart, and that a successful save replaces it with a Stitch. Use the existing Swift harness for planning parity, the app's Swift assembler for frozen seam parity, and full-resolution screenshot fixtures for both. For continuous plans, compare frame order, the fallback flag, seam offsets, and bar extents. Exercise disconnected fixtures against the new failure rule. Account for generated IDs and timestamps in comparisons. Check that existing stitches, including those with gaps, can be read and rendered, and inspect the pixels of representative output.

## Remaining cutovers

Move stitch persistence, compositing and export, repair rules, and video import into Rust in reviewable slices. Before cutting over the live Record workflow, verify that completed recordings are playable until the first stitch is saved and interrupted broadcasts discard staged data. Check memory, latency, and sustained capture on a physical device. Retire superseded Swift logic once its replacement passes the relevant parity checks.

The implementation plan can choose the Xcode build integration and codec dependencies after checking deployment and portability requirements. A standalone CLI and additional platforms are future consumers of the Rust core. Their commands, adapters, and distribution can be designed when those projects start.
