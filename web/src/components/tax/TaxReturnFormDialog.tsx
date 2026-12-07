import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  errorCode, guamToday, JURISDICTION_LABELS, newReturnDraftKey, NOTICE_CATEGORY_LABELS, PRIORITY_LABELS, readTaxSession,
  RETURN_TYPE_LABELS, validationMessage, writeTaxSession,
} from '@/lib/tax-practice';
import {
  taxPracticeApi, type TaxClientSummary, type TaxJurisdiction, type TaxNoticeCategory, type TaxPersonReference, type TaxPriority,
  type TaxReturnDetail, type TaxReturnInput, type TaxReturnType, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { TaxNoticeRoutingCue } from './TaxNoticeRoutingCue';
import { useTaxPractice } from './TaxPracticeContext';
import { FieldGroup, Segmented, TaxDialog } from './TaxFormParts';

const RETURN_TYPES: TaxReturnType[] = ['individual', 'business', 'amended', 'prior_year', 'extension', 'notice', 'other'];
const JURISDICTIONS: TaxJurisdiction[] = ['guam', 'federal', 'both', 'other'];

interface ReturnDraft {
  tax_client_id: number | null;
  client_name: string;
  tax_year: string;
  return_type: TaxReturnType;
  form_type: string;
  jurisdiction: TaxJurisdiction;
  priority: TaxPriority;
  due_on: string;
  stage_id: string;
  assigned_to_id: string;
  reviewed_by_id: string;
  notice_category: TaxNoticeCategory;
  notice_number: string;
  notice_received_on: string;
  payroll_notice_reference: string;
  notes: string;
}

/** Returns for last year are prepared until autumn; from October the current year is the usual one. */
function defaultTaxYear(): string {
  const [year, month] = guamToday().split('-').map(Number);
  return String(month >= 10 ? year : year - 1);
}

function emptyDraft(returnType: TaxReturnType = 'individual'): ReturnDraft {
  return {
    tax_client_id: null, client_name: '', tax_year: defaultTaxYear(), return_type: returnType, form_type: '', jurisdiction: 'guam',
    priority: 'normal', due_on: '', stage_id: '', assigned_to_id: '', reviewed_by_id: '', notice_category: 'income_tax',
    notice_number: '', notice_received_on: '', payroll_notice_reference: '', notes: '',
  };
}

function draftFromReturn(record: TaxReturnDetail): ReturnDraft {
  return {
    tax_client_id: record.tax_client_id, client_name: record.client_display_name ?? '', tax_year: String(record.tax_year),
    return_type: record.return_type as TaxReturnType, form_type: record.form_type ?? '', jurisdiction: record.jurisdiction as TaxJurisdiction,
    priority: record.priority ?? 'normal', due_on: record.due_on ?? '', stage_id: record.stage ? String(record.stage.id) : '',
    assigned_to_id: record.assigned_to?.id ? String(record.assigned_to.id) : '',
    reviewed_by_id: record.reviewed_by?.id ? String(record.reviewed_by.id) : '',
    notice_category: record.notice_category ?? 'income_tax', notice_number: record.notice_number ?? '',
    notice_received_on: record.notice_received_on ?? '', payroll_notice_reference: record.payroll_notice_reference ?? '',
    notes: record.notes ?? '',
  };
}

function readDraft(key: string): ReturnDraft | null {
  const raw = readTaxSession(key);
  if (!raw) return null;
  try {
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? { ...emptyDraft(), ...(parsed as Partial<ReturnDraft>) } : null;
  } catch {
    return null;
  }
}

const text = (value: string) => value.trim() || null;
const optionalId = (value: string) => (value ? Number(value) : null);

function payloadFrom(draft: ReturnDraft): TaxReturnInput {
  const notice = draft.return_type === 'notice';
  return {
    tax_year: Number(draft.tax_year),
    return_type: draft.return_type,
    form_type: text(draft.form_type),
    jurisdiction: draft.jurisdiction,
    priority: draft.priority,
    due_on: draft.due_on || null,
    assigned_to_id: optionalId(draft.assigned_to_id),
    reviewed_by_id: optionalId(draft.reviewed_by_id),
    notes: text(draft.notes),
    // Notice fields only on a Notice Response; the server refuses them elsewhere, so a return that stops being one clears them.
    notice_category: notice ? draft.notice_category : null,
    notice_number: notice ? text(draft.notice_number) : null,
    notice_received_on: notice ? draft.notice_received_on || null : null,
    payroll_notice_reference: notice ? text(draft.payroll_notice_reference) : null,
  };
}

type FieldErrors = Partial<Record<'client' | 'tax_year', string>>;

/** Who a return can be assigned to without a staff directory: nobody, the signed-in staff member, or whoever it already names. */
function PersonSelect({ label, value, current, userId, onChange }: {
  label: string; value: string; current?: TaxPersonReference | null; userId: number; onChange: (value: string) => void;
}): ReactElement {
  const other = current?.id && current.id !== userId ? current : null;
  return (
    <Select label={label} value={value} onChange={(event) => onChange(event.target.value)}>
      <option value="">Nobody yet</option>
      <option value={userId}>Me</option>
      {other && <option value={other.id ?? ''}>{other.name}</option>}
    </Select>
  );
}

function ClientPicker({ value, name, onPick, error }: {
  value: number | null; name: string; onPick: (client: TaxClientSummary | null) => void; error?: string;
}): ReactElement {
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<TaxClientSummary[]>();
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (value) return;
    const controller = new AbortController();
    const timer = globalThis.setTimeout(() => {
      setFailed(false);
      taxPracticeApi.listClients({ q: query.trim(), archived: 'active', per_page: 8 }, controller.signal)
        .then((page) => setResults(page.items))
        .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    }, query ? 250 : 0);
    return () => { globalThis.clearTimeout(timer); controller.abort(); };
  }, [query, value]);

  if (value) {
    return (
      <div className="flex min-h-11 items-center justify-between gap-3 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2">
        <span className="min-w-0">
          <span className="block text-xs font-semibold text-neutral-600">Client</span>
          <span className="block truncate text-sm font-semibold text-neutral-950">{name || 'Chosen client'}</span>
        </span>
        <Button type="button" variant="ghost" onClick={() => onPick(null)}>Change</Button>
      </div>
    );
  }
  return (
    <div className="space-y-2">
      <Input label="Client" type="search" placeholder="Search by name or email" value={query} error={error} onChange={(event) => setQuery(event.target.value)} />
      {failed ? (
        <p className="text-sm text-danger-700">Clients couldn’t be searched. Check your connection and type again.</p>
      ) : results && results.length === 0 ? (
        <p className="text-sm text-neutral-600">No active client matches. Add the client first, then create the return.</p>
      ) : results ? (
        <ul aria-label="Matching clients" className="max-h-56 divide-y divide-neutral-200 overflow-y-auto rounded-xl border border-neutral-200">
          {results.map((client) => (
            <li key={client.id}>
              <button type="button" className="flex min-h-11 w-full items-center px-3.5 text-left text-sm font-semibold text-neutral-900 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300" onClick={() => onPick(client)}>
                <span className="truncate">{client.display_name}</span>
              </button>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}

interface TaxReturnFormDialogProps {
  open: boolean;
  /** Edit this return; without one the dialog creates a return. */
  taxReturn?: TaxReturnDetail | null;
  /** For a new return: start with this client (from the client's page). */
  clientId?: number | null;
  /** The client's name, once it has loaded. */
  clientName?: string;
  /** For a new return: start as a Notice Response. */
  startAsNotice?: boolean;
  stages: TaxWorkflowStage[];
  onClose: () => void;
  onSaved: (saved: TaxReturnDetail) => void;
}

export function TaxReturnFormDialog({ open, taxReturn, clientId, clientName, startAsNotice = false, stages, onClose, onSaved }: TaxReturnFormDialogProps): ReactElement {
  const creating = !taxReturn;
  const context = useTaxPractice();
  const draftKey = newReturnDraftKey(context);
  const [draft, setDraft] = useState<ReturnDraft>(emptyDraft());
  const [restored, setRestored] = useState(false);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [failure, setFailure] = useState<string>();
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const activeStages = stages.filter((stage) => stage.is_active);

  useEffect(() => {
    if (!open) return;
    setErrors({});
    setFailure(undefined);
    if (taxReturn) {
      setDraft(draftFromReturn(taxReturn));
      setRestored(false);
      return;
    }
    let stored = readDraft(draftKey);
    // A draft started for another client (or for no client yet) never carries its year, form, notes or
    // notice details over to this one.
    if (stored && clientId && stored.tax_client_id !== clientId) {
      writeTaxSession(draftKey, null);
      stored = null;
    }
    const base = stored ?? emptyDraft(startAsNotice ? 'notice' : 'individual');
    setDraft(clientId && base.tax_client_id !== clientId ? { ...base, tax_client_id: clientId, client_name: '' } : base);
    setRestored(Boolean(stored));
  }, [open, taxReturn, draftKey, clientId, startAsNotice]);

  // The client's name arrives after the dialog opens when it starts from the client's page.
  useEffect(() => {
    if (!clientId || !clientName) return;
    setDraft((current) => (current.tax_client_id === clientId && current.client_name !== clientName ? { ...current, client_name: clientName } : current));
  }, [clientId, clientName]);

  const update = (changes: Partial<ReturnDraft>) => {
    setDraft((current) => {
      const next = { ...current, ...changes };
      if (creating) writeTaxSession(draftKey, JSON.stringify(next));
      return next;
    });
    if (changes.tax_client_id) setErrors((current) => ({ ...current, client: undefined }));
    if (changes.tax_year !== undefined) setErrors((current) => ({ ...current, tax_year: undefined }));
  };

  const close = () => {
    if (creating) writeTaxSession(draftKey, null);
    onClose();
  };

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    if (savingRef.current) return;
    const found: FieldErrors = {};
    if (creating && !draft.tax_client_id) found.client = 'Choose the client this return is for.';
    const year = Number(draft.tax_year);
    if (!Number.isInteger(year) || year < 1990 || year > 2100) found.tax_year = 'Enter a four-digit tax year.';
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then save again.');
      return;
    }
    savingRef.current = true;
    setSaving(true);
    setFailure(undefined);
    try {
      const saved = taxReturn
        ? await taxPracticeApi.updateReturn(taxReturn.id, payloadFrom(draft))
        : await taxPracticeApi.createReturn({
          ...payloadFrom(draft), tax_client_id: draft.tax_client_id as number, tax_year: year, return_type: draft.return_type,
          tax_workflow_stage_id: optionalId(draft.stage_id),
        });
      if (creating) writeTaxSession(draftKey, null);
      onSaved(saved);
    } catch (error) {
      const code = errorCode(error);
      setFailure(code === 'tax_return_duplicate'
        ? `This client already has a ${draft.tax_year} ${RETURN_TYPE_LABELS[draft.return_type].toLowerCase()} return${draft.form_type.trim() ? ` on Form ${draft.form_type.trim()}` : ''}. Open that one, or change the year, type or form.`
        : code === 'tax_client_archived'
          ? 'This client is archived. Make them active on their page before adding a return.'
          : `${validationMessage(error, 'The return couldn’t be saved.')} Nothing was saved.`);
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }

  const notice = draft.return_type === 'notice';
  const formId = creating ? 'tax-return-new-form' : 'tax-return-edit-form';
  const title = creating ? (notice ? 'New notice response' : 'New tax return') : `Edit ${taxReturn.tax_year} ${RETURN_TYPE_LABELS[taxReturn.return_type] ?? 'return'}`;

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={saving}
      wide
      title={title}
      description={creating ? 'Add the basics now. Fees, documents and income sources are added on the return’s page.' : 'Changes save for everyone on your Tax team and show in the return’s history.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={creating ? close : onClose} disabled={saving}>Cancel</Button>
        <Button type="submit" form={formId} loading={saving}>{creating ? (notice ? 'Create notice response' : 'Create return') : 'Save changes'}</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={(event) => { void submit(event); }} className="space-y-6">
        {restored && <Alert tone="info">We kept the return you were creating. Pick up where you left off, or cancel to discard it.</Alert>}
        {failure && <Alert tone="error">{failure}</Alert>}
        {creating && (
          <ClientPicker
            value={draft.tax_client_id}
            name={draft.client_name}
            error={errors.client}
            onPick={(picked) => update({ tax_client_id: picked?.id ?? null, client_name: picked?.display_name ?? '' })}
          />
        )}
        <FieldGroup title="Return">
          <div className="grid gap-3 sm:grid-cols-2">
            <Select label="Type" value={draft.return_type} onChange={(event) => update({ return_type: event.target.value as TaxReturnType })}>
              {RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
            </Select>
            <Input label="Tax year" inputMode="numeric" maxLength={4} value={draft.tax_year} error={errors.tax_year} onChange={(event) => update({ tax_year: event.target.value.replace(/\D/g, '') })} />
            <Select label="Agency" value={draft.jurisdiction} onChange={(event) => update({ jurisdiction: event.target.value as TaxJurisdiction })}>
              {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
            </Select>
            <Input label="Form (optional)" placeholder="For example 1040" autoComplete="off" value={draft.form_type} onChange={(event) => update({ form_type: event.target.value })} />
            <Input label="Due date (Guam, ChST)" type="date" value={draft.due_on} helperText="The day it’s due in Guam." onChange={(event) => update({ due_on: event.target.value })} />
            {creating && (
              <Select label="Starting stage" value={draft.stage_id} onChange={(event) => update({ stage_id: event.target.value })}>
                <option value="">No stage yet</option>
                {activeStages.map((stage) => <option key={stage.id} value={stage.id}>{stage.name}</option>)}
              </Select>
            )}
          </div>
          <Segmented<TaxPriority>
            label="Priority"
            value={draft.priority}
            options={(['normal', 'high', 'urgent'] as const).map((value) => ({ value, label: PRIORITY_LABELS[value] }))}
            onChange={(value) => update({ priority: value })}
          />
        </FieldGroup>
        {notice && (
          <FieldGroup title="Notice">
            <TaxNoticeRoutingCue routing={taxReturn?.notice_routing} />
            <div className="grid gap-3 sm:grid-cols-2">
              <Select label="Kind of notice" value={draft.notice_category} onChange={(event) => update({ notice_category: event.target.value as TaxNoticeCategory })}>
                {(Object.keys(NOTICE_CATEGORY_LABELS) as TaxNoticeCategory[]).map((value) => <option key={value} value={value}>{NOTICE_CATEGORY_LABELS[value]}</option>)}
              </Select>
              <Input label="Notice number (optional)" placeholder="For example CP2000" autoComplete="off" value={draft.notice_number} onChange={(event) => update({ notice_number: event.target.value })} />
              <Input label="Date received (optional)" type="date" value={draft.notice_received_on} onChange={(event) => update({ notice_received_on: event.target.value })} />
              <Input label="Payroll notice reference (optional)" helperText="Only for a letter that also covers payroll." autoComplete="off" value={draft.payroll_notice_reference} onChange={(event) => update({ payroll_notice_reference: event.target.value })} />
            </div>
          </FieldGroup>
        )}
        <FieldGroup title="Who’s working on it">
          <div className="grid gap-3 sm:grid-cols-2">
            <PersonSelect label="Preparer" value={draft.assigned_to_id} current={taxReturn?.assigned_to} userId={context.user_id} onChange={(value) => update({ assigned_to_id: value })} />
            {!creating && <PersonSelect label="Reviewer" value={draft.reviewed_by_id} current={taxReturn?.reviewed_by} userId={context.user_id} onChange={(value) => update({ reviewed_by_id: value })} />}
          </div>
        </FieldGroup>
        <div className="space-y-1.5">
          <label htmlFor={`${formId}-notes`} className={FIELD_LABEL}>Notes for your team (optional)</label>
          <Textarea id={`${formId}-notes`} rows={3} value={draft.notes} onChange={(event) => update({ notes: event.target.value })} />
        </div>
      </form>
    </TaxDialog>
  );
}
