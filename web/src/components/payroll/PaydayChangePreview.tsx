import { useEffect, useState, type ReactElement } from 'react';
import { ArrowRight } from 'lucide-react';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { payScheduleSettingsApi, type PaydayPreviewParams, type PaydayPreviewResponse, type PaydayPreviewRow } from '@/services/api';

/** A box in the form whose value the server can't use. */
export interface PaydayFieldProblem {
  field: 'pay_date_offset_days' | 'time_tracking_cutoff_days' | 'payday_exception_ends_on';
  message: string;
}

const PROBLEM_FIELDS: readonly string[] = ['pay_date_offset_days', 'time_tracking_cutoff_days', 'payday_exception_ends_on'];

function fieldProblem(failure: unknown): PaydayFieldProblem | null {
  const data = failure instanceof Error && 'data' in failure ? failure.data : null;
  const field = typeof data === 'object' && data !== null && 'field' in data ? data.field : null;
  return typeof field === 'string' && PROBLEM_FIELDS.includes(field)
    ? { field: field as PaydayFieldProblem['field'], message: (failure as Error).message }
    : null;
}

const PREVIEW_DEBOUNCE_MS = 300;

const FIX_THE_BOX = 'Fix the box marked in red above to see the new paydays.';

/** The server lists this many coming paydays at most. */
const LIST_LENGTH = 6;

/**
 * Dates in one list that the other doesn't have. Past the last pay period of
 * a full list nothing is marked: the other list only stopped there.
 */
function onlyIn(rows: PaydayPreviewRow[], others: PaydayPreviewRow[]): Set<string> {
  const through = others.length < LIST_LENGTH ? null : others.map(row => row.end_date).sort().at(-1)!;
  const known = new Set(others.map(row => row.pay_date));
  return new Set(rows.filter(row => !known.has(row.pay_date) && (through === null || row.end_date <= through)).map(row => row.pay_date));
}

function PaydayList({ title, rows, marked, mark, empty }: {
  title: string;
  rows: PaydayPreviewRow[];
  marked: Set<string>;
  mark: 'new' | 'gone';
  empty: string;
}): ReactElement {
  return <section aria-label={title} className="min-w-0 space-y-2">
    <h4 className="text-sm font-semibold text-neutral-950">{title}</h4>
    {rows.length === 0 ? <p className="text-sm leading-6 text-neutral-600">{empty}</p> : (
      <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
        {rows.map(row => <li key={row.start_date} className={`px-3 py-2 text-sm ${marked.has(row.pay_date) && mark === 'new' ? 'bg-primary-50/60' : ''}`}>
          <p className="flex flex-wrap items-baseline justify-between gap-x-3">
            <span className={marked.has(row.pay_date) ? 'font-semibold text-neutral-950' : 'text-neutral-800'}>{formatDate(row.pay_date, { includeWeekday: true })}</span>
            {marked.has(row.pay_date) && <span className={`text-xs font-semibold ${mark === 'new' ? 'text-primary-800' : 'text-neutral-600'}`}>{mark === 'new' ? 'New date' : row.payroll_made ? 'Already made, stays' : 'Goes away'}</span>}
          </p>
          <p className="text-xs leading-5 text-neutral-600">For {formatDateRange(row.start_date, row.end_date)}</p>
          {row.needs_decision && <p className="text-xs leading-5 text-warning-900">This one falls on a closed day and the rule can’t move it. Someone picks the date when the payroll is made.</p>}
        </li>)}
      </ul>
    )}
  </section>;
}

/**
 * What the unsaved schedule does to the coming paydays, old and new side by
 * side. Nothing here saves. onFieldProblem (a stable function) gets what is
 * wrong with one box, to show beside it, and null once that may have changed.
 */
export function PaydayChangePreview({ params, onFieldProblem }: {
  params: PaydayPreviewParams;
  onFieldProblem?: (problem: PaydayFieldProblem | null) => void;
}): ReactElement {
  const [preview, setPreview] = useState<PaydayPreviewResponse | null>(null);
  const [error, setError] = useState<string | null>(null);
  const key = JSON.stringify(params);

  useEffect(() => {
    // Dates for the last choices never stand in for the new ones while these load.
    setPreview(null);
    setError(null);
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      payScheduleSettingsApi.paydayPreview(JSON.parse(key) as PaydayPreviewParams, { signal: controller.signal })
        .then(response => { if (!controller.signal.aborted) setPreview(response); })
        .catch((failure: unknown) => {
          if (controller.signal.aborted) return;
          const problem = fieldProblem(failure);
          onFieldProblem?.(problem);
          setError(problem ? FIX_THE_BOX : failure instanceof Error ? failure.message : 'The new paydays didn’t load.');
        });
    }, PREVIEW_DEBOUNCE_MS);
    return () => { window.clearTimeout(timer); controller.abort(); onFieldProblem?.(null); };
  }, [key, onFieldProblem]);

  const gone = preview ? onlyIn(preview.current_paydays, preview.proposed_paydays) : new Set<string>();
  const added = preview ? onlyIn(preview.proposed_paydays, preview.current_paydays) : new Set<string>();
  const same = preview !== null && preview.proposed_paydays.length > 0 && gone.size === 0 && added.size === 0;

  return <Card role="region" aria-label="Paydays before and after this change" className="min-w-0 border-primary-200">
    <CardHeader>
      <div className="flex items-center gap-3"><ArrowRight className="h-5 w-5 shrink-0 text-primary-700" aria-hidden="true" /><CardTitle>{same ? 'These paydays stay the same' : 'These paydays will change'}</CardTitle></div>
      <CardDescription>
        From {formatDate(params.effective_on)} on. Nothing changes until you save, and payrolls already made keep their dates. A payday on a weekend or bank holiday follows the rule above. Pay periods don’t move: one can still end on a weekend.
      </CardDescription>
    </CardHeader>
    <CardContent aria-live="polite">
      {preview ? <div className="grid min-w-0 gap-5 sm:grid-cols-2">
        <PaydayList title="Paydays now" rows={preview.current_paydays} marked={gone} mark="gone" empty="No paydays are set from this date." />
        <PaydayList title="Paydays if you save" rows={preview.proposed_paydays} marked={added} mark="new" empty={preview.reason ?? 'This schedule doesn’t make any paydays yet.'} />
      </div> : <p role={error && error !== FIX_THE_BOX ? 'alert' : undefined} className="text-sm leading-6 text-neutral-600">{error ?? 'Working out the new paydays…'}</p>}
    </CardContent>
  </Card>;
}
