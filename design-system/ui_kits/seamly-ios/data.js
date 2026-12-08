/* One sample capture with two real problems in it, plus a clean one — so every
   screen can be seen in both its "needs a look" and "nothing to fix" state. */
const CAPTURES = [
  /* REAL capture: 7 device frames from StitchKit's own RealDevice fixtures.
     884 × 9927 px. Every number below came from the engine, not from imagination:
     2 of 4 content bands with undetected chrome, which is why the iOS status bar
     is sitting in the middle of the image. It earns its place as the ROUGH case —
     proof the design stays calm when a capture comes back needing work.
     Its three "lost lock" gaps are gone: since 2026-12-08 a Stitch is always one
     continuous chain, and frames that cannot form one stay a failed Source image
     set instead (SOURCES below) — nothing is saved with a hole in it. */
  { id: "c1", title: "Today", widthPx: 884, heightPx: 9927, frames: 7,
    image: "real-capture.jpg",
    marks: [
      { atPct: 7.5, kind: "confident" },
      { atPct: 9.0, kind: "flagged", n: 1 },
      { atPct: 11.0, kind: "confident" },
      { atPct: 22.5, kind: "confident" },
      { atPct: 59.0, kind: "flagged", n: 2 },
    ],
    findings: [
      { n: 1, kind: "bars", atPct: 9.0, title: "Bars uncertain — section 1",
        question: "Where do the bars end?",
        detail: "Bars weren't detected confidently here — set the crop.", dy: 0, conf: 0.41 },
      { n: 2, kind: "bars", atPct: 59.0, title: "Bars uncertain — section 3",
        question: "Where do the bars end?",
        detail: "Bars weren't detected confidently here — set the crop.", dy: 0, conf: 0.44 },
    ] },
  { id: "c2", title: "Today", widthPx: 884, heightPx: 6210, frames: 4,
    marks: [{ atPct: 33, kind: "confident" }, { atPct: 71, kind: "confident" }],
    findings: [] },
  { id: "c3", title: "Yesterday", widthPx: 1179, heightPx: 22940, frames: 14,
    marks: [{ atPct: 44, kind: "flagged", n: 1 }], incomplete: true,
    findings: [{ n: 1, kind: "flagged", atPct: 44, title: "Seam after frame 6",
      question: "Does this line up?", detail: "", dy: 310, conf: 0.58 }] },
  { id: "c4", title: "16 August", widthPx: 884, heightPx: 4120, frames: 3,
    marks: [{ atPct: 52, kind: "confident" }], findings: [] },
];
/* SOURCE IMAGE SETS. Every import first saves its frames as a set; a plan that
   forms one continuous chain replaces the set with a Stitch. A set stays in the
   Library only while it is waiting to be stitched or when its frames do not form
   one continuous scroll. Retrying a failed set fails the same way, so it offers
   Delete and a fresh capture, never "Retry". s1 is the newest item of all — so
   with "Failed stitch" on, Home opens on it rather than on an older Stitch. */
const SOURCES = [
  { id: "s1", origin: "broadcast", title: "Today", frames: 7, status: "failed" },
  { id: "s2", origin: "photos", title: "Yesterday", frames: 5, status: "ready" },
];
/* Every number of findings a capture has, flagged seams and uncertain bars alike. */
const flagged = (c) => c.findings.length;
/* "frames" for anything recorded, "images" for screenshots picked from Photos. */
const unitOf = (s) => (s.origin === "photos" ? "images" : "frames");
const againLabel = (s) => (s.origin === "broadcast" ? "Record again" : "Choose again");
Object.assign(window, { CAPTURES, SOURCES, flagged, unitOf, againLabel });
