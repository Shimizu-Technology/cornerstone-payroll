import { Button } from '@/components/ui/button';
import type { CheckIssueReviewRow } from '@/services/api';
import { formatCurrency, formatDate } from '@/lib/utils';
import type { ReviewChangedNotice } from './checkDelivery';

interface ReviewedChecksProps {
  rows: CheckIssueReviewRow[] | null;
  loading: boolean;
  error: string | null;
  onRetry: () => void;
  /** Why the list was loaded again (the server said a check changed) and what changed, shown above it. */
  changedNotice?: ReviewChangedNotice | null;
}

/**
 * The checks as they will be recorded: number, amount, the legal payee, the
 * mailing address and the date printed on the check. Recording is bound to
 * exactly this, so it is shown first.
 */
export function ReviewedChecks({ rows, loading, error, onRetry, changedNotice }: ReviewedChecksProps) {
  if (error) {
    return (
      <div role="alert" className="rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-950">
        <p className="font-semibold">Couldn&apos;t load the checks to review.</p>
        <p className="mt-1 text-xs leading-5">{error} Nothing can be recorded until they load.</p>
        <Button className="mt-3 max-sm:min-h-[44px]" size="sm" variant="outline" onClick={onRetry}>Try again</Button>
      </div>
    );
  }
  if (loading || !rows) {
    return <p role="status" className="rounded-xl border border-neutral-200 px-4 py-3 text-sm text-neutral-600">Loading the checks to review…</p>;
  }

  const total = rows.reduce((sum, row) => sum + Number(row.net_pay), 0);
  return (
    <>
    {changedNotice && (
      <div role="alert" className="rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 text-sm leading-5 text-amber-950">
        <p className="font-semibold">{changedNotice.title}</p>
        {changedNotice.changes.length > 0 && (
          <ul aria-label="What changed" className="mt-1 list-disc space-y-1 pl-5">
            {changedNotice.changes.map((change) => <li key={change} className="break-words">{change}</li>)}
          </ul>
        )}
        <p className="mt-1 text-xs">The list below is up to date now. Look it over, then confirm again.</p>
      </div>
    )}
    <div className="rounded-xl border border-neutral-200">
      <div className="flex items-center justify-between gap-3 border-b border-neutral-100 bg-neutral-50 px-4 py-2 text-sm">
        <span className="font-semibold text-neutral-900">{rows.length} check{rows.length === 1 ? '' : 's'}</span>
        <span className="font-mono font-semibold text-neutral-900">{formatCurrency(total)}</span>
      </div>
      <ul aria-label="Checks to record" className="max-h-56 divide-y divide-neutral-100 overflow-y-auto text-sm">
        {rows.map((row) => (
          <li key={row.payroll_item_id} className="flex items-start justify-between gap-3 px-4 py-2">
            <span className="min-w-0">
              <span className="font-mono font-semibold text-neutral-900">#{row.check_number || '—'}</span>{' '}
              <span className="break-words font-medium text-neutral-900">{row.payee || 'Payee missing'}</span>
              <span className="block break-words text-xs leading-5 text-neutral-600">{row.payee_address || 'No mailing address on file'}</span>
              {row.check_date && <span className="block text-xs leading-5 text-neutral-600">Check date: {formatDate(row.check_date)}</span>}
            </span>
            <span className="shrink-0 font-mono text-neutral-700">{formatCurrency(Number(row.net_pay))}</span>
          </li>
        ))}
      </ul>
    </div>
    </>
  );
}
