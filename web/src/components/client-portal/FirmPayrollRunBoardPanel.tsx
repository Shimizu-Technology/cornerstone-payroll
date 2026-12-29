import { CLIENT_FILES_LABEL } from '@/lib/client-files-status';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { ClipboardCheck } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Select } from '@/components/ui/select';
import { Table } from '@/components/ui/table';
import { FulfillmentDrawer, type FulfillmentDrawerTarget } from '@/components/payroll/fulfillment/FulfillmentDrawer';
import { formatDate } from '@/lib/display-date';
import { cn, formatGuamDateTime } from '@/lib/utils';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import {
  clientInboxApi,
  isPayrollDueSoon,
  PAYROLL_DUE_SOON_FILTER,
  PAYROLL_DUE_WINDOW_DAYS,
  type RunBoardBlocker,
  type RunBoardOwner,
  type RunBoardResponse,
  type RunBoardRow,
  type RunBoardStage,
} from '@/services/clientInbox';

const STAGE_LABELS: Record<RunBoardStage, string> = {
  awaiting_files: 'Awaiting files',
  changes_requested: 'Changes requested',
  draft: 'Draft',
  awaiting_approval: 'Awaiting approval',
  ready_to_commit: 'Ready to commit',
  tax_checks_pending: 'Tax checks',
  payroll_checks_pending: 'Payroll checks',
  delivery_pending: 'Check delivery',
  checklist_pending: 'Close-out checklist',
};

/** Stage filter value covering every committed run still in fulfillment. */
const FULFILLMENT_FILTER = 'fulfillment';

/** "cornerstone" is the server's word for the payroll firm; each firm reads its own name. */
function ownerLabels(firm: string): Record<RunBoardOwner, string> {
  return { client: 'Client', cornerstone: sentenceStart(firm), approver: 'Approver' };
}

const BLOCKER_LABELS: Record<string, string> = {
  pay_date_passed: 'Pay date passed',
  files_overdue: 'Files overdue',
  approval_overdue: 'Approve-by passed',
  pending_client_review: 'Client approval pending',
  stale_intake: 'Files not picked up',
  unverified_lifecycle_changes: 'Employee updates to verify',
  employee_readiness: 'Employees not ready to pay',
  tax_deposit_overdue: 'Tax deposit overdue',
  overdue_agency_notices: 'Overdue agency notice',
  overdue_fulfillment_step: 'Fulfillment step overdue',
  blocked_fulfillment_step: 'Fulfillment step blocked',
};

const STAGE_VARIANTS: Record<RunBoardStage, 'default' | 'warning' | 'info' | 'success' | 'danger'> = {
  awaiting_files: 'warning',
  changes_requested: 'danger',
  draft: 'default',
  awaiting_approval: 'info',
  ready_to_commit: 'success',
  tax_checks_pending: 'info',
  payroll_checks_pending: 'info',
  delivery_pending: 'info',
  checklist_pending: 'info',
};

function firmDatesNote(firm: string): string {
  return `Files due and Approve by are ${firm}’s working deadlines. Statutory tax deposit status comes from tax deposit dates and is shown separately.`;
}

/** Stage filter values that split Awaiting files by payday. */
const FILES_NOW_FILTER = 'awaiting_files_now';
const FILES_LATER_FILTER = 'awaiting_files_later';

type Filters = { client: string; stage: string; owner: string; blocker: string };

export type RunBoardClient = { id: number; name: string; demo?: boolean };

interface FirmPayrollRunBoardPanelProps {
  /** Accessible clients with payroll.firm_ops on (the Client filter's options). */
  clients: RunBoardClient[];
  selectedClientId: string;
  selectedStage: string;
  selectedOwner: string;
  selectedBlocker: string;
  onFilterChange: (filters: Record<string, string>) => void;
  onOpenLink: (row: RunBoardRow, path: string) => void;
}

function matches(row: RunBoardRow, filters: Filters, today: string): boolean {
  if (filters.client && String(row.company_id) !== filters.client) return false;
  if (filters.stage === PAYROLL_DUE_SOON_FILTER) {
    // The payrolls the Inbox counts as due: live ones, or a demo's once that demo is picked.
    if (!isPayrollDueSoon(row, today) || (row.is_demo && !filters.client)) return false;
  } else if (filters.stage === FULFILLMENT_FILTER) {
    if (!row.fulfillment) return false;
  } else if (filters.stage === FILES_NOW_FILTER || filters.stage === FILES_LATER_FILTER) {
    if (row.stage !== 'awaiting_files' || row.files_open !== (filters.stage === FILES_NOW_FILTER)) return false;
  } else if (filters.stage && row.stage !== filters.stage) return false;
  if (filters.owner && row.next_owner !== filters.owner) return false;
  if (filters.blocker === 'overdue') return row.overdue;
  if (filters.blocker === 'any') return row.blockers.length > 0;
  if (filters.blocker === 'none') return row.blockers.length === 0;
  if (filters.blocker) return row.blockers.some(blocker => blocker.kind === filters.blocker);
  return true;
}

function blockerLabel(kind: string, fallback?: string): string {
  return BLOCKER_LABELS[kind] ?? fallback ?? kind;
}

function contactLabel(row: RunBoardRow): string {
  if (row.fulfillment) {
    const owner = row.fulfillment.active_step?.assigned_to;
    if (!owner) return row.fulfillment.active_step ? 'Step unassigned' : 'Checklist items open';
    return `${owner.name ?? 'Former staff member'} · Step owner`;
  }
  if (!row.staff_contact) return 'Unassigned';
  return `${row.staff_contact.name} · ${row.staff_contact.team_role === 'lead' ? 'Lead' : 'Backup'}`;
}

/** A passed Files due date while the files aren't in reads as late (the server's files_overdue blocker). */
function filesLate(row: RunBoardRow): boolean {
  return row.blockers.some(blocker => blocker.kind === 'files_overdue');
}

function dateOrDash(value: string | null): string {
  return value ? formatDate(value) : '—';
}

function TaxDepositStatus({ row }: { row: RunBoardRow }): ReactElement {
  const deposits = row.tax_deposits;
  if (!deposits.active) return <span className="text-sm text-neutral-500">Not tracked</span>;
  if (deposits.status === 'overdue') {
    return <Badge variant="danger">{deposits.overdue_count} overdue</Badge>;
  }
  if (deposits.status === 'needs_date') return <Badge variant="warning">Needs due date</Badge>;
  if (deposits.status === 'upcoming' && deposits.next_due_on) {
    return <span className="text-sm text-neutral-800">Next due {formatDate(deposits.next_due_on)}</span>;
  }
  return <span className="text-sm text-neutral-800">Up to date</span>;
}

function BlockerList({ row, onOpenLink }: { row: RunBoardRow; onOpenLink: (row: RunBoardRow, path: string) => void }): ReactElement {
  if (!row.blockers.length) return <span className="text-sm text-neutral-500">None</span>;
  return <ul className="flex flex-col gap-1">
    {row.blockers.map((blocker: RunBoardBlocker) => {
      const tone = blocker.severity === 'danger' ? 'text-danger-700' : blocker.severity === 'warning' ? 'text-warning-800' : 'text-neutral-700';
      const text = `${blocker.label}${blocker.due_on ? ` · ${formatDate(blocker.due_on)}` : ''}`;
      return <li key={blocker.kind} className={cn('text-sm font-medium [overflow-wrap:anywhere]', tone)}>
        {blocker.link ? (
          <button type="button" onClick={() => onOpenLink(row, blocker.link!)} className="min-h-11 text-left underline underline-offset-2 md:min-h-0">
            {text}
          </button>
        ) : text}
      </li>;
    })}
  </ul>;
}

function PeriodCell({ row }: { row: RunBoardRow }): ReactElement {
  return <span className="block min-w-0">
    <span className="block font-medium text-neutral-950">{row.period_label}</span>
    {row.fulfillment && <span className="block text-xs text-neutral-600">Committed run</span>}
    {row.correction_run && <span className="block text-xs text-neutral-600">Correction run</span>}
    {!row.files_open && <span className="block text-xs text-neutral-600">Later payday · period still open</span>}
    {row.warnings.map(warning => <span key={warning} className="mt-1 block text-xs text-warning-800">{warning}</span>)}
  </span>;
}

function FulfillmentProgress({ row }: { row: RunBoardRow }): ReactElement | null {
  const fulfillment = row.fulfillment;
  if (!fulfillment) return null;
  const active = fulfillment.active_step;
  return <span className="flex flex-col items-start gap-1">
    <Badge variant={fulfillment.progress.complete ? 'success' : 'outline'}>
      <span data-testid="run-board-progress">{fulfillment.progress.label}</span>&nbsp;done
    </Badge>
    {active && <span className="text-xs text-neutral-700 [overflow-wrap:anywhere]">Now: {active.label}{active.due_on ? ` · due ${formatDate(active.due_on)}` : ''}</span>}
  </span>;
}

function CompanyCell({ row }: { row: RunBoardRow }): ReactElement {
  return <span className="flex flex-wrap items-center gap-1.5 font-semibold text-neutral-950 [overflow-wrap:anywhere]">
    {row.company_name}
    {row.is_demo && <DemoBadge />}
  </span>;
}

export function FirmPayrollRunBoardPanel({
  clients: enabledClients,
  selectedClientId,
  selectedStage,
  selectedOwner,
  selectedBlocker,
  onFilterChange,
  onOpenLink,
}: FirmPayrollRunBoardPanelProps): ReactElement {
  const firm = useFirmName();
  const OWNER_LABELS = ownerLabels(firm);
  const [board, setBoard] = useState<RunBoardResponse | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [loadedAt, setLoadedAt] = useState<string | null>(null);
  const [drawer, setDrawer] = useState<{ target: FulfillmentDrawerTarget; row: RunBoardRow } | null>(null);
  const version = useRef(0);
  const invalidateRequests = useCallback(() => { ++version.current; }, []);

  const load = useCallback(async (): Promise<void> => {
    const request = ++version.current;
    setBusy(true);
    setError(null);
    try {
      const response = await clientInboxApi.runBoard();
      if (version.current !== request) return;
      setBoard(response);
      setLoadedAt(new Date().toISOString());
    } catch (err) {
      if (version.current === request) setError(err instanceof Error ? err.message : 'Could not load the payroll run board');
    } finally {
      if (version.current === request) setBusy(false);
    }
  }, []);

  useEffect(() => {
    void load();
    return invalidateRequests;
  }, [load, invalidateRequests]);

  useEffect(() => {
    let pending: ReturnType<typeof setTimeout> | undefined;
    const refresh = () => {
      if (document.visibilityState === 'hidden') return;
      clearTimeout(pending);
      pending = setTimeout(() => void load(), 100);
    };
    const timer = setInterval(refresh, 60_000);
    window.addEventListener('focus', refresh);
    window.addEventListener('portal-work-changed', refresh);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      clearInterval(timer);
      clearTimeout(pending);
      window.removeEventListener('focus', refresh);
      window.removeEventListener('portal-work-changed', refresh);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [load]);

  const rows = useMemo(() => board?.data ?? [], [board]);
  const clients = useMemo(() => {
    const seen = new Map<number, RunBoardClient>();
    enabledClients.forEach(client => seen.set(client.id, client));
    rows.forEach(row => { if (!seen.has(row.company_id)) seen.set(row.company_id, { id: row.company_id, name: row.company_name, demo: row.is_demo }); });
    return [...seen.values()].sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }) || a.id - b.id);
  }, [enabledClients, rows]);
  const blockerKinds = useMemo(() => {
    const kinds = new Map<string, string>();
    rows.forEach(row => row.blockers.forEach(blocker => kinds.set(blocker.kind, blockerLabel(blocker.kind, blocker.label))));
    Object.entries(BLOCKER_LABELS).forEach(([kind, label]) => { if (!kinds.has(kind)) kinds.set(kind, label); });
    return [...kinds.entries()];
  }, [rows]);
  const filters: Filters = { client: selectedClientId, stage: selectedStage, owner: selectedOwner, blocker: selectedBlocker };
  const today = board?.meta.as_of ?? guamBusinessDate();
  const visible = rows.filter(row => matches(row, filters, today));
  const hasFilters = Boolean(selectedClientId || selectedStage || selectedOwner || selectedBlocker);
  const summary = board?.summary;
  const demoRuns = board?.meta.demo_run_count ?? 0;
  const openDrawer = (row: RunBoardRow): void => {
    if (!row.pay_period_id) return;
    setDrawer({ row, target: { companyId: row.company_id, companyName: row.company_name, payPeriodId: row.pay_period_id, periodLabel: row.period_label, isDemo: row.is_demo } });
  };

  const toggle = (changes: Partial<Filters>): void => {
    const next: Record<string, string> = { stage: '', owner: '', blocker: '' };
    for (const [key, value] of Object.entries(changes)) {
      next[key] = filters[key as keyof Filters] === value ? '' : (value ?? '');
    }
    onFilterChange(next);
  };

  const counters: { key: string; label: string; value: number | undefined; detail?: string; pressed: boolean; onClick: () => void; tone: string }[] = [
    { key: 'total', label: 'Active runs', value: summary?.total_active_runs, pressed: !selectedStage && !selectedOwner && !selectedBlocker, onClick: () => onFilterChange({ stage: '', owner: '', blocker: '' }), tone: 'text-neutral-700' },
    { key: 'overdue', label: 'Overdue', value: summary?.overdue_count, pressed: selectedBlocker === 'overdue' && !selectedStage && !selectedOwner, onClick: () => toggle({ blocker: 'overdue' }), tone: 'text-danger-800' },
    { key: 'files', label: 'Awaiting files, this payday', value: summary ? (summary.awaiting_files_now_count ?? summary.awaiting_files_count) : undefined, detail: summary?.awaiting_files_later_count ? `${summary.awaiting_files_later_count} more for later paydays` : undefined, pressed: selectedStage === FILES_NOW_FILTER && !selectedOwner && !selectedBlocker, onClick: () => toggle({ stage: FILES_NOW_FILTER }), tone: 'text-warning-800' },
    { key: 'approval', label: 'Awaiting approval', value: summary?.awaiting_approval_count, pressed: selectedStage === 'awaiting_approval' && !selectedOwner && !selectedBlocker, onClick: () => toggle({ stage: 'awaiting_approval' }), tone: 'text-primary-800' },
    { key: 'ready', label: 'Ready to commit', value: summary?.ready_to_commit_count, pressed: selectedStage === 'ready_to_commit' && !selectedOwner && !selectedBlocker, onClick: () => toggle({ stage: 'ready_to_commit' }), tone: 'text-success-800' },
    { key: 'fulfillment', label: 'In fulfillment', value: summary?.fulfillment_count, pressed: selectedStage === FULFILLMENT_FILTER && !selectedOwner && !selectedBlocker, onClick: () => toggle({ stage: FULFILLMENT_FILTER }), tone: 'text-primary-800' },
  ];

  if (board && !board.enabled) {
    return <p className="rounded-lg border border-neutral-200 bg-white p-6 text-neutral-600">
      The payroll run board isn’t turned on for any client you can access.
    </p>;
  }

  return (
    <div className="space-y-5">
      <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-6" aria-label="Payroll run counts">
        {counters.map(counter => (
          <button
            key={counter.key}
            type="button"
            onClick={counter.onClick}
            aria-pressed={counter.pressed}
            className={cn(
              'min-h-11 rounded-xl border bg-white p-4 text-left transition-colors focus-visible:outline-2 focus-visible:outline-offset-2',
              counter.pressed ? 'border-primary-400 bg-primary-50/60 ring-1 ring-primary-300' : 'border-neutral-200 hover:border-neutral-300 hover:bg-neutral-50',
            )}
          >
            <span className="block text-2xl font-bold tabular-nums text-neutral-950">{counter.value ?? '—'}</span>{' '}
            <span className={cn('mt-0.5 block text-sm font-medium', counter.tone)}>{counter.label}</span>
            {counter.detail && <span className="mt-0.5 block text-xs text-neutral-600">{counter.detail}</span>}
          </button>
        ))}
      </div>
      <p className="text-xs text-neutral-600" data-testid="run-board-counter-note">
        Counts include live clients only.{demoRuns > 0 ? ` ${demoRuns} demo ${demoRuns === 1 ? 'run is' : 'runs are'} listed below but not counted.` : ' Demo companies are listed but never counted.'}
      </p>

      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <label className="text-sm font-medium">
          Client
          <Select value={selectedClientId} onChange={e => onFilterChange({ client: e.target.value })} className="min-h-11">
            <option value="">All clients</option>
            {clients.map(client => <option key={client.id} value={client.id}>{client.name}{client.demo ? ' · Demo' : ''}</option>)}
          </Select>
        </label>
        <label className="text-sm font-medium">
          Stage
          <Select value={selectedStage} onChange={e => onFilterChange({ stage: e.target.value })} className="min-h-11">
            <option value="">All stages</option>
            <option value={PAYROLL_DUE_SOON_FILTER}>Payday in the next {PAYROLL_DUE_WINDOW_DAYS} days, not committed</option>
            {(Object.keys(STAGE_LABELS) as RunBoardStage[]).map(stage => stage === 'awaiting_files' ? [
              <option key={stage} value={stage}>Awaiting files, any payday</option>,
              <option key={FILES_NOW_FILTER} value={FILES_NOW_FILTER}>Awaiting files, this payday</option>,
              <option key={FILES_LATER_FILTER} value={FILES_LATER_FILTER}>Awaiting files, later paydays</option>,
            ] : <option key={stage} value={stage}>{STAGE_LABELS[stage]}</option>)}
            <option value={FULFILLMENT_FILTER}>Any fulfillment stage</option>
          </Select>
        </label>
        <label className="text-sm font-medium">
          Next owner
          <Select value={selectedOwner} onChange={e => onFilterChange({ owner: e.target.value })} className="min-h-11">
            <option value="">All owners</option>
            {(Object.keys(OWNER_LABELS) as RunBoardOwner[]).map(owner => <option key={owner} value={owner}>{OWNER_LABELS[owner]}</option>)}
          </Select>
        </label>
        <label className="text-sm font-medium">
          Blocker
          <Select value={selectedBlocker} onChange={e => onFilterChange({ blocker: e.target.value })} className="min-h-11">
            <option value="">Any or none</option>
            <option value="overdue">Overdue runs</option>
            <option value="any">Has a blocker</option>
            <option value="none">No blockers</option>
            {blockerKinds.map(([kind, label]) => <option key={kind} value={kind}>{label}</option>)}
          </Select>
        </label>
      </div>

      <div className="flex items-center justify-between gap-3">
        {/* Reserved height: refresh feedback never moves the controls (UI-07). */}
        <p role="status" className="min-h-5 text-sm text-neutral-600" data-testid="run-board-status">
          {busy ? 'Refreshing…' : loadedAt ? `Updated ${formatGuamDateTime(loadedAt, { hour: 'numeric', minute: '2-digit' })}` : ''}
        </p>
        <Button variant="outline" className="min-h-11 shrink-0" disabled={busy} onClick={() => void load()}>Refresh</Button>
      </div>

      {error && (
        <div role="alert" className="rounded-lg border border-danger-200 bg-white p-4">
          <p className="text-sm text-danger-800">{error}</p>
          <Button variant="outline" className="mt-2 min-h-11" onClick={() => void load()}>Retry</Button>
        </div>
      )}

      {board && !visible.length && !error && (
        <p className="rounded-lg border border-neutral-200 bg-white p-6 text-neutral-600">
          {hasFilters ? 'No payroll runs match these filters.' : 'No active payroll runs right now.'}
        </p>
      )}

      {visible.length > 0 && (
        <>
          {/* Sticky header and Client column (UI-03); every sticky cell is opaque. */}
          <Table containerClassName="hidden max-h-[70vh] rounded-xl border border-neutral-200 bg-white md:block" className="min-w-[64rem] text-left">
              <caption className="sr-only">Active payroll runs across clients</caption>
              <thead className="sticky top-0 z-30 border-b border-neutral-200 bg-neutral-50 text-xs uppercase tracking-wide text-neutral-600 [&_th]:bg-neutral-50">
                <tr>
                  <th scope="col" rowSpan={2} className="sticky left-0 z-40 border-r border-neutral-200 px-3 py-2 align-bottom font-semibold">Client</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold">Pay period</th>
                  <th scope="colgroup" colSpan={3} className="border-b border-neutral-200 px-3 pt-2 pb-1 font-semibold">Firm schedule</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold">Stage · next owner</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold">Staff contact</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold">Blockers</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold">Statutory tax deposits</th>
                  <th scope="col" rowSpan={2} className="px-3 py-2 align-bottom font-semibold"><span className="sr-only">Open</span></th>
                </tr>
                <tr className="normal-case tracking-normal">
                  <th scope="col" className="px-3 pt-1 pb-2 font-medium">Files due</th>
                  <th scope="col" className="px-3 pt-1 pb-2 font-medium">Approve by</th>
                  <th scope="col" className="px-3 pt-1 pb-2 font-medium">Pay date</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-200">
                {visible.map(row => (
                  <tr key={row.key} className={cn('align-top', row.overdue ? 'bg-danger-50' : 'bg-white')} data-testid="run-board-row">
                    <td className={cn('sticky left-0 z-10 border-r border-neutral-200 px-3 py-3', row.overdue ? 'bg-danger-50' : 'bg-white')}><CompanyCell row={row} /></td>
                    <td className="px-3 py-3"><PeriodCell row={row} /></td>
                    <td className="px-3 py-3 tabular-nums">{dateOrDash(row.files_due_on)}{filesLate(row) && <span className="block text-xs font-semibold text-danger-700">Late</span>}{row.files_due_overridden && <span className="block text-xs text-neutral-600">Set for this period</span>}</td>
                    <td className="px-3 py-3 tabular-nums">{dateOrDash(row.approval_due_on)}{row.approval_due_overridden && <span className="block text-xs text-neutral-600">Set for this period</span>}</td>
                    <td className="px-3 py-3 tabular-nums">{dateOrDash(row.pay_date)}</td>
                    <td className="px-3 py-3">
                      <span className="flex flex-col items-start gap-1">
                        <Badge variant={STAGE_VARIANTS[row.stage]}>{STAGE_LABELS[row.stage]}</Badge>
                        <span className="text-xs text-neutral-700">Next: {OWNER_LABELS[row.next_owner]}</span>
                        {row.client_files_status && <span className="text-xs text-neutral-700">{CLIENT_FILES_LABEL[row.client_files_status]}</span>}
                        <FulfillmentProgress row={row} />
                      </span>
                    </td>
                    <td className={cn('px-3 py-3 [overflow-wrap:anywhere]', (row.fulfillment ? !row.fulfillment.active_step?.assigned_to : !row.staff_contact) && 'text-neutral-500')}>{contactLabel(row)}</td>
                    <td className="px-3 py-3"><BlockerList row={row} onOpenLink={onOpenLink} /></td>
                    <td className="px-3 py-3"><TaxDepositStatus row={row} /></td>
                    <td className="px-3 py-3 text-right">
                      <span className="flex flex-col items-end gap-2">
                        {row.fulfillment && (
                          <Button size="sm" className="min-h-11 sm:min-h-11" onClick={() => openDrawer(row)} aria-label={`Fulfillment for ${row.company_name} ${row.period_label}`}>
                            <ClipboardCheck className="mr-1 h-4 w-4" aria-hidden="true" />Steps
                          </Button>
                        )}
                        <Button variant="outline" size="sm" onClick={() => onOpenLink(row, row.links.primary)} aria-label={`Open ${row.company_name} ${row.period_label}`}>Open</Button>
                      </span>
                    </td>
                  </tr>
                ))}
              </tbody>
          </Table>

          <ul className="space-y-3 md:hidden" aria-label="Payroll runs">
            {visible.map(row => (
              <li key={row.key} className={cn('rounded-xl border bg-white p-4', row.overdue ? 'border-danger-300' : 'border-neutral-200')} data-testid="run-board-card">
                <div className="flex flex-wrap items-start justify-between gap-2">
                  <CompanyCell row={row} />
                  <Badge variant={STAGE_VARIANTS[row.stage]}>{STAGE_LABELS[row.stage]}</Badge>
                </div>
                <div className="mt-1 text-sm text-neutral-700"><PeriodCell row={row} /></div>
                <p className="mt-1 text-sm text-neutral-700 [overflow-wrap:anywhere]">Next: {OWNER_LABELS[row.next_owner]} · {contactLabel(row)}</p>
                {row.client_files_status && <p className="mt-1 text-sm text-neutral-700">{CLIENT_FILES_LABEL[row.client_files_status]}</p>}
                {row.fulfillment && <div className="mt-2"><FulfillmentProgress row={row} /></div>}
                <section aria-label="Firm schedule" className="mt-3">
                  <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Firm schedule</h3>
                  <dl className="mt-1 grid grid-cols-3 gap-2 text-sm">
                    <div><dt className="text-xs text-neutral-600">Files due</dt><dd className="font-semibold tabular-nums text-neutral-950">{dateOrDash(row.files_due_on)}{filesLate(row) && <span className="block text-xs text-danger-700">Late</span>}</dd></div>
                    <div><dt className="text-xs text-neutral-600">Approve by</dt><dd className="font-semibold tabular-nums text-neutral-950">{dateOrDash(row.approval_due_on)}</dd></div>
                    <div><dt className="text-xs text-neutral-600">Pay date</dt><dd className="font-semibold tabular-nums text-neutral-950">{dateOrDash(row.pay_date)}</dd></div>
                  </dl>
                </section>
                <section aria-label="Statutory tax deposits" className="mt-3 flex flex-wrap items-center gap-2">
                  <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Statutory tax deposits</h3>
                  <TaxDepositStatus row={row} />
                </section>
                {row.blockers.length > 0 && (
                  <section aria-label="Blockers" className="mt-3">
                    <h3 className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Blockers</h3>
                    <div className="mt-1"><BlockerList row={row} onOpenLink={onOpenLink} /></div>
                  </section>
                )}
                <div className="mt-4 flex flex-col gap-2">
                  {row.fulfillment && (
                    <Button className="min-h-11 w-full" onClick={() => openDrawer(row)}>
                      <ClipboardCheck className="mr-1 h-4 w-4" aria-hidden="true" />Fulfillment steps
                    </Button>
                  )}
                  <Button variant={row.fulfillment ? 'outline' : 'primary'} className="min-h-11 w-full" onClick={() => onOpenLink(row, row.links.primary)}>
                    {row.pay_period_id ? 'Open pay run' : 'Open pay period files'}
                  </Button>
                  {row.pay_period_id && row.links.submission_period && (
                    <Button variant="outline" className="min-h-11 w-full" onClick={() => onOpenLink(row, row.links.submission_period!)}>
                      Pay period files
                    </Button>
                  )}
                </div>
              </li>
            ))}
          </ul>
        </>
      )}

      <p className="text-xs leading-5 text-neutral-600">{firmDatesNote(firm)}</p>
      {!board && busy && <p className="text-sm text-neutral-600">Loading payroll runs…</p>}
      <FulfillmentDrawer
        target={drawer?.target ?? null}
        onClose={() => setDrawer(null)}
        onChanged={() => void load()}
        onOpenLink={path => { const row = drawer?.row; setDrawer(null); if (row) onOpenLink(row, path); }}
      />
    </div>
  );
}
