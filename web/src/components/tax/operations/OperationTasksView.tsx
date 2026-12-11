import { useEffect, useState, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ChevronLeft, ChevronRight } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { featureUnavailable, OPERATION_TASK_STATUS_LABELS, taxClientPath } from '@/lib/tax-practice';
import {
  taxWorkApi, type OperationCycle, type OperationTask, type OperationTaskStatus, type OperationTaskFilters,
} from '@/services/tax-practice-work';
import type { Paged } from '@/services/tax-practice';
import { OperationTaskItem } from './OperationTaskItem';
import { operationsProblem } from './operationsCopy';

const PER_PAGE = 50;
type Who = 'me' | 'firm' | 'unassigned';
const WHO: Who[] = ['me', 'firm', 'unassigned'];
const WHO_CHOICES: { value: Who; label: string }[] = [
  { value: 'me', label: 'My tasks' }, { value: 'firm', label: 'Firm tasks' }, { value: 'unassigned', label: 'Unassigned' },
];
const STATUSES = ['open', 'not_started', 'in_progress', 'blocked', 'done', 'any'] as const;
type StatusFilter = typeof STATUSES[number];
const STATUS_FILTER_LABELS: Record<StatusFilter, string> = { open: 'Not done yet', any: 'Any status', ...OPERATION_TASK_STATUS_LABELS } as Record<StatusFilter, string>;

interface OperationTasksViewProps {
  onUnavailable: () => void;
  cyclePath: (cycleId: number) => string;
}

/**
 * Operations Board tasks across every checklist: the signed-in person's,
 * the whole firm's, or nobody's yet, soonest due first.
 */
export function OperationTasksView({ onUnavailable, cyclePath }: OperationTasksViewProps): ReactElement {
  const [params, setParams] = useSearchParams();
  const who = WHO.includes(params.get('who') as Who) ? params.get('who') as Who : 'me';
  const status = STATUSES.includes(params.get('status') as StatusFilter) ? params.get('status') as StatusFilter : 'open';
  const page = Math.max(1, Number(params.get('page')) || 1);
  const [result, setResult] = useState<Paged<OperationTask>>();
  const [cycles, setCycles] = useState<Map<number, OperationCycle>>(new Map());
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [loading, setLoading] = useState(true);

  const setParam = (updates: Record<string, string | null>) => setParams((current) => {
    const next = new URLSearchParams(current);
    Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
    return next;
  }, { replace: true });

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    const filters: OperationTaskFilters = {
      assignee: who === 'firm' ? undefined : who, status: status === 'any' ? undefined : status as OperationTaskStatus | 'open',
      page, per_page: PER_PAGE,
    };
    Promise.all([
      taxWorkApi.listOperationTasks(filters, controller.signal),
      taxWorkApi.listOperationCycles({ per_page: 200 }, controller.signal),
    ])
      .then(([tasks, cyclePage]) => {
        if (controller.signal.aborted) return;
        setResult(tasks);
        setCycles(new Map(cyclePage.items.map((cycle) => [cycle.id, cycle])));
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setResult(undefined);
        setLoadError(operationsProblem(error, 'Tasks couldn’t be loaded.'));
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [who, status, page, attempt, onUnavailable]);

  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;

  return (
    <section aria-labelledby="operation-tasks-title" className="space-y-4">
      <h2 id="operation-tasks-title" className="sr-only">Tasks</h2>
      <div className="rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4">
        <FilterChipRow
          ariaLabel="Whose tasks"
          activeMoreCount={status === 'open' ? 0 : 1}
          moreFilters={(
            <div className="sm:w-56">
              <Select label="Status" value={status} onChange={(event) => setParam({ status: event.target.value === 'open' ? null : event.target.value, page: null })}>
                {STATUSES.map((value) => <option key={value} value={value}>{STATUS_FILTER_LABELS[value]}</option>)}
              </Select>
            </div>
          )}
        >
          {WHO_CHOICES.map((choice) => (
            <FilterChip key={choice.value} label={choice.label} active={who === choice.value} onClick={() => setParam({ who: choice.value === 'me' ? null : choice.value, page: null })} />
          ))}
        </FilterChipRow>
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : loading && !result ? (
        <div className="space-y-2" role="status" aria-label="Loading tasks">
          {[0, 1, 2].map((row) => <Skeleton key={row} className="h-24 w-full rounded-2xl" />)}
        </div>
      ) : result && result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h3 className="text-base font-bold text-neutral-950">{who === 'me' ? 'Nothing on your list' : 'No tasks match'}</h3>
          <p className="mt-1 text-sm text-neutral-600">
            Tasks appear here once a client’s checklist is generated from an assigned template. Try another filter, or open Checklists.
          </p>
        </div>
      ) : result ? (
        <div aria-busy={loading || undefined} className={loading ? 'opacity-60' : undefined}>
          <ul aria-label="Operations tasks" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
            {result.items.map((task) => {
              const cycle = cycles.get(task.practice_operation_cycle_id);
              return (
                <li key={task.id} className="px-4 py-3">
                  <OperationTaskItem
                    task={task}
                    readOnly={cycle?.legacy_readonly || cycle?.status === 'cancelled'}
                    context={(
                      <p className="flex flex-wrap gap-x-2 text-xs font-semibold text-neutral-600">
                        {cycle ? (
                          <Link to={taxClientPath(cycle.tax_client_id)} className="inline-flex min-h-11 items-center text-primary-800 underline underline-offset-4 sm:min-h-0">{cycle.tax_client_name ?? 'Tax client'}</Link>
                        ) : null}
                        <Link to={cyclePath(task.practice_operation_cycle_id)} className="inline-flex min-h-11 items-center text-primary-800 underline underline-offset-4 sm:min-h-0">
                          {cycle?.cycle_label ?? 'Open checklist'}
                        </Link>
                      </p>
                    )}
                    onChanged={(saved) => setResult((current) => current && {
                      ...current, items: current.items.map((item) => (item.id === saved.id ? saved : item)),
                    })}
                  />
                </li>
              );
            })}
          </ul>
          {pageCount > 1 && (
            <nav aria-label="Task pages" className="mt-3 flex items-center justify-end gap-2">
              <Button type="button" variant="outline" aria-label="Previous page" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null })}>
                <ChevronLeft aria-hidden="true" className="h-4 w-4" />
              </Button>
              <Button type="button" variant="outline" aria-label="Next page" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) })}>
                <ChevronRight aria-hidden="true" className="h-4 w-4" />
              </Button>
            </nav>
          )}
        </div>
      ) : null}
    </section>
  );
}
