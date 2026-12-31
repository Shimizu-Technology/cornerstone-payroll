import { useState, type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { useFeedback } from '@/components/ui/action-feedback';
import { changeSummary, formatGuam } from '@/lib/payrollSubmissionFormat';
import { currentAppPath, employeePayItemsPath, employeePaymentMethodPath } from '@/lib/routes';
import { adminPayrollSubmissionsApi, type HandChange, type PeriodDetail } from '@/services/payrollSubmissions';

/** Deductions and direct deposit the client asked for: where to set each one up, and a tick once it's done. */
export function HandChanges({ period, companyId, onChanged }: { period: PeriodDetail; companyId: number; onChanged: (detail: PeriodDetail) => void }): ReactElement | null {
  const { notify } = useFeedback();
  const location = useLocation();
  const [saving, setSaving] = useState<string | null>(null);
  const changes = period.hand_changes || [];
  if (!changes.length) return null;
  const returnTo = currentAppPath(location.pathname, location.search);
  const left = changes.filter(change => !change.done).length;
  const mark = async (change: HandChange): Promise<void> => {
    if (saving) return;
    setSaving(change.key);
    try { onChanged((await adminPayrollSubmissionsApi.markChange(period.id ? String(period.id) : period.ref, change.key, !change.done)).data); }
    catch (err) { notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' }); }
    finally { setSaving(null); }
  };
  return <section aria-labelledby="hand-changes" className="rounded-lg border border-neutral-200 p-3 sm:p-4">
    <div className="flex flex-wrap items-baseline justify-between gap-x-3">
      <h3 id="hand-changes" className="font-semibold text-neutral-950">Deductions and direct deposit to set up</h3>
      <p role="status" className="text-sm text-neutral-600">{left ? `${left} left` : 'All done'}</p>
    </div>
    <p className="mt-1 text-sm text-neutral-600">Importing doesn’t set these up. Make each change on the person’s page, then tick Done.</p>
    <ul className="mt-2 divide-y divide-neutral-200">
      {changes.map(change => {
        const deposit = change.kind === 'direct_deposit_addition';
        const name = change.employee_name || 'This person';
        const what = deposit ? 'Switch to direct deposit' : changeSummary({ ...change, employee_name: undefined });
        const to = change.employee_id ? (deposit ? employeePaymentMethodPath : employeePayItemsPath)(companyId, change.employee_id, { returnTo }) : null;
        return <li key={change.key} className="flex flex-col gap-1 py-3 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
          <div className="min-w-0">
            <p className="break-words text-sm font-medium text-neutral-950">{name}</p>
            <p className="break-words text-sm text-neutral-700 first-letter:uppercase">{what}{change.note ? ` — ${change.note}` : ''}</p>
            {/* One line kept for who ticked it, so the list never moves. */}
            <p className="min-h-5 text-sm text-neutral-600">{change.done ? `Done by ${change.done_by || 'staff'} · ${formatGuam(change.done_at)}` : ''}</p>
          </div>
          <div className="flex shrink-0 items-center gap-5">
            {to && <Link to={to} aria-label={`${deposit ? 'Open payment method' : 'Open deductions'} for ${name}`} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline">{deposit ? 'Open payment method' : 'Open deductions'}</Link>}
            <label className="flex min-h-11 items-center gap-2 text-sm font-medium"><input type="checkbox" className="h-5 w-5" checked={saving === change.key ? !change.done : change.done} aria-disabled={saving !== null} onChange={() => void mark(change)} aria-label={`Done: ${name}, ${what}`} />Done</label>
          </div>
        </li>;
      })}
    </ul>
  </section>;
}
