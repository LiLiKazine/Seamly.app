# 2026-12-08-01: One Rust core — planning, saving and drawing

**Status:** In progress (Phase 0 done)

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

## What Was Discovered

- A failed set offers no "Retry": the same frames plan the same way, so retry would be a button
  that cannot help. "Choose again" covers video as well as Photos, since both start in a picker.
- At regular width a 3:5 plate would promise an image that does not exist, so Source image sets
  are rows above the grid rather than grid cells.
