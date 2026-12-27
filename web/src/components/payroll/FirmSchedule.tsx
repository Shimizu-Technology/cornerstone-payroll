import { useState, type FormEvent, type ReactElement } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { useReportUnsaved } from '@/hooks/useReportUnsaved';
import { payDateLabel } from '@/lib/clientPeriodState';
import { formatDate } from '@/lib/display-date';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import type { FirmScheduleDates } from '@/services/api';

/** Whose deadlines these are: the payroll firm's own, named for whoever reads them. */
function firmScheduleNote(firm: string): string {
  return `${sentenceStart(firm)}’s working deadlines for this payroll, separate from IRS and Guam statutory tax deposit due dates.`;
}
export const FIRM_SCHEDULE_TIME_ZONE_NOTE = 'Dates are Guam time (ChST).';

/** C-01 Files due, Approve by and Pay date for one pay cycle (payroll.firm_ops). */
export function FirmScheduleDatesList({ dates, compact = false, payDateExpected = false }: { dates: FirmScheduleDates; compact?: boolean; payDateExpected?: boolean }): ReactElement {
  const firm = useFirmName();
  const rows: { label: string; value: string | null; overridden?: boolean; clamped?: boolean; savedOverride?: string | null }[] = [
    {
      label: 'Files due',
      value: dates.files_due_on,
      overridden: dates.files_due_overridden,
      clamped: dates.files_due_clamped,
      savedOverride: dates.files_due_saved_override,
    },
    {
      label: 'Approve by',
      value: dates.approval_due_on,
      overridden: dates.approval_due_overridden,
      clamped: dates.approval_due_clamped,
      savedOverride: dates.approval_due_saved_override,
    },
    { label: payDateLabel(payDateExpected), value: dates.pay_date },
  ];
  if (compact) {
    return <span className="block text-sm text-neutral-700">
      Firm schedule: {rows.map(row => `${row.label} ${row.value ? formatDate(row.value) : 'not set'}`).join(' · ')}
      {dates.warnings.map(warning => <span key={warning} className="mt-1 block rounded border border-warning-300 bg-warning-50 px-2 py-1 text-xs text-warning-950">{warning}</span>)}
    </span>;
  }
  return <div className="space-y-2">
    <dl className="grid gap-2 sm:grid-cols-3">
      {rows.map(row => <div key={row.label} className="min-w-0 rounded-lg border border-neutral-200 bg-white px-3 py-2">
        <dt className="text-xs font-medium uppercase tracking-wide text-neutral-500">{row.label}</dt>
        <dd className="mt-0.5 break-words text-sm font-semibold text-neutral-950">
          {row.value ? formatDate(row.value, { includeWeekday: true }) : 'Not set'}
          {row.overridden && (
            <span className="block text-xs font-normal text-neutral-600">
              {row.clamped && row.savedOverride
                ? `Saved ${formatDate(row.savedOverride)}; adjusted to fit pay cycle`
                : 'Set for this period'}
            </span>
          )}
        </dd>
      </div>)}
    </dl>
    {dates.warnings.map(warning => <p key={warning} className="rounded-lg border border-warning-300 bg-warning-50 px-3 py-2 text-sm text-warning-950">{warning}</p>)}
    <p className="text-xs leading-5 text-neutral-600">{FIRM_SCHEDULE_TIME_ZONE_NOTE} {firmScheduleNote(firm)}</p>
  </div>;
}

type OverrideProps = {
  dates: FirmScheduleDates;
  minDate: string;
  onSave: (dates: { files_due_on: string; approval_due_on: string }) => Promise<void>;
  /** Told whether the dates here differ from what is saved. */
  onUnsavedChange?: (unsaved: boolean) => void;
};

/** Staff override of one period's Files due and Approve by. Blank returns to the computed date. */
export function FirmDeadlineOverrideForm({ dates, minDate, onSave, onUnsavedChange }: OverrideProps): ReactElement {
  const savedFilesDue = dates.files_due_overridden ? (dates.files_due_saved_override ?? dates.files_due_on ?? '') : '';
  const savedApprovalDue = dates.approval_due_overridden ? (dates.approval_due_saved_override ?? dates.approval_due_on ?? '') : '';
  const [filesDue, setFilesDue] = useState(savedFilesDue);
  const [approvalDue, setApprovalDue] = useState(savedApprovalDue);
  // What this form last saved, so a saved change stops counting as unsaved even before the page reloads.
  const [lastSaved, setLastSaved] = useState<{ filesDue: string; approvalDue: string } | null>(null);
  const matches = (dates: { filesDue: string; approvalDue: string } | null) => !!dates && dates.filesDue === filesDue && dates.approvalDue === approvalDue;
  useReportUnsaved(!matches({ filesDue: savedFilesDue, approvalDue: savedApprovalDue }) && !matches(lastSaved), onUnsavedChange);
  const [saving, setSaving] = useState(false);
  const [message, setMessage] = useState<{ tone: 'error' | 'success'; text: string } | null>(null);
  const { notify } = useFeedback();
  const maxDate = dates.pay_date ?? undefined;

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (filesDue && approvalDue && filesDue > approvalDue) {
      setMessage({ tone: 'error', text: 'Approve by can’t be before files are due.' });
      return;
    }
    setSaving(true);
    setMessage(null);
    try {
      await onSave({ files_due_on: filesDue, approval_due_on: approvalDue });
      setLastSaved({ filesDue, approvalDue });
      notify({ tone: 'success', message: 'Firm dates saved for this period.' });
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Those dates did not save. Try again.' });
    } finally {
      setSaving(false);
    }
  };

  return <form className="space-y-3" aria-label="Change firm dates for this period" onSubmit={event => void submit(event)}>
    <fieldset disabled={saving} className="grid gap-3 sm:grid-cols-2">
      <Input type="date" label="Files due (this period)" min={minDate} max={maxDate} value={filesDue}
        onChange={event => { setFilesDue(event.target.value); setMessage(null); }} helperText="Leave blank to use the schedule." className="min-h-11" />
      <Input type="date" label="Approve by (this period)" min={minDate} max={maxDate} value={approvalDue}
        onChange={event => { setApprovalDue(event.target.value); setMessage(null); }} helperText="Leave blank to use the schedule." className="min-h-11" />
    </fieldset>
    <Button type="submit" variant="outline" disabled={saving} aria-busy={saving}>Save firm dates</Button>
    {/* Validation; reserved so it never moves the button above it. Save results are toasts. */}
    <p role={message?.tone === 'error' ? 'alert' : 'status'} className={`min-h-5 text-sm ${message?.tone === 'error' ? 'text-danger-700' : 'text-success-800'}`}>
      {message?.text}
    </p>
  </form>;
}
