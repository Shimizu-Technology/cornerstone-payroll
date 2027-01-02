import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Eye, EyeOff, Landmark, ShieldCheck } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { SSN_NOT_KEPT, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientDetail, type TaxClientRevealed } from '@/services/tax-practice';
import { CheckboxRow, ConfirmDialog, DetailItem, Segmented, TaxDialog } from './TaxFormParts';

/** How long revealed values stay on screen before they're hidden again. */
export const REVEAL_SECONDS = 60;

interface TaxSensitivePanelProps {
  client: TaxClientDetail;
  onUpdated: (client: TaxClientDetail) => void;
}

const LIST = new Intl.ListFormat('en-US', { type: 'conjunction' });

type Editing = 'bank' | 'dates' | null;

/**
 * Dates of birth and refund bank details. They show masked (last four digits
 * at most); "Show" asks the server for them, which records who looked, and
 * hides them again after a minute. Edits are write-only: the form never
 * prefills a stored number.
 */
export function TaxSensitivePanel({ client, onUpdated }: TaxSensitivePanelProps): ReactElement {
  const [revealedRecord, setRevealed] = useState<TaxClientRevealed>();
  const [revealing, setRevealing] = useState(false);
  const [revealError, setRevealError] = useState<string>();
  const [editing, setEditing] = useState<Editing>(null);
  const [clearing, setClearing] = useState(false);
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string>();
  const [saved, setSaved] = useState<string>();
  const [routing, setRouting] = useState('');
  const [account, setAccount] = useState('');
  const [accountType, setAccountType] = useState<'checking' | 'savings'>(client.bank_account_type ?? 'checking');
  const [directDeposit, setDirectDeposit] = useState(client.wants_direct_deposit);
  const [dob, setDob] = useState('');
  const [spouseDob, setSpouseDob] = useState('');
  const busyRef = useRef(false);
  const clientIdRef = useRef(client.id);
  useEffect(() => { clientIdRef.current = client.id; }, [client.id]);
  const individual = client.client_type === 'individual';
  // Revealed values show only for the client they were read for.
  const revealed = revealedRecord?.id === client.id ? revealedRecord : undefined;

  // Revealed values never outlive the minute, or a change to the client.
  useEffect(() => {
    if (!revealedRecord) return;
    const timer = globalThis.setTimeout(() => setRevealed(undefined), REVEAL_SECONDS * 1000);
    return () => globalThis.clearTimeout(timer);
  }, [revealedRecord]);
  useEffect(() => { setRevealed(undefined); }, [client.id, client.updated_at]);

  async function reveal(): Promise<void> {
    if (revealing) return;
    setRevealing(true);
    setRevealError(undefined);
    try {
      const requestedId = client.id;
      const result = await taxPracticeApi.revealSensitive(requestedId);
      // A reply for a client that's no longer on screen is dropped.
      if (clientIdRef.current === requestedId && result.id === requestedId) setRevealed(result);
    } catch {
      setRevealError('The private details couldn’t be shown. Try again.');
    } finally {
      setRevealing(false);
    }
  }

  function openEditor(kind: Editing): void {
    setFailure(undefined);
    setSaved(undefined);
    setRouting('');
    setAccount('');
    setAccountType(client.bank_account_type ?? 'checking');
    setDirectDeposit(client.wants_direct_deposit || !client.has_bank_details);
    setDob('');
    setSpouseDob('');
    setEditing(kind);
  }

  async function save(input: Parameters<typeof taxPracticeApi.updateClient>[1], message: string, after: () => void): Promise<void> {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      onUpdated(await taxPracticeApi.updateClient(client.id, input));
      after();
      setSaved(message);
    } catch (error) {
      setFailure(`${validationMessage(error, 'The change couldn’t be saved.')} Nothing was changed.`);
    } finally {
      busyRef.current = false;
      setBusy(false);
    }
  }

  function submitBank(event: FormEvent): void {
    event.preventDefault();
    const routingDigits = routing.replace(/\D/g, '');
    const accountDigits = account.replace(/\D/g, '');
    // Adding details needs both numbers; updating checks only the ones entered.
    if ((!client.has_bank_details || routingDigits) && routingDigits.length !== 9) return setFailure('Enter the 9-digit routing number.');
    if ((!client.has_bank_details || accountDigits) && (accountDigits.length < 4 || accountDigits.length > 17)) {
      return setFailure('Enter the account number (4 to 17 digits).');
    }
    void save({
      ...(routingDigits ? { bank_routing_number: routingDigits } : {}),
      ...(accountDigits ? { bank_account_number: accountDigits } : {}),
      bank_account_type: accountType,
      wants_direct_deposit: directDeposit,
    }, 'Saved. The refund bank details are updated.', () => setEditing(null));
  }

  function submitDates(event: FormEvent): void {
    event.preventDefault();
    if (!dob && !spouseDob) return setFailure('Enter a date to save, or cancel.');
    void save({ ...(dob ? { date_of_birth: dob } : {}), ...(spouseDob ? { spouse_dob: spouseDob } : {}) },
      dob && spouseDob ? 'Saved. Both birth dates are updated.' : 'Saved. The birth date is updated.', () => setEditing(null));
  }

  const shown = (value: string | null | undefined, masked: string | null) => (revealed ? value || 'Not on file' : masked ?? '••••');
  const datesMissing = individual ? [
    !client.has_date_of_birth && 'the birth date', !client.has_spouse_dob && client.spouse_name && 'the spouse’s birth date',
  ].filter(Boolean) : [];
  const missing = [...datesMissing, !client.has_bank_details && 'refund bank details'].filter(Boolean);
  const hasDates = client.has_date_of_birth || client.has_spouse_dob;
  const anyBank = Boolean(client.has_bank_details || client.bank_routing_number || client.bank_account_number || client.bank_account_type || client.wants_direct_deposit);
  const anything = (individual && hasDates) || anyBank || client.dependents.some((dependent) => dependent.has_date_of_birth);

  return (
    <section aria-labelledby="tax-private-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="tax-private-title" className="flex items-center gap-2 text-base font-bold text-neutral-950">
            <ShieldCheck aria-hidden="true" className="h-4 w-4 text-primary-700" />Private details
          </h2>
          <p className="mt-1 text-sm leading-6 text-neutral-600">{anything ? 'Hidden until you show them. Showing them is recorded in the Tax activity log.' : 'Birth dates and refund bank details are kept here, hidden.'}</p>
          {individual && <p className="mt-1 max-w-2xl text-sm leading-6 text-neutral-600">{SSN_NOT_KEPT}</p>}
        </div>
        {anything && <Button type="button" variant="outline" loading={revealing} onClick={() => { if (revealed) setRevealed(undefined); else void reveal(); }}>
          {revealed ? <><EyeOff aria-hidden="true" className="mr-2 h-4 w-4" />Hide</> : <><Eye aria-hidden="true" className="mr-2 h-4 w-4" />Show for {REVEAL_SECONDS} seconds</>}
        </Button>}
      </div>
      {revealError && <Alert tone="error" className="mt-3">{revealError}</Alert>}
      {missing.length > 0 && <p className="mt-3 text-sm text-neutral-800">Not on file yet: {LIST.format(missing as string[])}.</p>}
      <dl className="mt-4 grid gap-4 empty:hidden sm:grid-cols-2">
        {individual && client.has_date_of_birth && <DetailItem label="Birth date" value={shown(revealed?.date_of_birth, client.date_of_birth)} />}
        {individual && client.has_spouse_dob && <DetailItem label="Spouse’s birth date" value={shown(revealed?.spouse_dob, client.spouse_dob)} />}
        {anyBank && <>
          <DetailItem label="Refund by direct deposit" value={client.wants_direct_deposit ? 'Yes' : 'No'} />
          {client.bank_account_type && <DetailItem label="Account type" value={client.bank_account_type === 'checking' ? 'Checking' : 'Savings'} />}
          {client.bank_routing_number && <DetailItem label="Routing number" value={shown(revealed?.bank_routing_number, client.bank_routing_number)} />}
          {client.bank_account_number && <DetailItem label="Account number" value={shown(revealed?.bank_account_number, client.bank_account_number)} />}
        </>}
        {client.dependents.filter((dependent) => dependent.has_date_of_birth).map((dependent) => {
          // Matched by id; a dependent added after the reveal stays masked until the next one.
          const revealedDependent = revealed?.dependents?.find((entry) => entry.id === dependent.id);
          return (
            <DetailItem
              key={dependent.id}
              label={`${dependent.name}’s birth date`}
              value={revealedDependent
                ? (revealedDependent.date_of_birth || 'Not on file')
                : dependent.date_of_birth ?? '••••'}
            />
          );
        })}
      </dl>
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:flex-wrap">
        <Button type="button" variant="secondary" onClick={() => openEditor('bank')}>
          <Landmark aria-hidden="true" className="mr-2 h-4 w-4" />{client.has_bank_details ? 'Update refund bank details' : 'Add refund bank details'}
        </Button>
        {individual && <Button type="button" variant="secondary" onClick={() => openEditor('dates')}>{hasDates ? 'Change birth dates' : 'Add birth date'}</Button>}
        {client.has_bank_details && (
          <Button type="button" variant="ghost" onClick={() => { setFailure(undefined); setSaved(undefined); setClearing(true); }}>Remove bank details</Button>
        )}
      </div>
      <p role="status" className="mt-2 min-h-5 text-sm text-success-800">{saved ?? ''}</p>

      <TaxDialog
        open={editing === 'bank'}
        onOpenChange={(open) => { if (!open) setEditing(null); }}
        busy={busy}
        title={client.has_bank_details ? 'Update refund bank details' : 'Add refund bank details'}
        description={client.has_bank_details
          ? 'Leave a number blank to keep the one on file. Stored numbers are never shown here.'
          : 'Where the client’s refund is deposited.'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-bank-form" loading={busy}>Save bank details</Button>
        </>}
      >
        <form id="tax-bank-form" noValidate className="space-y-4" onSubmit={submitBank}>
          {failure && <Alert tone="error">{failure}</Alert>}
          <Input label="Routing number" inputMode="numeric" autoComplete="off" maxLength={11} value={routing}
            placeholder={client.bank_routing_number ?? ''} onChange={(event) => setRouting(event.target.value)} />
          <Input label="Account number" inputMode="numeric" autoComplete="off" maxLength={20} value={account}
            placeholder={client.bank_account_number ?? ''} onChange={(event) => setAccount(event.target.value)} />
          <Segmented<'checking' | 'savings'> label="Account type" value={accountType}
            options={[{ value: 'checking', label: 'Checking' }, { value: 'savings', label: 'Savings' }]} onChange={setAccountType} />
          <CheckboxRow label="Deposit the refund to this account" checked={directDeposit} onChange={setDirectDeposit} />
        </form>
      </TaxDialog>

      <TaxDialog
        open={editing === 'dates'}
        onOpenChange={(open) => { if (!open) setEditing(null); }}
        busy={busy}
        title={hasDates ? 'Change birth dates' : 'Add birth date'}
        description={hasDates ? 'Leave a date blank to keep the one on file.' : 'Leave a date blank if you don’t have it.'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-dates-form" loading={busy}>Save dates</Button>
        </>}
      >
        <form id="tax-dates-form" noValidate className="space-y-4" onSubmit={submitDates}>
          {failure && <Alert tone="error">{failure}</Alert>}
          <Input label="Birth date" type="date" value={dob} onChange={(event) => setDob(event.target.value)} />
          <Input label="Spouse’s birth date" type="date" value={spouseDob} onChange={(event) => setSpouseDob(event.target.value)} />
        </form>
      </TaxDialog>

      <ConfirmDialog
        open={clearing}
        title="Remove refund bank details?"
        description="The routing and account numbers are removed from this client, and the refund won’t be set up for direct deposit. You can add them again later."
        confirmLabel="Remove bank details"
        danger
        busy={busy}
        error={failure}
        onCancel={() => setClearing(false)}
        onConfirm={() => {
          void save({ bank_routing_number: null, bank_account_number: null, bank_account_type: null, wants_direct_deposit: false },
            'Saved. The refund bank details are removed.', () => setClearing(false));
        }}
      />
    </section>
  );
}
