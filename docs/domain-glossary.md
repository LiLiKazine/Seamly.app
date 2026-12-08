# Seamly domain glossary

Use these definitions in discussions, design specs, code, and tests. The [recording and stitching lifecycle](superpowers/specs/2026-12-03-rust-domain-core-design.md#recording-and-stitching-lifecycle) describes the lifecycle rules and when they apply.

| Term | Meaning |
|---|---|
| **Broadcast** | A live screen-recording attempt started in Seamly. It can finish and produce a Recording or end unexpectedly. |
| **Recording** | A playable source video from a completed broadcast or a video import. It can be used to extract source images until the first Stitch from it is saved. |
| **Source image set** | The saved still images supplied to stitching, in their original selection or extraction order. A re-extraction creates a new set. If its images do not form one continuous overlap chain, the set is kept as failed until the user deletes it. |
| **Stitch plan** | The computed order and geometry that describe how source images fit together, including seams and screen bars. A successful plan connects every source image into one continuous overlap chain. Joins may still be flagged for review. |
| **Stitch** | The saved stitched result the user can reopen, repair, and export. It retains its current geometry and access to its source images. |
| **Repair** | A saved adjustment to an existing stitch. The stitch keeps its identity. |
| **Export** | An image or PDF produced from the stitch's current geometry. |
