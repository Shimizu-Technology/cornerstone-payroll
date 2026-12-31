/* eslint-disable react-refresh/only-export-components */
import { createContext, useCallback, useContext, useEffect, useLayoutEffect, useRef, useState, type ReactNode, type RefObject } from 'react';
import { Download, Printer, Search, X, ZoomIn, ZoomOut } from 'lucide-react';
// Keep the renderer and worker on the same compatibility build for older browsers.
import { getDocument, GlobalWorkerOptions, type PDFDocumentLoadingTask, type PDFDocumentProxy, type RenderTask } from 'pdfjs-dist/legacy/build/pdf.mjs';
import pdfWorkerUrl from 'pdfjs-dist/legacy/build/pdf.worker.min.mjs?url';
import { recordFileUse } from '@/lib/file-purpose';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from '@/components/ui/dialog';

GlobalWorkerOptions.workerSrc = pdfWorkerUrl;

/**
 * The employee app's reading mode: Zoom out and Zoom in by steps, pinch to zoom, and the page drawn
 * again at each size so its print stays sharp. `startLeft` (0 to 1, across the page) opens page 1
 * already big enough to read, with that point at the left edge; without it, the page opens as wide
 * as the screen. Pass a constant: a new object draws the page again.
 */
export interface PdfReader { startLeft?: number }

const ZOOM_STEPS = [1, 1.5, 2.25, 3, 4];
const MAX_ZOOM = ZOOM_STEPS[ZOOM_STEPS.length - 1];
/** Screen pixels per PDF point where a form's 9-point amounts can be read on a phone. */
const READABLE_SCALE = 1.1;
/** iPhones refuse a canvas over about 16.7 million pixels, and one page is held twice while it's drawn. */
const MAX_CANVAS_PIXELS = 12_000_000;

/** A point on the page (0 to 1 across and down) and where it belongs in the scroll box. */
interface Anchor { x: number; y: number; left: number; top: number }

export type PdfArtifact = { blob: Blob; filename: string; title?: string; note?: string };

function downloadPdf(artifact: PdfArtifact, url: string) {
  const link = document.createElement('a');
  link.href = url;
  link.download = artifact.filename;
  document.body.appendChild(link);
  link.click();
  link.remove();
}

export function PdfDocumentView({ blob, className, onPageRendered, reader }: { blob: Blob | null; className?: string; onPageRendered?: () => void; reader?: PdfReader }) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const scrollerRef = useRef<HTMLDivElement>(null);
  const [documentState, setDocumentState] = useState<{ blob: Blob; document: PDFDocumentProxy } | null>(null);
  const pdfDocument = documentState?.blob === blob ? documentState.document : null;
  const [pageNumber, setPageNumber] = useState(1);
  const [loading, setLoading] = useState(false);
  const [rendering, setRendering] = useState(false);
  const [paintedPage, setPaintedPage] = useState<{ document: PDFDocumentProxy; pageNumber: number } | null>(null);
  const pagePainted = paintedPage?.document === pdfDocument && paintedPage?.pageNumber === pageNumber;
  const [zoomed, setZoomed] = useState(false);
  const [error, setError] = useState<string | null>(null);
  // Reading mode: the size on screen follows a pinch; the page is drawn again once it settles.
  // Null until the first page's width is known.
  const [zoom, setZoom] = useState<number | null>(null);
  const [drawnZoom, setDrawnZoom] = useState<number | null>(null);
  const [boxWidth, setBoxWidth] = useState(0);
  const zoomRef = useRef(zoom);
  const paintedRef = useRef(paintedPage);
  const anchorRef = useRef<Anchor | null>(null);
  useLayoutEffect(() => {
    zoomRef.current = zoom;
    paintedRef.current = paintedPage;
  }, [zoom, paintedPage]);

  useEffect(() => {
    if (!blob) {
      setDocumentState(null);
      return;
    }

    let cancelled = false;
    let loadingTask: PDFDocumentLoadingTask | null = null;
    setDocumentState(null);
    setPageNumber(1);
    setZoomed(false);
    setZoom(null);
    setDrawnZoom(null);
    setError(null);
    setLoading(true);
    void blob.arrayBuffer().then((data) => {
      if (cancelled) return;
      loadingTask = getDocument({ data: new Uint8Array(data) });
      return loadingTask.promise;
    }).then((pdf) => {
      if (!pdf) return;
      if (cancelled) return;
      setDocumentState({ blob, document: pdf });
    }).catch(() => {
      if (!cancelled) setError('This PDF could not be displayed. You can still download and open it in a PDF viewer.');
    }).finally(() => {
      if (!cancelled) setLoading(false);
    });
    return () => {
      cancelled = true;
      if (loadingTask) void loadingTask.destroy();
    };
  }, [blob]);

  useEffect(() => {
    if (!pdfDocument || !canvasRef.current) return;
    let cancelled = false;
    let task: RenderTask | null = null;
    // A new size of the page already on screen: it stays up, stretched, until the sharp one is ready.
    const redraw = Boolean(reader) && paintedRef.current?.document === pdfDocument && paintedRef.current.pageNumber === pageNumber;
    if (!redraw) {
      setRendering(true);
      setPaintedPage(null);
      setError(null);
    }
    void pdfDocument.getPage(pageNumber).then(async (page) => {
      if (cancelled || !canvasRef.current) return false;
      const canvas = canvasRef.current;
      let scale = 1.75;
      if (reader) {
        const size = page.getViewport({ scale: 1 });
        const width = scrollerRef.current?.clientWidth || size.width;
        if (drawnZoom === null) {
          const start = reader.startLeft === undefined ? 1 : ZOOM_STEPS.find((step) => (width * step) / size.width >= READABLE_SCALE) ?? MAX_ZOOM;
          anchorRef.current = { x: start > 1 ? reader.startLeft ?? 0 : 0, y: 0, left: 0, top: 0 };
          setZoom(start);
          setDrawnZoom(start);
          return false;
        }
        scale = Math.min((width * drawnZoom * (window.devicePixelRatio || 1)) / size.width, Math.sqrt(MAX_CANVAS_PIXELS / (size.width * size.height)));
      }
      const viewport = page.getViewport({ scale });
      const target = reader ? document.createElement('canvas') : canvas;
      target.width = Math.ceil(viewport.width);
      target.height = Math.ceil(viewport.height);
      try {
        task = page.render({ canvas: target, viewport });
        await task.promise;
        if (!cancelled && target !== canvas) {
          canvas.width = target.width;
          canvas.height = target.height;
          canvas.getContext('2d')?.drawImage(target, 0, 0);
        }
      } finally {
        // Gives the memory back now, a stopped drawing's too; iPhones hold on to a canvas's pixels otherwise.
        if (target !== canvas) {
          target.width = 0;
          target.height = 0;
        }
      }
      return true;
    }).then((drawn) => {
      if (!cancelled && drawn) {
        setPaintedPage({ document: pdfDocument, pageNumber });
        onPageRendered?.();
        setRendering(false);
      }
    }).catch(() => {
      // The page on screen is still readable when only its sharper copy failed.
      if (!cancelled && !redraw) {
        setRendering(false);
        setError('This page could not be displayed. Download the PDF to view it in another viewer.');
      }
    });
    return () => {
      cancelled = true;
      task?.cancel();
    };
  }, [pdfDocument, pageNumber, onPageRendered, reader, drawnZoom, boxWidth]);

  // Turning the phone changes the page's width on screen.
  useEffect(() => {
    if (!reader) return;
    const measure = () => setBoxWidth(scrollerRef.current?.clientWidth ?? 0);
    window.addEventListener('resize', measure);
    return () => window.removeEventListener('resize', measure);
  }, [reader]);

  // Keeps the same spot of the form in view after a zoom, and opens page 1 at its starting spot.
  useLayoutEffect(() => {
    const [anchor, scroller, canvas] = [anchorRef.current, scrollerRef.current, canvasRef.current];
    if (!reader || !pagePainted || !anchor || !scroller || !canvas) return;
    scroller.scrollLeft = anchor.x * canvas.clientWidth - anchor.left;
    scroller.scrollTop = anchor.y * canvas.clientHeight - anchor.top;
    anchorRef.current = null;
  }, [reader, zoom, pagePainted]);

  /** Holds the spot now at (left, top) in the scroll box while the size changes. */
  const holdSpot = useCallback((left: number, top: number) => {
    const [scroller, canvas] = [scrollerRef.current, canvasRef.current];
    // Until the page is drawn there is no spot to hold: it still opens at its starting one.
    if (!paintedRef.current || !scroller || !canvas?.clientWidth || !canvas.clientHeight) return;
    anchorRef.current = { x: (scroller.scrollLeft + left) / canvas.clientWidth, y: (scroller.scrollTop + top) / canvas.clientHeight, left, top };
  }, []);

  // A pinch over the form zooms the form, not the whole screen. React's own touch handlers can't stop the browser's zoom.
  useEffect(() => {
    const scroller = scrollerRef.current;
    if (!reader || !pdfDocument || !scroller) return;
    let start: { gap: number; zoom: number } | null = null;
    const gapOf = ([a, b]: TouchList | Touch[]) => Math.max(1, Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY));
    const onStart = (event: TouchEvent) => {
      if (event.touches.length === 2 && zoomRef.current !== null) start = { gap: gapOf(event.touches), zoom: zoomRef.current };
    };
    const onMove = (event: TouchEvent) => {
      if (!start || event.touches.length !== 2) return;
      event.preventDefault();
      const [a, b] = [event.touches[0], event.touches[1]];
      const box = scroller.getBoundingClientRect();
      holdSpot((a.clientX + b.clientX) / 2 - box.left, (a.clientY + b.clientY) / 2 - box.top);
      setZoom(Math.min(MAX_ZOOM, Math.max(1, (start.zoom * gapOf(event.touches)) / start.gap)));
    };
    const onEnd = (event: TouchEvent) => {
      if (!start || event.touches.length >= 2) return;
      start = null;
      setDrawnZoom(zoomRef.current);
    };
    scroller.addEventListener('touchstart', onStart, { passive: true });
    scroller.addEventListener('touchmove', onMove, { passive: false });
    scroller.addEventListener('touchend', onEnd);
    scroller.addEventListener('touchcancel', onEnd);
    return () => {
      scroller.removeEventListener('touchstart', onStart);
      scroller.removeEventListener('touchmove', onMove);
      scroller.removeEventListener('touchend', onEnd);
      scroller.removeEventListener('touchcancel', onEnd);
    };
  }, [reader, pdfDocument, holdSpot]);

  if (reader) {
    const ready = Boolean(pdfDocument) && zoom !== null && !error;
    const smaller = ready ? ZOOM_STEPS.filter((step) => step < zoom! - 0.01).at(-1) : undefined;
    const bigger = ready ? ZOOM_STEPS.find((step) => step > zoom! + 0.01) : undefined;
    const zoomTo = (step: number | undefined) => {
      const scroller = scrollerRef.current;
      if (step === undefined || !scroller) return;
      // The middle across, and the line at the top stays at the top.
      holdSpot(scroller.clientWidth / 2, 0);
      setZoom(step);
      setDrawnZoom(step);
    };
    const turnTo = (next: number) => {
      anchorRef.current = { x: next === 1 && zoom !== 1 ? reader.startLeft ?? 0 : 0, y: 0, left: 0, top: 0 };
      setPageNumber(next);
    };
    return (
      <div className={`flex min-h-0 flex-col bg-slate-100 ${className || 'flex-1'}`}>
        <div className="flex shrink-0 flex-wrap items-center justify-center gap-x-6 gap-y-1 border-b border-slate-200 bg-white px-2 py-1.5 text-sm text-slate-700">
          {/* At a limit the button stays focusable (aria-disabled), so a keyboard never loses its place. */}
          <div className="flex gap-2" role="group" aria-label="Zoom">
            <Button variant="outline" className="min-h-[44px]" aria-disabled={smaller === undefined} onClick={() => zoomTo(smaller)}><ZoomOut aria-hidden="true" className="mr-2 h-5 w-5" />Zoom out</Button>
            <Button variant="outline" className="min-h-[44px]" aria-disabled={bigger === undefined} onClick={() => zoomTo(bigger)}><ZoomIn aria-hidden="true" className="mr-2 h-5 w-5" />Zoom in</Button>
          </div>
          {pdfDocument && pdfDocument.numPages > 1 && (
            <div className="flex items-center gap-1" role="group" aria-label="Pages">
              <Button variant="ghost" className="min-h-[44px]" aria-disabled={pageNumber <= 1} onClick={() => { if (pageNumber > 1) turnTo(pageNumber - 1); }}>Previous</Button>
              <span role="status">Page {pageNumber} of {pdfDocument.numPages}</span>
              <Button variant="ghost" className="min-h-[44px]" aria-disabled={pageNumber >= pdfDocument.numPages} onClick={() => { if (pageNumber < pdfDocument.numPages) turnTo(pageNumber + 1); }}>Next</Button>
            </div>
          )}
          <span role="status" className="sr-only">{ready ? `Size ${Math.round(zoom! * 100)}%` : ''}</span>
        </div>
        {error
          ? <p role="alert" className="px-4 py-8 text-center text-base text-red-700">We couldn’t show this PDF here. Choose Download to open it on your phone or computer.</p>
          : !pagePainted && <p role="status" className="px-4 py-8 text-center text-base text-slate-700">Opening the PDF…</p>}
        {/* Focusable, so arrow keys move around the page. */}
        <div ref={scrollerRef} data-testid="pdf-scroller" tabIndex={ready ? 0 : undefined} role="region" aria-label="PDF page. Scroll to move around it."
          className="min-h-0 flex-1 touch-pan-x touch-pan-y overflow-auto overscroll-contain focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary-700">
          {pdfDocument && <canvas ref={canvasRef} role="img" aria-label={`Page ${pageNumber}`} aria-hidden={!pagePainted || Boolean(error)}
            style={{ visibility: pagePainted && !error ? 'visible' : 'hidden', width: `${(zoom ?? 1) * 100}%` }} className="block h-auto max-w-none bg-white" />}
        </div>
      </div>
    );
  }

  return (
    <div className={`flex min-h-0 flex-col bg-slate-100 ${className || 'flex-1'}`}>
      <div className="flex min-h-12 shrink-0 flex-wrap items-center justify-center gap-4 border-b border-slate-200 bg-white px-4 py-2 text-sm text-slate-700 max-sm:flex-nowrap max-sm:gap-1 max-sm:px-1 max-sm:py-1">
        <Button variant="ghost" size="sm" className="max-sm:min-h-[44px]" disabled={!pdfDocument || pageNumber <= 1} onClick={() => setPageNumber((page) => page - 1)}>Previous</Button>
        <span role="status">{pdfDocument ? `Page ${pageNumber} of ${pdfDocument.numPages}` : loading ? 'Loading PDF…' : 'PDF preview'}</span>
        <Button variant="ghost" size="sm" className="max-sm:min-h-[44px]" disabled={!pdfDocument || pageNumber >= pdfDocument.numPages} onClick={() => setPageNumber((page) => page + 1)}>Next</Button>
        <Button variant="ghost" size="sm" className="max-sm:min-h-[44px]" disabled={!pdfDocument} onClick={() => setZoomed((value) => !value)}>
          <Search className="mr-2 h-4 w-4" />{zoomed ? 'Fit page' : 'Zoom in'}
        </Button>
      </div>
      {error && <p role="alert" className="px-4 py-3 text-center text-sm text-red-700">{error}</p>}
      <div className="min-h-0 flex-1 overflow-auto p-1 text-center sm:p-6">
        {rendering && <p role="status" className="text-sm text-slate-600">Rendering page…</p>}
        {loading && <p className="py-12 text-sm text-slate-600">Rendering PDF preview…</p>}
        {pdfDocument && <canvas ref={canvasRef} aria-label={`Page ${pageNumber} preview`} aria-hidden={!pagePainted || rendering || Boolean(error)} style={{ visibility: pagePainted && !rendering && !error ? 'visible' : 'hidden' }} className={`mx-auto h-auto bg-white shadow-lg ${zoomed ? 'max-w-none max-sm:w-[200%]' : 'max-w-full max-sm:w-full'}`} />}
      </div>
    </div>
  );
}

/** `reader`: the employee app's reading mode, the whole screen on a phone, with Download and Close. */
export function PdfPreview({ artifact, onClose, actions, reader, returnFocusRef }: {
  artifact: PdfArtifact | null; onClose: () => void; actions?: ReactNode; reader?: PdfReader; returnFocusRef?: RefObject<HTMLElement | null>;
}) {
  const [urlState, setUrlState] = useState<{ artifact: PdfArtifact; url: string } | null>(null);
  const url = urlState?.artifact === artifact ? urlState.url : null;
  const [blockedFor, setBlockedFor] = useState<PdfArtifact | null>(null);
  useEffect(() => {
    if (!artifact) {
      setUrlState(null);
      return;
    }
    const objectUrl = URL.createObjectURL(artifact.blob);
    setUrlState({ artifact, url: objectUrl });
    return () => URL.revokeObjectURL(objectUrl);
  }, [artifact]);

  const download = () => {
    if (!url || !artifact) return;
    downloadPdf(artifact, url);
    recordFileUse(artifact.blob, 'save');
  };

  if (reader) {
    return (
      <Dialog open={Boolean(artifact)} onOpenChange={(open) => { if (!open) onClose(); }} returnFocusRef={returnFocusRef}>
        {/* Closed, it stays mounted for a moment with nothing in it: hidden, so "Opening the PDF…" doesn't flash. */}
        <DialogContent className={`dialog-wide flex h-[min(88dvh,1000px)] w-full flex-col overflow-hidden p-0! max-sm:fixed max-sm:inset-0 max-sm:h-dvh max-sm:max-h-none max-sm:rounded-none max-sm:pt-[env(safe-area-inset-top)]! max-sm:pb-[env(safe-area-inset-bottom)]! ${artifact ? '' : 'invisible'}`}>
          <DialogHeader className="shrink-0 border-b px-3 py-2 text-left sm:px-4">
            <div className="flex items-center justify-between gap-2">
              <DialogTitle className="min-w-0 truncate max-sm:text-base">{artifact?.title || 'PDF'}</DialogTitle>
              <div className="flex shrink-0 gap-2">
                <Button variant="outline" className="min-h-[44px]" disabled={!url} onClick={download}><Download aria-hidden="true" className="mr-2 h-5 w-5 max-sm:hidden" />Download</Button>
                <Button variant="outline" className="min-h-[44px]" onClick={onClose}><X aria-hidden="true" className="mr-1 h-5 w-5" />Close</Button>
              </div>
            </div>
            {artifact?.note && <DialogDescription>{artifact.note}</DialogDescription>}
          </DialogHeader>
          <PdfDocumentView blob={artifact?.blob || null} reader={reader} />
        </DialogContent>
      </Dialog>
    );
  }

  return (
    <Dialog open={Boolean(artifact)} onOpenChange={(open) => { if (!open) onClose(); }} returnFocusRef={returnFocusRef}>
      <DialogContent className="dialog-wide flex h-[min(88dvh,1000px)] w-full flex-col overflow-hidden p-0">
        <DialogHeader className="shrink-0 border-b px-4 py-4 max-sm:space-y-0 max-sm:px-3 max-sm:py-2">
          <div className="flex flex-wrap items-center justify-between gap-4 max-sm:gap-2">
            <div className="min-w-0">
              <DialogTitle>{artifact?.title || 'PDF preview'}</DialogTitle>
              <DialogDescription className="max-sm:text-xs">{artifact?.note || 'Review the PDF here, then print or download a copy if needed.'}</DialogDescription>
            </div>
            <div className="flex flex-wrap gap-2 max-sm:w-full max-sm:[&>button]:min-h-[40px] max-sm:[&>button]:px-3">
              {actions}
              <Button variant="outline" disabled={!url} onClick={() => {
                if (!url || !artifact) return;
                // Not with "noopener": then the browser never says whether the window opened.
                const opened = window.open(url, '_blank');
                setBlockedFor(opened ? null : artifact);
                if (!opened) return;
                opened.opener = null;
                recordFileUse(artifact.blob, 'print');
              }}><Printer className="mr-2 h-4 w-4" />Open to print</Button>
              <Button variant="outline" disabled={!url || !artifact} onClick={download}><Download className="mr-2 h-4 w-4" />Download</Button>
              <Button variant="ghost" size="sm" onClick={onClose} aria-label="Close PDF preview"><X className="h-4 w-4" /></Button>
            </div>
          </div>
        </DialogHeader>
        {artifact && blockedFor === artifact && (
          <p role="alert" className="shrink-0 border-b border-red-200 bg-red-50 px-4 py-3 text-sm text-red-900">
            Your browser blocked the print window. Allow pop-ups for this site and try again, or choose Download and print the file.
          </p>
        )}
        <PdfDocumentView blob={artifact?.blob || null} />
      </DialogContent>
    </Dialog>
  );
}

const PdfPreviewContext = createContext<((artifact: PdfArtifact) => void) | null>(null);

export function PdfPreviewProvider({ children }: { children: ReactNode }) {
  const [artifact, setArtifact] = useState<PdfArtifact | null>(null);
  const show = useCallback((next: PdfArtifact) => setArtifact(next), []);
  return <PdfPreviewContext.Provider value={show}>{children}<PdfPreview artifact={artifact} onClose={() => setArtifact(null)} /></PdfPreviewContext.Provider>;
}

export function usePdfPreview() {
  const show = useContext(PdfPreviewContext);
  if (!show) throw new Error('PDF preview requires a PdfPreviewProvider');
  return show;
}

/**
 * Like usePdfPreview, but a PDF that finishes loading after the calling panel
 * unmounted (for example after the report period changed) is not shown, so an
 * old period's PDF can't replace the current preview.
 */
export function useMountedPdfPreview(): ReturnType<typeof usePdfPreview> {
  const show = usePdfPreview();
  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);
  return useCallback((...args: Parameters<typeof show>) => {
    if (mounted.current) show(...args);
  }, [show]) as ReturnType<typeof usePdfPreview>;
}
