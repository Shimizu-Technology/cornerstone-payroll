import { useEffect, useMemo, useState, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { AlertTriangle, ArrowRight, CalendarClock, CheckCircle2, ClipboardCheck, FilePlus2, PackageCheck, UserPlus, Wallet } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Skeleton } from '@/components/ui/skeleton';
import { TaxClientFormDialog } from '@/components/tax/TaxClientFormDialog';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxReturnFormDialog } from '@/components/tax/TaxReturnFormDialog';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import {
  boardDateLabel, DAILY_PRIORITY_LABELS, DAILY_STATUS_LABELS, featureUnavailable, formatCents, guamDueLabel, guamToday,
  hasUnpaidBalance, isInReviewStage, isReadyForPickupStage, isReturnDueWithinDays, isReturnLate, isWaitingForReviewer,
  RETURN_TYPE_LABELS, TAX_CLIENTS_PATH, TAX_DAILY_TASKS_PATH, TAX_RETURNS_PATH, taxClientPath, taxReturnPath,
} from '@/lib/tax-practice';
import { fetchTaxReturnsUpToCap } from '@/lib/tax-returns-loader';
import { cn } from '@/lib/utils';
import { taxPracticeApi, type TaxReturnSummary, type TaxWorkflowStage } from '@/services/tax-practice';
import { taxWorkApi, type DailyTask } from '@/services/tax-practice-work';

function returnLabel(item: TaxReturnSummary): string {
  return `${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'Return'}${item.form_type && item.form_type !== 'general' ? ` · Form ${item.form_type}` : ''}`;
}

interface SummaryTileProps {
  label: string;
  count: number;
  hint: string;
  href: string;
  alert?: boolean;
  icon: ReactElement;
}

function SummaryTile({ label, count, hint, href, alert = false, icon }: SummaryTileProps): ReactElement {
  return (
    <Link
      to={href}
      className={cn(
        'group flex min-h-28 flex-col justify-between rounded-2xl border p-4 transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2',
        alert
          ? 'border-danger-300 bg-danger-50/70 hover:border-danger-400 hover:bg-danger-50'
          : 'border-neutral-200 bg-white hover:border-primary-300 hover:bg-primary-50/30',
      )}
    >
      <div className="flex items-start justify-between gap-2">
        <span className={cn('text-sm font-semibold', alert ? 'text-danger-900' : 'text-neutral-700')}>{label}</span>
        <span className={cn('flex h-8 w-8 shrink-0 items-center justify-center rounded-xl', alert ? 'bg-danger-100 text-danger-700' : 'bg-neutral-100 text-neutral-600 group-hover:bg-primary-100 group-hover:text-primary-700')}>
          {icon}
        </span>
      </div>
      <div className="mt-3">
        <p className={cn('text-3xl font-extrabold tabular-nums tracking-tight', alert ? 'text-danger-700' : 'text-neutral-950')}>{count}</p>
        <p className={cn('mt-0.5 text-xs', alert ? 'text-danger-800' : 'text-neutral-600')}>{hint}</p>
      </div>
    </Link>
  );
}

/**
 * Tax Practice Home: a calm at-a-glance view of what's late, what needs
 * review, what's due soon, and today's open tasks.
 */
export function TaxHome(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const today = guamToday();
  const [returns, setReturns] = useState<TaxReturnSummary[]>();
  const [totalReturns, setTotalReturns] = useState(0);
  const [returnsCapped, setReturnsCapped] = useState(false);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [activeClientsCount, setActiveClientsCount] = useState<number>();
  const [dailyTasks, setDailyTasks] = useState<DailyTask[]>();
  const [dailyUnavailable, setDailyUnavailable] = useState(false);
  const [dailyFailed, setDailyFailed] = useState(false);
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [creatingClient, setCreatingClient] = useState(false);
  const [creatingReturn, setCreatingReturn] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    setDailyUnavailable(false);
    setDailyFailed(false);

    const returnsReq = fetchTaxReturnsUpToCap({}, { signal: controller.signal });
    const stagesReq = taxPracticeApi.listWorkflowStages(controller.signal).catch(() => [] as TaxWorkflowStage[]);
    const clientsReq = taxPracticeApi.listClients({ archived: 'active', per_page: 1 }, controller.signal)
      .then((page) => page.total)
      .catch(() => undefined);
    const dailyReq = taxWorkApi.listDailyTasks({ date: today, scope: 'mine', status: 'open' }, controller.signal)
      .then((board) => ({ status: 'ok' as const, tasks: board.daily_tasks }))
      .catch((error: unknown) => {
        if (controller.signal.aborted) return { status: 'aborted' as const };
        if (featureUnavailable(error)) return { status: 'unavailable' as const };
        return { status: 'failed' as const };
      });

    Promise.all([returnsReq, stagesReq, clientsReq, dailyReq])
      .then(([returnBatch, stageList, clientsTotal, dailyResult]) => {
        if (controller.signal.aborted) return;
        setReturns(returnBatch.items);
        setTotalReturns(returnBatch.total);
        setReturnsCapped(returnBatch.capped);
        setStages(stageList);
        setActiveClientsCount(clientsTotal);
        if (dailyResult.status === 'ok') setDailyTasks(dailyResult.tasks);
        else if (dailyResult.status === 'unavailable') setDailyUnavailable(true);
        else if (dailyResult.status === 'failed') setDailyFailed(true);
      })
      .catch(() => {
        if (controller.signal.aborted) return;
        setReturns(undefined);
        setLoadError('Your Tax Practice overview couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => {
        if (!controller.signal.aborted) setLoading(false);
      });

    return () => controller.abort();
  }, [today, attempt]);

  const metrics = useMemo(() => {
    const list = returns ?? [];
    const late = list
      .filter((item) => isReturnLate(item, today))
      .sort((a, b) => (a.due_on ?? '').localeCompare(b.due_on ?? ''));
    const dueSoon = list.filter((item) => isReturnDueWithinDays(item, 7, today));
    const inReview = list.filter((item) => !item.stage?.is_terminal && isInReviewStage(item.stage));
    const readyForPickup = list.filter((item) => !item.stage?.is_terminal && isReadyForPickupStage(item.stage));
    const unpaid = list.filter((item) => hasUnpaidBalance(item));
    const waitingForMyReview = list
      .filter((item) => isWaitingForReviewer(item, context.user_id))
      .sort((a, b) => (a.due_on ?? '9999-12-31').localeCompare(b.due_on ?? '9999-12-31'));

    return { late, dueSoon, inReview, readyForPickup, unpaid, waitingForMyReview };
  }, [returns, today, context.user_id]);

  const staffPeople = useTaxStaffPeople(context, { seedReturns: returns, skipReturnsFetch: true });

  const inReviewStage = useMemo(() => stages.find((stage) => stage.is_active && isInReviewStage(stage)), [stages]);
  const readyPickupStage = useMemo(() => stages.find((stage) => stage.is_active && isReadyForPickupStage(stage)), [stages]);

  const inReviewHref = inReviewStage ? `${TAX_RETURNS_PATH}?stage=${inReviewStage.id}` : `${TAX_RETURNS_PATH}?quick=in_review`;
  const readyPickupHref = readyPickupStage ? `${TAX_RETURNS_PATH}?stage=${readyPickupStage.id}` : `${TAX_RETURNS_PATH}?quick=ready_for_pickup`;

  return (
    <div className="mx-auto max-w-7xl space-y-6">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Tax Home</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">
            {boardDateLabel(today)}
            {typeof activeClientsCount === 'number' ? ` · ${activeClientsCount} active ${activeClientsCount === 1 ? 'client' : 'clients'}` : ''}. All dates and times are Guam time.
          </p>
        </div>
        <div className="flex flex-col-reverse gap-2 sm:flex-row">
          <Button type="button" variant="outline" onClick={() => setCreatingClient(true)}>
            <UserPlus aria-hidden="true" className="mr-2 h-4 w-4" />New client
          </Button>
          <Button type="button" onClick={() => setCreatingReturn(true)}>
            <FilePlus2 aria-hidden="true" className="mr-2 h-4 w-4" />New return
          </Button>
        </div>
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : loading && !returns ? (
        <div className="space-y-4" role="status" aria-label="Loading Tax Home">
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5">
            {[0, 1, 2, 3, 4].map((index) => <Skeleton key={index} className="h-28 w-full rounded-2xl" />)}
          </div>
          <Skeleton className="h-44 w-full rounded-2xl" />
          <Skeleton className="h-44 w-full rounded-2xl" />
        </div>
      ) : (
        <>
          <section aria-label="Practice overview">
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-5">
              <SummaryTile
                label="Late"
                count={metrics.late.length}
                hint={metrics.late.length === 0 ? (returnsCapped ? 'None in the newest loaded returns' : 'All open returns on time') : 'Past due date'}
                href={`${TAX_RETURNS_PATH}?due=late`}
                alert={metrics.late.length > 0}
                icon={<AlertTriangle aria-hidden="true" className="h-4 w-4" />}
              />
              <SummaryTile
                label="Due in 7 days"
                count={metrics.dueSoon.length}
                hint="Open returns due soon"
                href={`${TAX_RETURNS_PATH}?due=week`}
                icon={<CalendarClock aria-hidden="true" className="h-4 w-4" />}
              />
              <SummaryTile
                label="In review"
                count={metrics.inReview.length}
                hint="Waiting for a check"
                href={inReviewHref}
                icon={<ClipboardCheck aria-hidden="true" className="h-4 w-4" />}
              />
              <SummaryTile
                label="Ready for pickup"
                count={metrics.readyForPickup.length}
                hint="Ready for the client"
                href={readyPickupHref}
                icon={<PackageCheck aria-hidden="true" className="h-4 w-4" />}
              />
              <SummaryTile
                label="Unpaid balance"
                count={metrics.unpaid.length}
                hint="Returns with balance due"
                href={`${TAX_RETURNS_PATH}?balance=unpaid`}
                icon={<Wallet aria-hidden="true" className="h-4 w-4" />}
              />
            </div>
            {returnsCapped && (
              <p className="mt-2 text-xs text-neutral-600">
                Counts and queues reflect the newest {returns?.length ?? 0} of {totalReturns} returns. Open <Link to={TAX_RETURNS_PATH} className="font-semibold text-primary-800 underline underline-offset-4">Returns</Link> and filter by tax year to check older returns.
              </p>
            )}
          </section>

          <div className="grid gap-6 lg:grid-cols-2">
            <section aria-labelledby="tax-home-review-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <h2 id="tax-home-review-title" className="text-base font-bold text-neutral-950">Waiting for my review</h2>
                  <Badge variant={metrics.waitingForMyReview.length > 0 ? 'info' : 'default'}>{metrics.waitingForMyReview.length}</Badge>
                </div>
                <Link to={`${TAX_RETURNS_PATH}?review=me`} className="inline-flex min-h-11 items-center gap-1 text-sm font-semibold text-primary-800 underline-offset-4 hover:underline sm:min-h-0">
                  See queue<ArrowRight aria-hidden="true" className="h-4 w-4" />
                </Link>
              </div>
              {metrics.waitingForMyReview.length === 0 ? (
                <p className="mt-3 rounded-xl border border-dashed border-neutral-200 px-4 py-5 text-sm text-neutral-600">
                  {returnsCapped
                    ? `No returns waiting for your review in the newest ${returns?.length ?? 0} of ${totalReturns} returns.`
                    : 'No returns are waiting for your review right now.'}
                </p>
              ) : (
                <ul aria-label="Returns waiting for my review" className="mt-3 divide-y divide-neutral-200">
                  {metrics.waitingForMyReview.slice(0, 6).map((item) => {
                    const late = isReturnLate(item, today);
                    return (
                      <li key={item.id} className="flex flex-col gap-2 py-3 first:pt-1 last:pb-0 sm:flex-row sm:items-center sm:justify-between">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <span className="truncate font-semibold text-neutral-950">{item.client_display_name ?? 'Tax client'}</span>
                            {late && <Badge variant="danger">Late</Badge>}
                          </div>
                          <p className="truncate text-sm text-neutral-700">{returnLabel(item)}</p>
                          <p className="text-xs text-neutral-600">
                            {item.due_on ? `Due ${guamDueLabel(item.due_on)}` : 'No due date'}
                            {item.assigned_to?.name ? ` · Preparer: ${item.assigned_to.name}` : ''}
                          </p>
                        </div>
                        <Link
                          to={taxReturnPath(item.id)}
                          className="inline-flex min-h-11 shrink-0 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10"
                        >
                          Open
                        </Link>
                      </li>
                    );
                  })}
                </ul>
              )}
            </section>

            <section aria-labelledby="tax-home-daily-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <h2 id="tax-home-daily-title" className="text-base font-bold text-neutral-950">My work today</h2>
                  {dailyTasks && <Badge variant={dailyTasks.length > 0 ? 'info' : 'default'}>{dailyTasks.length}</Badge>}
                </div>
                <Link to={TAX_DAILY_TASKS_PATH} className="inline-flex min-h-11 items-center gap-1 text-sm font-semibold text-primary-800 underline-offset-4 hover:underline sm:min-h-0">
                  Open daily tasks<ArrowRight aria-hidden="true" className="h-4 w-4" />
                </Link>
              </div>
              {dailyUnavailable ? (
                <p className="mt-3 rounded-xl border border-dashed border-neutral-200 px-4 py-5 text-sm text-neutral-600">
                  Daily tasks aren’t switched on for your organization yet.
                </p>
              ) : dailyFailed ? (
                <p className="mt-3 rounded-xl border border-dashed border-danger-200 bg-danger-50/40 px-4 py-5 text-sm text-danger-800">
                  Today’s daily tasks couldn’t be loaded. Open Daily tasks to try again.
                </p>
              ) : !dailyTasks || dailyTasks.length === 0 ? (
                <p className="mt-3 rounded-xl border border-dashed border-neutral-200 px-4 py-5 text-sm text-neutral-600">
                  No open daily tasks assigned to you for today.
                </p>
              ) : (
                <ul aria-label="My work today" className="mt-3 divide-y divide-neutral-200">
                  {dailyTasks.slice(0, 6).map((task) => {
                    const taskLate = Boolean(task.due_on && task.due_on < today);
                    return (
                      <li key={task.id} className="flex flex-col gap-2 py-3 first:pt-1 last:pb-0 sm:flex-row sm:items-center sm:justify-between">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <span className="break-words font-semibold text-neutral-950">{task.title}</span>
                            {taskLate && <Badge variant="danger">Late</Badge>}
                            {(task.priority === 'high' || task.priority === 'urgent') && (
                              <Badge variant="warning">{DAILY_PRIORITY_LABELS[task.priority]}</Badge>
                            )}
                          </div>
                          <p className="text-xs text-neutral-600">
                            {DAILY_STATUS_LABELS[task.status] ?? task.status}
                            {task.tax_client_name ? ` · ${task.tax_client_name}` : ''}
                            {task.due_on ? ` · Due ${guamDueLabel(task.due_on)}` : ''}
                          </p>
                        </div>
                        <Link
                          to={task.tax_return_id ? taxReturnPath(task.tax_return_id) : TAX_DAILY_TASKS_PATH}
                          className="inline-flex min-h-11 shrink-0 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10"
                        >
                          Open
                        </Link>
                      </li>
                    );
                  })}
                </ul>
              )}
            </section>
          </div>

          <section aria-labelledby="tax-home-late-title" className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2">
                <h2 id="tax-home-late-title" className="text-base font-bold text-neutral-950">Late returns</h2>
                <Badge variant={metrics.late.length > 0 ? 'danger' : 'success'}>{metrics.late.length}</Badge>
              </div>
              <div className="flex items-center gap-4">
                <Link to={TAX_CLIENTS_PATH} className="inline-flex min-h-11 items-center text-sm font-semibold text-neutral-700 underline-offset-4 hover:text-neutral-950 hover:underline sm:min-h-0">
                  All clients
                </Link>
                <Link to={`${TAX_RETURNS_PATH}?due=late`} className="inline-flex min-h-11 items-center gap-1 text-sm font-semibold text-primary-800 underline-offset-4 hover:underline sm:min-h-0">
                  View all late<ArrowRight aria-hidden="true" className="h-4 w-4" />
                </Link>
              </div>
            </div>
            {metrics.late.length === 0 ? (
              <div className="mt-3 flex items-center gap-2 rounded-xl border border-dashed border-neutral-200 px-4 py-5 text-sm text-neutral-700">
                <CheckCircle2 aria-hidden="true" className="h-4 w-4 shrink-0 text-success-700" />
                <span>
                  {returnsCapped
                    ? `No late returns in the newest ${returns?.length ?? 0} of ${totalReturns} returns. Open Returns to check older tax years.`
                    : 'No late returns right now. Every open return is on track.'}
                </span>
              </div>
            ) : (
              <ul aria-label="Late returns" className="mt-3 divide-y divide-neutral-200">
                {metrics.late.map((item) => (
                  <li key={item.id} className="flex flex-col gap-3 py-3 first:pt-1 last:pb-0 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0 space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <Badge variant="danger">Late</Badge>
                        <span className="truncate font-semibold text-neutral-950">{item.client_display_name ?? 'Tax client'}</span>
                        <Badge variant="info">{item.stage?.name ?? 'No stage yet'}</Badge>
                      </div>
                      <p className="truncate text-sm text-neutral-700">
                        {returnLabel(item)} · <span className="font-semibold text-danger-700">Due {guamDueLabel(item.due_on)}</span>
                        {(item.balance_due_cents ?? 0) > 0 ? ` · Balance ${formatCents(item.balance_due_cents)}` : ''}
                      </p>
                      <p className="text-xs text-neutral-600">
                        Preparer: {item.assigned_to?.name ?? 'Unassigned'} · Reviewer: {item.reviewed_by?.name ?? 'Unassigned'}
                      </p>
                    </div>
                    <Link
                      to={taxReturnPath(item.id)}
                      className="inline-flex min-h-11 shrink-0 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10"
                    >
                      Open
                    </Link>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </>
      )}

      <TaxClientFormDialog
        open={creatingClient}
        onClose={() => setCreatingClient(false)}
        onSaved={(client) => navigate(taxClientPath(client.id))}
      />
      <TaxReturnFormDialog
        open={creatingReturn}
        stages={stages}
        people={staffPeople}
        onClose={() => setCreatingReturn(false)}
        onSaved={(saved) => navigate(taxReturnPath(saved.id))}
      />
    </div>
  );
}
