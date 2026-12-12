import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ChevronLeft, ChevronRight, Link2 } from 'lucide-react';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { IntakeStatusBadge } from '@/components/tax/intake/IntakeStatusBadge';
import { IntakeQueueOff } from '@/components/tax/intake/IntakeQueueOff';
import { INTAKE_SOURCE_LABELS, INTAKE_STATUSES, INTAKE_STATUS_LABELS, intakeName, intakeReviewProblem, taxIntakeSubmissionPath } from '@/components/tax/intake/intakeCopy';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { guamDateTime, taxClientPath } from '@/lib/tax-practice';
import { taxIntakeReviewApi, type IntakeSubmissionPage, type IntakeSubmissionStatus, type IntakeSubmissionSummary } from '@/services/tax-intake-review';

function positivePage(value: string | null): number {
  const page = Number(value);
  return Number.isSafeInteger(page) && page > 1 ? page : 1;
}

/**
 * Intake review (#991): Public Personal Tax Intake submissions waiting for a
 * decision, newest first. A submission whose email matches an existing
 * client is flagged here for staff only; the visitor never learns it. Dark
 * until org.tax_practice.public_intake is on.
 */
export function TaxIntakeReview(): ReactElement {
  const context = useTaxPractice();
  if (context.public_intake_active !== true) return <IntakeQueueOff />;
  return <IntakeQueue />;
}

function IntakeQueue(): ReactElement {
  const [params, setParams] = useSearchParams();
  const rawStatus = params.get('status');
  const status: IntakeSubmissionStatus = INTAKE_STATUSES.includes(rawStatus as IntakeSubmissionStatus) ? rawStatus as IntakeSubmissionStatus : 'pending_review';
  const page = positivePage(params.get('page'));
  const [result, setResult] = useState<IntakeSubmissionPage>();
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);

  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
      return next;
    }, { replace });
  }, [setParams]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    taxIntakeReviewApi.list(status, page, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setResult(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setResult(undefined);
        setLoadError(intakeReviewProblem(error, 'Intake submissions couldn’t be loaded.').replace(' Nothing was changed.', ''));
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [status, page, attempt]);

  const pending = status === 'pending_review';
  const returnTo = `?${params.toString()}`;

  return (
    <div className="mx-auto max-w-6xl space-y-5">
      <div>
        <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Intake review</h1>
        <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
          Tax intake forms sent from your website or front desk. Add each person as a new client, merge them into a client you already have, or reject the form. All times are Guam time.
        </p>
      </div>

      <div className="rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <FilterChipRow ariaLabel="Which submissions">
          {INTAKE_STATUSES.map((value) => (
            <FilterChip key={value} label={INTAKE_STATUS_LABELS[value]} active={status === value} onClick={() => setParam({ status: value === 'pending_review' ? null : value, page: null })} />
          ))}
        </FilterChipRow>
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading intake submissions">
          {[0, 1, 2].map((row) => <Skeleton key={row} className="h-14 w-full rounded-xl" />)}
        </div>
      ) : result && result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 className="text-base font-bold text-neutral-950">{pending ? 'Nothing waiting for review' : `Nothing ${INTAKE_STATUS_LABELS[status].toLowerCase()} yet`}</h2>
          <p className="mt-1 text-sm text-neutral-600">
            {pending ? 'New intake forms from your website or front desk show here.' : 'Reviewed forms show here once someone decides on them.'}
          </p>
        </div>
      ) : result ? (
        <div aria-busy={loading || undefined} className={loading ? 'opacity-60' : undefined}>
          <ul aria-label="Intake submissions" className="space-y-2 sm:hidden">
            {result.items.map((item) => (
              <li key={item.id}>
                <Link to={taxIntakeSubmissionPath(item.id)} state={{ returnTo }} className="block rounded-2xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="flex items-start justify-between gap-3">
                    <span className="min-w-0">
                      <span className="block truncate font-semibold text-neutral-950">{intakeName(item)}</span>
                      <span className="block truncate text-sm text-neutral-700">{item.email ?? 'No email'}</span>
                    </span>
                    <IntakeStatusBadge status={item.status} />
                  </span>
                  <span className="mt-2 block text-sm text-neutral-600">
                    {item.tax_year ?? '—'} · {INTAKE_SOURCE_LABELS[item.source]} · {guamDateTime(item.submitted_at)}
                  </span>
                  {item.matched_tax_client && <MatchBadge item={item} className="mt-2" />}
                </Link>
              </li>
            ))}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-20rem)] min-h-64" aria-label="Intake submissions">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-44 bg-neutral-50">Name</TableHead>
                  <TableHead className="bg-neutral-50">Email</TableHead>
                  <TableHead className="bg-neutral-50">Same email as</TableHead>
                  <TableHead className="bg-neutral-50">Tax year</TableHead>
                  <TableHead className="bg-neutral-50">From</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50">Received</TableHead>
                  <TableHead className="bg-neutral-50 text-right">Files</TableHead>
                  <TableHead className="bg-neutral-50">Status</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {result.items.map((item) => (
                  <TableRow key={item.id} className="bg-white">
                    <TableCell stickyLeft className="bg-white py-3">
                      <Link to={taxIntakeSubmissionPath(item.id)} state={{ returnTo }} className="inline-flex min-h-10 max-w-[14rem] items-center truncate font-semibold text-primary-800 underline-offset-4 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                        {intakeName(item)}
                      </Link>
                    </TableCell>
                    <TableCell className="max-w-[16rem] truncate py-3 text-neutral-700">{item.email ?? '—'}</TableCell>
                    <TableCell className="py-3">
                      {item.matched_tax_client
                        ? (
                          <Link to={taxClientPath(item.matched_tax_client.id)} className="inline-flex min-h-10 max-w-[14rem] items-center gap-1.5 rounded-full bg-warning-50 px-2.5 text-sm font-semibold text-warning-800 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                            <Link2 aria-hidden="true" className="h-4 w-4 shrink-0" /><span className="truncate">{item.matched_tax_client.display_name}</span>
                          </Link>
                        )
                        : <span className="text-neutral-500">—</span>}
                    </TableCell>
                    <TableCell className="py-3 tabular-nums text-neutral-700">{item.tax_year ?? '—'}</TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{INTAKE_SOURCE_LABELS[item.source]}</TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{guamDateTime(item.submitted_at)}</TableCell>
                    <TableCell className="py-3 text-right tabular-nums text-neutral-700">{item.upload_files_count}</TableCell>
                    <TableCell className="py-3"><IntakeStatusBadge status={item.status} /></TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
          {(page > 1 || result.hasMore) && (
            <nav aria-label="Intake pages" className="mt-3 flex items-center justify-end gap-2">
              <Button type="button" variant="outline" aria-label="Previous page" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)}><ChevronLeft aria-hidden="true" className="h-4 w-4" /></Button>
              <Button type="button" variant="outline" aria-label="Next page" disabled={!result.hasMore} onClick={() => setParam({ page: String(page + 1) }, false)}><ChevronRight aria-hidden="true" className="h-4 w-4" /></Button>
            </nav>
          )}
        </div>
      ) : null}
    </div>
  );
}

function MatchBadge({ item, className }: { item: IntakeSubmissionSummary; className?: string }): ReactElement {
  return (
    <span className={`flex min-w-0 items-center gap-1.5 text-sm ${className ?? ''}`}>
      <Link2 aria-hidden="true" className="h-4 w-4 shrink-0 text-warning-700" />
      <Badge variant="warning" className="min-w-0 truncate">Same email as {item.matched_tax_client?.display_name}</Badge>
    </span>
  );
}
