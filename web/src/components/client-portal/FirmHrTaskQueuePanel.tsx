import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { cn } from '@/lib/utils';
import type { CompanyListItem } from '@/services/api';
import { sentenceStart } from '@/hooks/useFirmName';
import { useAuth } from '@/contexts/AuthContext';
import { UNNAMED_FIRM } from '@/lib/firmName';
import {
  clientInboxApi,
  formatHrTaskDueDate,
  HR_DUE_WINDOW_LABEL,
  mergeHrTaskQueueGroups,
  type HrTaskDueFilter,
  type HrTaskOwnerParty,
  type HrTaskQueueCounts,
  type HrTaskQueueGroup,
  type HrTaskQueueItem,
} from '@/services/clientInbox';

interface FirmHrTaskQueuePanelProps {
  clients: CompanyListItem[];
  selectedClientId: string;
  selectedOwner: string;
  selectedDue: string;
  onFilterChange: (filters: Record<string, string>) => void;
  onOpenTask: (task: HrTaskQueueItem) => void;
}

const VALID_OWNERS = new Set<string>(['client', 'cornerstone', 'employee']);
const VALID_DUE = new Set<string>(['all', 'overdue', 'due_this_week']);

function groupSummary(group: HrTaskQueueGroup): string {
  const parts: string[] = [];
  if (group.overdue_count > 0) parts.push(`${group.overdue_count} overdue`);
  if (group.due_this_week_count > 0) parts.push(`${group.due_this_week_count} ${HR_DUE_WINDOW_LABEL.toLowerCase()}`);
  if (group.waiting_on_client_count > 0) parts.push(`${group.waiting_on_client_count} waiting on client`);
  return parts.join(' · ');
}

export function FirmHrTaskQueuePanel({
  clients,
  selectedClientId,
  selectedOwner,
  selectedDue,
  onFilterChange,
  onOpenTask,
}: FirmHrTaskQueuePanelProps): ReactElement {
  // This queue is the signed-in person's own firm's, whichever client is selected.
  const { user } = useAuth();
  const firm = sentenceStart(user?.organization_name?.trim() || UNNAMED_FIRM);
  const [groups, setGroups] = useState<HrTaskQueueGroup[]>([]);
  const [counts, setCounts] = useState<HrTaskQueueCounts | null>(null);
  const [cursor, setCursor] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const version = useRef(0);
  const extended = useRef(false);
  const invalidateRequests = useCallback(() => { ++version.current; }, []);

  const ownerFilter = VALID_OWNERS.has(selectedOwner) ? (selectedOwner as HrTaskOwnerParty) : undefined;
  const dueFilter: HrTaskDueFilter = VALID_DUE.has(selectedDue) ? (selectedDue as HrTaskDueFilter) : 'all';
  const companyId = Number(selectedClientId) || undefined;

  const load = useCallback(async (next?: string): Promise<void> => {
    const request = ++version.current;
    extended.current = Boolean(next);
    setBusy(true);
    setError(null);
    try {
      const filters = {
        company_id: companyId,
        owner_party: ownerFilter,
        due: dueFilter === 'all' ? undefined : dueFilter,
      };
      const response = await clientInboxApi.hrTasks({ ...filters, cursor: next });
      if (version.current !== request) return;
      setGroups(current => mergeHrTaskQueueGroups(next ? current : [], response.groups));
      if (!next) setCounts(response.counts ?? null);
      setCursor(response.meta.next_cursor);
    } catch (err) {
      if (version.current === request) {
        setError(err instanceof Error ? err.message : 'Could not load HR tasks');
        if (!next) {
          setGroups([]);
          setCounts(null);
          setCursor(null);
        }
      }
    } finally {
      if (version.current === request) setBusy(false);
    }
  }, [companyId, ownerFilter, dueFilter]);

  useEffect(() => {
    setGroups([]);
    setCursor(null);
    void load();
    return invalidateRequests;
  }, [load, invalidateRequests]);

  useEffect(() => {
    let pending: ReturnType<typeof setTimeout> | undefined;
    const refresh = () => {
      if (document.visibilityState === 'hidden') return;
      clearTimeout(pending);
      pending = setTimeout(() => {
        // Leave an expanded traversal intact until staff refresh or change filters.
        if (!extended.current) void load();
      }, 100);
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

  const hasFilters = Boolean(companyId || ownerFilter || dueFilter !== 'all');
  const toggleDue = (target: 'overdue' | 'due_this_week'): void => {
    onFilterChange({ due: dueFilter === target && !ownerFilter ? '' : target, owner: '' });
  };
  const toggleWaitingOnClient = (): void => {
    onFilterChange({ owner: ownerFilter === 'client' && dueFilter === 'all' ? '' : 'client', due: '' });
  };

  return (
    <div className="space-y-5">
      <div className="grid gap-3 sm:grid-cols-3" aria-label="HR task counts">
        <button
          type="button"
          onClick={() => toggleDue('overdue')}
          aria-pressed={dueFilter === 'overdue' && !ownerFilter}
          className={cn(
            'min-h-11 rounded-xl border bg-white p-4 text-left transition-colors focus-visible:outline-2 focus-visible:outline-offset-2',
            dueFilter === 'overdue' && !ownerFilter
              ? 'border-danger-400 bg-danger-50/50 ring-1 ring-danger-300'
              : 'border-neutral-200 hover:border-neutral-300 hover:bg-neutral-50'
          )}
        >
          <span className="block text-2xl font-bold tabular-nums text-neutral-950">{counts?.overdue ?? '—'}</span>{' '}
          <span className="mt-0.5 block text-sm font-medium text-danger-800">Overdue</span>
        </button>
        <button
          type="button"
          onClick={() => toggleDue('due_this_week')}
          aria-pressed={dueFilter === 'due_this_week' && !ownerFilter}
          className={cn(
            'min-h-11 rounded-xl border bg-white p-4 text-left transition-colors focus-visible:outline-2 focus-visible:outline-offset-2',
            dueFilter === 'due_this_week' && !ownerFilter
              ? 'border-warning-400 bg-warning-50/50 ring-1 ring-warning-300'
              : 'border-neutral-200 hover:border-neutral-300 hover:bg-neutral-50'
          )}
        >
          <span className="block text-2xl font-bold tabular-nums text-neutral-950">{counts?.due_this_week ?? '—'}</span>{' '}
          <span className="mt-0.5 block text-sm font-medium text-warning-800">{HR_DUE_WINDOW_LABEL}</span>
        </button>
        <button
          type="button"
          onClick={toggleWaitingOnClient}
          aria-pressed={ownerFilter === 'client' && dueFilter === 'all'}
          className={cn(
            'min-h-11 rounded-xl border bg-white p-4 text-left transition-colors focus-visible:outline-2 focus-visible:outline-offset-2',
            ownerFilter === 'client' && dueFilter === 'all'
              ? 'border-primary-400 bg-primary-50/60 ring-1 ring-primary-300'
              : 'border-neutral-200 hover:border-neutral-300 hover:bg-neutral-50'
          )}
        >
          <span className="block text-2xl font-bold tabular-nums text-neutral-950">{counts?.waiting_on_client ?? '—'}</span>{' '}
          <span className="mt-0.5 block text-sm font-medium text-primary-800">Waiting on client</span>
        </button>
      </div>

      <div className="grid gap-3 sm:grid-cols-3">
        <label className="text-sm font-medium">
          Client
          <Select value={selectedClientId} onChange={e => onFilterChange({ client: e.target.value })}>
            <option value="">All clients</option>
            {clients.map(client => (
              <option key={client.id} value={client.id}>{client.name}</option>
            ))}
          </Select>
        </label>
        <label className="text-sm font-medium">
          Owner
          <Select value={ownerFilter ?? ''} onChange={e => onFilterChange({ owner: e.target.value })}>
            <option value="">All owners</option>
            <option value="cornerstone">{firm}</option>
            <option value="client">Client</option>
            <option value="employee">Employee</option>
          </Select>
        </label>
        <label className="text-sm font-medium">
          Due
          <Select value={dueFilter} onChange={e => onFilterChange({ due: e.target.value === 'all' ? '' : e.target.value })}>
            <option value="all">Overdue or {HR_DUE_WINDOW_LABEL.toLowerCase()}</option>
            <option value="overdue">Overdue</option>
            <option value="due_this_week">{HR_DUE_WINDOW_LABEL}</option>
          </Select>
        </label>
      </div>

      <div className="flex items-center justify-between gap-3">
        <p className="text-sm text-neutral-600">Live clients with HR checklists on · Grouped by client</p>
        <Button variant="outline" disabled={busy} onClick={() => void load()}>Refresh</Button>
      </div>

      {error && (
        <div role="alert" className="rounded-lg border border-danger-200 bg-white p-4">
          <p className="text-sm text-danger-800">{error}</p>
          <Button variant="outline" className="mt-2" onClick={() => void load(cursor || undefined)}>Retry</Button>
        </div>
      )}

      {!busy && !error && !groups.length && (
        <p className="rounded-lg border border-neutral-200 bg-white p-6 text-neutral-600">
          {hasFilters ? 'No HR tasks match these filters.' : 'No HR tasks overdue or due in the next 7 days.'}
        </p>
      )}

      <div className="space-y-4">
        {groups.map(group => (
          <section
            key={group.company_id}
            aria-label={group.company_name}
            className="overflow-hidden rounded-xl border border-neutral-200 bg-white"
          >
            <header className="flex flex-wrap items-center justify-between gap-2 border-b border-neutral-200 bg-neutral-50 px-4 py-3">
              <h2 className="text-sm font-semibold text-neutral-950">{group.company_name}</h2>
              <p className="text-xs font-medium text-neutral-600 tabular-nums">{groupSummary(group)}</p>
            </header>
            <ul className="divide-y divide-neutral-200">
              {group.tasks.map(task => (
                <li key={task.id}>
                  <button
                    type="button"
                    onClick={() => onOpenTask(task)}
                    className="flex w-full flex-col gap-2 p-4 text-left hover:bg-primary-50 focus-visible:outline-2 focus-visible:outline-offset-2 sm:flex-row sm:items-center sm:justify-between"
                  >
                    <span className="min-w-0">
                      <span className="block break-words font-semibold text-neutral-950">{task.label}</span>{' '}
                      <span className="mt-0.5 block text-sm text-neutral-700">{task.employee_name}</span>
                      {task.due_basis && task.task_key !== 'i9_section_2' && (
                        <>
                          {' '}
                          <span className="mt-0.5 block text-xs text-neutral-600">{task.due_basis}</span>
                        </>
                      )}
                    </span>{' '}
                    <span className="flex shrink-0 flex-wrap items-center gap-2 sm:justify-end">
                      <Badge variant={task.due_bucket === 'overdue' ? 'danger' : 'warning'}>{task.due_label}</Badge>{' '}
                      <Badge variant={task.owner_party === 'client' ? 'info' : 'outline'}>{task.owner_party === 'cornerstone' ? firm : task.owner_label}</Badge>{' '}
                      <time className="text-xs font-medium tabular-nums text-neutral-600" dateTime={task.due_on}>
                        {formatHrTaskDueDate(task.due_on, task.due_date_label)}
                      </time>
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </div>

      {busy && <p role="status" className="text-sm text-neutral-600">Loading HR tasks…</p>}
      {cursor && (
        <Button variant="outline" className="w-full sm:w-auto" disabled={busy} onClick={() => void load(cursor)}>
          Load more
        </Button>
      )}
    </div>
  );
}
