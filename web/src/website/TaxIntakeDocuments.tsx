import { useEffect, useId, useRef, useState, type ChangeEvent, type ReactElement } from 'react';
import { AlertTriangle, CheckCircle2, FileText, Loader2, RotateCcw, ShieldCheck, Upload } from 'lucide-react';
import { formatBytes } from '@/lib/tax-portal';
import { FallbackGuidance } from './InquiryForm';
import type { SiteColors } from './site-data';
import { UPLOAD_CATEGORIES } from './tax-intake-fields';
import { uploadIntakeDocument, type IntakeReceipt, type UploadLimits } from './submit-tax-intake';
import type { WebsiteBranding } from './types';

const ALLOWED_EXTENSIONS = ['pdf', 'png', 'jpg', 'jpeg'];
const ACCEPT = '.pdf,.png,.jpg,.jpeg,application/pdf,image/png,image/jpeg';

type UploadStatus = 'queued' | 'uploading' | 'uploaded' | 'failed';

interface UploadItem {
  key: string;
  file: File;
  category: string;
  status: UploadStatus;
  message?: string;
  /** Only a failure trying again could fix (the connection or the server). */
  retryable?: boolean;
}

const CLOSED_MESSAGE = 'Uploads for these answers have closed, usually because the office has started reviewing them. Bring other documents to the office instead.';
const LIMIT_MESSAGE = 'You’ve reached the limit of 15 files or 100 MB for one intake. Bring anything else to the office.';

interface TaxIntakeDocumentsProps {
  receipt: IntakeReceipt;
  branding: WebsiteBranding;
  siteName: string;
  colors: SiteColors;
  /** Front-desk kiosk: the office's contact details show as text, never as links. */
  kiosk: boolean;
  /** Whether a file is waiting or sending, so a kiosk countdown can wait for it. */
  onBusyChange: (busy: boolean) => void;
  /** A file finished (or failed): the visitor is still here. */
  onActivity: () => void;
}

/**
 * Supporting documents for a sent intake: PDFs and photos, one at a time,
 * with the remaining files and space always in view. Files stay in memory
 * only; unmounting (a kiosk reset) cancels the upload in flight.
 */
export function TaxIntakeDocuments({ receipt, branding, siteName, colors, kiosk, onBusyChange, onActivity }: TaxIntakeDocumentsProps): ReactElement {
  const id = useId();
  const [category, setCategory] = useState('w2');
  const [items, setItems] = useState<UploadItem[]>([]);
  const [limits, setLimits] = useState<UploadLimits>(receipt.uploadLimits);
  const [closed, setClosed] = useState(false);
  const [unavailable, setUnavailable] = useState(false);
  const [pickError, setPickError] = useState<string>();
  const controller = useRef<AbortController | null>(null);
  const sequence = useRef(0);

  const pending = items.filter((item) => item.status === 'queued' || item.status === 'uploading');
  const filesLeft = Math.max(0, limits.files_remaining - pending.length);
  const bytesLeft = Math.max(0, limits.bytes_remaining - pending.reduce((sum, item) => sum + item.file.size, 0));
  const busy = pending.length > 0;

  useEffect(() => { onBusyChange(busy); }, [busy, onBusyChange]);
  useEffect(() => () => controller.current?.abort(), []);

  useEffect(() => {
    if (items.some((item) => item.status === 'uploading')) return;
    const next = items.find((item) => item.status === 'queued');
    if (!next) return;
    const request = new AbortController();
    controller.current = request;
    setItems((current) => current.map((item) => (item.key === next.key ? { ...item, status: 'uploading', message: undefined } : item)));
    void uploadIntakeDocument(receipt, next.file, next.category, request.signal).then((result) => {
      if (request.signal.aborted) return;
      const finish = (changes: Partial<UploadItem>): void => {
        setItems((current) => current.map((item) => (item.key === next.key ? { ...item, ...changes } : item)));
      };
      if (result.kind === 'uploaded') {
        setLimits(result.limits);
        setUnavailable(false);
        finish({ status: 'uploaded' });
      } else if (result.kind === 'limit') {
        if (result.limits) setLimits(result.limits);
        finish({ status: 'failed', message: LIMIT_MESSAGE, retryable: false });
      } else if (result.kind === 'rejected') {
        finish({ status: 'failed', message: result.message, retryable: false });
      } else if (result.kind === 'closed') {
        setClosed(true);
        setItems((current) => current.map((item) => (
          item.key === next.key || item.status === 'queued' ? { ...item, status: 'failed', message: CLOSED_MESSAGE, retryable: false } : item
        )));
      } else {
        setUnavailable(true);
        finish({ status: 'failed', message: 'This file didn’t upload. Check your connection and try again.', retryable: true });
      }
      onActivity();
    });
  }, [items, receipt, onActivity]);

  const choose = (event: ChangeEvent<HTMLInputElement>): void => {
    const files = Array.from(event.target.files ?? []);
    event.target.value = '';
    if (files.length === 0) return;
    const accepted: UploadItem[] = [];
    const problems: string[] = [];
    let roomFiles = filesLeft;
    let roomBytes = bytesLeft;
    for (const file of files) {
      // A name with no dot (or only a leading one) has no extension at all.
      const dot = file.name.lastIndexOf('.');
      const extension = dot > 0 ? file.name.slice(dot + 1).toLowerCase() : '';
      if (!ALLOWED_EXTENSIONS.includes(extension)) problems.push(`${file.name}: use a PDF, PNG, or JPEG.`);
      else if (file.size === 0) problems.push(`${file.name}: this file is empty.`);
      else if (file.size > limits.max_file_bytes) problems.push(`${file.name}: each file can be up to ${formatBytes(limits.max_file_bytes)}.`);
      else if (roomFiles < 1) problems.push(`${file.name}: no files left for this intake.`);
      else if (file.size > roomBytes) problems.push(`${file.name}: only ${formatBytes(roomBytes)} of space is left.`);
      else {
        sequence.current += 1;
        accepted.push({ key: `upload-${sequence.current}`, file, category, status: 'queued' });
        roomFiles -= 1;
        roomBytes -= file.size;
      }
    }
    setPickError(problems.length > 0 ? problems.join(' ') : undefined);
    if (accepted.length > 0) setItems((current) => [...current, ...accepted]);
    onActivity();
  };

  const retry = (key: string): void => {
    setItems((current) => current.map((item) => (item.key === key ? { ...item, status: 'queued', message: undefined } : item)));
    onActivity();
  };

  const uploadedCount = items.filter((item) => item.status === 'uploaded').length;
  const input = 'mt-1.5 block min-h-11 w-full min-w-0 rounded-lg border border-slate-300 bg-white px-3 py-2 text-base text-slate-900 shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-offset-1';

  return (
    <section aria-labelledby={`${id}-heading`} className="min-w-0 rounded-2xl border border-slate-200 bg-white p-5 shadow-sm sm:p-8">
      <h2 id={`${id}-heading`} className="text-xl font-semibold text-slate-900">Add supporting documents <span className="font-normal text-slate-600">(optional)</span></h2>
      <p className="mt-1 text-slate-700">W-2s, 1099s, last year’s return, or letters from a tax office help {siteName} get started. You can also bring them to the office.</p>

      <dl className="mt-5 grid gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4 text-sm sm:grid-cols-3" aria-live="polite">
        <div className="min-w-0">
          <dt className="text-slate-600">Files left</dt>
          <dd className="mt-0.5 font-semibold text-slate-900" data-testid="intake-files-left">{filesLeft} of {limits.max_files}</dd>
        </div>
        <div className="min-w-0">
          <dt className="text-slate-600">Space left</dt>
          <dd className="mt-0.5 font-semibold text-slate-900" data-testid="intake-bytes-left">{formatBytes(bytesLeft)} of {formatBytes(limits.max_total_bytes)}</dd>
        </div>
        <div className="min-w-0">
          <dt className="text-slate-600">Each file</dt>
          <dd className="mt-0.5 font-semibold text-slate-900">PDF, PNG, or JPEG up to {formatBytes(limits.max_file_bytes)}</dd>
        </div>
      </dl>

      {unavailable && (
        <div role="alert" className="mt-5 rounded-xl border border-slate-300 bg-slate-50 p-4 text-slate-900">
          <p className="font-semibold">Uploads aren’t working right now.</p>
          <FallbackGuidance branding={branding} siteName={siteName} kiosk={kiosk} lead="Your answers were already sent. Try again in a few minutes, or bring your documents to the office" />
        </div>
      )}

      {closed ? (
        <p role="status" className="mt-5 flex items-start gap-2 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
          <AlertTriangle aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />{CLOSED_MESSAGE}
        </p>
      ) : (
        <div className="mt-5 grid gap-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-end">
          <div className="min-w-0">
            <label htmlFor={`${id}-category`} className="block text-sm font-medium text-slate-800">What are you adding?</label>
            <select id={`${id}-category`} value={category} onChange={(event) => setCategory(event.target.value)} className={input} style={{ ['--tw-ring-color' as string]: colors.primary }}>
              {UPLOAD_CATEGORIES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
            </select>
          </div>
          <div className="min-w-0">
            <label
              className={`inline-flex min-h-11 w-full cursor-pointer items-center justify-center gap-2 rounded-lg px-5 py-2.5 text-base font-semibold shadow-sm focus-within:ring-2 focus-within:ring-offset-2 sm:w-auto ${filesLeft < 1 ? 'cursor-not-allowed opacity-60' : 'hover:opacity-90'}`}
              style={{ backgroundColor: colors.primary, color: colors.onPrimary, ['--tw-ring-color' as string]: colors.primary }}
            >
              <input type="file" accept={ACCEPT} multiple className="sr-only" onChange={choose} disabled={filesLeft < 1} aria-describedby={pickError ? `${id}-pick-error` : undefined} />
              <Upload aria-hidden="true" className="h-5 w-5" />Choose files
            </label>
          </div>
        </div>
      )}
      {pickError && <p id={`${id}-pick-error`} role="alert" className="mt-3 text-sm text-red-700">{pickError}</p>}

      {items.length > 0 && (
        <ul aria-label="Your documents" className="mt-5 space-y-2">
          {items.map((item) => (
            <li key={item.key} className="flex min-w-0 flex-col gap-2 rounded-xl border border-slate-200 p-3 sm:flex-row sm:items-center sm:justify-between">
              <span className="flex min-w-0 items-start gap-3">
                <FileText aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-slate-600" />
                <span className="min-w-0">
                  <span className="block break-all font-medium text-slate-900">{item.file.name}</span>
                  <span className="block text-sm text-slate-600">
                    {UPLOAD_CATEGORIES.find(([value]) => value === item.category)?.[1] ?? 'Document'} · {formatBytes(item.file.size)}
                  </span>
                  {item.message && <span className="mt-1 block text-sm text-red-700">{item.message}</span>}
                </span>
              </span>
              <span className="flex shrink-0 items-center gap-2 text-sm">
                {item.status === 'queued' && <span className="text-slate-700">Waiting…</span>}
                {item.status === 'uploading' && <span className="inline-flex items-center gap-1.5 text-slate-700"><Loader2 aria-hidden="true" className="h-4 w-4 motion-safe:animate-spin" />Uploading…</span>}
                {item.status === 'uploaded' && (
                  <span className="inline-flex items-center gap-1.5 text-emerald-800"><ShieldCheck aria-hidden="true" className="h-4 w-4" />Received · virus check next</span>
                )}
                {item.status === 'failed' && item.retryable && !closed && (
                  <button type="button" onClick={() => retry(item.key)} aria-label={`Try uploading ${item.file.name} again`} className="inline-flex min-h-11 items-center gap-1.5 rounded-lg border border-slate-300 px-3 font-semibold text-slate-900 hover:bg-slate-50">
                    <RotateCcw aria-hidden="true" className="h-4 w-4" />Try again
                  </button>
                )}
              </span>
            </li>
          ))}
        </ul>
      )}
      <p className="sr-only" aria-live="polite">{busy ? 'Uploading your documents.' : uploadedCount > 0 ? `${uploadedCount} document${uploadedCount === 1 ? '' : 's'} received.` : ''}</p>
      {uploadedCount > 0 && (
        <p className="mt-4 flex items-start gap-2 text-sm text-slate-700">
          <CheckCircle2 aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-emerald-700" />
          Each file is checked for viruses before anyone at the office opens it.
        </p>
      )}
    </section>
  );
}
