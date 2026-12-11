import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Download, Eye, EyeOff, FileUp, RefreshCw, ShieldAlert, ShieldCheck, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import {
  DOCUMENT_CATEGORY_LABELS, errorCode, formatFileSize, SCAN_STATUS_LABELS, TAX_DOCUMENT_MAX_BYTES, validationMessage,
} from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxDocument, type TaxDocumentCategory } from '@/services/tax-practice';
import { CheckboxRow, ConfirmDialog } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

const CATEGORIES = Object.keys(DOCUMENT_CATEGORY_LABELS) as TaxDocumentCategory[];

/** Adds documents not already listed, so an upload followed by "Show more documents" never lists a file twice. */
function mergeDocuments(current: TaxDocument[] | undefined, added: TaxDocument[]): TaxDocument[] {
  const seen = new Set((current ?? []).map((document) => document.id));
  return [...(current ?? []), ...added.filter((document) => !seen.has(document.id))];
}

/** A failed upload, in plain English, with what to do next. */
function uploadProblem(error: unknown): string {
  const code = errorCode(error);
  if (code === 'tax_document_file_invalid') return `${validationMessage(error, 'This file can’t be uploaded.')} Choose a PDF, image or office document up to 50 MB.`;
  if (code === 'tax_document_uploads_unavailable') return 'Uploads are paused because the virus scanner or document storage isn’t ready. Nothing was uploaded. Try again later.';
  if (code === 'tax_document_storage_unavailable') return 'Document storage is briefly unavailable. Nothing was uploaded. Try again in a few minutes.';
  if (error instanceof ApiError && error.status === 413) return 'This file is larger than 50 MB. Choose a smaller file or split it.';
  return `${validationMessage(error, 'The file couldn’t be uploaded.')} Nothing was uploaded.`;
}

interface UploadFormProps {
  returnId: number;
  onUploaded: (document: TaxDocument) => void;
}

function UploadForm({ returnId, onUploaded }: UploadFormProps): ReactElement {
  const [file, setFile] = useState<File | null>(null);
  const [category, setCategory] = useState<TaxDocumentCategory>('other');
  const [description, setDescription] = useState('');
  const [clientVisible, setClientVisible] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [busy, run] = useSingleFlight();
  const inputRef = useRef<HTMLInputElement>(null);

  function choose(next: File | null): void {
    setProblem(undefined);
    if (next && next.size > TAX_DOCUMENT_MAX_BYTES) {
      setFile(null);
      if (inputRef.current) inputRef.current.value = '';
      setProblem(`${next.name} is ${formatFileSize(next.size)}. Files can be up to 50 MB. Choose a smaller file or split it.`);
      return;
    }
    if (next && next.size === 0) {
      setFile(null);
      if (inputRef.current) inputRef.current.value = '';
      setProblem(`${next.name} is empty. Choose the file again.`);
      return;
    }
    setFile(next);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!file) {
      setProblem('Choose a file to upload.');
      return;
    }
    void run(async () => {
      try {
        const document = await taxPracticeApi.uploadDocument(returnId, file, { category, description: description.trim() || undefined, client_visible: clientVisible });
        onUploaded(document);
        setFile(null);
        setDescription('');
        setClientVisible(false);
        if (inputRef.current) inputRef.current.value = '';
      } catch (error) {
        setProblem(uploadProblem(error));
      }
    });
  }

  const inputId = `tax-document-file-${returnId}`;
  return (
    <form noValidate onSubmit={submit} className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-4" aria-label="Upload a document">
      <div className="space-y-1.5">
        <label htmlFor={inputId} className={FIELD_LABEL}>Choose a file</label>
        <input
          ref={inputRef}
          id={inputId}
          type="file"
          className="block min-h-11 w-full max-w-full rounded-xl border border-neutral-300 bg-white px-3 py-2 text-sm text-neutral-800 file:mr-3 file:min-h-9 file:rounded-full file:border-0 file:bg-primary-50 file:px-4 file:text-sm file:font-semibold file:text-primary-800"
          onChange={(event) => choose(event.target.files?.[0] ?? null)}
        />
        <p className="text-xs text-neutral-600">Up to 50 MB. Every file is checked for viruses before anyone can open it.</p>
      </div>
      <div className="grid gap-3 sm:grid-cols-2">
        <Select label="What is it?" value={category} onChange={(event) => setCategory(event.target.value as TaxDocumentCategory)}>
          {CATEGORIES.map((value) => <option key={value} value={value}>{DOCUMENT_CATEGORY_LABELS[value]}</option>)}
        </Select>
        <Input label="Description (optional)" autoComplete="off" value={description} onChange={(event) => setDescription(event.target.value)} />
      </div>
      <CheckboxRow
        label="Show to the client in their portal"
        hint="Off unless you turn it on, so drafts and internal files stay private."
        checked={clientVisible}
        onChange={setClientVisible}
      />
      {problem && <Alert tone="error">{problem}</Alert>}
      <Button type="submit" loading={busy}><FileUp aria-hidden="true" className="mr-2 h-4 w-4" />Upload</Button>
    </form>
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

const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

interface DocumentRowProps {
  returnId: number;
  document: TaxDocument;
  onChange: (document: TaxDocument) => void;
  onDelete: (document: TaxDocument) => void;
}

function DocumentRow({ returnId, document, onChange, onDelete }: DocumentRowProps): ReactElement {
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
    <li className="space-y-2 px-4 py-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <p className="break-all font-semibold text-neutral-950">{document.filename}</p>
          <p className="text-sm text-neutral-600">
            {formatFileSize(document.byte_size)} · added {formatGuamDate(document.created_at)}{document.uploaded_by ? ` by ${document.uploaded_by.name}` : ''}
            {document.description ? ` · ${document.description}` : ''}
          </p>
          <div className="mt-1.5 flex flex-wrap gap-1.5">
            <ScanBadge document={document} />
            <Badge variant={document.client_visible ? 'info' : 'outline'}>
              {document.client_visible ? 'Client can see it' : 'Staff only'}
            </Badge>
          </div>
        </div>
        <div className="flex shrink-0 flex-wrap items-center gap-1">
          {document.scan_status === 'error' && (
            <Button type="button" variant="outline" disabled={busy} onClick={rescan}>
              <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Check again
            </Button>
          )}
          <Button type="button" variant="outline" disabled={!document.downloadable || busy} onClick={download} aria-describedby={document.downloadable ? undefined : `tax-document-scan-${document.id}`}>
            <Download aria-hidden="true" className="mr-2 h-4 w-4" />Download
          </Button>
          <button
            type="button"
            className={iconButton}
            disabled={busy}
            aria-label={document.client_visible ? `Hide ${document.filename} from the client` : `Show ${document.filename} to the client`}
            onClick={() => save({ client_visible: !document.client_visible })}
          >
            {document.client_visible ? <EyeOff aria-hidden="true" className="h-4 w-4" /> : <Eye aria-hidden="true" className="h-4 w-4" />}
          </button>
          <button type="button" className={iconButton} disabled={busy} aria-label={`Delete ${document.filename}`} onClick={() => onDelete(document)}>
            <Trash2 aria-hidden="true" className="h-4 w-4" />
          </button>
        </div>
      </div>
      {!document.downloadable && <p id={`tax-document-scan-${document.id}`} className="text-sm text-neutral-700">{scan.detail}</p>}
      <div className="sm:w-64">
        <Select label="Category" value={document.category} disabled={busy} onChange={(event) => save({ category: event.target.value as TaxDocumentCategory })}>
          {CATEGORIES.map((value) => <option key={value} value={value}>{DOCUMENT_CATEGORY_LABELS[value]}</option>)}
        </Select>
      </div>
      {problem && <Alert tone="error">{problem}</Alert>}
    </li>
  );
}

/**
 * A return's private Tax Documents Vault. Files land in quarantine and can be
 * opened only after the virus scan finds them clean; staff uploads stay
 * hidden from the client unless someone shows them.
 */
export function TaxDocumentVault({ returnId }: { returnId: number }): ReactElement {
  const [documents, setDocuments] = useState<TaxDocument[]>();
  const [nextAfterId, setNextAfterId] = useState<number | null>(null);
  const [loadError, setLoadError] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [loadingMore, setLoadingMore] = useState(false);
  const [deleting, setDeleting] = useState<TaxDocument | null>(null);
  const [deleteProblem, setDeleteProblem] = useState<string>();
  const [notice, setNotice] = useState<{ tone: 'success' | 'error'; text: string }>();
  const [busy, run] = useSingleFlight();
  const generation = useRef(0);

  useEffect(() => {
    const controller = new AbortController();
    generation.current += 1;
    setLoadError(false);
    setLoadingMore(false);
    taxPracticeApi.listDocuments(returnId, {}, controller.signal)
      .then((page) => {
        if (controller.signal.aborted) return;
        setDocuments(page.documents);
        setNextAfterId(page.nextAfterId);
      })
      .catch(() => { if (!controller.signal.aborted) setLoadError(true); });
    return () => controller.abort();
  }, [returnId, attempt]);

  const replace = useCallback((document: TaxDocument) => {
    setDocuments((current) => current?.map((item) => (item.id === document.id ? document : item)));
  }, []);

  async function loadMore(): Promise<void> {
    if (!nextAfterId || loadingMore) return;
    const started = generation.current;
    setLoadingMore(true);
    try {
      const page = await taxPracticeApi.listDocuments(returnId, { after_id: nextAfterId });
      if (generation.current !== started) return;
      setDocuments((current) => mergeDocuments(current, page.documents));
      setNextAfterId(page.nextAfterId);
    } catch {
      if (generation.current === started) setNotice({ tone: 'error', text: 'More documents couldn’t be loaded. Try again.' });
    } finally {
      if (generation.current === started) setLoadingMore(false);
    }
  }

  function confirmDelete(): void {
    if (!deleting) return;
    void run(async () => {
      setDeleteProblem(undefined);
      try {
        await taxPracticeApi.deleteDocument(returnId, deleting.id);
        setDocuments((current) => current?.filter((item) => item.id !== deleting.id));
        setNotice({ tone: 'success', text: `${deleting.filename} was deleted.` });
        setDeleting(null);
      } catch (error) {
        const code = errorCode(error);
        setDeleteProblem(code === 'tax_document_is_consent_evidence'
          ? 'This file is the taxpayer’s signed copy of a §7216 consent, so it’s kept for the record and can’t be deleted. Revoking the consent doesn’t remove it either.'
          : error instanceof ApiError && error.status === 404
            ? 'This file was already deleted.'
            : `${validationMessage(error, 'The file couldn’t be deleted.')} Nothing was deleted.`);
        if (error instanceof ApiError && error.status === 404) setDocuments((current) => current?.filter((item) => item.id !== deleting.id));
      }
    });
  }

  const checking = documents?.some((document) => document.scan_status === 'pending' || document.scan_status === 'not_scanned');

  return (
    <section aria-labelledby="tax-vault-title" className="space-y-4">
      <div>
        <h2 id="tax-vault-title" className="text-base font-bold text-neutral-950">Documents</h2>
        <p className="mt-1 max-w-3xl text-sm text-neutral-600">
          This return’s private document vault. Files open only after the virus scan finds them clean, and stay staff-only unless you show them to the client.
        </p>
      </div>
      <UploadForm returnId={returnId} onUploaded={(document) => {
        setDocuments((current) => mergeDocuments(current, [document]));
        setNotice({ tone: 'success', text: `${document.filename} was uploaded. It can be opened once the virus scan finds it clean.` });
      }} />
      <div aria-live="polite">{notice && <Alert tone={notice.tone}>{notice.text}</Alert>}</div>
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>The documents couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !documents ? (
        <WorkspaceLoader label="Loading documents" minHeightClassName="min-h-32" />
      ) : documents.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No documents on this return yet.</p>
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
          <ul aria-label="Documents on this return" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
            {documents.map((document) => (
              <DocumentRow
                key={document.id}
                returnId={returnId}
                document={document}
                onChange={replace}
                onDelete={(item) => { setDeleteProblem(undefined); setNotice(undefined); setDeleting(item); }}
              />
            ))}
          </ul>
          {nextAfterId && (
            <Button type="button" variant="outline" loading={loadingMore} onClick={() => { void loadMore(); }}>Show more documents</Button>
          )}
        </>
      )}

      <ConfirmDialog
        open={deleting !== null}
        title={`Delete ${deleting?.filename ?? 'this file'}?`}
        description="The file is removed from the vault for everyone, including the client. A record that it was deleted stays in the audit log."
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
