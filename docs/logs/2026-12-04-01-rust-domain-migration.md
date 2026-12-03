# 2026-12-04-01: Rust migration and Photos milestone

**Status:** Decided

## Context

Seamly is moving application and image-processing logic into a portable Rust core. Swift will continue to own the iOS interface and Apple framework adapters. The first milestone needs an end-to-end migration that can be checked against the existing Swift stitcher.

## Options

| Decision | Chosen | Other approaches considered |
|---|---|---|
| Migration sequence | Port Photos planning directly into the Rust domain model and integrate it with the existing Swift app. | Reorganizing Swift first would move much of the same logic twice. An engine-wide cutover would tie the first release to changes in rendering, persistence, and live recording. |
| Bridge contract | Expose one typed, async method per native-facing use case. Rust schedules the work. | One Protobuf dispatcher would add a shared wire schema. Swift-owned scheduling would be simple for the first method and would leave scheduling policy with each future native client. |
| Binding generator | Use BoltFFI for Swift bindings, Apple packaging, and cancellation forwarding. | UniFFI supports the typed async API and has a longer production track record. BoltFFI provides the Apple package build and Swift cancellation forwarding directly. |

## Decision

Ship Rust Photos planning alongside a Library flow that preserves source images for retry. A successful plan connects every selected image in one overlap chain. A low-confidence join can still be saved for review.

## Rationale

Photos import lets the team verify geometry against existing Swift behavior while the current renderer and storage format remain usable. Saving the inputs first gives disconnected selections and failed saves a recovery path. The typed bridge expresses each use case directly and gives future native clients a shared Rust execution policy.

## What changed

- Added the [domain glossary](../domain-glossary.md).
- Recorded the lifecycle and native boundary in the [migration design](../superpowers/specs/2026-12-03-rust-domain-core-design.md).
- Added the [Photos milestone plan](../superpowers/plans/2026-12-04-rust-photos-milestone.md) for the parallel Rust and Swift work.

## What was discovered

- The current planner can return disconnected layouts. The new rule rejects those layouts for new Photos stitches and preserves readability of existing stitches with gaps.
- Awaitable business operations and live frame transfer have different lifetime needs. The planned ReplayKit adapter borrows frame pixels within the callback. The Photos comparison between owned bytes and saved inputs remains implementation work.
- BoltFFI benchmark results were evaluated as bridge measurements. Seamly's own geometry parity and peak memory will be checked with full-resolution inputs.
- The Rust pixel layer matches the Swift harness on the full-resolution `IMG_1863` to `IMG_1864` pair. Both implementations produce a 640-by-64 profile, a coarse offset of +418 rows, and the same masked overlap accounting.
