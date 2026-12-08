(function () {
  /* The app REGENERATES _ds_bundle.js during its self-check, and that rebuild
     drops any alias we add. So bind to the namespace the app assigns, and only
     fall back to the local build's name. Never depend on the alias alone. */
  const DS = window.SeamlyKit || window.SeamlyApp_f9e883 || window.SeamlyPaper;
  /* Local, not from the bundle: the app's rebuild drops helper exports.
     Thin space for thousands — never a comma. */
  const px = (n) => String(n).replace(/\B(?=(\d{3})+(?!\d))/g, " ");
/* RETURN HOME. The app is backgrounded while the user scrolls another app, so the
   most common launch context is "I just stopped a broadcast — what did I get?"
   This screen answers that before anything else: the newest capture, resolved,
   with its marks already visible and one way into fixing them.
   The dock is permanently present — the hero is never a toolbar icon. */
const { NavBar, IconButton, CaptureDock, StatusNote, EmptyState, Button, Icon, CaptureSheet } = DS;

/* A SOURCE IMAGE SET: frames saved, no Stitch. Shown as the frames themselves, laid
   out like contact prints, unjoined — so it is visibly NOT a capture. A failed set
   says why in ONE line and offers what can actually help: deleting it, or capturing
   again. Never "Retry": the same frames fail the same way. */
function SourceSetBody({ regular, source, onDelete, onAgain, onStitch }) {
  const failed = source.status === "failed";
  const unit = unitOf(source);
  return (
    <div style={{ display: "flex", flexDirection: "column", gap: "var(--s-5)",
      flexGrow: 1, minHeight: 0 }}>
      <div style={{ display: "grid", gap: "var(--s-3)", alignContent: "start",
        gridTemplateColumns: regular ? "repeat(auto-fill, minmax(88px, 1fr))"
                                     : "repeat(4, minmax(0, 1fr))",
        gridAutoRows: "max-content", overflowY: "auto", flexGrow: 1, minHeight: 0 }}>
        {Array.from({ length: source.frames }, (_, i) => (
          <CaptureSheet key={i} ribbon={false} style={{ aspectRatio: "9 / 19.5" }} />
        ))}
      </div>
      <div style={{ display: "flex", flexDirection: "column", gap: "var(--s-3)" }}>
        <StatusNote kind={failed ? "sourceFailed" : "sourceReady"} style={{ alignSelf: "flex-start" }} />
        {failed && (
          <p style={{ margin: 0, font: "var(--type-body)", color: "var(--ink)",
            maxWidth: "var(--measure)", textWrap: "pretty" }}>
            These {unit} don't form one continuous scroll.
          </p>
        )}
      </div>
      <div style={{ display: "flex", gap: "var(--s-4)" }}>
        <Button variant="outline" symbol="trash" onClick={onDelete} style={{ flex: 1 }}>Delete</Button>
        {failed
          ? <Button variant="filled" onClick={onAgain} style={{ flex: 1 }}>{againLabel(source)}</Button>
          : <Button variant="filled" onClick={onStitch} style={{ flex: 1 }}>Stitch {unit}</Button>}
      </div>
    </div>
  );
}

/* Opened from the Library. The same body as Home's, under its own bar. */
function SourceImagesScreen({ regular, source, onBack, onDelete, onAgain, onStitch }) {
  const gutter = regular ? "var(--gutter-regular)" : "var(--gutter-compact)";
  return (
    <div style={{ height: "100%", display: "flex", flexDirection: "column",
      background: "var(--paper)" }}>
      <NavBar title="Source images" subtitle={`${source.frames} ${unitOf(source)}`}
        onBack={onBack} backLabel={regular ? "Library" : ""} />
      <div style={{ flexGrow: 1, minHeight: 0, display: "flex",
        padding: `var(--s-4) ${gutter} var(--safe-bottom)`,
        maxWidth: regular ? 720 : "none", width: "100%", margin: "0 auto" }}>
        <SourceSetBody regular={regular} source={source} onDelete={onDelete}
          onAgain={onAgain} onStitch={onStitch} />
      </div>
    </div>
  );
}

function HomeScreen({ regular, capture, source, empty, onLibrary, onReview, onRepair,
                     onHelp, onCapture, onVideo, onPhotos, onDeleteSource, onAgain }) {
  const marks = capture ? capture.findings.length : 0;
  const gutter = regular ? "var(--gutter-regular)" : "var(--gutter-compact)";

  if (empty) {
    return (
      <div style={{ height: "100%", display: "flex", flexDirection: "column",
        background: "var(--paper)" }}>
        <NavBar large title="Seamly" subtitle="Capture beyond the screen"
          trailing={<IconButton symbol="questionmark.circle" label="How it works" onClick={onHelp} />} />
        <div style={{ flexGrow: 1, display: "flex", flexDirection: "column",
          justifyContent: "center", padding: `0 ${gutter}` }}>
          <EmptyState symbol="plus.viewfinder" title="Nothing captured yet"
            body="Record your screen while you scroll another app, and Seamly stitches everything you reveal into one image." />
        </div>
        <div style={{ padding: `var(--s-5) ${gutter} var(--safe-bottom)` }}>
          <CaptureDock onRecord={onCapture} onVideo={onVideo} onPhotos={onPhotos} />
        </div>
      </div>
    );
  }

  const bar = (
    <NavBar title="Seamly"
      trailing={<>
        <IconButton symbol="list.bullet" label="Library" onClick={onLibrary} />
        <IconButton symbol="questionmark.circle" label="How it works" onClick={onHelp} />
      </>} />
  );
  const dock = (
    <div style={{ padding: `var(--s-5) ${gutter} var(--safe-bottom)` }}>
      <CaptureDock onRecord={onCapture} onVideo={onVideo} onPhotos={onPhotos} />
    </div>
  );

  /* The newest item is a Source image set that could not be stitched. Home still
     answers "what did I get?" — honestly: frames, and why they are not a capture. */
  if (source) {
    return (
      <div style={{ height: "100%", display: "flex", flexDirection: "column",
        background: "var(--paper)" }}>
        {bar}
        <div style={{ padding: `0 ${gutter}`, display: "flex", alignItems: "baseline",
          justifyContent: "space-between", gap: "var(--s-4)" }}>
          <span style={{ font: "var(--type-largetitle)", letterSpacing: "var(--tracking-display)" }}>
            {source.title}
          </span>
          <span style={{ font: "var(--type-mono)", color: "var(--ink-faint)",
            fontVariantNumeric: "tabular-nums" }}>
            {source.frames} {unitOf(source)}
          </span>
        </div>
        <div style={{ flexGrow: 1, minHeight: 0, display: "flex",
          padding: `var(--s-5) ${gutter} 0`, maxWidth: regular ? 720 : "none",
          width: "100%", margin: "0 auto" }}>
          <SourceSetBody regular={regular} source={source}
            onDelete={onDeleteSource} onAgain={onAgain} />
        </div>
        {dock}
      </div>
    );
  }

  return (
    <div style={{ height: "100%", display: "flex", flexDirection: "column",
      background: "var(--paper)" }}>
      <NavBar title="Seamly"
        trailing={<>
          <IconButton symbol="list.bullet" label="Library" onClick={onLibrary} />
          <IconButton symbol="questionmark.circle" label="How it works" onClick={onHelp} />
        </>} />

      <div style={{ padding: `0 ${gutter}`, display: "flex", alignItems: "baseline",
        justifyContent: "space-between", gap: "var(--s-4)" }}>
        <span style={{ font: "var(--type-largetitle)", letterSpacing: "var(--tracking-display)" }}>
          {capture.title}
        </span>
        <span style={{ font: "var(--type-mono)", color: "var(--ink-faint)",
          fontVariantNumeric: "tabular-nums" }}>
          {px(capture.widthPx)} × {px(capture.heightPx)} px
        </span>
      </div>

      <div style={{ flexGrow: 1, minHeight: 0, display: "flex",
        padding: `var(--s-5) ${gutter}`, maxWidth: regular ? 720 : "none",
        width: "100%", margin: "0 auto" }}>
        <CaptureView capture={capture} onSelect={onRepair} />
      </div>

      <div style={{ padding: `0 ${gutter}`, display: "flex", alignItems: "center",
        justifyContent: "space-between", gap: "var(--s-4)", minHeight: 44 }}>
        {marks > 0 ? (
          <>
            <span style={{ display: "flex", gap: "var(--s-3)", flexWrap: "wrap" }}>
              {flagged(capture) > 0 && <StatusNote kind="flagged" count={flagged(capture)} />}
            </span>
            <Button variant="plain" onClick={onReview}>
              Review them <Icon name="arrow.right" size={16} />
            </Button>
          </>
        ) : (
          <span style={{ display: "flex", alignItems: "center", gap: "var(--s-4)", width: "100%",
            justifyContent: "space-between" }}>
            <StatusNote kind="ready" label="Every seam matched confidently" />
            <Button variant="plain" onClick={onReview}>Open</Button>
          </span>
        )}
      </div>

      <div style={{ padding: `var(--s-5) ${gutter} var(--safe-bottom)` }}>
        <CaptureDock onRecord={onCapture} onVideo={onVideo} onPhotos={onPhotos} />
      </div>
    </div>
  );
}
Object.assign(window, { HomeScreen, SourceImagesScreen });
})();
