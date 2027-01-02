import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { printBlob } from '@/lib/print-blob';
import { addDays, billClientName, billOf, billResult, errorCode, formatCents, guamToday, readTaxSession, requestKey, TAX_SETTINGS_PATH, taxClientPath, validationMessage, writeTaxSession } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxBillConfirmation, type TaxBillPreview, type TaxReturnDetail } from '@/services/tax-practice';
import { FactRow } from './ReturnCard';
import { TaxDialog } from './TaxFormParts';
import { useTaxPractice } from './TaxPracticeContext';
import { useSingleFlight } from './useSingleFlight';

function billPlan(preview: TaxBillPreview, name: string): string {
  if (preview.method === 'print') return `${name} has no email, so this bill can’t be emailed. Print it and hand it over. Once you print it, the return shows the bill as given to them.`;
  if (preview.method === 'pdf') {
    if (preview.skip_label) return `No email will go out. ${preview.skip_label}.`;
    if (preview.test_capture) return 'This copy saves a test email with the PDF. No email goes to the client.';
    return `The bill goes to ${name} by email as a PDF in about 5 minutes.`;
  }
  const shared = preview.show_return ? ' This also shows them the return’s progress.' : '';
  const email = preview.skip_label ? ` No email will go out. ${preview.skip_label}.`
    : preview.test_capture ? ' This copy saves a test email. No email goes to the client.' : ' They’ll get an email in about 5 minutes.';
  return `The bill will be available in the client portal.${shared}${email}`;
}

type PendingBillRequest = { key: string; dueOn: string; plan: TaxBillConfirmation };

function pendingBillRequest(slot: string): PendingBillRequest | undefined {
  try {
    const saved: unknown = JSON.parse(readTaxSession(slot) ?? 'null');
    const request = saved as Partial<PendingBillRequest> | null;
    if (typeof request?.key === 'string' && typeof request.dueOn === 'string' && request.plan) {
      return { key: request.key, dueOn: request.dueOn, plan: request.plan };
    }
  } catch {
    // An old or invalid entry can be replaced on confirmation.
  }
}

export function TaxSendBillDialog({ taxReturn, onSaved, onClose }: {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: Partial<TaxReturnDetail>) => void;
  onClose: () => void;
}): ReactElement {
  const { organization_id: organizationId, user_id: userId, tax_role: taxRole } = useTaxPractice();
  const keySlot = `tax-practice:bill-request:${organizationId}:${userId}:${taxReturn.id}`;
  const [pending, setPending] = useState(() => pendingBillRequest(keySlot));
  const [dueOn, setDueOn] = useState(pending?.dueOn ?? taxReturn.bill_due_on ?? addDays(guamToday(), 21));
  const [attempt, setAttempt] = useState(0);
  const [preview, setPreview] = useState<TaxBillPreview>();
  const [previewFailure, setPreviewFailure] = useState<{ message: string; retry: boolean }>();
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();
  const name = billClientName(taxReturn);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.previewBill(taxReturn.id, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setPreview(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        const archived = errorCode(error) === 'bill_client_archived';
        setPreviewFailure({
          message: archived
            ? validationMessage(error, 'Bring the client back from the archive before sending a bill.')
            : 'Couldn’t check how the client can get this bill.',
          retry: !archived,
        });
      });
    return () => controller.abort();
  }, [taxReturn.id, attempt]);

  function reloadPreview(): void {
    setPreview(undefined);
    setPreviewFailure(undefined);
    setAttempt((n) => n + 1);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!preview) return;
    void run(async () => {
      setFailure(undefined);
      const plan: TaxBillConfirmation = {
        method: preview.method, skip_reason: preview.skip_reason, show_return: preview.show_return,
        balance_cents: preview.balance_cents, test_capture: preview.test_capture, confirmation_digest: preview.confirmation_digest,
      };
      const request = pendingBillRequest(keySlot) ?? pending ?? { key: requestKey(), dueOn, plan };
      setPending(request);
      setDueOn(request.dueOn);
      writeTaxSession(keySlot, JSON.stringify(request));
      try {
        const { pdf_base64: pdf, ...saved } = await taxPracticeApi.sendBill(taxReturn.id, request.dueOn || null, request.key, request.plan);
        setPending(undefined);
        writeTaxSession(keySlot, null);
        if (pdf) printBlob(new Blob([Uint8Array.from(atob(pdf), (char) => char.charCodeAt(0))], { type: 'application/pdf' }));
        onSaved(saved);
      } catch (error) {
        const refused = error instanceof ApiError && error.status >= 400 && error.status < 500;
        if (refused) {
          setPending(undefined);
          writeTaxSession(keySlot, null);
        }
        if (['bill_preview_changed', 'bill_request_conflict', 'bill_client_archived'].includes(errorCode(error) ?? '')) reloadPreview();
        setFailure(refused ? validationMessage(error, 'The bill couldn’t be saved.') : 'We couldn’t confirm what happened. Try again to check the same bill.');
      }
    });
  }

  const plan = pending?.plan ?? preview;
  const printing = plan?.method === 'print';
  const action = pending ? 'Check the bill'
    : printing ? 'Print the bill'
      : plan?.skip_reason ? plan.method === 'portal' ? 'Show without email' : 'Save without email'
        : plan?.test_capture ? 'Save test bill' : 'Send the bill';
  const balance = plan?.balance_cents ?? billOf(taxReturn).balance_cents;

  return (
    <TaxDialog
      open busy={busy}
      onOpenChange={(open) => { if (!open) onClose(); }}
      title={pending ? `Check the bill for ${name}` : printing ? `Print the bill for ${name}` : plan?.test_capture ? `Save a test bill for ${name}` : `Send ${name} the bill`}
      footer={<>
        <Button type="button" variant="ghost" disabled={busy} onClick={onClose}>Cancel</Button>
        {previewFailure
          ? previewFailure.retry && <Button type="button" onClick={reloadPreview}>Try again</Button>
          : <Button type="submit" form="tax-send-bill" disabled={!preview} loading={busy}>{action}</Button>}
      </>}
    >
      <form id="tax-send-bill" className="space-y-4" onSubmit={submit}>
        <dl><FactRow label="They owe">{formatCents(balance)}</FactRow></dl>
        {balance > 0 && !previewFailure && taxReturn.payment_status !== 'waived' && (
          <div className="sm:max-w-60">
            <Input label="Pay by (optional)" type="date" value={dueOn} disabled={busy || Boolean(pending)} onChange={(event) => setDueOn(event.target.value)} />
          </div>
        )}
        {preview && pending
          ? <Alert tone="info">Check what happened to the bill you already confirmed.</Alert>
          : preview
            ? <Alert tone="info">
              {billPlan(preview, name)} {preview.recipient_email && !preview.skip_reason && (
                <span className="mt-1 block break-all">Email address {preview.recipient_email}</span>
              )} {printing && (
                <Link to={`${taxClientPath(taxReturn.tax_client_id)}?edit=1`} className="font-semibold underline">Or add an email first.</Link>
              )}
            </Alert>
            : <p role="status" className="text-sm text-neutral-700">{previewFailure?.message ?? 'Checking how the client will get the bill…'}</p>}
        {preview?.payment_instructions_set === false && !pending && (
          <Alert tone="warning">
            The bill doesn’t say how to pay yet.{' '}
            {taxRole === 'admin'
              ? <Link to={TAX_SETTINGS_PATH} className="font-semibold underline underline-offset-4">Write it once in Tax settings</Link>
              : 'A Tax admin can write it once in Tax settings'}
            {' '}and it shows on every bill.
          </Alert>
        )}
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
      {bill.balance_cents > 0 && bill.due_on && <p className="text-sm text-neutral-700">Pay by {formatDate(bill.due_on)}.</p>}
      {last && !bill.due_on && bill.balance_cents > 0 && <p className="text-sm text-neutral-700">No pay-by date.</p>}
      {shown
        ? <p className="text-sm text-neutral-700">The client can see this bill online.</p>
        : <p className="text-sm text-neutral-700">The client can’t see this bill online.</p>}
      {last?.changed && bill.balance_cents > 0 && <p className="text-sm text-neutral-700">
        {taxReturn.bill_delivery?.test_capture ? 'The bill changed. Prepare another test bill to check it.'
          : shown ? 'The client can see the updated bill. Send it again to let them know.' : 'The bill changed. Send it again so the client has the new bill.'}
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
        {canPrint && <Button type="button" variant="ghost" disabled={busy} onClick={print}>{last?.status === 'printed' ? 'Print it again' : 'Print a copy'}</Button>}
        {taxReturn.bill_shared && <Button type="button" variant="ghost" disabled={busy} onClick={() => save({ bill_shared: false })}>Stop showing the bill</Button>}
      </div>
      {failure && <Alert tone="error">{failure}</Alert>}
    </section>
  );
}
