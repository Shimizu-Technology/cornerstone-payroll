import { useCallback, useEffect, useId, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useLocation, useNavigate, useSearchParams } from 'react-router';
import {
  ArrowDown, ArrowUp, CalendarDays, ChevronLeft, ChevronRight, Copy, FileSpreadsheet, ListPlus, MoreHorizontal, Pencil,
  Plus, Printer, Trash2, X,
} from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { ICON_CONTROL_SIZE } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { FilterChip, FilterChipDivider, FilterChipRow } from '@/components/tax/FilterChipRow';
import { ConfirmDialog } from '@/components/tax/TaxFormParts';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { ClientPicker } from '@/components/tax/TaxPickers';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { DailyBulkDialog, DailyCopyDialog, DailyImportDialog } from '@/components/tax/daily/DailyBoardDialogs';
import { DailyTaskDialog } from '@/components/tax/daily/DailyTaskDialog';
import { dailyProblem } from '@/components/tax/daily/dailyCopy';
import { formatDate } from '@/lib/display-date';
import { cn } from '@/lib/utils';
import {
  addDays, boardDateLabel, DAILY_PRIORITY_LABELS, DAILY_STATUS_LABELS, dailyBoardReturnKey, featureUnavailable, guamToday,
  readTaxSession, TAX_DAILY_TASKS_PATH, taxClientPath, taxReturnPath, validDay, writeTaxSession,
} from '@/lib/tax-practice';
import { taxWorkApi, type DailyTask, type DailyTaskBoard, type DailyTaskPriority, type DailyTaskStatus } from '@/services/tax-practice-work';

const PRIORITIES: DailyTaskPriority[] = ['low', 'normal', 'high', 'urgent'];
const STATUSES = Object.keys(DAILY_STATUS_LABELS) as DailyTaskStatus[];
const PRIORITY_VARIANT: Record<DailyTaskPriority, 'default' | 'info' | 'warning' | 'danger'> = { low: 'default', normal: 'info', high: 'warning', urgent: 'danger' };
const FILTER_KEYS = ['scope', 'status', 'priority', 'client', 'return'];
const iconButton = 'inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:pointer-events-none disabled:opacity-40 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';
// The day arrows share the date field's height, corners and border, so the three read as one control.
const stepButton = cn(ICON_CONTROL_SIZE, 'inline-flex shrink-0 items-center justify-center rounded-xl border border-neutral-300 bg-white text-neutral-700 shadow-sm transition-[background-color,border-color,color,transform] duration-150 ease-out hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 active:scale-[0.97] motion-reduce:active:scale-100');
const linkClass = 'inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0';
const menuItemClass = 'flex min-h-11 w-full items-center gap-2.5 rounded-lg px-3 py-2 text-left text-sm font-medium text-neutral-800 hover:bg-neutral-100 focus-visible:bg-neutral-100 focus-visible:outline-none disabled:pointer-events-none disabled:opacity-40 sm:min-h-10';

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

function TaskLinks({ task }: { task: DailyTask }): ReactElement | null {
  if (!task.tax_client_id && !task.tax_return_id) return null;
  return (
    <span className="flex flex-wrap gap-x-3 text-sm">
      {task.tax_client_id && <Link to={taxClientPath(task.tax_client_id)} className={linkClass}>{task.tax_client_name ?? 'Tax client'}</Link>}
      {task.tax_return_id && <Link to={taxReturnPath(task.tax_return_id)} className={linkClass}>Open return</Link>}
    </span>
  );
}

/**
 * The Daily Task Board: one Guam date at a time, defaulting to the whole firm's
 * tasks with a one-tap switch to My tasks, quick status changes, reordering,
 * bulk adding, copy/carry-over, spreadsheet import, and print support. The date
 * and filters live in the URL, so back and reload keep them (UX-05).
 */
export function TaxDailyTasks(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const location = useLocation();
  const [params, setParams] = useSearchParams();
  const today = guamToday();
  const day = validDay(params.get('date')) ? params.get('date') as string : today;
  const scope: 'firm' | 'mine' = params.get('scope') === 'mine' ? 'mine' : 'firm';
  const status = ['done', 'all', ...STATUSES].includes(params.get('status') ?? '') ? params.get('status') as string : 'open';
  const priority = PRIORITIES.includes(params.get('priority') as DailyTaskPriority) ? params.get('priority') as DailyTaskPriority : undefined;
  const clientId = positiveId(params.get('client'));
  const returnId = positiveId(params.get('return'));
  const [board, setBoard] = useState<DailyTaskBoard>();
  const [loadError, setLoadError] = useState<string>();
  const [unavailable, setUnavailable] = useState(false);
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<DailyTask | 'new' | null>(null);
  const [dialog, setDialog] = useState<'bulk' | 'import' | 'copy' | null>(null);
  const [copyIds, setCopyIds] = useState<number[]>([]);
  const [deleting, setDeleting] = useState<DailyTask | null>(null);
  const [deleteError, setDeleteError] = useState<string>();
  const [selected, setSelected] = useState<Set<number>>(new Set());
  const [problem, setProblem] = useState<string>();
  const [notice, setNotice] = useState<{ text: string; date?: string }>();
  const [pickedClientName, setPickedClientName] = useState('');
  const [moreMenuOpen, setMoreMenuOpen] = useState(false);
  const moreMenuRef = useRef<HTMLDivElement>(null);
  const moreTriggerRef = useRef<HTMLButtonElement>(null);
  const moreMenuId = useId();
  const [busy, run] = useSingleFlight();
  // Bumped on every board load, so a reorder answered after the date or
  // filters changed never replaces the board now on screen.
  const boardGeneration = useRef(0);
  // Coming back from a client or return: the saved filters to restore before
  // the first load, so the default board is never fetched or saved over them.
  const [restoreTo, setRestoreTo] = useState<string | null>(() => (location.search ? null : readTaxSession(dailyBoardReturnKey(context))));

  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      Object.entries(updates).forEach(([key, value]) => (value ? next.set(key, value) : next.delete(key)));
      return next;
    }, { replace });
  }, [setParams]);

  // The More menu: focus moves into it on open, arrows move between items,
  // Escape (or Tab) closes it and a tap or click outside does too.
  useEffect(() => {
    if (!moreMenuOpen) return;
    const menuItems = (): HTMLButtonElement[] => Array.from(
      moreMenuRef.current?.querySelectorAll<HTMLButtonElement>('[role="menuitem"]:not(:disabled)') ?? [],
    );
    menuItems()[0]?.focus();
    function onPointerDown(event: PointerEvent): void {
      if (moreMenuRef.current && !moreMenuRef.current.contains(event.target as Node)) {
        setMoreMenuOpen(false);
      }
    }
    function onKeyDown(event: KeyboardEvent): void {
      if (event.key === 'Escape') {
        event.preventDefault();
        setMoreMenuOpen(false);
        moreTriggerRef.current?.focus();
        return;
      }
      if (event.key === 'Tab') {
        setMoreMenuOpen(false);
        return;
      }
      if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp' && event.key !== 'Home' && event.key !== 'End') return;
      const items = menuItems();
      if (items.length === 0) return;
      event.preventDefault();
      const index = items.indexOf(document.activeElement as HTMLButtonElement);
      const next = event.key === 'Home' ? 0
        : event.key === 'End' ? items.length - 1
          : event.key === 'ArrowDown' ? (index + 1) % items.length
            : (index <= 0 ? items.length - 1 : index - 1);
      items[next]?.focus();
    }
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [moreMenuOpen]);

  // Coming back from a client or return: the same filters, on today's date unless one was chosen.
  useEffect(() => {
    if (!restoreTo) return;
    if (location.search) setRestoreTo(null);
    else navigate(`${TAX_DAILY_TASKS_PATH}${restoreTo}`, { replace: true });
  }, [restoreTo, location.search, navigate]);

  useEffect(() => {
    if (restoreTo) return;
    const search = new URLSearchParams(location.search);
    const kept = new URLSearchParams();
    FILTER_KEYS.forEach((key) => { const value = search.get(key); if (value) kept.set(key, value); });
    writeTaxSession(dailyBoardReturnKey(context), kept.toString() ? `?${kept.toString()}` : null);
  }, [location.search, context, restoreTo]);

  useEffect(() => {
    if (restoreTo) return;
    boardGeneration.current += 1;
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    setSelected(new Set());
    taxWorkApi.listDailyTasks({
      date: day, scope, status: status === 'all' ? undefined : status as DailyTaskStatus | 'open' | 'done', priority,
      tax_client_id: clientId, tax_return_id: returnId,
    }, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setBoard(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) {
          setUnavailable(true);
          return;
        }
        setBoard(undefined);
        setLoadError(dailyProblem(error, 'The board couldn’t be loaded.'));
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [day, scope, status, priority, clientId, returnId, attempt, restoreTo]);

  const tasks = useMemo(() => board?.daily_tasks ?? [], [board]);
  const staffMembers = useMemo(() => board?.staff_members ?? [], [board]);
  const boardToday = board?.meta.today ?? today;
  const openTaskIds = useMemo(() => tasks.filter((item) => !item.done).map((item) => item.id), [tasks]);
  const isSpecificStatus = !['open', 'done', 'all'].includes(status);
  const activeMoreCount = (isSpecificStatus ? 1 : 0) + (priority ? 1 : 0) + (clientId ? 1 : 0) + (returnId ? 1 : 0);
  const filtered = status !== 'open' || Boolean(priority || clientId || returnId);
  // The server reorders a whole date at once, so every task of the date must be on screen.
  const canReorder = scope === 'firm' && status === 'all' && !priority && !clientId && !returnId;
  const activeClientName = clientId
    ? (pickedClientName || tasks.find((item) => item.tax_client_id === clientId)?.tax_client_name || 'Selected client')
    : '';

  const isLate = (task: DailyTask): boolean => Boolean(!task.done && task.due_on && task.due_on < boardToday);

  function act(task: () => Promise<string>): void {
    void run(async () => {
      setProblem(undefined);
      setNotice(undefined);
      try {
        setNotice({ text: await task() });
      } catch (error) {
        setProblem(dailyProblem(error));
        setAttempt((value) => value + 1);
      }
    });
  }

  function changeStatus(task: DailyTask, next: DailyTaskStatus): void {
    act(async () => {
      const saved = await taxWorkApi.updateDailyTask(task.id, { status: next });
      setBoard((current) => current && { ...current, daily_tasks: current.daily_tasks.map((item) => (item.id === saved.id ? saved : item)) });
      return `${saved.title}: ${DAILY_STATUS_LABELS[saved.status]}.`;
    });
  }

  function move(index: number, offset: -1 | 1): void {
    const next = [...tasks];
    const [item] = next.splice(index, 1);
    next.splice(index + offset, 0, item);
    const generation = boardGeneration.current;
    act(async () => {
      const saved = await taxWorkApi.reorderDailyTasks(day, next.map((task) => task.id));
      if (generation === boardGeneration.current) setBoard((current) => current && { ...current, daily_tasks: saved });
      return `${item.title} moved ${offset < 0 ? 'up' : 'down'}.`;
    });
  }

  const toggle = (id: number) => setSelected((current) => {
    const next = new Set(current);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    return next;
  });

  const clearFilters = () => {
    setPickedClientName('');
    setParams(new URLSearchParams(day === today ? {} : { date: day }), { replace: true });
  };
  const goTo = (next: string) => setParam({ date: next === today ? null : next }, false);

  function openCopyDialog(ids: number[]): void {
    setCopyIds(ids);
    setDialog('copy');
  }

  const rowActions = (task: DailyTask, index: number) => (
    <span className="flex items-center gap-1">
      {canReorder && (
        <>
          <button type="button" className={iconButton} disabled={busy || loading || index === 0} aria-label={`Move ${task.title} up`} onClick={() => move(index, -1)}><ArrowUp aria-hidden="true" className="h-4 w-4" /></button>
          <button type="button" className={iconButton} disabled={busy || loading || index === tasks.length - 1} aria-label={`Move ${task.title} down`} onClick={() => move(index, 1)}><ArrowDown aria-hidden="true" className="h-4 w-4" /></button>
        </>
      )}
      <button type="button" className={iconButton} disabled={busy || loading} aria-label={`Edit ${task.title}`} onClick={() => setEditing(task)}><Pencil aria-hidden="true" className="h-4 w-4" /></button>
      <button type="button" className={iconButton} disabled={busy || loading} aria-label={`Delete ${task.title}`} onClick={() => { setDeleteError(undefined); setDeleting(task); }}><Trash2 aria-hidden="true" className="h-4 w-4" /></button>
    </span>
  );

  const statusSelect = (task: DailyTask) => (
    <Select aria-label={`Status of ${task.title}`} value={task.status} disabled={busy || loading} onChange={(event) => changeStatus(task, event.target.value as DailyTaskStatus)}>
      {STATUSES.map((value) => <option key={value} value={value}>{DAILY_STATUS_LABELS[value]}</option>)}
    </Select>
  );

  const selectBox = (task: DailyTask) => (
    <label className="inline-flex h-11 w-11 shrink-0 cursor-pointer items-center justify-center rounded-full hover:bg-neutral-100 sm:h-10 sm:w-10 print:hidden">
      <span className="sr-only">Select {task.title}</span>
      <input type="checkbox" className="h-5 w-5 rounded border-neutral-300 text-primary-700 focus:ring-primary-500" checked={selected.has(task.id)} onChange={() => toggle(task.id)} />
    </label>
  );

  if (unavailable) {
    return (
      <div className="mx-auto max-w-6xl">
        <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
          <h1 className="text-lg font-bold text-neutral-950">The Daily Task Board isn’t available yet</h1>
          <p className="mt-2 text-sm leading-6 text-neutral-700">This part of Tax Practice is still being switched on for your organization. Nothing is lost; check back after the next update.</p>
        </section>
      </div>
    );
  }

  return (
    <div className="mx-auto max-w-6xl space-y-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Daily tasks</h1>
          <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">Today’s practice work in one place, for you or the whole firm. All dates and times are Guam time.</p>
        </div>
        <div className="flex flex-wrap items-center gap-2 print:hidden">
          <Button type="button" onClick={() => setEditing('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a task</Button>
          <span className="hidden sm:inline-flex">
            <Button type="button" variant="outline" onClick={() => window.print()}><Printer aria-hidden="true" className="mr-2 h-4 w-4" />Print</Button>
          </span>
          <div ref={moreMenuRef} className="relative">
            <Button
              ref={moreTriggerRef}
              type="button"
              variant="outline"
              aria-haspopup="menu"
              aria-expanded={moreMenuOpen}
              aria-controls={moreMenuId}
              onClick={() => setMoreMenuOpen((open) => !open)}
            >
              <MoreHorizontal aria-hidden="true" className="mr-1.5 h-4 w-4" />
              More
            </Button>
            {moreMenuOpen && (
              <div
                id={moreMenuId}
                role="menu"
                aria-label="More actions"
                className="absolute right-0 top-full z-30 mt-2 w-56 rounded-xl border border-neutral-200 bg-white p-1.5 shadow-lg"
              >
                <button
                  type="button"
                  role="menuitem"
                  className={menuItemClass}
                  onClick={() => { setMoreMenuOpen(false); setDialog('bulk'); }}
                >
                  <ListPlus aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-600" />
                  <span>Add several</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  className={menuItemClass}
                  onClick={() => { setMoreMenuOpen(false); setDialog('import'); }}
                >
                  <FileSpreadsheet aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-600" />
                  <span>Import spreadsheet</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  disabled={openTaskIds.length === 0}
                  className={menuItemClass}
                  onClick={() => { setMoreMenuOpen(false); openCopyDialog(openTaskIds); }}
                >
                  <Copy aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-600" />
                  <span>Carry over unfinished</span>
                </button>
                <button
                  type="button"
                  role="menuitem"
                  className={cn(menuItemClass, 'sm:hidden')}
                  onClick={() => { setMoreMenuOpen(false); window.print(); }}
                >
                  <Printer aria-hidden="true" className="h-4 w-4 shrink-0 text-neutral-600" />
                  <span>Print board</span>
                </button>
              </div>
            )}
          </div>
        </div>
      </div>

      <TaxPanelErrorBoundary resetKey={day} onRetry={() => setAttempt((value) => value + 1)}>
        <div className="space-y-5">
          <div className="space-y-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:p-4 print:rounded-none print:border-0 print:p-0">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
              <div className="min-w-0">
                <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Board date</p>
                <h2 className="flex items-center gap-2 text-lg font-bold text-neutral-950">
                  <CalendarDays aria-hidden="true" className="h-5 w-5 shrink-0 text-primary-700 print:hidden" />
                  <span>{boardDateLabel(day)}</span>
                  {day === today && <Badge variant="info" className="print:hidden">Today</Badge>}
                </h2>
              </div>
              <div className="flex flex-wrap items-center gap-2 print:hidden">
                {/* One row of equal-height controls. "Today" wraps below it before the date field gets narrower than about 150px. */}
                <div className="flex min-w-64 flex-1 items-center gap-2 sm:flex-none">
                  <button type="button" className={stepButton} aria-label="Previous day" onClick={() => goTo(addDays(day, -1))}><ChevronLeft aria-hidden="true" className="h-4 w-4" /></button>
                  <div className="min-w-0 flex-1 sm:w-44 sm:flex-none">
                    <Input aria-label="Board date" type="date" value={day} onChange={(event) => { if (validDay(event.target.value)) goTo(event.target.value); }} />
                  </div>
                  <button type="button" className={stepButton} aria-label="Next day" onClick={() => goTo(addDays(day, 1))}><ChevronRight aria-hidden="true" className="h-4 w-4" /></button>
                </div>
                {day !== today && <Button type="button" variant="ghost" onClick={() => goTo(today)}>Today</Button>}
              </div>
            </div>

            <FilterChipRow
              ariaLabel="Filter daily tasks"
              activeMoreCount={activeMoreCount}
              moreFilters={
                <>
                  <div className="w-full sm:w-48">
                    <Select
                      label="Specific status"
                      value={status}
                      onChange={(event) => setParam({ status: event.target.value === 'open' ? null : event.target.value })}
                    >
                      <option value="open">Not done yet</option>
                      <option value="done">Done</option>
                      <option value="all">Any status</option>
                      {STATUSES.map((value) => <option key={value} value={value}>{DAILY_STATUS_LABELS[value]}</option>)}
                    </Select>
                  </div>
                  <div className="w-full sm:w-40">
                    <Select
                      label="Priority"
                      value={priority ?? ''}
                      onChange={(event) => setParam({ priority: event.target.value || null })}
                    >
                      <option value="">Any priority</option>
                      {PRIORITIES.map((value) => <option key={value} value={value}>{DAILY_PRIORITY_LABELS[value]}</option>)}
                    </Select>
                  </div>
                  <div className="w-full sm:min-w-64 sm:flex-1">
                    <ClientPicker
                      label="Client"
                      value={clientId ?? null}
                      name={activeClientName}
                      onPick={(client) => {
                        setPickedClientName(client?.display_name ?? '');
                        setParam({ client: client ? String(client.id) : null });
                      }}
                      emptyHint="No active client matches."
                    />
                  </div>
                </>
              }
            >
              <FilterChip label="Firm tasks" active={scope === 'firm'} onClick={() => setParam({ scope: null })} />
              <FilterChip label="My tasks" active={scope === 'mine'} onClick={() => setParam({ scope: 'mine' })} />
              <FilterChipDivider />
              <FilterChip label="Open" active={status === 'open'} onClick={() => setParam({ status: null })} />
              <FilterChip label="Done" active={status === 'done'} onClick={() => setParam({ status: 'done' })} />
              <FilterChip label="All" active={status === 'all'} onClick={() => setParam({ status: 'all' })} />
            </FilterChipRow>

            {(clientId || returnId || filtered) && (
              <div className="flex flex-wrap items-center gap-2 text-sm text-neutral-700 print:hidden">
                {clientId && <span>Showing one client’s tasks.</span>}
                {returnId && <span>Showing one return’s tasks.</span>}
                <Button type="button" variant="ghost" onClick={clearFilters}><X aria-hidden="true" className="mr-1.5 h-4 w-4" />Clear filters</Button>
              </div>
            )}
          </div>

          <div aria-live="polite" className="space-y-2 print:hidden">
            {problem && <Alert tone="error">{problem}</Alert>}
            {notice && (
              <Alert tone="success" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
                <span>{notice.text}</span>
                {notice.date && <Button type="button" variant="outline" onClick={() => { goTo(notice.date as string); setNotice(undefined); }}>Go to {formatDate(notice.date)}</Button>}
              </Alert>
            )}
          </div>

          {tasks.length > 0 && (
            <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between print:hidden">
              <p className="text-sm text-neutral-600">
                {selected.size > 0 ? `${selected.size} selected.` : 'Select tasks to copy them to another date.'}
                {!canReorder && tasks.length > 1 && ' To reorder, show Firm tasks with All status and no other filter.'}
              </p>
              <div className="flex flex-col gap-2 sm:flex-row">
                <Button type="button" variant="ghost" onClick={() => setSelected(selected.size === tasks.length ? new Set() : new Set(tasks.map((task) => task.id)))}>
                  {selected.size === tasks.length ? 'Select none' : 'Select all'}
                </Button>
                <Button type="button" variant="outline" disabled={selected.size === 0} onClick={() => openCopyDialog([...selected])}><Copy aria-hidden="true" className="mr-2 h-4 w-4" />Copy to another date</Button>
              </div>
            </div>
          )}

          {loadError ? (
            <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between print:hidden">
              <span>{loadError}</span>
              <span className="flex flex-col gap-2 sm:flex-row">
                {filtered && <Button type="button" variant="ghost" onClick={clearFilters}>Clear filters</Button>}
                <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
              </span>
            </Alert>
          ) : loading && !board ? (
            <div className="space-y-2 print:hidden" role="status" aria-label="Loading tasks">
              {[0, 1, 2].map((row) => <Skeleton key={row} className="h-16 w-full rounded-xl" />)}
            </div>
          ) : tasks.length === 0 ? (
            <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
              <h2 className="text-base font-bold text-neutral-950">{filtered ? 'No tasks match' : scope === 'mine' ? 'Nothing on your list for this day' : 'No tasks for this day'}</h2>
              <p className="mt-1 text-sm text-neutral-600">{filtered ? 'Try another filter, or clear the filters.' : 'Add a task, add several at once, or import a spreadsheet.'}</p>
              <Button type="button" className="mt-4 print:hidden" onClick={() => setEditing('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a task</Button>
            </div>
          ) : (
            <div aria-busy={loading || undefined} className={loading ? 'opacity-60' : undefined}>
              <ul aria-label="Daily tasks" className="space-y-2 sm:hidden print:hidden">
                {tasks.map((task, index) => (
                  <li key={task.id} className="rounded-2xl border border-neutral-200 bg-white p-3">
                    <div className="flex items-start gap-1">
                      {selectBox(task)}
                      <div className="min-w-0 flex-1 space-y-1.5 pt-2">
                        <p className={`break-words font-semibold ${task.done ? 'text-neutral-500 line-through' : 'text-neutral-950'}`}>{task.title}</p>
                        {task.description && (
                          <p className="truncate text-xs text-neutral-600">{task.description}</p>
                        )}
                        <div className="flex flex-wrap items-center gap-1.5 text-sm text-neutral-600">
                          <Badge variant={PRIORITY_VARIANT[task.priority]}>{DAILY_PRIORITY_LABELS[task.priority]}</Badge>
                          {task.due_on && <span>Due {formatDate(task.due_on)}</span>}
                          {isLate(task) && <Badge variant="danger">Late</Badge>}
                        </div>
                        <dl className="flex flex-wrap gap-x-4 gap-y-1 text-xs text-neutral-600">
                          <div>
                            <dt className="inline font-semibold text-neutral-700">Staff: </dt>
                            <dd className="inline">{task.assigned_to_name ?? 'Unassigned'}</dd>
                          </div>
                          <div>
                            <dt className="inline font-semibold text-neutral-700">Reviewed by: </dt>
                            <dd className="inline">{task.reviewed_by_name ?? '—'}</dd>
                          </div>
                        </dl>
                        <TaskLinks task={task} />
                      </div>
                    </div>
                    <div className="mt-2 space-y-2">
                      {statusSelect(task)}
                      <div className="flex justify-end">{rowActions(task, index)}</div>
                    </div>
                  </li>
                ))}
              </ul>
              <div className="hidden overflow-hidden rounded-2xl border border-neutral-200 bg-white sm:block print:block print:overflow-visible print:rounded-none print:border-0">
                {/* Status comes right after the task, and people and dates share cells, so the whole table fits at 1280. */}
                <Table containerClassName="print:overflow-visible" className="[&_td]:px-3 [&_th]:px-3" aria-label="Daily tasks">
                  <TableHeader>
                    <TableRow>
                      <TableHead stickyLeft className="min-w-56 bg-neutral-50 print:static">Task</TableHead>
                      <TableHead className="min-w-40 bg-neutral-50 print:min-w-0">Status</TableHead>
                      <TableHead className="whitespace-nowrap bg-neutral-50">Due and priority</TableHead>
                      <TableHead className="bg-neutral-50">Client</TableHead>
                      <TableHead className="bg-neutral-50">Staff</TableHead>
                      <TableHead className="bg-neutral-50 text-right print:hidden"><span className="sr-only">Actions</span></TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody className="bg-white">
                    {tasks.map((task, index) => (
                      <TableRow key={task.id} className="bg-white">
                        <TableCell stickyLeft className="whitespace-normal! bg-white py-2 print:static">
                          <span className="flex items-start gap-1">
                            {selectBox(task)}
                            <span className="min-w-0 max-w-[22rem] pt-1.5 sm:pt-2 print:pt-0">
                              <span className={`block break-words font-semibold ${task.done ? 'text-neutral-500 line-through' : 'text-neutral-950'}`}>{task.title}</span>
                              {task.description && (
                                <span className="mt-0.5 block truncate text-xs text-neutral-600">{task.description}</span>
                              )}
                            </span>
                          </span>
                        </TableCell>
                        <TableCell className="py-2">
                          <div className="print:hidden">{statusSelect(task)}</div>
                          <span className="hidden print:inline">{DAILY_STATUS_LABELS[task.status]}</span>
                        </TableCell>
                        <TableCell className="whitespace-nowrap py-2 text-neutral-700">
                          <span className="flex flex-col items-start gap-1">
                            <span className="inline-flex items-center gap-1.5">
                              <span>{task.due_on ? formatDate(task.due_on) : '—'}</span>
                              {isLate(task) && <Badge variant="danger">Late</Badge>}
                            </span>
                            <Badge variant={PRIORITY_VARIANT[task.priority]}>{DAILY_PRIORITY_LABELS[task.priority]}</Badge>
                          </span>
                        </TableCell>
                        <TableCell className="whitespace-normal! py-2">{(task.tax_client_id || task.tax_return_id) ? <TaskLinks task={task} /> : <span className="text-neutral-600">—</span>}</TableCell>
                        <TableCell className="whitespace-normal! py-2 text-neutral-700">
                          <span className="block">{task.assigned_to_name ?? 'Unassigned'}</span>
                          {task.reviewed_by_name && <span className="block text-xs text-neutral-600">Reviewed by {task.reviewed_by_name}</span>}
                        </TableCell>
                        <TableCell className="py-2 text-right print:hidden"><span className="inline-flex justify-end">{rowActions(task, index)}</span></TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              </div>
            </div>
          )}
        </div>
      </TaxPanelErrorBoundary>

      <DailyTaskDialog
        task={editing}
        day={day}
        staffMembers={staffMembers}
        onClose={() => setEditing(null)}
        onSaved={(saved, created) => {
          setEditing(null);
          setProblem(undefined);
          if (saved.task_date !== day) {
            setNotice({ text: `${saved.title} moved to ${formatDate(saved.task_date)}.`, date: saved.task_date });
          } else {
            setNotice({ text: created ? `${saved.title} was added.` : `${saved.title} was saved.` });
          }
          setAttempt((value) => value + 1);
        }}
      />
      <DailyBulkDialog
        open={dialog === 'bulk'}
        day={day}
        staffMembers={staffMembers}
        onClose={() => setDialog(null)}
        onCreated={(count) => { setDialog(null); setNotice({ text: `Added ${count} task${count === 1 ? '' : 's'}.` }); setAttempt((value) => value + 1); }}
      />
      <DailyImportDialog open={dialog === 'import'} day={day} onClose={() => setDialog(null)} onImported={(count) => { setDialog(null); setNotice({ text: `Imported ${count} task${count === 1 ? '' : 's'}.` }); setAttempt((value) => value + 1); }} />
      <DailyCopyDialog
        open={dialog === 'copy'}
        day={day}
        taskIds={copyIds}
        onClose={() => setDialog(null)}
        onCopied={({ target, created, skipped }) => {
          setDialog(null);
          setSelected(new Set());
          setNotice({
            text: `Copied ${created} task${created === 1 ? '' : 's'} to ${formatDate(target)}${skipped > 0 ? `; ${skipped} ${skipped === 1 ? 'was' : 'were'} already there` : ''}.`,
            date: target,
          });
        }}
      />
      <ConfirmDialog
        open={deleting !== null}
        title={deleting ? `Delete ${deleting.title}?` : 'Delete task?'}
        description="It comes off the board for good."
        confirmLabel="Delete task"
        danger
        busy={busy}
        error={deleteError}
        onCancel={() => setDeleting(null)}
        onConfirm={() => {
          if (!deleting) return;
          void run(async () => {
            try {
              await taxWorkApi.deleteDailyTask(deleting.id);
              setBoard((current) => current && { ...current, daily_tasks: current.daily_tasks.filter((item) => item.id !== deleting.id) });
              setNotice({ text: `${deleting.title} was deleted.` });
              setDeleting(null);
            } catch (error) {
              setDeleteError(dailyProblem(error, 'The task couldn’t be deleted.'));
            }
          });
        }}
      />
    </div>
  );
}
