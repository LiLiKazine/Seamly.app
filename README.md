# Seamly

**Capture beyond the screen.** Seamly turns a scroll into a single, seamless long
screenshot — of *any* app. Start a capture, scroll through the content you want, stop,
and Seamly stitches everything you revealed into one continuous image.

iOS doesn't natively support scrolling screenshots outside of Safari's full-page PDF
export. Seamly fills that gap for every app.

> **Status: the pipeline is built and works end to end** — live broadcast capture, video
> import, photo import, stitching, and export all ship. The interface is built to
> [`design-system/`](design-system/): direction **Paper**, and it opens on your most recent
> capture rather than an empty home, because the usual reason you launch it is "I just stopped
> a broadcast — what did I get?"
> A bad stitch is no longer a dead end: **repair is a queue**. The capture enumerates its own
> weak points and walks you through them one question at a time — *Does this line up?* — with a
> wide affirmative answer, because most flagged seams turn out fine. Numeric controls sit behind
> an explicit *Adjust manually* path
> ([spec 3](docs/superpowers/specs/2026-08-20-paper-interface-design.md)).
> Planning, saving and drawing all run in **one Rust core**: the same planner for every source,
> the only writer of records, and the renderer behind the preview, the PNG and the PDF
> ([log](docs/logs/2026-12-08-01-rust-one-core.md)).
> One known issue is tracked as a test rather than hidden: the sparse broken-capture fixture
> still needs to be replaced by a dense live-frame regression oracle
> ([log](docs/logs/2026-07-05-03-real-frame-orientation-and-signal-fix.md)).
> Design specs live in [`docs/superpowers/specs/`](docs/superpowers/specs/); every
> significant decision is logged in [`DECISIONS.md`](DECISIONS.md) and [`docs/logs/`](docs/logs/).

## How It Works

There are three ways to get a long screenshot. All save stitches in the same format.

### Record (live broadcast)

Because iOS only lets an app see *another* app's screen through **ReplayKit system
broadcast**, capture works like a screen recording you drive yourself:

1. Open Seamly and tap the big **Record** button on home. Choose *Seamly* in the system sheet;
   after a short countdown the red recording indicator appears.
2. Switch to the app you want and **scroll steadily**. Seamly banks a frame each time you've
   scrolled far enough to need one. If you scroll too fast, you'll feel a **buzz** — just ease up.
3. Stop the broadcast (from the red indicator / Control Center) and return to Seamly.
4. Seamly stitches it and takes you **straight to the result** — no list to notice, nothing to
   tap. Save it to Photos (or share, copy, or export a PDF), line up a misjoined boundary if one
   needs it, then clear it out.

Capture is *process-after-stop*: Seamly is backgrounded while you scroll another app, so
the stitched result is assembled when you come back — not shown live. (A broadcast
extension can't draw on screen, so mid-capture guidance is a sound/haptic cue, never a
banner that would land in your capture.)

Record needs an iPhone or iPad whose screen recording isn't restricted. Where ReplayKit
broadcast can't work — an iPad app running on a Mac, Screen Time or an MDM profile
disallowing screen recording, the screen mirrored over AirPlay — the dock says so in the
Record button's place and points at the two import paths, rather than showing a button that
does nothing. (Seamly is not offered on Mac or Apple Vision Pro for the same reason.)

### From Video

Already have a screen recording? **From Video** on home decodes it through the *same*
frame-picking code the live path uses (sampled at 30 fps) and stitches in capture order.

### From Photos

**From Photos** on home stitches a set of overlapping screenshots you took by hand.
Seamly looks for a continuous chain of overlapping images and tries your pick order
if it cannot recover one. If either order produces a continuous chain, Seamly saves
the stitch. Otherwise, the source images stay in Library so you can retry.

## Features

- 📜 **Scroll to capture** — no manual screenshotting; scroll the target app and Seamly
  grabs the frames automatically via a screen broadcast
- 🎞️ **Three ways in** — live broadcast, an existing screen recording, or a set of
  hand-taken screenshots
- 🧭 **Order recovery** — scroll order is derived from pairwise pixel overlap, so shuffled
  or unordered input still assembles correctly
- 🧠 **Pixel-exact seams** — detects the vertical scroll offset between frames and merges
  them with a hard cut on identical pixels (no blurry blending of crisp text)
- 🧹 **Automatic chrome handling** — the fixed status bar, nav bar, and tab bar are
  detected (as the rows that don't move) and kept only once, not repeated down the image
- 📳 **Too-fast warning** — a haptic cue when overlap with the last banked frame drops
  toward the loss threshold
- 💬 **One plain-language verdict** — an uncertain join, a bar that couldn't be identified,
  frames that don't form one continuous scroll, or a recording that stopped early is reported as *one* sentence
  in ordinary English, not a wall of badges. Pipeline vocabulary never reaches the screen.
- 🔧 **Repair as a queue** — a misjoined boundary is fixable, not fatal: the capture asks about
  each weak point in turn, zoomed to it, and you drag the two halves until they line up
- 🖼️ **Flexible export** — **Save to Photos** is the primary action; also PNG share, copy to
  clipboard, and **PDF** (paginated for very long pages)
- 🕘 **Recents** — finished captures stay reachable until you remove them, so nothing is lost
  if a broadcast is interrupted (partial captures are recovered and labelled as ending early)
- 🩺 **Diagnostics** — the broadcast extension can't show UI, so it logs to a shared file
  the app can read back and share
- 🔒 **Fully offline** — all processing happens on-device. The broadcast sees your screen
  only during the session you start, and nothing ever leaves your phone

### Roadmap

- [x] Import existing screenshots from Photos (the manual alternative to broadcast)
- [x] Import an existing screen recording
- [x] Guided repair for a bad stitch — drag a misjoined boundary until it lines up
- [x] Robust scroll-direction scoring on image-heavy content
- [x] One Rust core — one planner for every source, one writer, one renderer
- [ ] Rust CLI for visual triage (until then: `SEAMLY_DUMP_RENDERS`, see [Testing](#testing))
- [ ] Faster broadcast planning (today every ordered pair is matched — quadratic in keyframes)
- [ ] Recovering frames that don't chain (today: the set is kept, failed, for you to delete or redo)
- [ ] Horizontal / 2-D stitching for wide content
- [ ] Annotation tools (blur sensitive info, arrows, text)
- [ ] Share extension — stitch directly from the Photos share sheet
- [ ] iPad and macOS (Catalyst) support

## Architecture

The main components and their responsibilities:

| Piece | Role |
|---|---|
| **Rust workspace** (`Seamly/Rust/crates/`) | The one core. `stitch-core` plans any source (`plan_source` with the source's order strategy), models a saved Stitch and its repairs, lays it out and draws it (`render`), and writes it as PNG or paginated PDF (`export`). `stitch-store` is the only writer of the app's store: it adopts staged frames as a Source image set, stitches it, lists the Library, deletes, opens, saves repairs atomically, and renders previews and exports from a Stitch's own folder. `stitch-bridge` exposes its async API to Swift through BoltFFI. |
| **`StitchKit`** (local Swift package) | Frame picking (`KeyframeSelector`, `ScrollCaptureDriver`, `VideoKeyframeSource`) with the vertical profile and offset matcher it needs, keyframe I/O, and the App Group store the extension writes. Core Graphics + Accelerate only; no UIKit, no ReplayKit. Imported by both the app and the extension. |
| **`Seamly`** (app target, SwiftUI) | Home opens on the newest item — a Stitch, or a Source image set that failed to stitch. Library lists both. Review displays a Stitch and guides repair. Swift decodes and stages pixels, shows Rust's preview, and places its marks by Rust's layout; it writes no records and draws no Stitch. |
| **`SeamlyBroadcast`** (Broadcast Upload Extension) | `RPBroadcastSampleHandler` that receives live frames and does only the minimum real-time work: profile each frame, bank a keyframe when the view has scrolled far enough, fire the safety cue. Holds one frame at a time and computes **no** geometry (stays under the ~50 MB extension memory limit). Does not link the Rust bridge. |
| App Group container | Shared handoff — the extension writes raw keyframes + a list of them; after the broadcast stops, the app hard-links them into a staging folder and Rust adopts them as a Source image set. |

### The load-bearing decision: capture banks frames, the app derives geometry

The extension's only job is to save overlapping keyframes and a list of them. It computes
no order, no seams, no chrome measurements. All of that is derived from the keyframes at import
time, when Rust plans the adopted Source image set.

This is a deliberate reversal of the original streaming design. A live tracker inside the
extension has one shot at every frame, is memory-starved, and cannot revisit a decision —
so when it lost lock it produced nothing at all. Re-deriving on the app side has the whole
frame set available, can be re-run after a fix, and is testable off-device.

### Pipeline

```
ReplayKit raw frames ── SampleHandler ── ScrollCaptureDriver ── App Group keyframes ──┐
video file ── VideoKeyframeSource ── ScrollCaptureDriver ── keyframes ────────────────┤
picked screenshots ── decoded as picked ──────────────────────────────────────────────┤
      │  Swift: SourceImageStore stages raw frames (+ an sRGB matching copy) ─────────┘
      ▼
Rust adopt_source_set → Source image set (record.json, profile.icc, frames)
      │  stitch_source → plan_source(frames, strategy)
      │    AnyChain (Photos) · RecoverOrInputOrder (broadcast) · InputOrder (video)
      │    pairwise offsets → order → one chain → per-frame bars → frozen seams (±16 px)
      ├─ doesn't chain → the set stays, failed: Home shows it with Delete / Record again
      ▼
Stitch (manifest.json, profile.icc, frames; non-destructive; repairs save through Rust)
      │  render::layout — hard cuts at the stored dy, no refinement
      ├─ render_preview (≤4096 px tall — GPU texture ceiling) → Home, Review, Library
      └─ export_png / export_pdf (512-row bands, ICC-tagged)  → Photos / PNG / PDF / clipboard
```

### Stitching approach

Adjacent frames differ by a pure integer *vertical* shift, and overlap pixels are
*identical* — so Seamly does **not** use Vision's
`VNTranslationalImageRegistrationRequest` (its global registration is corrupted by the
fixed chrome and isn't pixel-exact).

Instead, Rust's planner (`stitch-core`) reduces each frame to a stack of **per-row luminance
signatures**: the frame is drawn small in sRGB and each row becomes a short vector of BT.601 luma
samples across the width, with the row's mean and variance. It then scores candidate offsets by
**variance-weighted mean absolute difference** over those signatures, rewarding offsets that
explain more of the frame, and derives confidence from how far the best score sits below the best
*distinct* competitor (found by walking out of the winning score's valley). Swift's
`VerticalProfile` and `OffsetMatcher` do the same on-device, but only to pick keyframes.

Two details are load-bearing and were each paid for with a real bug:

- **A per-row *mean* alone is not enough.** On feed content it collapses to a near-tie
  between a real scroll and its mirror image, which is how the matcher shipped an inverted
  sign for three fix cycles. Comparing the whole horizontal signature disambiguates it.
- **Orientation has exactly one convention.** Profile row 0 is the image's top row, and a
  downward scroll yields a positive `dy`. There is no compensating flip anywhere.

A same-screen static-row signal (including translucent bars, recognized by shape rather than
brightness), combined with each seam's aligned residual, measures top and bottom chrome for every
frame independently. Matching and the full-resolution seam search accept a distinct mask for each
side, so a collapsing toolbar cannot leak its old size into the next frame. The seams are frozen
once, at planning. Rust's renderer then resolves user overrides over automatic measurements, crops
each frame by its own chrome, and draws **hard cuts** — never feathered, never re-searched.

## Tech Stack

| Layer | Choice |
|---|---|
| Language | Rust (planning, the store, rendering and export) and Swift 6 (app, extension, and `StitchKit`; Xcode test targets use Swift 5) |
| UI | SwiftUI + Observation (`@Observable`) |
| Concurrency | Swift Concurrency (`async`/`await`, actors, `Task.detached` for pixel work) — no GCD |
| Screen capture | ReplayKit system broadcast (`RPSystemBroadcastPickerView` + Broadcast Upload Extension) |
| Profiling / matching | Variance-weighted MAD over row signatures — in Rust for planning, in Swift (`vDSP`) for keyframe picking |
| Rendering | Rust: hard-cut seams drawn in row bands; `png` crate (iCCP-tagged) and a hand-written PDF over `flate2` |
| Bridge | BoltFFI (`stitch-bridge`), async calls on Rust worker threads |
| Video decode | AVFoundation (`AVAssetReader`), sampled at 30 fps |
| Export | Photos (PNG), PDF, share sheet, clipboard — all from Rust's files |
| Color | Source-preserving (the capture's color space is carried through the manifest) |
| Testing | Swift Testing (`import Testing`) and `cargo test` |
| Minimum target | iOS 26.0 |

## Project Structure

```
Seamly/                            # repo root (README, CLAUDE.md, DECISIONS.md, docs/)
└── Seamly/
    ├── Seamly.xcodeproj           # app + extension + test targets (schemes are shared)
    ├── Rust/crates/               # the one core
    │   ├── stitch-core/           # planning, saved-Stitch model + repair, render, export
    │   ├── stitch-store/          # the app store: adopt, stitch, list, delete, open, repair
    │   └── stitch-bridge/         # BoltFFI surface (scripts/build-rust-apple.sh packages it)
    ├── StitchKit/                 # local Swift package — frame picking + the extension's store
    │   ├── Sources/StitchKit/
    │   │   ├── VerticalProfile, FrameProfile        # signal (for keyframe picking)
    │   │   ├── OffsetMatcher, Match                 # matching (for keyframe picking)
    │   │   ├── ChromeDomain, ChromeStaticRowDetector    # chrome + row signal
    │   │   ├── KeyframeSelector, ScrollCaptureDriver # frame picking
    │   │   ├── StitchSession, SessionStore, KeyframeIO, Diagnostics
    │   │   ├── AppGroup                              # ids shared by app + extension
    │   │   └── PixelBufferImage, VideoKeyframeSource # adapters
    │   └── Tests/StitchKitTests/                    # + Fixtures/ (synthetic, wikipedia, RealDevice, …)
    ├── Seamly/                    # app target
    │   ├── SeamlyApp.swift, AppShell.swift          # routing
    │   ├── Core/                  # CaptureModel, RustStitchService, SourceImageStore,
    │   │                          # Placement, StitchAssembler (join crops),
    │   │                          # Capture+Design, AppGroup+Observer
    │   ├── DesignSystem/          # Tokens/ (the Paper token port), Components/ (20 components),
    │   │                          # CaptureGeometry (the one coordinate space),
    │   │                          # CaptureView (the shared capture surface),
    │   │                          # CaptureFinding, ZoomState, and CaptureCondition
    │   │                          # (the only pipeline→English translation)
    │   └── Features/
    │       ├── Capture/           # broadcast picker
    │       ├── Home/              # opens on the newest item (return-home)
    │       ├── Library/           # every Stitch and Source image set; a grid at regular width
    │       ├── Result/            # ReviewScreen — the capture at length, rail at regular width
    │       ├── Repair/            # the queue: one question at a time
    │       ├── Import/            # the import sheet, and PickedMovie
    │       ├── Export/            # Photos / PDF / share / clipboard
    │       ├── Onboarding/        # FirstRunView
    │       └── Diagnostics/       # reads back the extension's shared log
    ├── SeamlyBroadcast/           # Broadcast Upload Extension (RPBroadcastSampleHandler)
    ├── SeamlyTests/               # app-level tests (import, repair, render parity)
    └── SeamlyUITests/
```

## Getting Started

### Requirements

- Xcode 26+ (iOS 26.0 SDK)
- iOS 26.0 deployment target
- Rust installed through rustup. The build script installs the pinned BoltFFI CLI and Apple targets.
- A device for real capture — the broadcast picker and system broadcast are best
  exercised on hardware

### Build

```bash
git clone https://github.com/<your-org>/seamly.git
cd seamly
scripts/build-rust-apple.sh
open Seamly/Seamly.xcodeproj
```

Set your development team under *Signing & Capabilities* (both the app and the
`SeamlyBroadcast` extension need signing, and both must share the same **App Group**),
select a device, and hit ⌘R. Rerun the Apple build script after changing Rust or the bridge.

## Testing

Swift tests use **Swift Testing** (`import Testing`, `@Test`, `#expect`); Rust tests use
`cargo test`. Planning is covered in three deliberately different tiers:

- **Synthetic** — generated frames at known offsets, so matching, chrome detection and
  rendering are verified deterministically (`stitch-core/tests`).
- **Real screenshots** — real Photos screenshot sets with documented ground truth.
- **Real device keyframes** — actual broadcast output from a physical device
  (`Fixtures/RealDevice`), kept as a regression oracle. Every real set's plan is pinned as
  literals in `stitch-core/tests/source_planning.rs`; those tests are `#[ignore]`d because they
  need the fetched fixtures and macOS ImageIO.

That third tier exists because the first two produced **three consecutive cycles of false
green**: synthetic fixtures were built upside-down and compensated by a flip in the
profiler, so the two inverted conventions cancelled and every real capture shattered while
the suite stayed green. When adding a test here, prefer real pixels, and treat a green
synthetic suite as necessary but not sufficient.

For the same reason a stitch must be *looked at*: it can pass every structural gate — right
order, one chain, high seam confidence — and still be visibly wrong. Until the Rust CLI
exists, `RenderParityTests` writes each fixture's Rust PNG and PDF into the folder
`SEAMLY_DUMP_RENDERS` names; look at them, then pin whatever they turn up as a test.

```bash
scripts/fetch-fixtures.sh            # once, on a fresh clone
scripts/build-rust-apple.sh          # before an Xcode build, and after any Rust change

# Rust
cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace
cargo test --manifest-path Seamly/Rust/Cargo.toml --workspace -- --ignored   # real fixtures

# StitchKit package tests (frame picking, I/O)
swift test --package-path Seamly/StitchKit

# App/UI tests
xcodebuild test -project Seamly/Seamly.xcodeproj -scheme Seamly \
  -destination 'platform=iOS Simulator,name=iPhone 17'

# Visual triage: every fixture's render, written to /tmp/renders
TEST_RUNNER_SEAMLY_DUMP_RENDERS=/tmp/renders xcodebuild test -project Seamly/Seamly.xcodeproj \
  -scheme Seamly -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SeamlyTests/RenderParityTests
```

The only expected known issue is the sparse broken-capture oracle in
`baidu_clean_downward_scroll_plans_as_one_chain`, recorded as `#[should_panic]` over the
unchanged assertion and linked to its decision log rather than deleted or faked green. Treat any
additional known issue as a regression that needs investigation.

## Privacy

Seamly processes all images on-device. During a capture, the ReplayKit broadcast sees
your screen only for the duration of the session you start, and Seamly only ever keeps
the frames it stitches. It requests write access to your photo library only when you
export. Nothing ever leaves your phone.

## License

TBD

## Contributing

Issues and PRs welcome. Please read [`DECISIONS.md`](DECISIONS.md) first — it records why
the architecture is shaped the way it is, including several approaches that were tried and
abandoned.
