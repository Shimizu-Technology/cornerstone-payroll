import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Download, Eye, EyeOff, FileSearch, FileUp, RefreshCw, ShieldAlert, ShieldCheck, Trash2, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import {
  DOCUMENT_CATEGORIES, DOCUMENT_CATEGORY_LABELS, errorCode, formatFileSize, guessDocumentCategory, SCAN_STATUS_LABELS, TAX_DOCUMENT_MAX_BYTES, validationMessage,
} from '@/lib/tax-practice';
import { cn, formatGuamDate } from '@/lib/utils';
import { useRefreshMark } from '@/hooks/useRefreshMark';
import { trackedFetch } from '@/lib/tracked-fetch';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxDocument, type TaxDocumentCategory, type TaxDocumentPage, type TaxDocumentRequest } from '@/services/tax-practice';
import { CheckboxRow, ConfirmDialog, TaxDialog } from './TaxFormParts';
import { SIGNED_FORM_LABEL, uploadProblem } from './taxUploads';
import { useSingleFlight } from './useSingleFlight';

const CATEGORIES = DOCUMENT_CATEGORIES;

/** Adds documents not already listed, so an upload followed by "Show more documents" never lists a file twice. */
function mergeDocuments(current: TaxDocument[] | undefined, added: TaxDocument[]): TaxDocument[] {
  const seen = new Set((current ?? []).map((document) => document.id));
  return [...(current ?? []), ...added.filter((document) => !seen.has(document.id))];
}

/**
 * The list from its start, as far as it already shows: everything somebody
 * asked to see, and what was added since. When it showed all there was, it
 * still does.
 */
async function readAsFar(returnId: number, listed: { documents: TaxDocument[]; more: boolean }, refresh: boolean, signal: AbortSignal): Promise<TaxDocumentPage> {
  const last = Math.max(0, ...listed.documents.map((document) => document.id));
  const many = listed.documents.length > 50;
  const params = { ...(refresh ? { refresh } : {}), ...(refresh || many ? { per_page: many ? 100 : 50 } : {}) };
  let { documents, nextAfterId } = await taxPracticeApi.listDocuments(returnId, params, signal);
  while (nextAfterId && !signal.aborted && (!listed.more || nextAfterId < last)) {
    const page: TaxDocumentPage = await taxPracticeApi.listDocuments(returnId, { ...params, per_page: 100, after_id: nextAfterId }, signal);
    documents = mergeDocuments(documents, page.documents);
    nextAfterId = page.nextAfterId;
  }
  return { documents, nextAfterId };
}

/** At most this many files go up in one batch. */
const MAX_BATCH = 20;

type QueueStatus = 'queued' | 'uploading' | 'done' | 'failed';
/** The taxpayer's signed signature form is stored as Other; naming it here lets the page ask when they signed. */
const SIGNED_FORM = 'signed_form';
type UploadKind = TaxDocumentCategory | typeof SIGNED_FORM;
interface QueuedFile { key: string; file: File; category: UploadKind; status: QueueStatus; problem?: string }

const QUEUE_STATUS_LABELS: Record<QueueStatus, string> = {
  queued: 'Ready to upload', uploading: 'Uploading…', done: 'Uploaded', failed: 'Not uploaded',
};

/** A best guess at the kind of file from its name, so most files need no change. */
function guessKind(name: string): UploadKind {
  return /8879|8453|signature/.test(name.toLowerCase()) ? SIGNED_FORM : guessDocumentCategory(name);
}

interface AddPaperProps {
  returnId: number;
  /** Called once a batch finishes, with every file that went up. */
  onUploaded: (documents: TaxDocument[], signedForm?: TaxDocument) => void;
  /** With the client's signed form, if one of the files that went up is it. */
  onClose: (signedForm?: TaxDocument) => void;
}

/** Add one or several files. Closes by itself once everything is in. */
function AddPaperDialog({ returnId, onUploaded, onClose }: AddPaperProps): ReactElement {
  const [queue, setQueue] = useState<QueuedFile[]>([]);
  const [description, setDescription] = useState('');
  const [clientVisible, setClientVisible] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [dragging, setDragging] = useState(false);
  const [busy, run] = useSingleFlight();
  const inputRef = useRef<HTMLInputElement>(null);
  const keySeed = useRef(0);
  const signed = useRef<TaxDocument>(undefined);
  const close = () => onClose(signed.current);

  function add(files: File[]): void {
    setProblem(undefined);
    const refused: string[] = [];
    const accepted: QueuedFile[] = [];
    for (const file of files) {
      if (file.size > TAX_DOCUMENT_MAX_BYTES) {
        refused.push(`${file.name} is ${formatFileSize(file.size)}. Files can be up to 50 MB. Choose a smaller file or split it.`);
      } else if (file.size === 0) {
        refused.push(`${file.name} is empty. Choose the file again.`);
      } else {
        keySeed.current += 1;
        accepted.push({ key: `f${keySeed.current}`, file, category: guessKind(file.name), status: 'queued' });
      }
    }
    const waitingNow = queue.filter((item) => item.status !== 'done');
    const room = Math.max(0, MAX_BATCH - waitingNow.length);
    if (accepted.length > room) refused.push(`Up to ${MAX_BATCH} files go up at a time. Upload these first, then add the rest.`);
    const toAdd = accepted.slice(0, room);
    if (toAdd.length > 0) {
      setQueue((current) => {
        const waiting = current.filter((item) => item.status !== 'done');
        return [...waiting, ...toAdd.slice(0, Math.max(0, MAX_BATCH - waiting.length))];
      });
    }
    if (refused.length) setProblem(refused.join(' '));
    if (inputRef.current) inputRef.current.value = '';
  }

  const patch = (key: string, changes: Partial<QueuedFile>) =>
    setQueue((current) => current.map((item) => (item.key === key ? { ...item, ...changes } : item)));

  function submit(event: FormEvent): void {
    event.preventDefault();
    const pending = queue.filter((item) => item.status === 'queued' || item.status === 'failed');
    if (pending.length === 0) {
      setProblem('Choose a file to upload.');
      return;
    }
    void run(async () => {
      setProblem(undefined);
      const uploaded: TaxDocument[] = [];
      // One at a time, so each file shows where it stands and one failure never stops the rest.
      for (const item of pending) {
        patch(item.key, { status: 'uploading', problem: undefined });
        try {
          const document = await taxPracticeApi.uploadDocument(returnId, item.file, {
            category: item.category === SIGNED_FORM ? 'other' : item.category,
            description: description.trim() || (item.category === SIGNED_FORM ? SIGNED_FORM_LABEL : undefined), client_visible: clientVisible,
          });
          uploaded.push(document);
          if (item.category === SIGNED_FORM) signed.current = document;
          patch(item.key, { status: 'done' });
        } catch (error) {
          patch(item.key, { status: 'failed', problem: uploadProblem(error) });
        }
      }
      if (uploaded.length === 0) return;
      onUploaded(uploaded, signed.current);
      setQueue((current) => current.filter((item) => item.status !== 'done'));
      if (uploaded.length === pending.length) close();
    });
  }

  const waiting = queue.filter((item) => item.status !== 'done');
  const inputId = `tax-document-file-${returnId}`;
  const uploadLabel = waiting.length > 1 ? `Upload ${waiting.length} files` : 'Upload';
  const formId = `tax-add-paper-${returnId}`;
  return (
    <TaxDialog
      open
      busy={busy}
      onOpenChange={(open) => { if (!open) close(); }}
      title="Add a paper"
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={close}>Cancel</Button>
        <Button type="submit" form={formId} loading={busy} disabled={waiting.length === 0}><FileUp aria-hidden="true" className="mr-2 h-4 w-4" />{uploadLabel}</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={submit} className="space-y-3" aria-label="Upload documents">
      <div
        data-testid="tax-document-dropzone"
        onDragEnter={(event) => { event.preventDefault(); setDragging(true); }}
        onDragOver={(event) => { event.preventDefault(); event.dataTransfer.dropEffect = 'copy'; setDragging(true); }}
        onDragLeave={(event) => { if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setDragging(false); }}
        onDrop={(event) => {
          event.preventDefault();
          setDragging(false);
          if (!busy) add(Array.from(event.dataTransfer.files ?? []));
        }}
        className={cn(
          'flex flex-col items-center gap-3 rounded-xl border-2 border-dashed px-4 py-6 text-center transition-colors',
          dragging ? 'border-primary-400 bg-primary-50/70' : 'border-neutral-300 bg-neutral-50/60',
        )}
      >
        <FileUp aria-hidden="true" className="h-6 w-6 text-neutral-500" />
        <p className="text-sm font-semibold text-neutral-800">Drag files here, or</p>
        <input
          ref={inputRef}
          id={inputId}
          type="file"
          multiple
          className="sr-only"
          disabled={busy}
          onChange={(event) => add(Array.from(event.target.files ?? []))}
        />
        <label
          htmlFor={inputId}
          className="inline-flex min-h-11 cursor-pointer items-center justify-center rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800 focus-within:ring-2 focus-within:ring-primary-300 sm:min-h-10 [input:focus-visible+&]:ring-2 [input:focus-visible+&]:ring-primary-300 [input:focus-visible+&]:ring-offset-2"
        >
          Choose files
        </label>
        <p className="text-xs text-neutral-600">PDFs, images or office documents, up to 50 MB each. Every file is checked for viruses before anyone can open it.</p>
      </div>

      {waiting.length > 0 && (
        <ul aria-label="Files to upload" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
          {waiting.map((item) => (
            <li key={item.key} className="space-y-2 px-3 py-3">
              <div className="flex items-start justify-between gap-2">
                <div className="min-w-0">
                  <p className="break-all text-sm font-semibold text-neutral-950">{item.file.name}</p>
                  <p className="text-xs text-neutral-600">
                    {formatFileSize(item.file.size)} · <span data-testid="queue-status" className={item.status === 'failed' ? 'font-semibold text-danger-700' : undefined}>{QUEUE_STATUS_LABELS[item.status]}</span>
                  </p>
                </div>
                {item.status !== 'uploading' && (
                  <button
                    type="button"
                    className={iconButton}
                    disabled={busy}
                    aria-label={`Remove ${item.file.name} from the upload`}
                    onClick={() => setQueue((current) => current.filter((entry) => entry.key !== item.key))}
                  >
                    <X aria-hidden="true" className="h-4 w-4" />
                  </button>
                )}
              </div>
              <div className="sm:w-64">
                <Select
                  label={`What is ${item.file.name}?`}
                  value={item.category}
                  disabled={busy}
                  onChange={(event) => patch(item.key, { category: event.target.value as UploadKind })}
                >
                  <option value={SIGNED_FORM}>{SIGNED_FORM_LABEL}</option>
                  {CATEGORIES.map((value) => <option key={value} value={value}>{DOCUMENT_CATEGORY_LABELS[value]}</option>)}
                </Select>
              </div>
              {item.problem && <Alert tone="error">{item.problem}</Alert>}
            </li>
          ))}
        </ul>
      )}

      {waiting.length > 0 && <>
      <Input label="Description (optional)" helperText={waiting.length > 1 ? 'Added to every file in this upload.' : undefined} autoComplete="off" value={description} onChange={(event) => setDescription(event.target.value)} />
      <CheckboxRow
        label="Show to the client in their portal"
        hint="Off unless you turn it on, so drafts and internal files stay private."
        checked={clientVisible}
        onChange={setClientVisible}
      />
      </>}
      {problem && <Alert tone="error">{problem}</Alert>}
      </form>
    </TaxDialog>
  );
}

function ScanBadge({ document }: { document: TaxDocument }): ReactElement {
  const scan = SCAN_STATUS_LABELS[document.scan_status] ?? SCAN_STATUS_LABELS.pending;
  const Icon = document.scan_status === 'clean' ? ShieldCheck : ShieldAlert;
  return (
    <Badge variant={scan.variant}>
      <Icon aria-hidden="true" className="mr-1 h-3.5 w-3.5" />{scan.label}
    </Badge>
  );
}

/** Only clean PDFs and ordinary images open in the preview; everything else downloads. */
const PREVIEWABLE_TYPES = new Set(['application/pdf', 'image/png', 'image/jpeg', 'image/gif', 'image/webp']);

function canPreviewDocument(document: TaxDocument): boolean {
  return document.scan_status === 'clean' && document.downloadable && PREVIEWABLE_TYPES.has(document.content_type);
}

interface PreviewState { document: TaxDocument; src?: string; problem?: string }

/**
 * Shows a clean PDF or image in a vertical-only dialog. The file is fetched
 * through the same clean-only link as Download (asked for "inline") and shown
 * from a blob URL, revoked when the dialog closes or the page leaves. Where
 * storage won't hand the file to the page directly, the short-lived inline
 * link itself is shown.
 */
function DocumentPreviewDialog({ returnId, document, onClose, onBlocked }: {
  returnId: number;
  document: TaxDocument | null;
  onClose: () => void;
  onBlocked: (document: TaxDocument, scanStatus: TaxDocument['scan_status']) => void;
}): ReactElement {
  const [preview, setPreview] = useState<PreviewState>();

  useEffect(() => {
    if (!document) {
      setPreview(undefined);
      return undefined;
    }
    if (!canPreviewDocument(document)) {
      setPreview({ document, problem: 'Only a PDF or image that passed the virus check can be previewed.' });
      return undefined;
    }
    const controller = new AbortController();
    let blobUrl: string | undefined;
    setPreview({ document });
    void (async () => {
      try {
        const link = await taxPracticeApi.documentDownloadUrl(returnId, document.id, 'inline');
        if (controller.signal.aborted) return;
        let validatedUrl: string;
        try {
          const parsed = new URL(link.url.trim());
          if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
            throw new Error('Unsupported preview URL protocol');
          }
          validatedUrl = parsed.toString();
        } catch {
          setPreview({ document, problem: 'The preview couldn’t load. Try downloading the file instead.' });
          return;
        }
        let src = validatedUrl;
        let response: Response | undefined;
        try {
          response = await trackedFetch(validatedUrl, { signal: controller.signal, credentials: 'omit' });
        } catch {
          if (controller.signal.aborted) return;
          // Network or CORS fetch block: fall back to the validated short-lived signed HTTP(S) URL.
        }
        if (response) {
          if (!response.ok) throw new Error(`HTTP ${response.status}`);
          const blob = await response.blob();
          if (controller.signal.aborted) return;
          blobUrl = URL.createObjectURL(new Blob([blob], { type: document.content_type }));
          src = blobUrl;
        }
        setPreview({ document, src });
      } catch (error) {
        if (controller.signal.aborted) return;
        if (errorCode(error) === 'tax_document_not_clean') {
          const status = (error as ApiError).data as { scan_status?: TaxDocument['scan_status'] } | undefined;
          if (status?.scan_status) onBlocked(document, status.scan_status);
          setPreview({ document, problem: 'This file can’t be opened until the virus check finds it clean.' });
        } else {
          setPreview({ document, problem: 'The preview couldn’t load. Check your connection and try again, or download the file.' });
        }
      }
    })();
    return () => {
      controller.abort();
      if (blobUrl) URL.revokeObjectURL(blobUrl);
    };
  }, [document, returnId, onBlocked]);

  const isImage = document?.content_type.startsWith('image/');
  return (
    <TaxDialog
      open={document !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      wide
      title={document ? `Preview ${document.filename}` : 'Preview'}
      description={document ? `${DOCUMENT_CATEGORY_LABELS[document.category] ?? 'Document'} · ${formatFileSize(document.byte_size)}` : undefined}
      footer={<Button type="button" variant="ghost" onClick={onClose}>Close</Button>}
    >
      {preview?.problem ? (
        <Alert tone="error">{preview.problem}</Alert>
      ) : !preview?.src ? (
        <WorkspaceLoader label="Loading preview" minHeightClassName="min-h-40" />
      ) : isImage ? (
        <img src={preview.src} alt={preview.document.filename} referrerPolicy="no-referrer" className="mx-auto h-auto max-w-full rounded-lg" />
      ) : (
        <iframe src={preview.src} title={`Preview of ${preview.document.filename}`} referrerPolicy="no-referrer" className="h-[70dvh] w-full rounded-lg border border-neutral-200" />
      )}
    </TaxDialog>
  );
}

const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';
const wordButton = 'inline-flex min-h-11 items-center gap-1.5 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:min-h-9 sm:text-xs sm:pointer-coarse:min-h-11';

interface DocumentRowProps {
  returnId: number;
  document: TaxDocument;
  onChange: (document: TaxDocument) => void;
  onDelete: (document: TaxDocument) => void;
  onPreview: (document: TaxDocument) => void;
}

function DocumentRow({ returnId, document, onChange, onDelete, onPreview }: DocumentRowProps): ReactElement {
  const [busy, run] = useSingleFlight();
  const [problem, setProblem] = useState<string>();
  const scan = SCAN_STATUS_LABELS[document.scan_status] ?? SCAN_STATUS_LABELS.pending;

  function save(input: { category?: TaxDocumentCategory; client_visible?: boolean }): void {
    void run(async () => {
      setProblem(undefined);
      try {
        onChange(await taxPracticeApi.updateDocument(returnId, document.id, input));
      } catch (error) {
        setProblem(`${validationMessage(error, 'The document couldn’t be changed.')} Nothing was changed.`);
      }
    });
  }

  function download(): void {
    void run(async () => {
      setProblem(undefined);
      try {
        const link = await taxPracticeApi.documentDownloadUrl(returnId, document.id);
        const anchor = globalThis.document.createElement('a');
        anchor.href = link.url;
        anchor.rel = 'noopener noreferrer';
        anchor.click();
      } catch (error) {
        const code = errorCode(error);
        if (code === 'tax_document_not_clean') {
          const status = (error as ApiError).data as { scan_status?: TaxDocument['scan_status'] } | undefined;
          if (status?.scan_status) onChange({ ...document, scan_status: status.scan_status, downloadable: false });
          setProblem('This file can’t be opened until the virus scan finds it clean.');
        } else if (code === 'tax_document_storage_unavailable') {
          setProblem('Document storage is briefly unavailable. Try again in a few minutes.');
        } else {
          setProblem('The download couldn’t start. Check your connection and try again.');
        }
      }
    });
  }

  function rescan(): void {
    void run(async () => {
      setProblem(undefined);
      try {
        onChange(await taxPracticeApi.rescanDocument(returnId, document.id));
      } catch (error) {
        const code = errorCode(error);
        if (code === 'tax_document_uploads_unavailable') {
          setProblem('Rescanning is paused because the virus scanner or document storage isn’t ready. Try again later.');
        } else if (code === 'tax_document_not_rescanable') {
          const status = (error as ApiError).data as { scan_status?: TaxDocument['scan_status'] } | undefined;
          if (status?.scan_status) onChange({ ...document, scan_status: status.scan_status, downloadable: status.scan_status === 'clean' });
          setProblem('Only a file whose malware scan failed can be rescanned.');
        } else {
          setProblem('The rescan couldn’t be queued. Check your connection and try again.');
        }
      }
    });
  }

  return (
    <li id={`tax-document-row-${document.id}`} className="scroll-mt-24 space-y-2 py-2.5">
      <div className="flex flex-col gap-1.5 @min-[36rem]:flex-row @min-[36rem]:items-start @min-[36rem]:justify-between">
        <div className="min-w-0">
          <p className="break-all font-semibold text-neutral-950">{document.filename}</p>
          <p className="text-sm text-neutral-600 wrap-anywhere">
            {formatFileSize(document.byte_size)} · added {formatGuamDate(document.created_at)}{document.uploaded_by ? ` by ${document.uploaded_by.name}` : ''}
            {document.description ? ` · ${document.description}` : ''}
          </p>
          <div className="mt-1 flex flex-wrap items-center gap-1.5">
            <div className="w-44">
              <Select aria-label={`Kind of paper: ${document.filename}`} className="sm:min-h-8 sm:py-0.5 sm:text-[0.8125rem] sm:pointer-coarse:min-h-11" value={document.category} disabled={busy} onChange={(event) => save({ category: event.target.value as TaxDocumentCategory })}>
                {CATEGORIES.map((value) => <option key={value} value={value}>{DOCUMENT_CATEGORY_LABELS[value]}</option>)}
              </Select>
            </div>
            <ScanBadge document={document} />
            <Badge variant={document.client_visible ? 'info' : 'outline'}>
              {document.client_visible ? 'Client can see it' : 'Staff only'}
            </Badge>
          </div>
        </div>
        <div className="flex shrink-0 flex-wrap items-center gap-1">
          {document.scan_status === 'error' && (
            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={rescan}>
              <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Check again
            </Button>
          )}
          {canPreviewDocument(document) && (
            <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => onPreview(document)} aria-label={`Preview ${document.filename}`}>
              <FileSearch aria-hidden="true" className="mr-2 h-4 w-4" />Preview
            </Button>
          )}
          <Button type="button" size="sm" variant="outline" aria-label={`Download ${document.filename}`} disabled={!document.downloadable || busy} onClick={download} aria-describedby={document.downloadable ? undefined : `tax-document-scan-${document.id}`}>
            <Download aria-hidden="true" className="mr-2 h-4 w-4" />Download
          </Button>
          <button
            type="button"
            className={wordButton}
            disabled={busy}
            aria-label={document.client_visible ? `Hide ${document.filename} from the client` : `Show ${document.filename} to the client`}
            onClick={() => save({ client_visible: !document.client_visible })}
          >
            {document.client_visible
              ? <><EyeOff aria-hidden="true" className="h-4 w-4" />Hide from client</>
              : <><Eye aria-hidden="true" className="h-4 w-4" />Show to client</>}
          </button>
          <button type="button" className={cn(wordButton, 'text-danger-700 hover:bg-danger-50 hover:text-danger-800')} disabled={busy} aria-label={`Delete ${document.filename}`} onClick={() => onDelete(document)}>
            <Trash2 aria-hidden="true" className="h-4 w-4" />Delete
          </button>
        </div>
      </div>
      {!document.downloadable && <p id={`tax-document-scan-${document.id}`} className="text-sm text-neutral-700">{scan.detail}</p>}
      {problem && <Alert tone="error">{problem}</Alert>}
    </li>
  );
}

interface AskedAgain { id: number; label: string }

function quoted(labels: string[]): string {
  const names = labels.map((label) => `“${label}”`);
  return names.length > 1 ? `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}` : names[0] ?? '';
}

/** What a deleted file had answered is needed again, and nobody has told the client. */
function askedAgainSentence(items: AskedAgain[], clientSees?: boolean): string {
  if (items.length === 0) return '';
  const back = ` ${quoted(items.map((item) => item.label))} ${items.length === 1 ? 'is' : 'are'} back on ${clientSees ? 'the client’s' : 'this return’s'} list as needed.`;
  if (clientSees) return `${back} They aren’t emailed about it; choose Ask again above to email them.`;
  return `${back}${cantSeeYet(clientSees)}`;
}

/** Said only once it's known: the list may still be loading. */
function cantSeeYet(clientSees?: boolean): string {
  return clientSees === false ? ' The client can’t see that list in their portal yet.' : '';
}

/** What deleting this file asks the client for again: what it came in for, unless that has been asked for again since. */
function answeredBy(document: TaxDocument | null, requests: TaxDocumentRequest[] = []): string[] {
  const key = (label: string) => label.trim().toLowerCase();
  const listed = new Set(requests.filter((item) => item.status === 'needed').map((item) => key(item.label)));
  return requests.filter((item) => {
    if (item.status !== 'received' || item.document?.id !== document?.id || listed.has(key(item.label))) return false;
    listed.add(key(item.label));
    return true;
  }).map((item) => item.label);
}

/**
 * A return's private files. Each lands in quarantine and can be opened only
 * after the virus scan finds it clean; staff uploads stay hidden from the
 * client unless someone shows them.
 *
 * onDocumentsChanged gets how many live documents an upload added (positive) or a delete removed (negative), so the
 * packet button can keep its document count current without reloading the page.
 */
export function TaxDocumentVault({ returnId, adding, onAddingChange, requests, clientSeesRequests, onHaveAnotherFile, onDocumentsChanged, onSignedForm, added, papersVersion, refreshKey = 0 }: {
  returnId: number;
  /** The form to add files is open. */
  adding: boolean;
  onAddingChange: (adding: boolean) => void;
  /** What the client was asked for, once loaded, so a delete can say what it asks for again. */
  requests?: TaxDocumentRequest[];
  /** Whether the client can open that list in their portal, once loaded. */
  clientSeesRequests?: boolean;
  /** Staff deleted a duplicate: choose the file they kept for this request. */
  onHaveAnotherFile?: (requestId: number) => void;
  onDocumentsChanged?: (delta: number) => void;
  /** A file went up as the client's signed signature form. */
  onSignedForm?: (document: TaxDocument) => void;
  /** A file another form on the page put here. */
  added?: TaxDocument;
  /** Changes when any of the return's papers did, so the list is read again. */
  papersVersion?: string;
  /** A new value loads the list again (the client just sent a file). */
  refreshKey?: number;
}): ReactElement {
  const [documents, setDocuments] = useState<TaxDocument[]>();
  // Counts what changed the list here, so a read that began before it never puts the old list back.
  const changes = useRef(0);
  const [overtaken, setOvertaken] = useState(0);
  const changeList = useCallback((change: (current?: TaxDocument[]) => TaxDocument[] | undefined) => {
    changes.current += 1;
    setDocuments(change);
  }, []);
  const [nextAfterId, setNextAfterId] = useState<number | null>(null);
  const [loadError, setLoadError] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [loadingMore, setLoadingMore] = useState(false);
  const [deleting, setDeleting] = useState<TaxDocument | null>(null);
  const [deleteProblem, setDeleteProblem] = useState<string>();
  const [notice, setNotice] = useState<{ tone: 'success' | 'error'; text: string; askedAgain?: AskedAgain[] }>();
  const [busy, run] = useSingleFlight();
  const generation = useRef(0);
  const byItself = useRefreshMark(documents !== undefined, `${attempt}:${refreshKey}`);
  const listed = useRef<{ documents: TaxDocument[]; more: boolean }>({ documents: [], more: true });
  useEffect(() => { listed.current = { documents: documents ?? [], more: documents === undefined || nextAfterId !== null }; }, [documents, nextAfterId]);
  const [previewing, setPreviewing] = useState<TaxDocument | null>(null);
  const [scrollToId, setScrollToId] = useState<number>();
  // Documents this vault has already reported as removed, so a repeated delete (or a 404 after one) never takes the
  // return's document count down twice for the same file.
  const reportedRemoved = useRef(new Set<number>());

  const removeDocument = useCallback((id: number) => {
    changeList((current) => current?.filter((item) => item.id !== id));
    if (reportedRemoved.current.has(id)) return;
    reportedRemoved.current.add(id);
    onDocumentsChanged?.(-1);
  }, [onDocumentsChanged, changeList]);

  // After an upload, bring the newest file's row into view (on a phone it is below the form).
  useEffect(() => {
    if (!scrollToId) return;
    const row = globalThis.document.getElementById(`tax-document-row-${scrollToId}`);
    if (row && typeof row.scrollIntoView === 'function') row.scrollIntoView({ behavior: 'smooth', block: 'center' });
    setScrollToId(undefined);
  }, [scrollToId, documents]);

  const blockPreview = useCallback((document: TaxDocument, scanStatus: TaxDocument['scan_status']) => {
    changeList((current) => current?.map((item) => (item.id === document.id ? { ...item, scan_status: scanStatus, downloadable: false } : item)));
  }, [changeList]);

  useEffect(() => {
    const controller = new AbortController();
    generation.current += 1;
    setLoadError(false);
    setLoadingMore(false);
    const started = changes.current;
    readAsFar(returnId, listed.current, byItself(), controller.signal)
      .then((page) => {
        if (controller.signal.aborted) return;
        if (changes.current !== started) {
          setOvertaken((value) => value + 1);
          return;
        }
        setDocuments(page.documents);
        setNextAfterId(page.nextAfterId);
      })
      .catch(() => { if (!controller.signal.aborted) setLoadError(true); });
    return () => controller.abort();
  }, [returnId, attempt, refreshKey, papersVersion, overtaken, byItself]);

  useEffect(() => { if (added) changeList((current) => mergeDocuments(current, [added])); }, [added, changeList]);

  const replace = useCallback((document: TaxDocument) => {
    changeList((current) => current?.map((item) => (item.id === document.id ? document : item)));
  }, [changeList]);

  async function loadMore(): Promise<void> {
    if (!nextAfterId || loadingMore) return;
    const started = generation.current;
    setLoadingMore(true);
    try {
      const page = await taxPracticeApi.listDocuments(returnId, { after_id: nextAfterId });
      if (generation.current !== started) return;
      changeList((current) => mergeDocuments(current, page.documents));
      setNextAfterId(page.nextAfterId);
    } catch {
      if (generation.current === started) setNotice({ tone: 'error', text: 'More papers couldn’t be loaded. Try again.' });
    } finally {
      if (generation.current === started) setLoadingMore(false);
    }
  }

  function confirmDelete(): void {
    if (!deleting) return;
    void run(async () => {
      setDeleteProblem(undefined);
      try {
        const result = await taxPracticeApi.deleteDocument(returnId, deleting.id);
        removeDocument(deleting.id);
        setNotice({ tone: 'success', text: `${deleting.filename} was deleted.`, askedAgain: result?.asked_for_again });
        setDeleting(null);
      } catch (error) {
        // Already gone (someone else deleted it): drop the row, close the dialog so it can't be confirmed again,
        // and say so above the list.
        if (error instanceof ApiError && error.status === 404) {
          removeDocument(deleting.id);
          setNotice({ tone: 'success', text: `${deleting.filename} was already deleted.` });
          setDeleting(null);
          return;
        }
        const code = errorCode(error);
        setDeleteProblem(code === 'tax_document_is_consent_evidence'
          ? 'This file is the taxpayer’s signed copy of a §7216 consent, so it’s kept for the record and can’t be deleted. Revoking the consent doesn’t remove it either.'
          : `${validationMessage(error, 'The file couldn’t be deleted.')} Nothing was deleted.`);
      }
    });
  }

  function chooseAnother(item: AskedAgain): void {
    setNotice((current) => current && { ...current, askedAgain: current.askedAgain?.filter((other) => other.id !== item.id) });
    onHaveAnotherFile?.(item.id);
  }

  const answered = answeredBy(deleting, requests);
  const askedAgain = notice?.askedAgain ?? [];
  const checking = documents?.some((document) => document.scan_status === 'pending' || document.scan_status === 'not_scanned');

  return (
    <section aria-label="Files" className="space-y-2">
      {adding && <AddPaperDialog returnId={returnId} onClose={(signedForm) => { onAddingChange(false); if (signedForm) onSignedForm?.(signedForm); }} onUploaded={(uploaded, signedForm) => {
        changeList((current) => mergeDocuments(current, uploaded));
        if (uploaded.length > 0) onDocumentsChanged?.(uploaded.length);
        setNotice({
          tone: 'success',
          text: uploaded.length === 1
            ? `${uploaded[0].filename} was uploaded. It can be opened once the virus check finds it clean.`
            : `${uploaded.length} files were uploaded. Each can be opened once the virus check finds it clean.`,
        });
        if (!signedForm) setScrollToId(uploaded[uploaded.length - 1]?.id);
      }} />}
      <div aria-live="polite">
        {notice && (
          <Alert tone={notice.tone} className="space-y-3">
            <p className="break-words [overflow-wrap:anywhere]">{notice.text}{askedAgainSentence(askedAgain, clientSeesRequests)}</p>
            {onHaveAnotherFile && askedAgain.length > 0 && (
              <div className="flex flex-wrap gap-2">
                {askedAgain.map((item) => (
                  <Button key={item.id} type="button" variant="outline" className="h-auto min-h-11 whitespace-normal py-2 text-left" onClick={() => chooseAnother(item)}>
                    {askedAgain.length === 1 ? 'We have it in another file' : `We have “${item.label}” in another file`}
                  </Button>
                ))}
              </div>
            )}
          </Alert>
        )}
      </div>
      {loadError && (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{documents ? 'The latest files couldn’t be loaded.' : 'The files couldn’t be loaded.'}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      )}
      {!documents ? !loadError && (
        <WorkspaceLoader label="Loading documents" minHeightClassName="min-h-12" />
      ) : documents.length === 0 ? (
        <p className="text-sm text-neutral-600">No papers yet.</p>
      ) : (
        <>
          {checking && (
            <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <p className="text-sm text-neutral-700">Some files are still being checked for viruses.</p>
              <Button type="button" variant="ghost" onClick={() => setAttempt((value) => value + 1)}>
                <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Check again
              </Button>
            </div>
          )}
          <ul aria-label="Papers on this return" className="divide-y divide-neutral-200 border-t border-neutral-200">
            {documents.map((document) => (
              <DocumentRow
                key={document.id}
                returnId={returnId}
                document={document}
                onChange={replace}
                onDelete={(item) => { setDeleteProblem(undefined); setNotice(undefined); setDeleting(item); }}
                onPreview={setPreviewing}
              />
            ))}
          </ul>
          {nextAfterId && (
            <Button type="button" variant="outline" loading={loadingMore} onClick={() => { void loadMore(); }}>Show more papers</Button>
          )}
        </>
      )}

      <DocumentPreviewDialog returnId={returnId} document={previewing} onClose={() => setPreviewing(null)} onBlocked={blockPreview} />

      <ConfirmDialog
        open={deleting !== null}
        title={`Delete ${deleting?.filename ?? 'this file'}?`}
        description={answered.length > 0 ? (
          <div className="space-y-3">
            <p className="break-words font-semibold text-neutral-950 [overflow-wrap:anywhere]">
              This is the file for {quoted(answered)}. {clientSeesRequests
                ? `Deleting it asks the client for ${answered.length === 1 ? 'it' : 'them'} again.`
                : `Deleting it puts ${answered.length === 1 ? 'it' : 'them'} back on this return’s list as needed.${cantSeeYet(clientSeesRequests)}`}
            </p>
            <p>If you have {answered.length === 1 ? 'it' : 'them'} in another file, you can choose that one right after. The file is removed from the vault for everyone, including the client. A record that it was deleted stays in the audit log.</p>
          </div>
        ) : 'The file is removed from the vault for everyone, including the client. If it came in for something you asked for, that is needed again. A record that it was deleted stays in the audit log.'}
        confirmLabel="Delete file"
        danger
        busy={busy}
        error={deleteProblem}
        onCancel={() => setDeleting(null)}
        onConfirm={confirmDelete}
      />
    </section>
  );
}
