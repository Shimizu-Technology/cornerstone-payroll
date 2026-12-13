import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowLeft, ChevronLeft, ChevronRight, History, PlayCircle } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { CheckboxRow, TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { formatDateRange } from '@/lib/display-date';
import {
  CYCLE_STATUS_LABELS, featureUnavailable, guamDueLabel, guamToday, OPERATION_CATEGORY_LABELS, taxClientPath, validDay,
} from '@/lib/tax-practice';
import {
  taxWorkApi, type OperationAssignment, type OperationCycle, type OperationCycleStatus, type OperationTemplate,
} from '@/services/tax-practice-work';
import type { Paged } from '@/services/tax-practice';
import { ApiError } from '@/services/api';
import { OperationTaskItem } from './OperationTaskItem';
import { operationsProblem } from './operationsCopy';
import { ASSIGNMENTS_PER_PAGE, useAssignmentPages } from './useAssignmentPages';

const PER_PAGE = 50;

/** A record id from the URL: a positive whole number, or undefined. */
function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return value !== null && value !== '' && Number.isSafeInteger(id) && id > 0 ? id : undefined;
}
const CYCLE_STATUSES: OperationCycleStatus[] = ['active', 'completed', 'cancelled'];

function CycleBadges({ cycle }: { cycle: OperationCycle }): ReactElement {
  return (
    <span className="flex flex-wrap gap-1.5">
      <Badge variant={cycle.status === 'completed' ? 'success' : cycle.status === 'cancelled' ? 'default' : 'info'}>{CYCLE_STATUS_LABELS[cycle.status]}</Badge>
      <Badge variant="outline">{OPERATION_CATEGORY_LABELS[cycle.category] ?? 'Operations'}</Badge>
      {cycle.legacy_readonly && <Badge variant="warning">Migrated history · read-only</Badge>}
    </span>
  );
}

const cycleTitle = (cycle: OperationCycle) => cycle.cycle_label || formatDateRange(cycle.period_start, cycle.period_end);

interface GenerateDialogProps {
  open: boolean;
  onClose: () => void;
  onGenerated: (cycle: OperationCycle, created: boolean) => void;
}

/** Generates one client's checklist for the period containing a Guam date. */
function GenerateDialog({ open, onClose, onGenerated }: GenerateDialogProps): ReactElement {
  const pages = useAssignmentPages({ active: true });
  const { reset } = pages;
  const [templates, setTemplates] = useState<Map<number, OperationTemplate>>(new Map());
  const [assignmentId, setAssignmentId] = useState('');
  const [date, setDate] = useState(guamToday());
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    if (!open) return;
    const controller = new AbortController();
    setFailure(undefined);
    setDate(guamToday());
    reset();
    Promise.all([
      taxWorkApi.listOperationAssignments({ active: true, page: 1, per_page: ASSIGNMENTS_PER_PAGE }, controller.signal),
      taxWorkApi.listOperationTemplates({}, controller.signal),
    ])
      .then(([page, response]) => {
        if (controller.signal.aborted) return;
        setTemplates(new Map(response.operation_templates.map((template) => [template.id, template])));
        reset(page);
      })
      .catch((error: unknown) => { if (!controller.signal.aborted) setFailure(operationsProblem(error, 'Client assignments couldn’t be loaded.')); });
    return () => controller.abort();
  }, [open, reset]);

  const assignments: OperationAssignment[] | undefined = pages.assignments?.filter((item) =>
    !item.legacy_readonly && templates.get(item.practice_operation_template_id)?.category !== 'payroll');

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!assignmentId) {
      setFailure('Choose the client and template.');
      return;
    }
    if (!validDay(date)) {
      setFailure('Choose a valid date.');
      return;
    }
    void run(async () => {
      setFailure(undefined);
      try {
        const response = await taxWorkApi.generateOperationCycle(Number(assignmentId), date);
        onGenerated(response.operation_cycle, response.created);
        setAssignmentId('');
      } catch (error) {
        setFailure(operationsProblem(error, 'The checklist couldn’t be generated.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Generate a checklist"
      description="Makes the client’s checklist for the period that includes this date. If that period already has one, it opens instead of making a copy."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="operation-generate-form" loading={busy}>Generate checklist</Button>
      </>}
    >
      <form id="operation-generate-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        {!assignments ? (
          <WorkspaceLoader label="Loading client assignments" />
        ) : assignments.length === 0 && !pages.hasMore ? (
          <Alert tone="info">No client is assigned a template yet. A Tax admin assigns templates under Client assignments.</Alert>
        ) : (
          <>
          <Select label="Client and template" value={assignmentId} onChange={(event) => setAssignmentId(event.target.value)}>
            <option value="">Choose…</option>
            {assignments.map((item) => (
              <option key={item.id} value={item.id}>
                {item.tax_client_name ?? 'Tax client'} · {templates.get(item.practice_operation_template_id)?.name ?? 'Template'}
              </option>
            ))}
          </Select>
          {pages.hasMore && (
            <div className="flex flex-col gap-2 text-sm text-neutral-600 sm:flex-row sm:items-center sm:justify-between">
              <span>Not every client is listed yet.</span>
              <Button type="button" variant="outline" loading={pages.loadingMore} onClick={() => pages.loadMore((error) => setFailure(operationsProblem(error, 'More client assignments couldn’t be loaded.')))}>Load more clients</Button>
            </div>
          )}
          </>
        )}
        <Input label="A date in the period" type="date" value={date} onChange={(event) => setDate(event.target.value)} />
      </form>
    </TaxDialog>
  );
}

/**
 * One checklist. A missing, deleted or other-organization checklist (404) is
 * "not found" here, with the way back to the list; the rest of Operations
 * stays usable.
 */
function CycleDetail({ cycleId, notice, onBack }: { cycleId: number | undefined; notice?: string; onBack: () => void }): ReactElement {
  const [cycle, setCycle] = useState<OperationCycle>();
  const [failure, setFailure] = useState<string>();
  const [notFound, setNotFound] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    setCycle(undefined);
    setFailure(undefined);
    setNotFound(false);
    if (cycleId === undefined) {
      setNotFound(true);
      return;
    }
    const controller = new AbortController();
    taxWorkApi.getOperationCycle(cycleId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setCycle(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (error instanceof ApiError && error.status === 404) return setNotFound(true);
        setFailure(operationsProblem(error, 'The checklist couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [cycleId, attempt]);

  const tasks = cycle?.tasks ?? [];
  const done = tasks.filter((task) => task.status === 'done').length;

  return (
    <section aria-labelledby="operation-cycle-title" className="space-y-4">
      <button type="button" onClick={onBack} className="inline-flex min-h-11 items-center gap-1.5 rounded-full pr-3 text-sm font-semibold text-neutral-700 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <ArrowLeft aria-hidden="true" className="h-4 w-4" />All checklists
      </button>
      <div aria-live="polite">{notice && <Alert tone="success">{notice}</Alert>}</div>
      {notFound ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h2 id="operation-cycle-title" className="text-base font-bold text-neutral-950">Checklist not found</h2>
          <p className="mt-1 text-sm text-neutral-600">It may have been deleted, or the link is wrong. Use All checklists above to find the one you need.</p>
        </div>
      ) : failure ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{failure}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !cycle ? (
        <WorkspaceLoader label="Loading checklist" />
      ) : (
        <>
          <div className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <p className="text-sm font-semibold">
              <Link to={taxClientPath(cycle.tax_client_id)} className="inline-flex min-h-11 items-center text-primary-800 underline underline-offset-4 sm:min-h-0">{cycle.tax_client_name ?? 'Tax client'}</Link>
            </p>
            <h2 id="operation-cycle-title" className="mt-1 text-xl font-extrabold tracking-tight text-neutral-950">{cycleTitle(cycle)}</h2>
            <p className="mt-1 text-sm text-neutral-600">
              {formatDateRange(cycle.period_start, cycle.period_end)} · Due {guamDueLabel(cycle.due_on)} · {done} of {tasks.length} done
            </p>
            <div className="mt-3"><CycleBadges cycle={cycle} /></div>
          </div>
          {cycle.legacy_readonly && (
            <Alert tone="info" className="flex gap-2">
              <History aria-hidden="true" className="mt-1 h-4 w-4 shrink-0" />
              <span>
                This checklist was moved from the old system and stays read-only.
                {cycle.category === 'payroll' ? ' Payroll runs now live on the Payroll Run Board; this record is kept for history.' : ''}
                {' '}Time-entry links are shown on each task so the history stays traceable.
              </span>
            </Alert>
          )}
          {tasks.length === 0 ? (
            <p className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-8 text-center text-sm text-neutral-600">This checklist has no tasks.</p>
          ) : (
            <ol aria-label="Checklist tasks" className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
              {tasks.map((task) => (
                <li key={task.id} className="px-4 py-3">
                  <OperationTaskItem
                    task={task}
                    siblings={tasks}
                    readOnly={cycle.legacy_readonly || cycle.status === 'cancelled'}
                    onChanged={(saved, status) => setCycle((current) => current && {
                      ...current, status: status ?? current.status,
                      tasks: current.tasks?.map((item) => (item.id === saved.id ? saved : item)),
                    })}
                  />
                </li>
              ))}
            </ol>
          )}
        </>
      )}
    </section>
  );
}

/** Generated checklists (cycles), newest period first, migrated history included and marked read-only. */
export function OperationCyclesView({ onUnavailable }: { onUnavailable: () => void }): ReactElement {
  const [params, setParams] = useSearchParams();
  const cycleParam = params.get('cycle') || null;
  const cycleId = positiveId(cycleParam);
  const status = CYCLE_STATUSES.includes(params.get('cstatus') as OperationCycleStatus) ? params.get('cstatus') as OperationCycleStatus : undefined;
  const hideHistory = params.get('history') === 'hide';
  const page = Math.max(1, Number(params.get('page')) || 1);
  const [result, setResult] = useState<Paged<OperationCycle>>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [generating, setGenerating] = useState(false);
  const [notice, setNotice] = useState<string>();

  const setParam = (updates: Record<string, string | null>, replace = true) => setParams((current) => {
    const next = new URLSearchParams(current);
    Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
    return next;
  }, { replace });

  useEffect(() => {
    if (cycleParam) return;
    const controller = new AbortController();
    setLoadError(undefined);
    taxWorkApi.listOperationCycles({ status, include_legacy: hideHistory ? false : undefined, page, per_page: PER_PAGE }, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setResult(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setLoadError(operationsProblem(error, 'Checklists couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [cycleParam, status, hideHistory, page, attempt, onUnavailable]);

  if (cycleParam) return <CycleDetail cycleId={cycleId} notice={notice} onBack={() => { setNotice(undefined); setParam({ cycle: null }, false); }} />;

  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;

  return (
    <section aria-labelledby="operation-cycles-title" className="space-y-4">
      <h2 id="operation-cycles-title" className="sr-only">Checklists</h2>
      <div className="flex flex-col gap-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:flex-row sm:items-start sm:justify-between sm:p-4">
        <FilterChipRow
          ariaLabel="Checklist status"
          className="flex-1"
          activeMoreCount={hideHistory ? 1 : 0}
          moreFilters={<CheckboxRow label="Hide migrated history" checked={hideHistory} onChange={(value) => setParam({ history: value ? 'hide' : null, page: null })} />}
        >
          <FilterChip label="Any status" active={!status} onClick={() => setParam({ cstatus: null, page: null })} />
          {CYCLE_STATUSES.map((value) => (
            <FilterChip key={value} label={CYCLE_STATUS_LABELS[value]} active={status === value} onClick={() => setParam({ cstatus: value, page: null })} />
          ))}
        </FilterChipRow>
        <Button type="button" onClick={() => setGenerating(true)}><PlayCircle aria-hidden="true" className="mr-2 h-4 w-4" />Generate a checklist</Button>
      </div>
      <div aria-live="polite">{notice && <Alert tone="success">{notice}</Alert>}</div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !result ? (
        <div className="space-y-2" role="status" aria-label="Loading checklists">
          {[0, 1, 2].map((row) => <Skeleton key={row} className="h-16 w-full rounded-xl" />)}
        </div>
      ) : result.items.length === 0 ? (
        <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
          <h3 className="text-base font-bold text-neutral-950">No checklists yet</h3>
          <p className="mt-1 text-sm text-neutral-600">Generate one for a client with an assigned template, or wait for the next automatic one.</p>
        </div>
      ) : (
        <>
          <ul aria-label="Checklists" className="space-y-2 sm:hidden">
            {result.items.map((cycle) => (
              <li key={cycle.id}>
                <button type="button" onClick={() => setParam({ cycle: String(cycle.id) }, false)} className="block w-full rounded-2xl border border-neutral-200 bg-white p-4 text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="block truncate font-semibold text-neutral-950">{cycle.tax_client_name ?? 'Tax client'}</span>
                  <span className="block truncate text-sm text-neutral-700">{cycleTitle(cycle)}</span>
                  <span className="mt-1 block text-sm text-neutral-600">Due {guamDueLabel(cycle.due_on)}</span>
                  <span className="mt-2 block"><CycleBadges cycle={cycle} /></span>
                </button>
              </li>
            ))}
          </ul>
          <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block">
            <Table stickyHeader containerClassName="max-h-[calc(100dvh-22rem)] min-h-64" aria-label="Checklists">
              <TableHeader>
                <TableRow>
                  <TableHead stickyLeft className="z-30 min-w-60 bg-neutral-50">Client and checklist</TableHead>
                  <TableHead className="bg-neutral-50">Period</TableHead>
                  <TableHead className="whitespace-nowrap bg-neutral-50">Due</TableHead>
                  <TableHead className="bg-neutral-50">Status</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody className="bg-white">
                {result.items.map((cycle) => (
                  <TableRow key={cycle.id} className="bg-white">
                    <TableCell stickyLeft className="bg-white py-3">
                      <button type="button" onClick={() => setParam({ cycle: String(cycle.id) }, false)} className="block min-h-10 text-left focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                        <span className="block max-w-[18rem] truncate font-semibold text-primary-800 hover:underline">{cycle.tax_client_name ?? 'Tax client'}</span>
                        <span className="block max-w-[18rem] truncate text-xs text-neutral-600">{cycleTitle(cycle)}</span>
                      </button>
                    </TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{formatDateRange(cycle.period_start, cycle.period_end)}</TableCell>
                    <TableCell className="whitespace-nowrap py-3 text-neutral-700">{guamDueLabel(cycle.due_on)}</TableCell>
                    <TableCell className="py-3"><CycleBadges cycle={cycle} /></TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </div>
          {pageCount > 1 && (
            <nav aria-label="Checklist pages" className="flex items-center justify-end gap-2">
              <Button type="button" variant="outline" aria-label="Previous page" disabled={page <= 1} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null })}><ChevronLeft aria-hidden="true" className="h-4 w-4" /></Button>
              <Button type="button" variant="outline" aria-label="Next page" disabled={page >= pageCount} onClick={() => setParam({ page: String(page + 1) })}><ChevronRight aria-hidden="true" className="h-4 w-4" /></Button>
            </nav>
          )}
        </>
      )}

      <GenerateDialog
        open={generating}
        onClose={() => setGenerating(false)}
        onGenerated={(cycle, created) => {
          setGenerating(false);
          setNotice(created ? `Checklist generated for ${cycle.tax_client_name ?? 'the client'}.` : 'That period already had its checklist, so it opened instead.');
          setParam({ cycle: String(cycle.id) }, false);
        }}
      />
    </section>
  );
}
