import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Download, ShieldAlert, ShieldCheck } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { formatBytes, PORTAL_CATEGORY_LABELS, PORTAL_SCAN_LABELS, portalApiCode } from '@/lib/tax-portal';
import { safeExternalUrl } from '@/lib/safe-url';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  isViewOnlyLink, taxPortalApi, type TaxPortalDocument, type TaxPortalLink, type TaxPortalReturn, type TaxPortalUploadResult,
} from '@/services/tax-portal';
import { PortalUploadForm } from './PortalUploadForm';

/** How often a file still being checked for viruses is asked about, and for how long. */
export const SCAN_POLL_MS = 5_000;
export const SCAN_POLL_LIMIT = 36;

const WAITING = new Set(['pending', 'not_scanned']);

function DocumentRow({ document, onOpen, opening }: { document: TaxPortalDocument; onOpen: (document: TaxPortalDocument) => void; opening: boolean }): ReactElement {
  const scan = PORTAL_SCAN_LABELS[document.scan_status] ?? PORTAL_SCAN_LABELS.pending;
  const Icon = document.scan_status === 'clean' ? ShieldCheck : ShieldAlert;
  return (
    <li className="flex flex-col gap-3 rounded-xl border border-neutral-200 bg-white p-4 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0">
        <p className="break-words font-semibold text-neutral-950 [overflow-wrap:anywhere]">{document.filename}</p>
        <p className="mt-0.5 text-sm text-neutral-600">
          {PORTAL_CATEGORY_LABELS[document.category] ?? 'Document'} · {formatBytes(document.byte_size)} · {formatGuamDate(document.created_at)}
          {document.uploaded_by_you ? ' · Sent by you' : ''}
        </p>
        <p className="mt-2 flex flex-wrap items-center gap-2 text-sm text-neutral-700">
          <Badge variant={scan.variant}><Icon aria-hidden="true" className="mr-1 h-3.5 w-3.5" />{scan.label}</Badge>
          {document.scan_status !== 'clean' && <span>{scan.detail}</span>}
        </p>
      </div>
      {document.downloadable && document.scan_status === 'clean' && (
        <Button type="button" variant="outline" className="w-full sm:w-auto" loading={opening} onClick={() => onOpen(document)}>
          <Download aria-hidden="true" className="mr-2 h-4 w-4" />Download
        </Button>
      )}
    </li>
  );
}

/** The return's documents the client may see, and (when allowed) a way to send more. */
export function PortalDocuments({ link, taxReturn, sent, onDocumentsChanged }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  /** The last file sent from a request above, to show here at once. */
  sent?: TaxPortalUploadResult;
  onDocumentsChanged: () => void;
}): ReactElement {
  const [documents, setDocuments] = useState<TaxPortalDocument[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [opening, setOpening] = useState<number | null>(null);
  const [openProblem, setOpenProblem] = useState<string>();
  const [announcement, setAnnouncement] = useState('');
  const polls = useRef(0);
  const viewOnly = isViewOnlyLink(link);

  const load = useCallback(async (signal?: AbortSignal) => {
    const response = await taxPortalApi.documents(link.id, taxReturn.id, signal);
    return response.documents;
  }, [link.id, taxReturn.id]);

  // A new profile or return starts empty, never showing the last one's files.
  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    setDocuments(undefined);
    setAnnouncement('');
    polls.current = 0;
    load(controller.signal)
      .then((value) => { if (!controller.signal.aborted) setDocuments(value); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [load, attempt]);

  const add = useCallback((saved: TaxPortalDocument) => {
    polls.current = 0;
    setDocuments((current) => [saved, ...(current ?? []).filter((document) => document.id !== saved.id)]);
  }, []);
  useEffect(() => { if (sent && sent.document.tax_return_id === taxReturn.id) add(sent.document); }, [sent, add, taxReturn.id]);

  // Live scan status: while a file is still being checked, ask again every few seconds.
  const waiting = documents?.some((document) => WAITING.has(document.scan_status)) ?? false;
  useEffect(() => {
    if (!waiting || polls.current >= SCAN_POLL_LIMIT) return undefined;
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      polls.current += 1;
      load(controller.signal).then((next) => {
        if (controller.signal.aborted) return;
        const finished = next.filter((document) => !WAITING.has(document.scan_status)
          && documents?.some((before) => before.id === document.id && WAITING.has(before.scan_status)));
        setDocuments(next);
        if (finished.length > 0) {
          setAnnouncement(finished.map((document) => `${document.filename}: ${PORTAL_SCAN_LABELS[document.scan_status]?.label ?? 'checked'}`).join('. '));
          onDocumentsChanged();
        }
      }).catch(() => undefined);
    }, SCAN_POLL_MS);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [waiting, documents, load, onDocumentsChanged]);

  const open = async (document: TaxPortalDocument) => {
    setOpening(document.id);
    setOpenProblem(undefined);
    try {
      const target = await taxPortalApi.downloadLink(link.id, taxReturn.id, document.id);
      const url = safeExternalUrl(target.url);
      if (!url) throw new Error('unsafe link');
      window.location.assign(url);
    } catch (error) {
      if (portalApiCode(error) === 'tax_document_not_clean') {
        const status = (error as ApiError).data as { scan_status?: TaxPortalDocument['scan_status'] };
        if (status.scan_status) {
          setDocuments((current) => current?.map((item) => (item.id === document.id ? { ...item, scan_status: status.scan_status!, downloadable: false } : item)));
        }
        setOpenProblem('This file can’t be opened until the virus check finds it clean.');
      } else {
        setOpenProblem('The file couldn’t be opened. Try again.');
      }
    } finally {
      setOpening(null);
    }
  };

  const uploadAllowed = !viewOnly && taxReturn.documents_enabled;

  return (
    <section aria-labelledby="portal-documents-title" className="space-y-3">
      <h2 id="portal-documents-title" className="text-lg font-bold text-neutral-950">Documents</h2>
      <p role="status" aria-live="polite" className="sr-only">{announcement}</p>
      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Your documents couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !documents ? (
        <LoadingRegion label="Loading documents"><Skeleton className="h-16 w-full" /></LoadingRegion>
      ) : documents.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 bg-white p-4 text-sm text-neutral-600">No documents on this return yet.</p>
      ) : (
        <ul className="space-y-2">
          {documents.map((document) => <DocumentRow key={document.id} document={document} opening={opening === document.id} onOpen={(item) => { void open(item); }} />)}
        </ul>
      )}
      {openProblem && <Alert tone="error">{openProblem}</Alert>}

      {viewOnly ? (
        <Alert tone="info">Your access is view and download only, so you can’t send documents here. The taxpayer can, or contact the tax preparer.</Alert>
      ) : !taxReturn.documents_enabled ? (
        <Alert tone="info">This return isn’t taking documents right now. If your tax preparer asked you for something, contact them.</Alert>
      ) : null}
      {uploadAllowed && (
        <PortalUploadForm
          link={link}
          taxReturn={taxReturn}
          requests={(taxReturn.document_requests ?? []).filter((request) => request.status === 'needed')}
          onUploaded={(result) => {
            add(result.document);
            onDocumentsChanged();
          }}
        />
      )}
    </section>
  );
}
