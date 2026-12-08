(function () {
  /* The app REGENERATES _ds_bundle.js during its self-check, and that rebuild
     drops any alias we add. So bind to the namespace the app assigns, and only
     fall back to the local build's name. Never depend on the alias alone. */
  const DS = window.SeamlyKit || window.SeamlyApp_f9e883 || window.SeamlyPaper;
/* Compact: a ruled list. Regular: a grid of uniform 3:5 cells — never square, and
   never sized by capture length; length is told by the ribbon and the number.
   The dock stays, because the capture affordance is permanently present. */
const { NavBar, IconButton, CaptureListRow, CaptureGridCard, CaptureDock, ImportRow,
        StatusNote, Icon } = DS;

const ORIGIN = { broadcast: "a recording", video: "a video", photos: "Photos" };

/* A Source image set is not a capture, so it never borrows the capture's sheet
   thumbnail: a stack glyph, the count, where it came from, and its state in words.
   Sets list ABOVE the Stitches in both size classes — at regular width as ruled rows
   over the grid, because a 3:5 plate would promise an image that does not exist. */
function SourceSetRow({ source, onClick }) {
  return (
    <button type="button" onClick={onClick}
      style={{ display: "flex", alignItems: "center", gap: "var(--s-4)", width: "100%",
        padding: "var(--s-4) 0", background: "transparent", border: "none",
        borderBottom: "1px solid var(--rule-faint)", cursor: "pointer",
        textAlign: "left", color: "var(--ink)" }}>
      <span style={{ width: 46, height: 46, flex: "none", display: "grid", placeItems: "center",
        color: "var(--accent)" }}><Icon name="photo.stack" size={26} /></span>
      <span style={{ display: "flex", flexDirection: "column", gap: 4, flexGrow: 1, minWidth: 0 }}>
        <span style={{ font: "var(--type-headline)" }}>{source.title}</span>
        <span style={{ font: "var(--type-mono)", fontSize: 11, color: "var(--ink-faint)",
          fontVariantNumeric: "tabular-nums" }}>
          {source.frames} {unitOf(source)} · from {ORIGIN[source.origin]}</span>
        <span style={{ display: "flex" }}>
          <StatusNote kind={source.status === "failed" ? "sourceFailed" : "sourceReady"} size="small" />
        </span>
      </span>
      <Icon name="chevron.right" size={16} style={{ color: "var(--ink-faint)" }} />
    </button>
  );
}

const heading = (text, first) => (
  <div style={{ font: "var(--type-caps)", textTransform: "uppercase",
    letterSpacing: "var(--tracking-caps)", color: "var(--ink-faint)",
    margin: first ? "var(--s-5) 0 var(--s-2)" : "var(--s-7) 0 var(--s-2)" }}>{text}</div>
);

function LibraryScreen({ regular, captures, sources = [], onOpen, onOpenSource, onBack,
                         onCapture, onVideo, onPhotos }) {
  const gutter = regular ? "var(--gutter-regular)" : "var(--gutter-compact)";
  const count = captures.length + sources.length;
  return (
    <div style={{ height: "100%", display: "flex", flexDirection: "column",
      background: "var(--paper)" }}>
      <NavBar large title="Library" subtitle={`${count} items`}
        onBack={onBack} backLabel=""
        trailing={<IconButton symbol="plus.viewfinder" label="Capture" onClick={onCapture} />} />

      <div style={{ flexGrow: 1, overflow: "auto", padding: `0 ${gutter} var(--s-8)` }}>
        {sources.length > 0 && (
          <div style={{ maxWidth: regular ? 620 : "none" }}>
            {heading("Source images", true)}
            {sources.map((s) => (
              <SourceSetRow key={s.id} source={s} onClick={() => onOpenSource(s)} />
            ))}
          </div>
        )}
        {sources.length > 0 && heading("Stitches", false)}
        {regular ? (
          <div style={{ display: "grid",
            gridTemplateColumns: "repeat(auto-fill, minmax(190px, 1fr))",
            gap: "var(--s-7)", paddingTop: sources.length ? 0 : "var(--s-5)" }}>
            {captures.map((c) => (
              <CaptureGridCard key={c.id} title={c.title} widthPx={c.widthPx}
                heightPx={c.heightPx} image={c.image} marks={c.marks.filter((m) => m.n)}
                flaggedCount={flagged(c)} incomplete={c.incomplete}
                onClick={() => onOpen(c)} />
            ))}
          </div>
        ) : (
          <div>
            {captures.map((c) => (
              <CaptureListRow key={c.id} title={c.title} widthPx={c.widthPx}
                heightPx={c.heightPx} image={c.image} marks={c.marks.filter((m) => m.n)}
                flaggedCount={flagged(c)} incomplete={c.incomplete}
                onClick={() => onOpen(c)} />
            ))}
            <div style={{ marginTop: "var(--s-7)" }}>
              <div style={{ font: "var(--type-caps)", textTransform: "uppercase",
                letterSpacing: "var(--tracking-caps)", color: "var(--ink-faint)",
                marginBottom: "var(--s-3)" }}>Or start from something you already have</div>
              <ImportRow symbol="film" title="From Video" detail="Stitch an existing screen recording" />
              <ImportRow symbol="photo.on.rectangle" title="From Photos" detail="Pick overlapping screenshots" />
            </div>
          </div>
        )}
      </div>

      <div style={{ padding: `var(--s-5) ${gutter} var(--safe-bottom)` }}>
        <CaptureDock onRecord={onCapture} onVideo={onVideo} onPhotos={onPhotos} />
      </div>
    </div>
  );
}
Object.assign(window, { LibraryScreen });
})();
