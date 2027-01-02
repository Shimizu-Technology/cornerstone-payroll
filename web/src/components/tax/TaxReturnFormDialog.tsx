import { useEffect, useLayoutEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import {
  errorCode, JURISDICTION_LABELS, LETTER_AGENCIES, NOTICE_CATEGORY_LABELS, PRIORITY_LABELS, RETURN_TYPE_LABELS, TAX_DATE_ERROR, validTaxDate, validationMessage,
} from '@/lib/tax-practice';
import {
  taxPracticeApi, type TaxJurisdiction, type TaxNoticeCategory, type TaxPersonReference, type TaxPriority,
  type TaxReturnDetail, type TaxReturnInput, type TaxReturnType,
} from '@/services/tax-practice';
import { TaxNoticeRoutingCue } from './TaxNoticeRoutingCue';
import { useTaxPractice } from './TaxPracticeContext';
import { FieldGroup, Segmented, TaxDialog } from './TaxFormParts';
import { PersonSelect } from './TaxPickers';

const RETURN_TYPES: TaxReturnType[] = ['individual', 'business', 'amended', 'prior_year', 'extension', 'notice', 'other'];
const JURISDICTIONS: TaxJurisdiction[] = ['guam', 'federal', 'both', 'other'];

interface ReturnDraft {
  tax_year: string;
  return_type: TaxReturnType;
  form_type: string;
  jurisdiction: TaxJurisdiction;
  priority: TaxPriority;
  due_on: string;
  assigned_to_id: string;
  reviewed_by_id: string;
  notice_category: TaxNoticeCategory;
  notice_number: string;
  notice_received_on: string;
  payroll_notice_reference: string;
  notes: string;
  subject: string;
  printedOn: string;
  agency: string;
}

function draftFromReturn(record: TaxReturnDetail): ReturnDraft {
  return {
    tax_year: String(record.tax_year),
    return_type: record.return_type as TaxReturnType, form_type: record.return_type === 'notice' ? '' : record.form_type ?? '', jurisdiction: record.jurisdiction as TaxJurisdiction,
    priority: record.priority ?? 'normal', due_on: record.due_on ?? '',
    assigned_to_id: record.assigned_to?.id ? String(record.assigned_to.id) : '',
    reviewed_by_id: record.reviewed_by?.id ? String(record.reviewed_by.id) : '',
    notice_category: record.notice_category ?? 'income_tax', notice_number: record.notice_number ?? '',
    notice_received_on: record.notice_received_on ?? '', payroll_notice_reference: record.payroll_notice_reference ?? '',
    notes: record.notes ?? '',
    subject: record.notice_routing?.letter?.subject ?? record.form_type ?? '',
    printedOn: record.notice_routing?.letter?.printed_on ?? '',
    agency: record.notice_routing?.letter?.agency ?? (record.jurisdiction === 'guam' ? 'guam_drt' : record.jurisdiction === 'federal' ? 'irs' : record.jurisdiction),
  };
}

const text = (value: string) => value.trim() || null;
const optionalId = (value: string) => (value ? Number(value) : null);

function payloadFrom(draft: ReturnDraft): TaxReturnInput {
  const notice = draft.return_type === 'notice';
  return {
    tax_year: Number(draft.tax_year),
    return_type: draft.return_type,
    ...(!notice && { form_type: text(draft.form_type), jurisdiction: draft.jurisdiction }),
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

type FieldErrors = Partial<Record<keyof ReturnDraft, string>>;
const FIELD_LABELS: Record<string, string> = {
  return_type: 'type', tax_year: 'tax year', form_type: 'form', jurisdiction: 'agency', priority: 'priority',
  due_on: 'due date', assigned_to_id: 'preparer', reviewed_by_id: 'reviewer', notes: 'notes',
  letter_subject: 'what the letter is about', letter_printed_on: 'date on the letter', letter_agency: 'agency',
  notice_category: 'kind of notice', notice_number: 'notice number', notice_received_on: 'date received',
  payroll_notice_reference: 'payroll notice reference',
};
const DATE_FIELDS: Record<string, keyof ReturnDraft> = { due_on: 'due_on', notice_received_on: 'notice_received_on', letter_printed_on: 'printedOn' };

function changedValues<T extends object>(current: T, previous: Partial<T>): Partial<T> {
  return Object.fromEntries(Object.entries(current).filter(([key, value]) => value !== previous[key as keyof T])) as Partial<T>;
}

const letterInput = (draft: ReturnDraft) => ({ subject: draft.subject.trim(), printed_on: draft.printedOn || null, agency: draft.agency });

/** Assignable staff come from Tax Practice staff grants and practice returns, plus "Me" and whoever is already chosen. */
interface TaxReturnFormDialogProps {
  open: boolean;
  taxReturn: TaxReturnDetail;
  focusDueDate?: boolean;
  people?: TaxPersonReference[];
  onClose: () => void;
  onSaved: (saved: TaxReturnDetail) => void;
  onLatest?: (latest: TaxReturnDetail) => void;
}

export function TaxReturnFormDialog({ open, taxReturn, focusDueDate = false, people = [], onClose, onSaved, onLatest }: TaxReturnFormDialogProps): ReactElement {
  const context = useTaxPractice();
  const [draft, setDraft] = useState(() => draftFromReturn(taxReturn));
  const [opened, setOpened] = useState(taxReturn);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [failure, setFailure] = useState<string>();
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const dueDateRef = useRef<HTMLInputElement>(null);
  const notice = draft.return_type === 'notice';

  useEffect(() => {
    if (!open || !focusDueDate || !notice) return;
    const frame = window.requestAnimationFrame(() => {
      dueDateRef.current?.focus({ preventScroll: true });
      dueDateRef.current?.scrollIntoView?.({ block: 'center' });
    });
    return () => window.cancelAnimationFrame(frame);
  }, [open, focusDueDate, notice]);

  // The return whose details fill the form, so fresher data for the same return never wipes what's being typed.
  const filledFrom = useRef<number | null>(null);
  // Before the form is shown, so nothing typed the moment it appears is overwritten.
  useLayoutEffect(() => {
    if (!open) {
      filledFrom.current = null;
      return;
    }
    if (filledFrom.current === taxReturn.id) return;
    filledFrom.current = taxReturn.id;
    setErrors({});
    setFailure(undefined);
    setOpened(taxReturn);
    setDraft(draftFromReturn(taxReturn));
  }, [open, taxReturn]);

  const update = (changes: Partial<ReturnDraft>) => {
    setDraft((current) => ({ ...current, ...changes }));
    setErrors((current) => Object.fromEntries(Object.entries(current).filter(([field]) => !(field in changes))));
  };

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    if (savingRef.current) return;
    const found: FieldErrors = {};
    const year = Number(draft.tax_year);
    if (!Number.isInteger(year) || year < 1990 || year > 2100) found.tax_year = 'Enter a four-digit tax year.';
    const previous = draftFromReturn(opened);
    if (notice && !draft.subject.trim()) found.subject = 'Enter what the letter is about.';
    for (const field of ['due_on', 'notice_received_on', 'printedOn'] as const) {
      if (field !== 'due_on' && !notice) continue;
      if (draft[field] && draft[field] !== previous[field] && !validTaxDate(draft[field])) found[field] = TAX_DATE_ERROR;
    }
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then save again.');
      return;
    }
    savingRef.current = true;
    setSaving(true);
    setFailure(undefined);
    try {
      const input = changedValues(payloadFrom(draft), payloadFrom(previous));
      const letter = notice ? changedValues(letterInput(draft), opened.return_type === 'notice' ? letterInput(previous) : {}) : {};
      const options = opened.edit_fields ? {
        expected_fields: opened.edit_fields,
        ...(Object.keys(letter).length > 0 ? { letter } : {}),
      } : undefined;
      const saved = options ? await taxPracticeApi.updateReturn(taxReturn.id, input, options) : await taxPracticeApi.updateReturn(taxReturn.id, payloadFrom(draft));
      onSaved(saved);
    } catch (error) {
      const code = errorCode(error);
      const data = error instanceof ApiError ? error.data as {
        return?: TaxReturnDetail; changed_fields?: string[]; field_errors?: Record<string, string[]>;
      } | undefined : undefined;
      if (code === 'letter_stale' && data?.return) {
        const latest = data.return;
        const names = Array.from(new Set(data.changed_fields?.map((field) => FIELD_LABELS[field]).filter(Boolean)));
        setOpened(latest);
        setDraft({ ...draftFromReturn(latest), ...changedValues(draft, previous) });
        onLatest?.(latest);
        setFailure(`Someone changed ${names.length ? names.join(', ') : 'the return details'}. The latest details are loaded and your edits are still here. Review them and save again.`);
        return;
      }
      if (code === 'tax_return_duplicate') {
        setFailure(`This client already has a ${draft.tax_year} ${RETURN_TYPE_LABELS[draft.return_type].toLowerCase()} return${draft.form_type.trim() ? ` on Form ${draft.form_type.trim()}` : ''}. Open that one, or change the year, type or form.`);
        return;
      }
      if (code === 'tax_client_archived') {
        setFailure('This client is archived. Make them active on their page before adding a return.');
        return;
      }
      const reported = Object.entries(data?.field_errors ?? {});
      if (reported.length) {
        const inline: FieldErrors = {};
        const otherFields: string[] = [];
        for (const [field, messages] of reported) {
          if (DATE_FIELDS[field] && messages.includes(TAX_DATE_ERROR)) inline[DATE_FIELDS[field]] = TAX_DATE_ERROR;
          else otherFields.push(field);
        }
        setErrors(inline);
        const names = Array.from(new Set(otherFields.map((field) => FIELD_LABELS[field]).filter(Boolean)));
        if (otherFields.length) setFailure(names.length ? `Check the ${names.join(', ')} and save again.` : 'Check the return details and save again.');
        return;
      }
      setFailure(code === 'tax_return_invalid' ? 'Check the return details and save again.'
        : `${validationMessage(error, 'The return couldn’t be saved.')} Nothing was saved.`);
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }

  const formId = 'tax-return-edit-form';
  const title = `Edit ${taxReturn.tax_year} ${RETURN_TYPE_LABELS[taxReturn.return_type] ?? 'return'}`;

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={saving}
      wide
      title={title}
      description="Changes save for everyone on your Tax team and show in the return’s history."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={saving}>Cancel</Button>
        <Button type="submit" form={formId} loading={saving}>Save changes</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={(event) => { void submit(event); }} className="space-y-6">
        {failure && <Alert tone="error">{failure}</Alert>}
        <FieldGroup title="Return">
          <div className="grid gap-3 sm:grid-cols-2">
            <Select label="Type" value={draft.return_type} onChange={(event) => update({ return_type: event.target.value as TaxReturnType })}>
              {RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
            </Select>
            <Input label="Tax year" inputMode="numeric" maxLength={4} value={draft.tax_year} error={errors.tax_year} onChange={(event) => update({ tax_year: event.target.value.replace(/\D/g, '') })} />
            {!notice && <Select label="Agency" value={draft.jurisdiction} onChange={(event) => update({ jurisdiction: event.target.value as TaxJurisdiction })}>
              {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
            </Select>}
            {!notice && <Input label="Form (optional)" placeholder="For example 1040" autoComplete="off" value={draft.form_type} onChange={(event) => update({ form_type: event.target.value })} />}
            {!notice && <Input label="Due date" type="date" value={draft.due_on} error={errors.due_on} helperText="The day it’s due in Guam time." onChange={(event) => update({ due_on: event.target.value })} />}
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
              <>
                <Input label="What the letter is about" value={draft.subject} maxLength={200} error={errors.subject} onChange={(event) => update({ subject: event.target.value })} />
                <Input label="Date on the letter" type="date" value={draft.printedOn} error={errors.printedOn} onChange={(event) => update({ printedOn: event.target.value })} />
                <Select label="Agency" error={errors.agency} value={draft.agency} onChange={(event) => update({ agency: event.target.value })}>
                  {['guam_drt', 'irs', 'ssa', 'other', 'both'].map((agency) => <option key={agency} value={agency}>{LETTER_AGENCIES[agency]}</option>)}
                </Select>
              </>
              <Select label="Kind of notice" value={draft.notice_category} onChange={(event) => update({ notice_category: event.target.value as TaxNoticeCategory })}>
                {(Object.keys(NOTICE_CATEGORY_LABELS) as TaxNoticeCategory[]).map((value) => <option key={value} value={value}>{NOTICE_CATEGORY_LABELS[value]}</option>)}
              </Select>
              <Input label="Notice number (optional)" placeholder="For example CP2000" autoComplete="off" value={draft.notice_number} onChange={(event) => update({ notice_number: event.target.value })} />
              <Input label="Date received (optional)" type="date" value={draft.notice_received_on} error={errors.notice_received_on} onChange={(event) => update({ notice_received_on: event.target.value })} />
              <Input label="Payroll notice reference (optional)" helperText="Only for a letter that also covers payroll." autoComplete="off" value={draft.payroll_notice_reference} onChange={(event) => update({ payroll_notice_reference: event.target.value })} />
              <Input ref={dueDateRef} label="Due date" type="date" value={draft.due_on} error={errors.due_on} helperText="Use the due date on the letter, in Guam time." onChange={(event) => update({ due_on: event.target.value })} />
            </div>
          </FieldGroup>
        )}
        <FieldGroup title="Who’s working on it">
          <div className="grid gap-3 sm:grid-cols-2">
            <PersonSelect label="Preparer" value={draft.assigned_to_id} current={taxReturn?.assigned_to} people={people} userId={context.user_id} onChange={(value) => update({ assigned_to_id: value })} />
            {!notice && <PersonSelect label="Reviewer" value={draft.reviewed_by_id} current={taxReturn?.reviewed_by} people={people} userId={context.user_id} onChange={(value) => update({ reviewed_by_id: value })} />}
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
