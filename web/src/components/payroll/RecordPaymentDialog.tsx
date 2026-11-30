import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { formatCurrency } from '@/lib/utils';
import { remittanceRecording, type RecordedProof, type RecordingContext } from '@/services/remittance-recording';
import type { PayrollLiabilityCenter, PayrollLiabilityCenterObligation } from '@/types';

const PAYERS = [
  { value: 'cornerstone', label: 'Cornerstone' },
  { value: 'client', label: 'Client' },
  { value: 'other', label: 'Other payer' },
];

const METHODS = [
  { value: 'ach', label: 'ACH' },
  { value: 'eftps', label: 'EFTPS' },
  { value: 'wire', label: 'Wire' },
  { value: 'card', label: 'Card' },
  { value: 'check', label: 'Cornerstone check' },
  { value: 'client_paper_check', label: 'Check written by the client or another payer' },
  { value: 'cash', label: 'Cash' },
  { value: 'other', label: 'Other' },
];

const EVIDENCE = [
  { value: 'reference_only', label: 'Reference only' },
  { value: 'electronic_confirmation', label: 'Electronic confirmation' },
  { value: 'independently_verified', label: 'Independently verified' },
];

const WAGE_BASES = [
  { value: 'signed_receipts', label: 'Signed receipts' },
  { value: 'client_confirmation', label: 'Client confirmation' },
  { value: 'bank_statement', label: 'Bank statement' },
  { value: 'other', label: 'Other evidence' },
];

function message(caught: unknown) {
  return caught instanceof Error ? caught.message : 'The evidence could not be saved. Try again.';
}

interface RecordingProps {
  center: PayrollLiabilityCenter;
  onUpdated: (center: PayrollLiabilityCenter) => void;
}

export function RemittanceRecordingPanel(props: RecordingProps) {
  const { activeCompanyId, scopeChangePending } = useCompany();
  if (scopeChangePending || (activeCompanyId !== null && activeCompanyId !== props.center.company_id)) return null;
  return <CompanyRemittanceRecordingPanel {...props} />;
}

function CompanyRemittanceRecordingPanel({ center, onUpdated }: RecordingProps) {
  const companyId = center.company_id;
  const [recording, setRecording] = useState<RecordingContext | null>(null);
  const [editor, setEditor] = useState<{ kind: 'payment'; proof?: RecordedProof } | { kind: 'wages' } | null>(null);
  const [notice, setNotice] = useState('');
  const [refresh, setRefresh] = useState(0);
  const refreshController = useRef<AbortController | null>(null);
  const mounted = useRef(false);

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      refreshController.current?.abort();
    };
  }, []);

  useEffect(() => {
    const controller = new AbortController();
    void remittanceRecording.get(companyId, controller.signal).then((data) => {
      if (!controller.signal.aborted) setRecording(data);
    }).catch(() => {
      if (!controller.signal.aborted) setRecording(null);
    });
    return () => controller.abort();
  }, [companyId, center, refresh]);

  if (!recording) return null;

  const saved = (status: string) => {
    if (!mounted.current) return;

    setEditor(null);
    setNotice(status);
    setRefresh((value) => value + 1);
    refreshController.current?.abort();
    const controller = new AbortController();
    refreshController.current = controller;
    void remittanceRecording.center(companyId, controller.signal).then((response) => {
      if (!controller.signal.aborted) onUpdated(response.payroll_liability_center);
    }).catch(() => {
      if (!controller.signal.aborted) setNotice(`${status} Refresh the Liability Center for updated balances.`);
    });
  };

  const applied = new Set(recording.settlements.flatMap((proof) => proof.payment_ids));
  const hasHistorical = center.payments.some((payment) => payment.paid_at && !payment.voided && !applied.has(payment.id));

  return (
    <section className="space-y-4 border-t border-neutral-200 p-4 sm:p-6" aria-label="Payment and wage evidence">
      <div className="flex flex-wrap items-center gap-2">
        <Button type="button" onClick={() => setEditor({ kind: 'payment' })} disabled={!center.obligations.length}>Record payment</Button>
        <Button type="button" variant="outline" onClick={() => setEditor({ kind: 'wages' })} disabled={!recording.periods.length}>Attest wage delivery</Button>
      </div>
      {notice && <p className="text-sm text-neutral-800" role="status">{notice}</p>}
      {hasHistorical && <p className="text-sm text-neutral-600">Payer not recorded for historical payments without proof.</p>}
      {recording.settlements.length > 0 && (
        <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
          {recording.settlements.map((proof) => (
            <li key={proof.id} className="flex flex-col gap-2 p-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="min-w-0 space-y-1">
                <p className="font-medium text-neutral-950">{proof.authority} · {formatCurrency(Number(proof.amount))}</p>
                <p className="break-words text-sm text-neutral-700">{proof.payer_name} · {formatDate(proof.settled_on)} · {METHODS.find(({ value }) => value === proof.method)?.label} · {proof.reference}</p>
                {proof.payer === 'cornerstone' && proof.method === 'check' && !proof.instrument_check_id && !proof.review_message &&
                  <p className="text-sm text-neutral-600">Cornerstone check written outside Payroll. It is excluded from the check register and bank reconciliation.</p>}
                {Number(proof.unapplied_amount) > 0 && <p className="text-sm font-medium text-warning-900">{formatCurrency(Number(proof.unapplied_amount))} unapplied. {proof.review_message ?? 'Possible overpayment or credit. Review with the recipient.'}</p>}
              </div>
              <Button type="button" size="sm" variant="outline" onClick={() => setEditor({ kind: 'payment', proof })}>Correct evidence</Button>
            </li>
          ))}
        </ul>
      )}
      {editor?.kind === 'payment' && (
        <RecordPaymentDialog center={center} recording={recording} previous={editor.proof} onClose={() => setEditor(null)} onSaved={saved} />
      )}
      {editor?.kind === 'wages' && (
        <WageDeliveryDialog companyId={companyId} periods={recording.periods} onClose={() => setEditor(null)} onSaved={saved} />
      )}
    </section>
  );
}

function lineKey(periodId: number, category: string) {
  return `${periodId}:${category}`;
}

function RecordPaymentDialog({ center, recording, previous, onClose, onSaved }: {
  center: PayrollLiabilityCenter;
  recording: RecordingContext;
  previous?: RecordedProof;
  onClose: () => void;
  onSaved: (status: string) => void;
}) {
  const first = center.obligations[0];
  const [authority, setAuthority] = useState(previous?.authority ?? first?.authority ?? '');
  const [payer, setPayer] = useState(previous?.payer ?? 'cornerstone');
  const [method, setMethod] = useState(previous?.method ?? 'ach');
  const [evidenceKind, setEvidenceKind] = useState(previous?.evidence_kind ?? 'reference_only');
  const [amount, setAmount] = useState(previous?.amount ?? '');
  const [lineAmounts, setLineAmounts] = useState<Record<string, string>>(() => {
    if (previous) return Object.fromEntries(previous.intended_allocation.map((line) => [lineKey(line.pay_period_id, line.category), line.amount]));
    return {};
  });
  const [selectedIds, setSelectedIds] = useState<number[]>([]);
  const [instrument, setInstrument] = useState<number | null>(previous?.instrument_check_id ?? null);
  const [replace, setReplace] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const pending = useRef(false);
  const requestKey = useRef(crypto.randomUUID());

  const obligations = center.obligations.filter((obligation) => obligation.authority === authority);
  const lines = obligations.flatMap((obligation) =>
    obligation.categories.map(({ category }) => ({ obligation, category, key: lineKey(obligation.pay_period_id, category) })));
  const reservations = recording.reservations.filter((payment) =>
    payment.payable_to.trim().toLowerCase() === (authority === 'Guam Department of Revenue and Taxation' ? 'Treasurer of Guam' : authority).trim().toLowerCase());
  const payee = authority === 'Guam Department of Revenue and Taxation' ? 'Treasurer of Guam' : authority;
  const applied = new Set(recording.settlements.flatMap((proof) => proof.payment_ids));
  const legacyPayments = center.payments.filter((payment) => payment.paid_at && !payment.voided &&
    !applied.has(payment.id) && payment.payable_to.trim().toLowerCase() === payee.trim().toLowerCase());
  const matchingInstruments = [...reservations, ...legacyPayments].filter((payment) => payment.payment_method === method);
  const electronic = ['ach', 'eftps', 'wire', 'card'].includes(method);
  const canIdentifyInstrument = payer === 'cornerstone' && (electronic || method === 'check');
  const amountFor = (key: string) => lineAmounts[key] ?? (lines.length === 1 ? amount : '');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending.current) return;
    const fields = new FormData(event.currentTarget);
    const text = (key: string) => String(fields.get(key) ?? '').trim();
    const intended_allocation = lines.filter(({ key }) => Number(amountFor(key)) > 0)
      .map(({ obligation, category, key }) => ({ pay_period_id: obligation.pay_period_id, category, amount: amountFor(key) }));
    if (!intended_allocation.length) {
      setError('Enter at least one amount from the receipt breakdown.');
      return;
    }

    pending.current = true;
    setBusy(true);
    setError('');
    try {
      const result = await remittanceRecording.record(center.company_id, {
        authority, payer, payer_name: text('payer_name'), method, amount, settled_on: text('settled_on'),
        reference: text('reference'), evidence_kind: evidenceKind, verification_source: text('verification_source'),
        note: text('note'), intended_allocation, instrument_check_id: canIdentifyInstrument && matchingInstruments.some(({ id }) => id === instrument) ? instrument : null,
        idempotency_key: requestKey.current, supersedes_id: previous?.id, reservation_ids: selectedIds, replace,
      });
      const unapplied = Number(result.settlement.unapplied_amount);
      onSaved(unapplied > 0
        ? `Payment recorded. ${formatCurrency(unapplied)} unapplied. ${result.review_message ?? 'Review with the recipient.'}`
        : 'Payment recorded.');
    } catch (caught) {
      setError(message(caught));
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }} dismissOnEscape={!busy}>
      <DialogContent className="w-full max-w-2xl">
        <DialogHeader>
          <DialogTitle>{previous ? 'Correct payment evidence' : 'Record payment'}</DialogTitle>
          <DialogDescription>Enter the payer and the breakdown on the recipient’s receipt. Any amount that cannot be applied stays available for review.</DialogDescription>
        </DialogHeader>
        <form className="space-y-4" onSubmit={(event) => void submit(event)}>
          <fieldset className="grid min-w-0 gap-3 sm:grid-cols-2" disabled={busy}>
            <div className="sm:col-span-2">
              <Select label="Recipient" value={authority} disabled={!!previous} onChange={(event) => {
                setAuthority(event.target.value);
                setLineAmounts({});
                setSelectedIds([]);
                setReplace(false);
                setInstrument(null);
              }} options={[...new Set(center.obligations.map((item) => item.authority).concat(previous?.authority ?? []))].map((value) => ({ value, label: value }))} />
            </div>
            <Select label="Payer" value={payer} options={PAYERS} onChange={(event) => {
              const value = event.target.value;
              setPayer(value);
              if (method === 'check' && value !== 'cornerstone') setMethod('client_paper_check');
              if (method === 'client_paper_check' && value === 'cornerstone') setMethod('check');
            }} />
            <Input key={payer} name="payer_name" label="Payer name" defaultValue={previous?.payer === payer ? previous.payer_name : payer === 'cornerstone' ? 'Cornerstone' : ''} required />
            <Input name="settled_on" label="Payment date" type="date" defaultValue={previous?.settled_on ?? guamBusinessDate()} max={guamBusinessDate()} required />
            <Input label="Total payment" type="number" min="0.01" step="0.01" inputMode="decimal" value={amount} onChange={(event) => setAmount(event.target.value)} required />
            <Select label="Method" value={method} options={METHODS.filter(({ value }) => value !== (payer === 'cornerstone' ? 'client_paper_check' : 'check'))}
              onChange={(event) => {
                setMethod(event.target.value);
                if (evidenceKind === 'electronic_confirmation') setEvidenceKind('reference_only');
              }} />
            <Input name="reference" label={electronic ? 'Confirmation number' : 'Payment reference'} defaultValue={previous?.reference} required />
            <Select label="Date evidence" value={evidenceKind} onChange={(event) => setEvidenceKind(event.target.value)}
              options={EVIDENCE.filter(({ value }) => electronic || value !== 'electronic_confirmation')} />
            {evidenceKind === 'independently_verified' && <Input name="verification_source" label="Verification source" helperText="For example, agency statement or bank record" defaultValue={previous?.verification_source ?? ''} required />}
            {canIdentifyInstrument && matchingInstruments.length > 0 && (
              <div className="sm:col-span-2">
                <Select label="Payroll instrument on the receipt" value={instrument ?? ''} onChange={(event) => setInstrument(Number(event.target.value) || null)}
                  options={[{ value: '', label: 'None selected' }, ...matchingInstruments.map((payment) => ({
                    value: String(payment.id),
                    label: `${payment.check_number ? `Check #${payment.check_number}` : `Payment #${payment.id}`} · ${formatCurrency(Number(payment.amount))}${'paid_at' in payment ? ' · paid, payer not recorded' : ' · prepared'}`,
                  }))]} />
              </div>
            )}
          </fieldset>
          <fieldset disabled={busy} className="space-y-2">
            <legend className="mb-2 text-sm font-semibold">Receipt breakdown by payroll and category</legend>
            {lines.map(({ key, category, obligation }) => (
              <ProofAmount key={key} category={category} obligation={obligation} value={amountFor(key)}
                onChange={(value) => setLineAmounts((current) => ({ ...current, [key]: value }))} />
            ))}
          </fieldset>
          {reservations.length > 0 && (
            <fieldset disabled={busy} className="space-y-2 rounded-lg border border-neutral-200 p-3">
              <legend className="px-1 text-sm font-semibold">Prepared payments</legend>
              <p className="text-sm text-neutral-700">Matching proof can settle a prepared payment. If the receipt differs, select the unpaid reservations to replace.</p>
              {reservations.map((payment) => (
                <label className="flex items-center gap-2 py-1 text-sm" key={payment.id}>
                  <input type="checkbox" checked={selectedIds.includes(payment.id)} disabled={!!payment.printed_at}
                    onChange={(event) => setSelectedIds((current) => event.target.checked ? [...current, payment.id] : current.filter((id) => id !== payment.id))} />
                  {payment.check_number ? `Check #${payment.check_number}` : `Payment #${payment.id}`} · {formatCurrency(Number(payment.amount))}
                  {payment.printed_at ? ' · printed' : ''}
                </label>
              ))}
              {selectedIds.length > 0 && (
                <label className="flex items-center gap-2 py-1 text-sm font-medium">
                  <input type="checkbox" checked={replace} onChange={(event) => setReplace(event.target.checked)} />
                  Void the selected reservations if the proof differs
                </label>
              )}
            </fieldset>
          )}
          <label className="block text-sm font-medium">Note (optional)<Textarea name="note" className="mt-1" defaultValue={previous?.note ?? ''} disabled={busy} /></label>
          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" disabled={busy}>{busy ? 'Saving…' : 'Save payment evidence'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function ProofAmount({ category, obligation, value, onChange }: {
  category: string;
  obligation: PayrollLiabilityCenterObligation;
  value: string;
  onChange: (value: string) => void;
}) {
  const label = category.replaceAll('_', ' ');
  return (
    <div className="grid items-center gap-2 rounded-lg border border-neutral-200 p-3 sm:grid-cols-[1fr_8rem]">
      <div className="text-sm"><p className="font-medium">{formatDateRange(obligation.period_start, obligation.period_end)}</p><p className="text-neutral-600">{label}</p></div>
      <Input aria-label={`Amount for ${label}, payroll ending ${obligation.period_end}`} type="number" min="0" step="0.01"
        inputMode="decimal" placeholder="0.00" value={value} onChange={(event) => onChange(event.target.value)} />
    </div>
  );
}

function WageDeliveryDialog({ companyId, periods, onClose, onSaved }: {
  companyId: number;
  periods: RecordingContext['periods'];
  onClose: () => void;
  onSaved: (status: string) => void;
}) {
  const [periodId, setPeriodId] = useState(periods[0]?.id);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const period = periods.find((item) => item.id === periodId);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!periodId || busy) return;
    const fields = new FormData(event.currentTarget);
    const text = (key: string) => String(fields.get(key) ?? '');
    setBusy(true);
    setError('');
    try {
      await remittanceRecording.attest(companyId, {
        pay_period_id: periodId, delivered_on: text('delivered_on'), basis: text('basis'), note: text('note'),
      });
      onSaved('Wage delivery attestation saved.');
    } catch (caught) {
      setError(message(caught));
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !busy) onClose(); }} dismissOnEscape={!busy}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>Attest wage delivery</DialogTitle>
          <DialogDescription>Record the date all wages in this payroll were available to employees.</DialogDescription>
        </DialogHeader>
        <form className="space-y-4" onSubmit={(event) => void submit(event)}>
          <fieldset className="space-y-4" disabled={busy}>
            <Select label="Payroll" value={periodId} onChange={(event) => setPeriodId(Number(event.target.value))}
              options={periods.map(({ id, start_date, end_date }) => ({ value: String(id), label: formatDateRange(start_date, end_date) }))} />
            <Input key={periodId} type="date" name="delivered_on" label="Wages available on" max={guamBusinessDate()} defaultValue={period?.delivered_on ?? ''} required />
            <Select label="Evidence" name="basis" options={WAGE_BASES} placeholder="Choose evidence" defaultValue="" required />
            <label className="block text-sm font-medium">Note (optional)<Textarea name="note" className="mt-1" /></label>
          </fieldset>
          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" disabled={busy}>{busy ? 'Saving…' : 'Save attestation'}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
