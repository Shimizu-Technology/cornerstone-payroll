import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useParams } from 'react-router';
import { ArrowLeft, CheckCheck, Download, Pencil, Printer, Send, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { ConfirmDialog, DetailItem } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { returnLabel } from '@/components/tax/daily/dailyCopy';
import { TransmittalFormDialog } from '@/components/tax/transmittals/TransmittalFormDialog';
import { TransmittalStatusBadge } from '@/components/tax/transmittals/TransmittalStatusBadge';
import { transmittalProblem } from '@/components/tax/transmittals/transmittalCopy';
import { formatDate } from '@/lib/display-date';
import { printBlob } from '@/lib/print-blob';
import { saveBlob } from '@/lib/save-blob';
import {
  formatCents, guamDateTime, TAX_TRANSMITTALS_PATH, taxClientPath, taxReturnPath, TRANSMITTAL_ITEM_KIND_LABELS,
} from '@/lib/tax-practice';
import { taxWorkApi, type TransmittalDetail } from '@/services/tax-practice-work';

type Confirm = 'sent' | 'acknowledged' | 'delete' | null;

/**
 * One Tax transmittal: what's in it, who it's for, its status, and the PDF.
 * A draft can be edited, deleted or marked sent; a sent one can be marked
 * acknowledged. The PDF downloads as a file, never through a link with a
 * token in it.
 */
export function TaxTransmittalDetail(): ReactElement {
  const { transmittalId } = useParams();
  const id = Number(transmittalId);
  const navigate = useNavigate();
  const location = useLocation();
  const [transmittal, setTransmittal] = useState<TransmittalDetail>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState(false);
  const [confirm, setConfirm] = useState<Confirm>(null);
  // The dialog keeps its wording while it closes.
  const [shown, setShown] = useState<Exclude<Confirm, null>>('sent');
  useEffect(() => { if (confirm) setShown(confirm); }, [confirm]);
  const [confirmError, setConfirmError] = useState<string>();
  const [problem, setProblem] = useState<string>();
  const [notice, setNotice] = useState<string | undefined>(() => ((location.state as { created?: boolean } | null)?.created ? 'Draft created. Add anything missing, then mark it sent when it’s handed over.' : undefined));
  const [busy, run] = useSingleFlight();
  const [downloading, download] = useSingleFlight();
  const [printing, print] = useSingleFlight();
  const printCleanup = useRef<(() => void) | null>(null);
  useEffect(() => () => printCleanup.current?.(), []);

  // Another transmittal opened: drop the one on screen (and its dialogs) so
  // none of its actions run while the next one loads.
  useEffect(() => {
    setTransmittal(undefined);
    setEditing(false);
    setConfirm(null);
    setProblem(undefined);
  }, [id]);

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    if (!Number.isSafeInteger(id) || id <= 0) {
      setLoadError('That transmittal isn’t in your practice.');
      return;
    }
    taxWorkApi.getTransmittal(id, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setTransmittal(next); })
      .catch((error: unknown) => { if (!controller.signal.aborted) setLoadError(transmittalProblem(error, 'The transmittal couldn’t be loaded.')); });
    return () => controller.abort();
  }, [id, attempt]);

  function confirmAction(): void {
    if (!transmittal || !confirm) return;
    void run(async () => {
      setConfirmError(undefined);
      try {
        if (confirm === 'delete') {
          await taxWorkApi.deleteTransmittal(transmittal.id);
          navigate(TAX_TRANSMITTALS_PATH, { replace: true });
          return;
        }
        const response = await taxWorkApi.transitionTransmittal(transmittal.id, confirm);
        setTransmittal(response.transmittal);
        setNotice(confirm === 'sent' ? `${transmittal.transmittal_number} is marked sent. Its contents are now locked.` : `${transmittal.transmittal_number} is marked acknowledged.`);
        setConfirm(null);
      } catch (error) {
        setConfirmError(transmittalProblem(error));
      }
    });
  }

  function downloadPdf(): void {
    if (!transmittal) return;
    void download(async () => {
      setProblem(undefined);
      try {
        const file = await taxWorkApi.downloadTransmittalPdf(transmittal.id);
        saveBlob(file.blob, file.filename ?? `${transmittal.transmittal_number}.pdf`);
      } catch (error) {
        setProblem(transmittalProblem(error, 'The PDF couldn’t be downloaded.'));
      }
    });
  }

  function printPdf(): void {
    if (!transmittal) return;
    void print(async () => {
      setProblem(undefined);
      try {
        const file = await taxWorkApi.downloadTransmittalPdf(transmittal.id);
        printCleanup.current?.();
        printCleanup.current = printBlob(file.blob);
      } catch (error) {
        setProblem(transmittalProblem(error, 'The PDF couldn’t be opened for printing.'));
      }
    });
  }

  return (
    <div className="mx-auto max-w-4xl space-y-5">
      <Link to={TAX_TRANSMITTALS_PATH} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <ArrowLeft aria-hidden="true" className="h-4 w-4" />All transmittals
      </Link>
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !transmittal ? (
        <WorkspaceLoader label="Loading transmittal" />
      ) : (
        <>
          <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
            <div className="min-w-0">
              <h1 className="font-display text-[1.65rem] font-extrabold tabular-nums leading-tight tracking-tight text-neutral-950 sm:text-3xl">{transmittal.transmittal_number}</h1>
              <p className="mt-1 flex flex-wrap items-center gap-2 text-sm text-neutral-600">
                <TransmittalStatusBadge status={transmittal.status} />
                <Link to={taxClientPath(transmittal.tax_client_id)} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">{transmittal.client_display_name}</Link>
                {transmittal.tax_return && (
                  <Link to={taxReturnPath(transmittal.tax_return.id)} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">{returnLabel(transmittal.tax_return)}</Link>
                )}
              </p>
            </div>
            <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:justify-end">
              <Button type="button" variant="outline" loading={downloading} onClick={downloadPdf}><Download aria-hidden="true" className="mr-2 h-4 w-4" />Download PDF</Button>
              <Button type="button" variant="outline" loading={printing} onClick={printPdf}><Printer aria-hidden="true" className="mr-2 h-4 w-4" />Print</Button>
              {transmittal.status === 'draft' && (
                <span className="flex flex-col gap-1 sm:items-end">
                  <Button type="button" disabled={transmittal.items.length === 0} aria-describedby={transmittal.items.length === 0 ? 'transmittal-send-hint' : undefined} onClick={() => { setConfirmError(undefined); setConfirm('sent'); }}><Send aria-hidden="true" className="mr-2 h-4 w-4" />Mark as sent</Button>
                  {transmittal.items.length === 0 && <span id="transmittal-send-hint" className="text-xs text-neutral-600">Add at least one item first.</span>}
                </span>
              )}
              {transmittal.status === 'sent' && <Button type="button" onClick={() => { setConfirmError(undefined); setConfirm('acknowledged'); }}><CheckCheck aria-hidden="true" className="mr-2 h-4 w-4" />Mark as acknowledged</Button>}
            </div>
          </div>

          <div aria-live="polite" className="space-y-2">
            {problem && <Alert tone="error">{problem}</Alert>}
            {notice && <Alert tone="success">{notice}</Alert>}
          </div>

          <section aria-labelledby="transmittal-details" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <div className="flex items-center justify-between gap-3">
              <h2 id="transmittal-details" className="text-base font-bold text-neutral-950">Details</h2>
              {transmittal.editable && (
                <span className="flex gap-1">
                  <Button type="button" variant="ghost" onClick={() => setEditing(true)}><Pencil aria-hidden="true" className="mr-2 h-4 w-4" />Edit</Button>
                  <Button type="button" variant="ghost" onClick={() => { setConfirmError(undefined); setConfirm('delete'); }}><Trash2 aria-hidden="true" className="mr-2 h-4 w-4" />Delete</Button>
                </span>
              )}
            </div>
            <dl className="mt-3 grid gap-4 sm:grid-cols-3">
              <DetailItem label="Date" value={formatDate(transmittal.transmittal_date)} />
              <DetailItem label="Recipient" value={transmittal.recipient_name ?? 'Not named'} />
              <DetailItem label="Recipient email" value={transmittal.recipient_email ?? 'None'} />
              <DetailItem label="Sent" value={transmittal.sent_at ? guamDateTime(transmittal.sent_at) : 'Not yet'} />
              <DetailItem label="Acknowledged" value={transmittal.acknowledged_at ? guamDateTime(transmittal.acknowledged_at) : 'Not yet'} />
              <DetailItem label="Created by" value={transmittal.created_by?.name ?? 'Unknown'} />
            </dl>
            {transmittal.notes && <p className="mt-4 whitespace-pre-line break-words text-sm leading-6 text-neutral-700">{transmittal.notes}</p>}
          </section>

          <section aria-labelledby="transmittal-items" className="rounded-2xl border border-neutral-200 bg-white">
            <h2 id="transmittal-items" className="border-b border-neutral-200 px-4 py-3 text-base font-bold text-neutral-950 sm:px-5">Items ({transmittal.items.length})</h2>
            {transmittal.items.length === 0 ? (
              <p className="px-4 py-6 text-sm text-neutral-600 sm:px-5">No items yet. Add at least one before marking it sent.</p>
            ) : (
              <ol aria-label="Transmittal items" className="divide-y divide-neutral-200">
                {transmittal.items.map((item, index) => (
                  <li key={index} className="flex flex-col gap-1 px-4 py-3 sm:flex-row sm:items-start sm:justify-between sm:px-5">
                    <span className="min-w-0">
                      <span className="block text-xs font-semibold text-neutral-500">{TRANSMITTAL_ITEM_KIND_LABELS[item.kind] ?? 'Item'}</span>
                      <span className="block break-words font-semibold text-neutral-950">{item.title}</span>
                      {item.description && <span className="block break-words text-sm text-neutral-600">{item.description}</span>}
                    </span>
                    <span className="shrink-0 text-sm tabular-nums text-neutral-700">
                      {item.quantity ? `× ${item.quantity}` : ''}{item.amount_cents !== undefined ? ` · ${formatCents(item.amount_cents)}` : ''}
                    </span>
                  </li>
                ))}
              </ol>
            )}
            {transmittal.items_total_cents > 0 && (
              <p className="border-t border-neutral-200 px-4 py-3 text-right text-sm font-semibold tabular-nums text-neutral-950 sm:px-5">Total {formatCents(transmittal.items_total_cents)}</p>
            )}
          </section>

          <TransmittalFormDialog
            transmittal={editing ? transmittal : null}
            onClose={() => setEditing(false)}
            onSaved={(saved) => { setTransmittal(saved); setEditing(false); setNotice('Draft saved.'); }}
          />
          <ConfirmDialog
            open={confirm !== null}
            title={shown === 'delete' ? `Delete ${transmittal.transmittal_number}?` : shown === 'sent' ? `Mark ${transmittal.transmittal_number} as sent?` : `Mark ${transmittal.transmittal_number} as acknowledged?`}
            description={shown === 'delete'
              ? 'The draft is deleted. Its number isn’t reused.'
              : shown === 'sent'
                ? 'Do this once it’s handed over. Its items and details are then locked, so the record matches what the client received.'
                : 'Do this once the client confirms they received it.'}
            confirmLabel={shown === 'delete' ? 'Delete draft' : shown === 'sent' ? 'Mark as sent' : 'Mark as acknowledged'}
            danger={shown === 'delete'}
            busy={busy}
            error={confirmError}
            onCancel={() => setConfirm(null)}
            onConfirm={confirmAction}
          />
        </>
      )}
    </div>
  );
}
