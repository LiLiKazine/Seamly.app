# Seamly

An iOS app that stitches overlapping screenshots into a single seamless long screenshot —
filling the gap where iOS has no scrolling-screenshot capture outside Safari. On-device
only, no accounts, no uploads.

## Status

**The pipeline is built and works end to end.** Live ReplayKit broadcast capture, video
import, photo import, order recovery, stitching, and export (Photos / PNG / PDF /
clipboard) all ship. `README.md` is now an accurate description of the code, not a spec —
trust it.

**The UI is now built to `design-system/`** (`docs/logs/2026-08-20-paper-interface.md`).
Direction **Paper**; IA **return-home**. Four screens and two sheets:

- **Home** opens on the most recent capture, because the common launch context is "I just
  stopped a broadcast — what did I get?" A dock carries Record / From Video / From Photos.
- **Library** lists every capture, and grids them at regular width. Diagnostics is behind
  its overflow.
- **Review** is the capture at length, with a margin rail at regular width.
- **Repair is a queue** (`Features/Repair/RepairQueueView.swift`, `RepairQueueModel.swift`):
  the capture enumerates its own problems and asks about them one at a time — seams and
  bars — with a wide affirmative answer, because most flagged seams turn out fine and
  the common case must be one tap. Numeric steppers live behind an explicit *Adjust
  manually* path. That is a narrow secondary affordance, **not** a return of the old
  `EditView` form, which was a test harness rather than a design.

This puts the pipeline's own words on screen (`UNCERTAIN SEAM`, `dy +420 px`), which
supersedes `docs/superpowers/specs/2026-08-17-guided-repair-design.md` — it rejected
per-seam and per-bar controls and kept "seam", "chrome", "confidence", "offset" and
"segment" off the screen entirely. **That earlier prohibition no longer holds.**

Repair saves through Rust, like every other write to the app store: `RepairQueueModel` →
`CaptureModel.applyRepair` → Rust `stitch-store`, one batch at Done against the revision the
queue opened. Review and the queue open the Stitch fresh through `CaptureModel.openStitch`
before offering anything actionable, and the queue resolves its start finding by
`Finding.Target`, not by number. `CaptureModel.update(_:)` (the old Swift whole-manifest write)
is gone.

**Some things about that UI are load-bearing and easy to break by accident:**

1. **`CaptureGeometry` is the one coordinate space.** The margin marker, the rule on the
   sheet, the image and the scale bracket all resolve from a single `scrollY` in a single
   `GeometryReader`, so there is nothing for them to drift relative to. Do not add a second
   source of scroll position, and note that `CaptureView`'s overlay must stay
   `alignment: .topLeading` — at the default `.center` every mark is displaced by half the
   viewport/content difference, which looks plausible until the capture is long.
2. **`SeamlyColor.sheet` is fixed white in BOTH themes**, and `seamConfident` is fixed ink.
   A capture must never be dimmed at night. Do not "fix" either into a semantic colour.
3. **Never fade `BroadcastPickerButton` to hide it.** SwiftUI does not route touches into a
   near-transparent `UIViewRepresentable` host, and its cutoff is far above UIKit's documented
   0.01 alpha floor. A `.opacity(0.02)` on it shipped a Record button that swallowed every tap
   while `window.hitTest` still returned the picker's private `UIButton` and XCUITest still
   called it `isHittable` — so both dock UI tests stayed green over a dead button. `CaptureDock`
   now stacks the picker *underneath* an opaque slab with `allowsHitTesting(false)` on the
   covers. A `#if DEBUG` guard in `BroadcastPickerButton` trips if it is ever faded again
   (`docs/logs/2026-08-22-02-record-button-dead-tap.md`).
4. **`--icon-field` / `--icon-join` are theme-stable too**, for the same class of reason.
   The app icon ("Ruled, three uneven" — `docs/logs/2026-08-22-app-icon.md`) is ink-dominant
   by construction: paper joins over an ink field. `--ink` and `--paper` both flip in the dark
   scope, so building the mark on them inverts it at night and the joins become cuts in a
   sheet. Only the accent changes appearance, and `--mark-flag` does that by itself. Do not
   "tidy" them into `--ink`/`--paper`.
5. **The extension needs its own copy of the icon, and `make-app-icon.swift` writes both.**
   The broadcast picker's row is the *extension's* row. An appex with no icon does not borrow
   the app's current one — iOS resolves a fallback once, caches it per extension bundle id, and
   an iconless appex has nothing whose bytes ever change to invalidate it. That shipped a picker
   still showing the pre-Paper gradient while the Home Screen was correct. Once a device has
   cached that fallback, **only a reboot clears it** — a delete + reinstall does not, because the
   rendition lives in a system-wide cache keyed by bundle id + version and the version has never
   been bumped. Do not delete `SeamlyBroadcast/Assets.xcassets` or its
   `ASSETCATALOG_COMPILER_APPICON_NAME`; the catalog cannot be shared with the app's because
   target membership follows the folder (`docs/logs/2026-08-22-03-broadcast-extension-icon.md`).

One known issue is tracked as a test, not hidden:

- The dense live-frame regression oracle still needs a real capture; the existing device
  fixtures (`RealDevice/baidu-*`) come from a *broken* capture with fast-flick gaps, and the
  planner cannot chain them as one clean downward scroll —
  `docs/logs/2026-07-05-03-real-frame-orientation-and-signal-fix.md`. It is
  `baidu_clean_downward_scroll_plans_as_one_chain` in `stitch-core/tests/source_planning.rs`,
  marked `#[should_panic]` over the unchanged one-chain assertion (and `#[ignore]`, like every
  real-fixture Rust test: run them with `cargo test … -- --ignored`).

Do not "fix" this by relaxing the assertion. If you make it pass legitimately, remove the
`should_panic` and say so.

Closed since: the old Swift planner (`BatchStitcher`) mis-scoring scroll direction on
image-heavy content (issue #2) — the video tier now stitches into one continuous segment. Its last break was blamed on an
"unmatchable" fixture keyframe for two cycles; the real cause was `OffsetMatcher` discarding
large offsets, `docs/logs/2026-08-08-02-masked-overlap-floor.md`.

## Design

`design-system/` is the **design source of truth**: tokens, 20 components each with a
`.d.ts` contract and a `.prompt.md`, guideline cards, and a live click-through UI kit
covering six screens in both size classes. Also published at
[claude.ai/design](https://claude.ai/design/p/f9e8831d-2cc1-4513-9cf0-aea67fd27259).
The shipped UI is built to it. Where the two ever disagree again, **the design is the
intent and the code is history.**

- **Direction: Paper.** The capture is a sheet lying on a desk — warm light ground,
  square-cornered sheets, depth from rules rather than shadow.
- **The load-bearing rule.** On a light ground a thin rule over white captured content is
  easy to miss, so the mark on the sheet stays quiet and *findability lives in the margin*,
  where the ground is always paper and contrast is guaranteed whatever was captured.
- **IA: return-home.** The app opens on the most recent capture, because its most common
  launch context is "I just stopped a broadcast — what did I get?"
- **Repair: a queue.** The capture enumerates its own problems and asks about them one at
  a time, rather than the user hunting a 15 000 px image.
- `design-system/swiftui/SeamlyTokens.swift` — token port, typechecks under Swift 6
  against the iOS 26 SDK. `FEASIBILITY.md` beside it records what does **not** port:
  line-height is a multiplier in CSS but additive leading in SwiftUI, `.tracking()` does
  not scale with Dynamic Type, and the CSS breakpoints should be replaced by
  `horizontalSizeClass` rather than translated.

Colour tokens are contrast-solved against the ground, not picked by eye; every token
clears 4.5:1. If you change one, re-check it.

## Architecture

Four parts: the Rust workspace (`Seamly/Rust/crates/`, **the one core** — it plans every
source, writes every record, and draws every preview, PNG and PDF), `StitchKit` (local SwiftPM
package: frame selection, keyframe I/O and the App Group store the extension shares), `Seamly`
(SwiftUI app) and `SeamlyBroadcast` (Broadcast Upload Extension). The extension and the app hand
off through an App Group container. The extension does **not** link the Rust bridge.

**One planner, one writer, one renderer.** There is no second implementation of any of them in
Swift, and none should be added: `BatchStitcher`, `Compositor`, `stitch-cli` and
`StitchAssembler`'s geometry and drawing were retired by
`docs/logs/2026-12-08-01-rust-one-core.md`. A saved Stitch is **one continuous chain** — segment
breaks (gaps) no longer exist; frames that don't chain leave a failed Source image set instead.

### The invariant that matters most

**The extension banks frames; the app derives all geometry.**

`SeamlyBroadcast` profiles each frame, banks a keyframe when the view has scrolled far
enough, writes raw BGRA bytes, and appends a manifest entry. It computes **no** order, **no**
seams, **no** chrome measurements. All of it is derived from the keyframes at import, when the
app adopts them as a Source image set and Rust plans it (`plan_source`, strategy
`RecoverOrInputOrder`); the extension's manifest is only a list of frames.

This is a deliberate reversal of the original streaming design (a live tracker in the
extension lost lock and produced nothing). If you find yourself adding geometry computation
to `SampleHandler`, that's the wrong side of the boundary — put it in `stitch-core`'s planner,
where it has the whole frame set, can be re-run after a fix, and is testable off-device.

The extension is also under a hard **~50 MB** footprint ceiling: hold at most one frame,
`autoreleasepool` per frame, keep everything else 1-D, and never add an encoder or a GPU
`CIContext` to the hot path.

### Rust owns the app store

Rust (`Seamly/Rust/crates/stitch-store`, reached through `stitch-bridge` and
`Core/RustStitchService`) is the **only writer** of the app's own container. It adopts the frames
Swift stages as a Source image set, plans and saves the Stitch it becomes, lists the Library,
deletes, opens, and saves repairs — and it orders every save and delete of one item across every
window with its own per-item lock. Swift's part:

1. **Swift writes pixels, never records.** `SourceImageStore` writes raw frames (and an sRGB
   matching copy when the set is not sRGB) into `<app>/staging/<uuid>/`, then hands the folder to
   `StitchServicing.adoptSourceSet`, which writes `record.json` and moves it into
   `source-images/`. A Stitch's `manifest.json` is only ever written by Rust. The App Group is the
   extension's store and keeps Swift's `SessionStore`; the app reads it and removes what it adopted.
2. **Everything goes through `StitchServicing`** — `listLibrary`, `stitchSource`, `delete`,
   `openStitch`, `applyRepair` (one batch against the revision it opened), `renderPreview`,
   `exportPNG`, `exportPDF`. Never rewrite or remove anything under `sessions/` or
   `source-images/` from Swift.
3. **Swift places nothing by its own rule.** Every opened Stitch carries Rust's layout
   (`OpenedStitch.placement`, `Core/Placement.swift`), and the margin marks, findings and image all
   resolve from it. A Stitch Rust cannot lay out (a missing seam, no `profile.icc`) is reported
   unreadable rather than drawn with a guess.

Rust publishes a Stitch in one rename, so an open never sees one half-written. Within a window,
`CaptureModel` runs a Stitch's opens and repairs one at a time so their results adopt in order.

`stitch-store`'s `manifest.rs` still keeps `StitchSession`'s Codable encoding and rejects unknown
keys, because a save rewrites the whole file. Change both together, with the fixture
`Seamly/Rust/crates/stitch-store/tests/fixtures/manifest.json`.

### Stitching approach

No Vision. `VNTranslationalImageRegistrationRequest` is *not* used — its global registration
is corrupted by fixed chrome and isn't pixel-exact. Instead:

Planning is `stitch-core` (`planning.rs` with `profile.rs`, `matching.rs`, `bars.rs`,
`refinement.rs`). It reduces every row of a small sRGB rendering to a short vector of BT.601 luma
samples (a **row signature**), scores candidate offsets by variance-weighted MAD over those
signatures, derives each frame's bars (chrome) from a same-screen static-row signal plus aligned
seam residuals, and freezes each seam with a ±16 px full-resolution search — at planning time
only. Matching and refinement use asymmetric masks when adjacent frames have different chrome.
The order strategy follows the source: `AnyChain` (Photos — picker order means nothing),
`RecoverOrInputOrder` (broadcast), `InputOrder` (video). `render.rs` then draws the saved
geometry exactly — user overrides over automatic bars, **hard cuts**, never feathered — and
`export.rs` writes the PNG and the paginated PDF in bands, tagged with the Stitch's own ICC.

Swift's `VerticalProfile` / `OffsetMatcher` / `ChromeStaticRowDetector` remain in `StitchKit`
only to *select* keyframes (has the view scrolled far enough?) in the extension and from video;
they decide nothing that is saved.

Two conventions are load-bearing, each paid for with a real bug (see `DECISIONS.md`):

1. **Profile row 0 is the image's top row, and a downward scroll yields positive `dy`.**
   There is no compensating flip anywhere. Do not add one.
2. **Row *signatures*, not row means.** A per-row mean alone collapses to a near-tie between
   a real scroll and its mirror on feed content — that shipped an inverted sign for three
   fix cycles.

## Tech decisions

- **iOS app, SwiftUI, Swift 6 language mode** for the app, extension, and `StitchKit`.
  No UIKit unless a capability is unavailable in SwiftUI (`BroadcastPickerButton` is the
  legitimate exception — `RPSystemBroadcastPickerView` has no SwiftUI equivalent).
- **Swift Concurrency over GCD.** `async`/`await`, `Task`, structured concurrency — not
  `DispatchQueue`. Pixel work goes off the main actor via `Task.detached` with `Sendable`
  boundaries; see `CaptureModel`.
- **Actors / `@MainActor` over locks.** `CaptureModel` is `@MainActor @Observable` and is the
  single source of truth for captures. `StitchKit`'s types are `Sendable` value types.
- **Pure app-level types are `nonisolated`.** The app target sets
  `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so anything meant to be usable off the main
  actor (`CaptureCondition`, `CaptureFacts`, `ZoomState`, `Placement`, `SourceImageStore`)
  must say so. SwiftUI views must **not**.
- **Apple adapters use first-party frameworks.** Swift decodes (ImageIO, AVFoundation), and the
  app reaches Rust through BoltFFI (`stitch-bridge`). Generate its local Swift package before
  building the Xcode project.

## Error handling

**Never swallow errors silently.** A bare `try?` around the App Group import is exactly why
"coming back from a broadcast does nothing" shipped (`DECISIONS.md`, `[B4]`).

Don't: `try?` that drops the error · empty `catch {}` / `catch { return nil }` · masking
fallbacks like `?? someDefault` or `?? image`.

Do, in order of preference:

- **Propagate** with `throws` / `try` — most of `StitchKit` already does.
- **Handle at the boundary**: recover, surface it (`CaptureModel.importError`,
  `Capture.Phase.failed`), or log via `Diagnostics`.
- **Never show a raw error to a user.** `StitchKit`'s error types are plain `Error` enums, so
  `localizedDescription` bridges them to *"The operation couldn't be completed.
  (StitchKit.KeyframeIO.IOError error 1.)"*. Anything user-visible goes through
  `CaptureCondition.message(for:)`; the raw error still goes to `Diagnostics`.
- **Ignore explicitly and narrowly** when you must: catch it and comment why — e.g.
  `catch { /* best-effort cleanup; source already gone */ }`. If a reviewer can't tell the
  error was ignored *on purpose*, the handling is wrong.

The extension can't show UI and its container isn't reliably pullable over USB, so its errors
go to `Diagnostics` (unified log + a durable App Group file `DiagnosticsView` reads back).

## Commands

```bash
# Fetch the binary test fixtures — REQUIRED ONCE on a fresh clone, before any test run.
# They are GitHub Release assets, not committed; see "Fixtures" below.
scripts/fetch-fixtures.sh

# Generate the local Apple binding package before an Xcode build — and again after any
# change under Seamly/Rust, which the app links through it.
scripts/build-rust-apple.sh

# Rust workspace (Seamly/Rust/crates/*)
cargo fmt --manifest-path Seamly/Rust/Cargo.toml --all --check
cargo clippy --manifest-path Seamly/Rust/Cargo.toml --workspace --all-targets -- -D warnings
cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace

# StitchKit tests — the fast, primary loop (no simulator, no signing).
swift test --package-path Seamly/StitchKit

# One suite while iterating
swift test --package-path Seamly/StitchKit --filter OffsetMatcherTests

# Regenerate the app icon into BOTH appiconsets (app + broadcast extension). Parses the
# hexes out of design-system/tokens/colors.css, so the icon stays derivable from the design
# system — never hand-edit the PNGs, and never update just one of the two.
swift scripts/make-app-icon.swift

# Real-fixture Rust tests (planning parity over every real set, the baidu known issue) are
# #[ignore]d: they need the fetched fixtures and macOS ImageIO.
cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace -- --ignored

# Visual triage — run this before believing a stitch is correct. There is no CLI until the
# Rust one exists; RenderParityTests writes every fixture's Rust PNG and PDF into the folder
# SEAMLY_DUMP_RENDERS names (TEST_RUNNER_ passes it through xcodebuild), and nothing otherwise.
TEST_RUNNER_SEAMLY_DUMP_RENDERS=/tmp/renders xcodebuild -project Seamly/Seamly.xcodeproj \
  -scheme Seamly -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SeamlyTests/RenderParityTests test

# Build (simulator) — verified working
xcodebuild -project Seamly/Seamly.xcodeproj -scheme Seamly \
  -destination 'platform=iOS Simulator,name=iPhone 17' build

# App/UI tests
xcodebuild -project Seamly/Seamly.xcodeproj -scheme Seamly \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

**Launching with `-SeamlySeedMisalignedCapture` (`#if DEBUG` only) writes a deliberately
misaligned two-keyframe capture straight into app storage** (`Core/DebugSeed.swift`) — the only way
to reach guided repair from a UI test or by hand, since the real import paths are system pickers a
test cannot drive. This narrowly reverses Spec 1's "no test-only hooks in app storage" decision; it
stays a single explicit launch argument, not a general fixture mechanism (`docs/logs/
2026-08-18-02-guided-repair.md`).

**Launching with `-SeamlyLiveCaptureUnavailable` (`#if DEBUG` only) forces the dock into its
"live capture cannot work here" branch**, where the Record slab is replaced by a sentence naming the
import paths. The simulator has no recording service and is deliberately treated as *available* so
the dock UI tests keep touching the real picker, which leaves that branch unreachable there without
this argument (`docs/logs/2026-09-04-01-live-capture-availability.md`). The decision itself is
`LiveCaptureAvailability`, a pure enum; `LiveCaptureMonitor` only feeds it from ReplayKit.

All paths above are from the **repo root**. Note the nested layout: the root holds
`README.md`, `CLAUDE.md`, `DECISIONS.md`, and `docs/`; the Xcode project and the package
live one level down in `Seamly/`.

Day-to-day: open `Seamly/Seamly.xcodeproj`, select the `Seamly` scheme, set your development
team under *Signing & Capabilities*, ▶ Run. No API keys or configuration needed.

## Key locations

- **Frame picking and the extension's store:** `Seamly/StitchKit/Sources/StitchKit/`
  — `VerticalProfile`/`FrameProfile` (signal), `OffsetMatcher` (matching),
  `ChromeDomain`/`ChromeStaticRowDetector` (per-keyframe chrome + row signal),
  `KeyframeSelector`/`ScrollCaptureDriver`/`VideoKeyframeSource` (frame picking),
  `StitchSession`/`SessionStore`/`KeyframeIO`/`Diagnostics` (persistence),
  `AppGroup` (identifiers shared with the extension)
- **Rust (the core — start here):** `Seamly/Rust/crates/` — `stitch-core` (`plan_source` for
  every source, saved-Stitch model, repairable joins and repair rules, `render` layout and pixels,
  `export` PNG/PDF), `stitch-store` (Source image set adoption, stitching, Library listing, delete,
  manifest codec, open, atomic repair save, preview and export from a Stitch's folder; one lock per
  item), `stitch-bridge` (the BoltFFI surface `scripts/build-rust-apple.sh` packages for Swift)
- **App:** `Seamly/Seamly/` — `AppShell` (routing), `Core/` (`CaptureModel`,
  `RustStitchService` (every app-store call, through Rust), `SourceImageStore` (stages frames),
  `Placement` (Rust's layout, as Swift reads it), `StitchAssembler` (frame reads for the repair
  queue's join crops only), `Capture+Design`, `AppGroup+Observer`), `DesignSystem/`
  (`Tokens/SeamlyTokens`, `Components/` — 20 components in seven folders — plus
  `CaptureGeometry` (the one coordinate space), `CaptureView` (the shared capture surface),
  `CaptureFinding` (a capture's own problems, enumerated), `ZoomState`, and `CaptureCondition`
  — the *only* place pipeline facts and errors become English), and `Features/` (`Capture`,
  `Home`, `Library`, `Result`, `Repair`, `Import`, `Export`, `Onboarding`, `Diagnostics`)
- **Extension:** `Seamly/SeamlyBroadcast/SampleHandler.swift` — plus its own
  `Assets.xcassets` holding the app icon, which the broadcast picker needs and cannot
  inherit from the app
- **Tests:** `Seamly/Rust/crates/*/tests/` (planning, store, render, export) ·
  `Seamly/StitchKit/Tests/StitchKitTests/` (frame picking, I/O) · `Seamly/SeamlyTests/`
  (app-level import, repair, and `RenderParityTests`, which pins each fixture's render by digest) ·
  `Seamly/SeamlyUITests/`
- **Fixtures:** `Seamly/StitchKit/Tests/StitchKitTests/Fixtures/` — synthetic, `wikipedia.png`,
  `Example/`, `RealDevice/` (broadcast keyframes), `Screenshots/` (Photos-app screenshots),
  `Screenshots2/` (same, but with a live clock inside the bars), `Screenshots3/` (a large scroll
  step, and a bottom bar that *collapses* after the first shot), `Screenshots4/` (a very large
  scroll step — one pair overlaps only 4.6%), `Recordings/` (three untrimmed handheld screen
  recordings). The last five carry a `README.md` with ground truth and resolution — read it before
  measuring.
- **Why the code is like this:** `DECISIONS.md` + `docs/logs/` (one log per significant
  change) · `docs/superpowers/plans/` and `docs/superpowers/specs/`

## Testing

- Use **Swift Testing** (`import Testing`, `@Test`, `#expect`) — not XCTest, except
  `SeamlyUITests` (XCUIApplication requires it).
- Keep the stitching core pure and testable, and cover it with TDD before wiring up UI.
- Fixtures are read from disk — never the photo library. Bundled (`Bundle.module`) or
  source-relative `#filePath`, either is fine.
- **The binary fixtures are not committed.** They are hosted as assets on the `fixtures-v1`
  GitHub Release and fetched by `scripts/fetch-fixtures.sh`, which verifies each set's SHA-256
  against `Fixtures/manifest.json`. Every set's `README.md` — the ground truth — *is* in the repo
  and must stay there; only the pixels live outside. `wikipedia.png` is also still committed,
  because `Package.swift` declares it as a single-file resource and SwiftPM fails the whole
  **build** when a declared resource path is missing.
- **Adding a fixture set is a three-step change:** drop it in `Fixtures/`, write its `README.md`
  with raw-pixel ground truth, then re-cut and upload its tarball and update `manifest.json`.
  `FixturePresenceTests` fails if a set on disk is missing from the manifest — otherwise it would
  work here and be absent from every fresh clone.
- A missing fixture must **fail**, never skip. `FixturePresenceTests` is the single actionable
  failure for an unfetched checkout; do not add `withKnownIssue` or an early return to it.

**A green suite here has lied three times** — synthetic fixtures built upside-down cancelled out
a flip in `VerticalProfile`, and a later cycle passed at half resolution. Every real capture
shattered while the suite stayed green. So:

- Prefer **real pixels**. A green synthetic suite is necessary but not sufficient.
- Fixtures must be **full resolution** — a different downsample changes `rowScale` and so
  matching. (`RealDevice/youtube-*` is a documented exception — see its README.)
- For anything visual, render the output and **look at it** (`SEAMLY_DUMP_RENDERS`, above). A stitch can
  clear every structural gate — right order, no breaks, high confidence — and still be
  plainly wrong; the translucent-chrome bug did exactly that.
- When a test can't yet pass honestly, use `withKnownIssue` (Swift) or `#[should_panic]` on
  the unchanged assertion (Rust) with a link to its decision log. Never fake green.

## Gotchas

- **Deployment target is iOS 26.0.**
- **Test targets are on `SWIFT_VERSION = 5.0`** while the app, extension, and `StitchKit`
  are on 6.0 — so strict concurrency checking does not cover the Xcode test targets.
  `StitchKit`'s own tests *are* Swift 6.
- **Schemes are shared** (`Seamly`, `SeamlyBroadcast`), so `xcodebuild` works from a fresh
  checkout without opening Xcode first.
- **Xcode Cloud generates the Rust binding package itself.** `stitch-bridge/dist/apple` is
  gitignored, so a fresh clone cannot resolve packages until it exists.
  `Seamly/ci_scripts/ci_post_clone.sh` (beside the `.xcodeproj`, where Xcode Cloud looks for it)
  installs a minimal Rust toolchain and runs `scripts/build-rust-apple.sh`. Keep that script
  runnable from a bare machine: it is the only way CI gets the package.
- **Bundle ids:** app `io.github.lilikazine.Seamly`, extension
  `io.github.lilikazine.Seamly.Broadcast`, App Group
  `group.io.github.lilikazine.Seamly`. Signing needs your own team, and the app and
  extension must share the App Group or every capture silently produces nothing.
- **The App Group id and the Darwin notification name live in `StitchKit.AppGroup`** —
  one declaration each, used by both targets. The two `.entitlements` files still repeat the
  group id literally (entitlements are build config and can't reference Swift); those are the
  only remaining copies, and they must match `AppGroup.identifier` or every capture silently
  produces nothing (a wrong group id just yields `nil` for the container).
- **Target membership follows the folder.** The project uses **Xcode synchronized folder
  groups** (one `PBXFileSystemSynchronizedRootGroup` per target folder), so adding or deleting
  a source file needs no `.pbxproj` edit — but a file under `Seamly/` is app-only and one under
  `SeamlyBroadcast/` is extension-only. There is no shared app-level folder, so **code both
  targets need belongs in `StitchKit`**; that's why `AppGroup` lives there rather than in the
  app. App-only glue can still extend it (`Core/AppGroup+Observer.swift`).
- **Older logs say "Longshot."** That was the previous product name; it survives in
  `DECISIONS.md` and `docs/logs/` as historical record. The bundle ids are `Seamly`.
- **A stopped broadcast doesn't fire `scenePhase`** when stopped from Control Center, so the
  extension posts a Darwin notification that `AppGroup.startBroadcastFinishObserver()`
  bridges to `NotificationCenter`. The foreground scan is still the source of truth.
- **Display proxies are capped at 4096 px tall** (`render::PREVIEW_MAX_HEIGHT`, which
  `render_preview` box-averages down to). A GPU texture tops out ~16,384 px/side, so a full-res
  stitch cannot render as one texture — never bind a full composite to an `Image`; files go
  through `exportPNG` / `exportPDF`.
- **Landscape iPhone is unproven on screen.** `SeamlyLayout.isShort` moves the position scale
  under the sheet, and no automated run has ever photographed it: `XCUIDevice.shared.orientation`
  rotates the screenshot buffer but the app's window scene does not resize, so every landscape
  capture is portrait content rotated 90° on black — with or without test clones. The branch is
  self-consistent by inspection (`CaptureView.swift:85`, `:96`, `:106`), but rotate a device by
  hand before trusting it (`docs/logs/2026-08-20-paper-interface.md`).
- **The real-frame test tiers are slow** (several minutes for the package). Inherent to the
  fixtures, not a hang; use `--filter` while iterating.
- **`#expect` over `contains(where:)` / `allSatisfy` won't compile** — the macro loses the
  `rethrows` conversion and demands a `try`. Bind to a local first. Not a `SWIFT_VERSION`
  artifact; it reproduces in `StitchKit`'s Swift 6 tests too.
- **Rust's renderer never refines — it draws the manifest verbatim.** The ±16 px seam search
  happens once, when `stitch-core` plans a source; `render::layout` places every join at its
  stored `dy`. This is load-bearing for guided repair: a user's hand-aligned `provisionalDy` is
  exactly what gets drawn, with nothing re-searching around it. **Refinement must never move into
  the draw path** (`render`, `export`, `render_preview`, or anything run after `openStitch` /
  `applyRepair`) — it would re-center its ±16 px window on the user's own value and can silently
  move it, undoing a repair the next time the app opens. See
  `docs/logs/2026-08-18-01-frozen-geometry.md` and `[GR-1]` in `DECISIONS.md`.
- **Broadcast planning is quadratic.** `RecoverOrInputOrder` matches every ordered pair (about
  12 ms a pair on an M-series Mac, so 36 keyframes take ~15 s; a phone is slower). Video's
  `InputOrder` is linear, and Photos' `AnyChain` refuses more than 20 frames.
- **Pre-release items are removed when the Library lists.** `manifest.rs` rejects unknown keys,
  so a manifest still carrying `segmentBreaks`, and a set folder with Swift's old `source.json`
  and no `record.json`, can never be opened; `list_library` deletes exactly those two shapes
  rather than leave them invisible and holding their frames' space. Anything else unreadable
  (a missing seam, no `profile.icc`, damage) is reported and kept. There is no migration, by
  design (`docs/logs/2026-12-08-01-rust-one-core.md`).
- **A SwiftUI `.frame(w,h).clipped()` thumbnail can still report an inflated tap/accessibility
  frame.** `.clipped()` only affects painting; without an explicit `.contentShape(Rectangle())`,
  the hit-test and accessibility geometry follow the *unclipped* content's own render size. This
  bit `HomeView`'s recents thumbnail for exactly this reason — see `docs/logs/
  2026-08-18-02-guided-repair.md`, "What Was Discovered." Any new fixed-box image thumbnail
  needs `.contentShape(Rectangle())` alongside `.clipped()`, not instead of it.
