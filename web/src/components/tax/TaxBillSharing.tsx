import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { printBlob } from '@/lib/print-blob';
import { addDays, billOf, errorCode, formatCents, guamToday, readTaxSession, requestKey, taxClientPath, validationMessage, writeTaxSession } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxBillPreview, type TaxReturnDetail } from '@/services/tax-practice';
import { FactRow } from './ReturnCard';
import { TaxDialog } from './TaxFormParts';
import { useTaxPractice } from './TaxPracticeContext';
import { useSingleFlight } from './useSingleFlight';

const monthDay = { month: 'short', day: 'numeric' } as const;

export function billAction(taxReturn: TaxReturnDetail): 'Send the bill' | 'Send it again' | undefined {
  const bill = billOf(taxReturn);
  if (bill.balance_cents <= 0 || bill.source === 'voided_invoice' || taxReturn.bill_delivery?.blocked_by_invoice) return undefined;
  if (taxReturn.linked_invoice_id) return 'Send the bill';
  const last = taxReturn.bill_delivery?.last;
  if (last?.status === 'pending' && !last.changed) return undefined;
  return last ? 'Send it again' : 'Send the bill';
}

export const billClientName = (taxReturn: TaxReturnDetail): string =>
  taxReturn.client?.short_name ?? taxReturn.client_display_name ?? 'the client';

export function billResult(taxReturn: TaxReturnDetail): string | undefined {
  const delivery = taxReturn.bill_delivery;
  const last = delivery?.last;
  if (!last) return undefined;
  const name = billClientName(taxReturn);
  const date = formatGuamDate(last.at, monthDay);
  const shown = last.method === 'portal' && delivery.portal_shown;
  switch (last.status) {
    case 'sent': return `Bill sent to ${name} on ${date}.`;
    case 'printed': return `Printed on ${date}.`;
    case 'pending': return shown ? `Shown to ${name}. Email queued.` : `Bill email to ${name} queued.`;
    case 'captured': return shown ? `Shown to ${name}, no email sent. Test email captured.` : 'Test email captured. No email sent to the client.';
    default: {
      const result = shown ? `Shown to ${name}, no email sent.` : 'No bill email sent.';
      const reason = last.skip_label ?? (last.status === 'failed' ? 'The email couldn’t be delivered' : undefined);
      return reason ? `${result} ${reason}.` : result;
    }
  }
}

function billPlan(preview: TaxBillPreview, name: string): string {
  if (preview.method === 'print') return `There’s no email address for ${name}. Print a copy to give them.`;
  if (preview.method === 'pdf') {
    if (preview.skip_label) return `No email will go out. ${preview.skip_label}.`;
    if (preview.test_capture) return 'This copy saves a test email with the PDF. No email goes to the client.';
    return `The bill goes to ${name} by email as a PDF in about 5 minutes.`;
  }
  const shared = preview.show_return ? ' This also shows them the return’s progress.' : '';
  const email = preview.skip_label ? ` No email will go out. ${preview.skip_label}.`
    : preview.test_capture ? ' This copy saves a test email. No email goes to the client.' : ' They’ll get an email in about 5 minutes.';
  return `${name} can see the bill on their phone.${shared}${email}`;
}

export function TaxSendBillDialog({ taxReturn, onSaved, onClose }: {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: Partial<TaxReturnDetail>) => void;
  onClose: () => void;
}): ReactElement {
  const { organization_id: organizationId, user_id: userId } = useTaxPractice();
  const keySlot = `tax-practice:bill-request:${organizationId}:${userId}:${taxReturn.id}`;
  // A reload that already shows a newer receipt has recovered the answer.
  const lastId = taxReturn.bill_delivery?.last?.id ?? 0;
  const [storedId, storedKey] = (readTaxSession(keySlot) ?? '').split(':');
  const request = useRef<string | null>(storedId === String(lastId) ? storedKey ?? null : null);
  const [dueOn, setDueOn] = useState(taxReturn.bill_due_on ?? addDays(guamToday(), 21));
  const [attempt, setAttempt] = useState(0);
  const [preview, setPreview] = useState<TaxBillPreview>();
  const [previewFailed, setPreviewFailed] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const name = billClientName(taxReturn);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.previewBill(taxReturn.id, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setPreview(next); })
      .catch(() => { if (!controller.signal.aborted) setPreviewFailed(true); });
    return () => controller.abort();
  }, [taxReturn.id, attempt]);

  function reloadPreview(): void {
    setPreview(undefined);
    setPreviewFailed(false);
    setAttempt((n) => n + 1);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!preview) return;
    void run(async () => {
      setFailure(undefined);
      const key = request.current ?? requestKey();
      request.current = key;
      writeTaxSession(keySlot, `${lastId}:${key}`);
      try {
        const { pdf_base64: pdf, ...saved } = await taxPracticeApi.sendBill(taxReturn.id, dueOn || null, key, preview);
        request.current = null;
        writeTaxSession(keySlot, null);
        if (pdf) printBlob(new Blob([Uint8Array.from(atob(pdf), (char) => char.charCodeAt(0))], { type: 'application/pdf' }));
        onSaved(saved);
      } catch (error) {
        const refused = error instanceof ApiError && error.status >= 400 && error.status < 500;
        if (refused) {
          request.current = null;
          writeTaxSession(keySlot, null);
        }
        if (errorCode(error) === 'bill_preview_changed') reloadPreview();
        setFailure(refused ? validationMessage(error, 'The bill couldn’t be saved.') : 'We couldn’t confirm what happened. Try again to check the same bill.');
      }
    });
  }

  const printing = preview?.method === 'print';
  const action = printing ? 'Print the bill'
    : preview?.skip_reason ? preview.method === 'portal' ? 'Show without email' : 'Save without email' : 'Send the bill';

  return (
    <TaxDialog
      open busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title={printing ? `Print the bill for ${name}` : `Send ${name} the bill`}
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        {previewFailed
          ? <Button type="button" onClick={reloadPreview}>Try again</Button>
          : <Button type="submit" form="tax-send-bill" disabled={!preview} loading={busy}>{action}</Button>}
      </>}
    >
      <form id="tax-send-bill" className="space-y-4" onSubmit={submit}>
        <dl><FactRow label="They owe">{formatCents(preview?.balance_cents ?? billOf(taxReturn).balance_cents)}</FactRow></dl>
        <div className="sm:max-w-60">
          <Input label="Pay by (optional)" type="date" value={dueOn} disabled={busy} onChange={(event) => setDueOn(event.target.value)} />
        </div>
        {preview
          ? <Alert tone="info">{billPlan(preview, name)} {printing && (
            <Link to={taxClientPath(taxReturn.tax_client_id)} className="font-semibold underline">Add an email on the client’s page.</Link>
          )}</Alert>
          : <p role="status" className="text-sm text-neutral-700">{previewFailed ? 'Couldn’t check how the client can get this bill.' : 'Checking how the client will get the bill…'}</p>}
        {failure && <Alert tone="error">{failure}</Alert>}
      </form>
    </TaxDialog>
  );
}

export function TaxBillSharing({ taxReturn, onSaved }: {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
}): ReactElement {
  const bill = billOf(taxReturn);
  const last = taxReturn.bill_delivery?.last;
  const shown = bill.source !== 'voided_invoice' &&
    (taxReturn.bill_delivery?.portal_shown ?? (taxReturn.bill_shared && taxReturn.portal_visible));
  const result = billResult(taxReturn);
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const [dueDraft, setDueDraft] = useState<string>();
  const canPrint = !taxReturn.linked_invoice_id && !taxReturn.bill_delivery?.blocked_by_invoice && bill.balance_cents > 0 && Boolean(last);
  const canEditDate = !taxReturn.linked_invoice_id && bill.balance_cents > 0 && (last || shown);

  function save(input: { bill_due_on: string | null } | { bill_shared: false }): void {
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(await taxPracticeApi.updateReturn(taxReturn.id, input));
        setDueDraft(undefined);
      } catch (error) {
        setFailure(validationMessage(error, 'The bill couldn’t be updated.'));
      }
    });
  }

  function print(): void {
    void run(async () => {
      setFailure(undefined);
      try {
        const { blob } = await taxPracticeApi.billPdf(taxReturn.id, 'print');
        printBlob(blob);
      } catch (error) {
        setFailure(validationMessage(error, 'The bill couldn’t be opened for printing.'));
      }
    });
  }

  return (
    <section aria-label="Bill" className="space-y-2 border-t border-neutral-200 pt-2">
      {result && <p role="status" className="text-sm font-semibold text-neutral-950">{result}</p>}
      {bill.due_on && <p className="text-sm text-neutral-700">Pay by {formatDate(bill.due_on)}.</p>}
      {last && !bill.due_on && bill.balance_cents > 0 && <p className="text-sm text-neutral-700">No pay-by date.</p>}
      {shown
        ? <p className="text-sm text-neutral-700">{billClientName(taxReturn)} can see this bill when they sign in.</p>
        : <p className="text-sm text-neutral-700">The client can’t see this bill online.</p>}
      {last?.changed && bill.balance_cents > 0 && <p className="text-sm text-neutral-700">
        {shown ? 'The client can see the updated bill. Send it again to let them know.' : 'The bill changed. Send it again so the client has the new bill.'}
      </p>}
      {dueDraft !== undefined && (
        <form className="flex flex-wrap items-end gap-2" onSubmit={(event) => { event.preventDefault(); save({ bill_due_on: dueDraft || null }); }}>
          <Input label="Pay by (optional)" type="date" value={dueDraft} onChange={(event) => setDueDraft(event.target.value)} />
          <Button type="submit" variant="outline" loading={busy}>Save date</Button>
          <Button type="button" variant="ghost" disabled={busy} onClick={() => setDueDraft(undefined)}>Cancel</Button>
        </form>
      )}
      <div className="flex flex-wrap gap-1">
        {canEditDate && dueDraft === undefined && (
          <Button type="button" variant="ghost" disabled={busy} onClick={() => setDueDraft(taxReturn.bill_due_on ?? '')}>Change pay-by date</Button>
        )}
        {canPrint && <Button type="button" variant="ghost" disabled={busy} onClick={print}>Print a copy</Button>}
        {taxReturn.bill_shared && <Button type="button" variant="ghost" disabled={busy} onClick={() => save({ bill_shared: false })}>Stop showing the bill</Button>}
      </div>
      {failure && <Alert tone="error">{failure}</Alert>}
    </section>
  );
}
