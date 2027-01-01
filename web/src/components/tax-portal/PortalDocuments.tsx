import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Check, Clock, TriangleAlert } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { PORTAL_CATEGORY_LABELS, PORTAL_FILE_STATUS, plainMoment, portalApiCode, type SentNews } from '@/lib/tax-portal';
import { safeExternalUrl } from '@/lib/safe-url';
import { ApiError } from '@/services/api';
import {
  taxPortalApi, type TaxPortalDocument, type TaxPortalDocumentRequest, type TaxPortalLink, type TaxPortalReturn, type TaxPortalUploadResult,
} from '@/services/tax-portal';
import { PortalNews } from './PortalNews';
import { PortalUploadForm } from './PortalUploadForm';

/** How often a file still being checked for viruses is asked about, and for how long. */
export const SCAN_POLL_MS = 5_000;
export const SCAN_POLL_LIMIT = 36;

const WAITING = new Set(['pending', 'not_scanned']);
const isRefused = (document: TaxPortalDocument) => document.scan_status === 'infected' || document.scan_status === 'error';

const ROW = 'flex items-start gap-3 py-3 [overflow-wrap:anywhere]';

function DocumentRow({ document, request, firmName, canSend, opening, onOpen }: {
  document: TaxPortalDocument;
  /** What we asked for that this file answered. */
  request?: TaxPortalDocumentRequest;
  firmName: string;
  canSend: boolean;
  opening: boolean;
  onOpen: (document: TaxPortalDocument) => void;
}): ReactElement {
  const status = document.scan_status === 'clean' ? undefined : PORTAL_FILE_STATUS[document.scan_status];
  const blocked = isRefused(document);
  const Icon = blocked ? TriangleAlert : status ? Clock : Check;
  const kind = request?.label ?? (document.category === 'other' ? undefined : PORTAL_CATEGORY_LABELS[document.category]);
  const from = document.uploaded_by_you ? 'Sent by you' : document.upload_source === 'portal' ? 'Sent' : `From ${firmName},`;
  return (
    <li className={ROW}>
      <Icon aria-hidden="true" className={`mt-0.5 h-5 w-5 shrink-0 ${blocked ? 'text-danger-700' : status ? 'text-neutral-500' : 'text-success-700'}`} />
      <div className="flex min-w-0 flex-1 flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <div className="min-w-0 flex-[1_1_10rem]">
          <p className="font-semibold text-neutral-950">{document.filename}</p>
          <p className="text-sm leading-6 text-neutral-600">{kind ? `${kind} · ` : ''}{from} {plainMoment(document.created_at)}</p>
          {status && <p className={`text-sm leading-6 ${blocked ? 'font-medium text-danger-800' : 'text-neutral-700'}`}>{status.what}{canSend && status.next ? ` ${status.next}` : ''}</p>}
        </div>
        {document.downloadable && !status && (
          <Button type="button" variant="outline" aria-label={`Download ${document.filename}`} loading={opening} onClick={() => onOpen(document)}>
            Download
          </Button>
        )}
      </div>
    </li>
  );
}

/** What the client sent and what the office shared, and (when allowed) a way to send more. */
export function PortalDocuments({ link, taxReturn, firmName, canSend, sent, waitingOn, news, onPick, onUploaded, onRefused, onDocumentsChanged }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  firmName: string;
  canSend: boolean;
  /** The last file sent from this page, to show here at once. */
  sent?: TaxPortalUploadResult;
  /** The file the page is still saying thank you for. */
  waitingOn?: number;
  /** What became of the last file sent from here. */
  news?: SentNews;
  onPick: () => void;
  onUploaded: (result: TaxPortalUploadResult, news: SentNews) => void;
  /** Told when the virus check refuses the file in `waitingOn`. */
  onRefused: () => void;
  onDocumentsChanged: () => void;
}): ReactElement {
  const [documents, setDocuments] = useState<TaxPortalDocument[]>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [opening, setOpening] = useState<number | null>(null);
  const [openProblem, setOpenProblem] = useState<string>();
  const [announcement, setAnnouncement] = useState('');
  const [holding, setHolding] = useState(false);
  const polls = useRef(0);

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
          setAnnouncement(finished.map((document) => `${document.filename}: ${document.scan_status === 'clean' ? 'ready to open.' : PORTAL_FILE_STATUS[document.scan_status as 'infected' | 'error'].what}`).join(' '));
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
        setOpenProblem('This file can’t be opened right now. We’re still checking it, or it has a virus.');
      } else {
        setOpenProblem('The file couldn’t be opened. Try again.');
      }
    } finally {
      setOpening(null);
    }
  };

  const refused = documents?.some((document) => document.id === waitingOn && isRefused(document)) ?? false;
  useEffect(() => { if (refused) onRefused(); }, [refused, onRefused]);

  const answered = new Map(taxReturn.document_requests.filter((request) => request.status === 'received' && request.document_id).map((request) => [request.document_id, request]));
  // On paper, or a file the client can't open here: still theirs, and still in.
  const withoutFile = documents
    ? taxReturn.document_requests.filter((request) => request.status === 'received' && !documents.some((document) => document.id === request.document_id)) : [];

  return (
    <section aria-labelledby="portal-documents-title" className="space-y-2 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <h2 id="portal-documents-title" className="font-display text-lg font-bold text-neutral-950">Your papers</h2>
      <p role="status" aria-live="polite" className="sr-only">{announcement}</p>
      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Your papers couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !documents ? (
        <LoadingRegion label="Loading your papers"><Skeleton className="h-16 w-full" /></LoadingRegion>
      ) : documents.length + withoutFile.length === 0 ? (
        <p className="text-base text-neutral-600">None yet.</p>
      ) : (
        <ul aria-label="Your papers" className="divide-y divide-neutral-200">
          {documents.map((document) => (
            <DocumentRow key={document.id} document={document} request={answered.get(document.id)} firmName={firmName} canSend={canSend} opening={opening === document.id} onOpen={(item) => { void open(item); }} />
          ))}
          {withoutFile.map((request) => (
            <li key={`request-${request.id}`} className={ROW}>
              <Check aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-success-700" />
              <div className="min-w-0">
                <p className="font-semibold text-neutral-950">{request.label}</p>
                <p className="text-sm leading-6 text-neutral-600">We got it{request.on_paper ? ' on paper' : ''}{request.received_at ? ` ${plainMoment(request.received_at)}` : ''}</p>
              </div>
            </li>
          ))}
        </ul>
      )}
      {openProblem && <Alert tone="error">{openProblem}</Alert>}
      {/* With nothing named, "Send a paper" is at the top of the page instead. A file already in this form keeps it here. */}
      <div className="flex flex-col gap-3 pt-1 empty:hidden">
        {((canSend && taxReturn.papers_needed !== 'any') || holding) && (
          <PortalUploadForm
            link={link}
            taxReturn={taxReturn}
            requests={taxReturn.document_requests.filter((request) => request.status === 'needed')}
            startLabel="Send another paper"
            primary={false}
            onPick={onPick}
            onUploaded={onUploaded}
            onHoldChange={setHolding}
          />
        )}
        <PortalNews news={news} />
      </div>
    </section>
  );
}
