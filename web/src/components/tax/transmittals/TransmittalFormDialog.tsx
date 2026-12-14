import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { returnLabel } from '@/components/tax/daily/dailyCopy';
import {
  centsToDollarsInput, guamToday, newTransmittalDraftKey, parseDollarsToCents, readTaxSession, TRANSMITTAL_ITEM_KIND_LABELS, validDay,
  writeTaxSession,
} from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnSummary } from '@/services/tax-practice';
import { taxWorkApi, type TransmittalDetail, type TransmittalItem, type TransmittalItemKind } from '@/services/tax-practice-work';
import { transmittalProblem } from './transmittalCopy';

const KINDS = Object.keys(TRANSMITTAL_ITEM_KIND_LABELS) as TransmittalItemKind[];
const MAX_ITEMS = 50;

interface ItemDraft { kind: TransmittalItemKind; title: string; description: string; quantity: string; amount: string }
interface Draft {
  tax_client_id: number | null; client_name: string; tax_return_id: string; transmittal_date: string;
  recipient_name: string; recipient_email: string; notes: string; items: ItemDraft[];
}

const emptyItem = (): ItemDraft => ({ kind: 'document', title: '', description: '', quantity: '1', amount: '' });
const blank = (): Draft => ({
  tax_client_id: null, client_name: '', tax_return_id: '', transmittal_date: guamToday(), recipient_name: '', recipient_email: '', notes: '',
  items: [emptyItem()],
});

function fromDetail(detail: TransmittalDetail): Draft {
  return {
    tax_client_id: detail.tax_client_id, client_name: detail.client_display_name, tax_return_id: detail.tax_return_id ? String(detail.tax_return_id) : '',
    transmittal_date: detail.transmittal_date, recipient_name: detail.recipient_name ?? '', recipient_email: detail.recipient_email ?? '',
    notes: detail.notes ?? '',
    items: detail.items.length > 0 ? detail.items.map((item) => ({
      kind: item.kind, title: item.title, description: item.description ?? '', quantity: item.quantity ? String(item.quantity) : '',
      amount: centsToDollarsInput(item.amount_cents),
    })) : [emptyItem()],
  };
}

interface TransmittalFormDialogProps {
  /** The draft to edit, "new", or null when closed. */
  transmittal: TransmittalDetail | 'new' | null;
  /** For a new transmittal: start with this client. */
  client?: { id: number; name: string } | null;
  /** For a new transmittal: start with this return of that client chosen. */
  returnId?: number | null;
  onClose: () => void;
  onSaved: (saved: TransmittalDetail, created: boolean) => void;
}

/**
 * Creates or edits a draft Tax transmittal: the client, an optional return of
 * that client, the date (Guam) and the items handed over. The number
 * (PREFIX-YYYY-NNNN) is given by the server when it's created. A new draft's
 * fields are kept for the session (cleared on sign-out) and never carried to
 * another client.
 */
export function TransmittalFormDialog({ transmittal, client, returnId, onClose, onSaved }: TransmittalFormDialogProps): ReactElement {
  const context = useTaxPractice();
  const editing = transmittal && transmittal !== 'new' ? transmittal : null;
  const [draft, setDraft] = useState<Draft>(blank());
  const [returns, setReturns] = useState<TaxReturnSummary[]>([]);
  const [failure, setFailure] = useState<string>();
  const [clientError, setClientError] = useState<string>();
  const [busy, run] = useSingleFlight();
  const draftKey = newTransmittalDraftKey(context);

  useEffect(() => {
    if (!transmittal) return;
    setFailure(undefined);
    setClientError(undefined);
    if (editing) {
      setDraft(fromDetail(editing));
      return;
    }
    let saved: Partial<Draft> | null = null;
    try {
      saved = JSON.parse(readTaxSession(draftKey) ?? 'null') as Partial<Draft> | null;
    } catch {
      saved = null;
    }
    const start = client ? { ...blank(), tax_client_id: client.id, client_name: client.name } : blank();
    // A saved draft for another client stays put rather than appearing here.
    const next = saved && (!client || saved.tax_client_id === client.id) ? { ...start, ...saved } : start;
    // Started from a return's page: that return is chosen, and the client's name stays the one just loaded.
    setDraft({
      ...next,
      ...(client?.name ? { client_name: client.name } : {}),
      ...(client && returnId ? { tax_return_id: String(returnId) } : {}),
    });
  }, [transmittal, editing, client, returnId, draftKey]);

  useEffect(() => {
    setReturns([]);
    if (!draft.tax_client_id) return;
    const controller = new AbortController();
    taxPracticeApi.listClientReturns(draft.tax_client_id, controller.signal)
      .then((response) => { if (!controller.signal.aborted) setReturns(response.returns); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [draft.tax_client_id]);

  function update(changes: Partial<Draft>): void {
    setDraft((current) => {
      const next = { ...current, ...changes };
      if (!editing) writeTaxSession(draftKey, JSON.stringify(next));
      return next;
    });
  }

  const updateItem = (index: number, changes: Partial<ItemDraft>) =>
    update({ items: draft.items.map((item, position) => (position === index ? { ...item, ...changes } : item)) });

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!draft.tax_client_id) {
      setClientError('Choose the client.');
      return;
    }
    if (!validDay(draft.transmittal_date)) return setFailure('Choose a valid transmittal date.');
    if (draft.recipient_email.trim() && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(draft.recipient_email.trim())) {
      return setFailure('The recipient email doesn’t look right. Check it, or leave it blank.');
    }
    const items: TransmittalItem[] = [];
    for (const [index, item] of draft.items.entries()) {
      const label = `Item ${index + 1}`;
      if (!item.title.trim() && !item.description.trim() && !item.amount.trim()) continue;
      if (!item.title.trim()) return setFailure(`${label} needs a name.`);
      const quantity = item.quantity.trim() === '' ? undefined : Number(item.quantity);
      if (quantity !== undefined && !(Number.isInteger(quantity) && quantity >= 1 && quantity <= 9999)) {
        return setFailure(`${label}: the quantity must be a whole number from 1 to 9,999.`);
      }
      const cents = item.amount.trim() === '' ? undefined : parseDollarsToCents(item.amount);
      if (cents === null) return setFailure(`${label}: enter the amount in dollars, like 125.00.`);
      items.push({
        kind: item.kind, title: item.title.trim(), ...(item.description.trim() ? { description: item.description.trim() } : {}),
        ...(quantity !== undefined ? { quantity } : {}), ...(cents !== undefined ? { amount_cents: cents } : {}),
      });
    }
    const body = {
      tax_return_id: draft.tax_return_id ? Number(draft.tax_return_id) : null, transmittal_date: draft.transmittal_date,
      recipient_name: draft.recipient_name.trim() || null, recipient_email: draft.recipient_email.trim() || null,
      notes: draft.notes.trim() || null, items,
    };
    void run(async () => {
      setFailure(undefined);
      try {
        if (editing) {
          onSaved(await taxWorkApi.updateTransmittal(editing.id, body), false);
        } else {
          const saved = await taxWorkApi.createTransmittal({ ...body, tax_client_id: draft.tax_client_id ?? undefined });
          writeTaxSession(draftKey, null);
          onSaved(saved, true);
        }
      } catch (error) {
        setFailure(transmittalProblem(error, 'The transmittal couldn’t be saved.'));
      }
    });
  }

  return (
    <TaxDialog
      open={transmittal !== null}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      wide
      title={editing ? `Edit ${editing.transmittal_number}` : 'New transmittal'}
      description={editing ? 'Only a draft can be changed. Once it’s marked sent, it’s kept as it was handed over.' : 'It gets its number when you create it. Add what you’re handing over; you can change the draft until it’s sent.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="tax-transmittal-form" loading={busy}>{editing ? 'Save draft' : 'Create draft'}</Button>
      </>}
    >
      <form id="tax-transmittal-form" noValidate onSubmit={submit} className="space-y-5">
        {failure && <Alert tone="error">{failure}</Alert>}
        {editing ? (
          <p className="text-sm text-neutral-700">Client: <span className="font-semibold">{editing.client_display_name}</span></p>
        ) : (
          <ClientPicker
            value={draft.tax_client_id}
            name={draft.client_name}
            error={clientError}
            onPick={(picked) => { setClientError(undefined); update({ tax_client_id: picked?.id ?? null, client_name: picked?.display_name ?? '', tax_return_id: '' }); }}
            emptyHint="No active client matches. Add the client first, then create the transmittal."
          />
        )}
        <div className="grid gap-3 sm:grid-cols-2">
          {draft.tax_client_id && (
            <Select label="Return (optional)" value={draft.tax_return_id} onChange={(event) => update({ tax_return_id: event.target.value })}>
              <option value="">Not for one return</option>
              {draft.tax_return_id && !returns.some((item) => String(item.id) === draft.tax_return_id) && <option value={draft.tax_return_id}>The linked return</option>}
              {returns.map((item) => <option key={item.id} value={item.id}>{returnLabel(item)}</option>)}
            </Select>
          )}
          <Input label="Date" type="date" value={draft.transmittal_date} onChange={(event) => update({ transmittal_date: event.target.value })} />
          <Input label="Recipient (optional)" maxLength={200} value={draft.recipient_name} onChange={(event) => update({ recipient_name: event.target.value })} />
          <Input label="Recipient email (optional)" type="email" inputMode="email" maxLength={320} value={draft.recipient_email} onChange={(event) => update({ recipient_email: event.target.value })} />
        </div>
        <FieldGroup title="What’s being handed over">
          <ol className="space-y-3">
            {draft.items.map((item, index) => (
              <li key={index} className="space-y-3 rounded-xl border border-neutral-200 p-3">
                <div className="flex items-center justify-between gap-2">
                  <p className="text-sm font-semibold text-neutral-800">Item {index + 1}</p>
                  {draft.items.length > 1 && (
                    <button type="button" aria-label={`Remove item ${index + 1}`} onClick={() => update({ items: draft.items.filter((_, position) => position !== index) })} className="inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11">
                      <Trash2 aria-hidden="true" className="h-4 w-4" />
                    </button>
                  )}
                </div>
                <div className="grid gap-3 sm:grid-cols-[10rem_1fr]">
                  <Select label="Kind" value={item.kind} onChange={(event) => updateItem(index, { kind: event.target.value as TransmittalItemKind })}>
                    {KINDS.map((value) => <option key={value} value={value}>{TRANSMITTAL_ITEM_KIND_LABELS[value]}</option>)}
                  </Select>
                  <Input label="Name" maxLength={200} placeholder="For example: 2026 Form 1040 (signed copy)" value={item.title} onChange={(event) => updateItem(index, { title: event.target.value })} />
                </div>
                <div className="grid gap-3 sm:grid-cols-[1fr_7rem_9rem]">
                  <Input label="Details (optional)" maxLength={1000} value={item.description} onChange={(event) => updateItem(index, { description: event.target.value })} />
                  <Input label="Quantity" type="number" inputMode="numeric" min={1} max={9999} value={item.quantity} onChange={(event) => updateItem(index, { quantity: event.target.value })} />
                  <Input label="Amount ($, optional)" inputMode="decimal" value={item.amount} onChange={(event) => updateItem(index, { amount: event.target.value })} />
                </div>
              </li>
            ))}
          </ol>
          <Button type="button" variant="outline" disabled={draft.items.length >= MAX_ITEMS} onClick={() => update({ items: [...draft.items, emptyItem()] })}>
            <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add an item
          </Button>
        </FieldGroup>
        <div className="space-y-1.5">
          <label htmlFor="tax-transmittal-notes" className={FIELD_LABEL}>Notes (optional)</label>
          <Textarea id="tax-transmittal-notes" rows={3} maxLength={5000} value={draft.notes} onChange={(event) => update({ notes: event.target.value })} />
        </div>
      </form>
    </TaxDialog>
  );
}
