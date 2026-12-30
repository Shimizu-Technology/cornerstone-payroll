/* eslint-disable react-refresh/only-export-components */
import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from 'react';
import { Download, Printer, Search, X } from 'lucide-react';
// Keep the renderer and worker on the same compatibility build for older browsers.
import { getDocument, GlobalWorkerOptions, type PDFDocumentLoadingTask, type PDFDocumentProxy, type RenderTask } from 'pdfjs-dist/legacy/build/pdf.mjs';
import pdfWorkerUrl from 'pdfjs-dist/legacy/build/pdf.worker.min.mjs?url';
import { recordFileUse } from '@/lib/file-purpose';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from '@/components/ui/dialog';

GlobalWorkerOptions.workerSrc = pdfWorkerUrl;

export type PdfArtifact = { blob: Blob; filename: string; title?: string; note?: string };

function downloadPdf(artifact: PdfArtifact, url: string) {
  const link = document.createElement('a');
  link.href = url;
  link.download = artifact.filename;
  document.body.appendChild(link);
  link.click();
  link.remove();
}

export function PdfDocumentView({ blob, className, onPageRendered }: { blob: Blob | null; className?: string; onPageRendered?: () => void }) {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const [documentState, setDocumentState] = useState<{ blob: Blob; document: PDFDocumentProxy } | null>(null);
  const pdfDocument = documentState?.blob === blob ? documentState.document : null;
  const [pageNumber, setPageNumber] = useState(1);
  const [loading, setLoading] = useState(false);
  const [rendering, setRendering] = useState(false);
  const [paintedPage, setPaintedPage] = useState<{ document: PDFDocumentProxy; pageNumber: number } | null>(null);
  const pagePainted = paintedPage?.document === pdfDocument && paintedPage?.pageNumber === pageNumber;
  const [zoomed, setZoomed] = useState(false);
  const [error, setError] = useState<string | null>(null);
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
    setRendering(true);
    setPaintedPage(null);
    setError(null);
    void pdfDocument.getPage(pageNumber).then((page) => {
      if (cancelled || !canvasRef.current) return;
      const viewport = page.getViewport({ scale: 1.75 });
      const canvas = canvasRef.current;
      canvas.width = Math.ceil(viewport.width);
      canvas.height = Math.ceil(viewport.height);
      task = page.render({ canvas, viewport });
      return task.promise;
    }).then(() => {
      if (!cancelled) {
        setPaintedPage({ document: pdfDocument, pageNumber });
        onPageRendered?.();
        setRendering(false);
      }
    }).catch(() => {
      if (!cancelled) {
        setRendering(false);
        setError('This page could not be displayed. Download the PDF to view it in another viewer.');
      }
    });
    return () => {
      cancelled = true;
      task?.cancel();
    };
  }, [pdfDocument, pageNumber, onPageRendered]);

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

export function PdfPreview({ artifact, onClose, actions }: { artifact: PdfArtifact | null; onClose: () => void; actions?: ReactNode }) {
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

  return (
    <Dialog open={Boolean(artifact)} onOpenChange={(open) => { if (!open) onClose(); }}>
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
              <Button variant="outline" disabled={!url || !artifact} onClick={() => {
                if (!url || !artifact) return;
                downloadPdf(artifact, url);
                recordFileUse(artifact.blob, 'save');
              }}><Download className="mr-2 h-4 w-4" />Download</Button>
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
