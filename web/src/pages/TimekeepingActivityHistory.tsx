import { useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Download } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useCompany } from '@/contexts/CompanyContext';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { saveBlob } from '@/lib/save-blob';
import {
  ACCESS_ERROR_CODES,
  apiErrorCode,
  apiErrorMessage,
  rangeError,
  shiftDate,
  type DateRange,
} from '@/lib/timekeeping-workforce';
import { formatGuamDateTimeShort } from '@/lib/utils';
import { useGuamToday } from '@/lib/useGuamToday';
import {
  timekeepingActivityHistoryApi,
  clientTimekeepingActivityHistoryApi,
  type ActivityCategory,
  type ActivityEvent,
  type ActivityHistoryFilters,
  type ActivityHistoryPage,
  type TimekeepingActivityHistoryApi,
} from '@/services/timekeeping-activity-history';

const MAX_RANGE_DAYS = 92;
const SEARCH_DELAY_MS = 350;
const ACTIVITY_HISTORY_POLL_MS = 30_000;

type LoadState =
  | { status: 'loading' }
  | { status: 'ready' }
  | { status: 'switched_off' }
  | { status: 'denied'; message: string }
  | { status: 'error'; message: string };

interface TimekeepingActivityHistoryProps {
  audience?: 'staff' | 'supervisor' | 'client';
  historyApi?: TimekeepingActivityHistoryApi;
}

/**
 * Timekeeping activity history (#883): who changed what, searchable and
 * filterable, with the filtered view downloadable as CSV. The API limits a
 * time supervisor to its review groups' shift events and its own downloads.
 * Switching company remounts the page, so no filter, row or cursor carries
 * over.
 */
export default function TimekeepingActivityHistory(props: TimekeepingActivityHistoryProps = {}): ReactElement {
  const { activeCompanyId } = useCompany();
  return <ActivityHistoryPage key={activeCompanyId ?? 'no-company'} {...props} />;
}

function ActivityHistoryPage({
  audience = 'staff',
  historyApi = audience === 'client' ? clientTimekeepingActivityHistoryApi : timekeepingActivityHistoryApi,
}: TimekeepingActivityHistoryProps): ReactElement {
  const today = useGuamToday();
  const [range, setRange] = useState<DateRange>(() => ({ from: shiftDate(today, -13), to: today }));
  const [category, setCategory] = useState('');
  const [actorId, setActorId] = useState('');
  const [employeeId, setEmployeeId] = useState('');
  const [groupId, setGroupId] = useState('');
  const [searchInput, setSearchInput] = useState('');
  const [search, setSearch] = useState('');
  const [state, setState] = useState<LoadState>({ status: 'loading' });
  const [options, setOptions] = useState<ActivityHistoryPage['filters'] | null>(null);
  const [events, setEvents] = useState<ActivityEvent[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  // True while a changed filter reloads: the rows stay on screen, dimmed.
  const [refreshing, setRefreshing] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [moreError, setMoreError] = useState<string | null>(null);
  const [exporting, setExporting] = useState(false);
  // Reserved line beside the download button, so feedback never moves it (UI-07).
  const [exportStatus, setExportStatus] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);
  const loadSeq = useRef(0);
  const hasLoadedMoreRef = useRef(false);

  useEffect(() => {
    const timer = window.setTimeout(() => setSearch(searchInput.trim()), SEARCH_DELAY_MS);
    return () => window.clearTimeout(timer);
  }, [searchInput]);

  const invalidRange = rangeError(range, MAX_RANGE_DAYS);
  const filters = useMemo<ActivityHistoryFilters>(() => ({
    from_date: range.from,
    to_date: range.to,
    category: (category || undefined) as ActivityCategory | undefined,
    actor_user_id: actorId ? Number(actorId) : undefined,
    employee_id: employeeId ? Number(employeeId) : undefined,
    review_group_id: groupId ? Number(groupId) : undefined,
    q: search || undefined,
  }), [range, category, actorId, employeeId, groupId, search]);

  useEffect(() => {
    if (invalidRange) {
      // Drop anything still in flight for dates that are no longer asked for.
      loadSeq.current += 1;
      hasLoadedMoreRef.current = false;
      setRefreshing(false);
      setLoadingMore(false);
      setNextCursor(null);
      return;
    }
    const seq = ++loadSeq.current;
    hasLoadedMoreRef.current = false;
    setState((current) => (current.status === 'ready' ? current : { status: 'loading' }));
    setRefreshing(true);
    // A load-more for the previous filters can no longer land, so it can no longer be "loading".
    setLoadingMore(false);
    setMoreError(null);
    historyApi.list(filters).then(
      (page) => {
        if (seq !== loadSeq.current) return;
        if (page.filters) {
          setOptions(page.filters);
          if (filters.actor_user_id && !page.filters.actors.some((a) => a.id === filters.actor_user_id)) setActorId('');
          if (filters.employee_id && !page.filters.workers.some((w) => w.id === filters.employee_id)) setEmployeeId('');
        }
        setEvents(page.events);
        setNextCursor(page.pagination.next_cursor);
        setState({ status: 'ready' });
        setRefreshing(false);
      },
      (error: unknown) => {
        if (seq !== loadSeq.current) return;
        setRefreshing(false);
        const code = apiErrorCode(error);
        if (code === 'module_switched_off') setState({ status: 'switched_off' });
        else if (code && ACCESS_ERROR_CODES.has(code)) setState({ status: 'denied', message: apiErrorMessage(error, 'You cannot see this activity.') });
        else setState({ status: 'error', message: apiErrorMessage(error, 'The activity history did not load. Try again.') });
      },
    );
  }, [historyApi, filters, invalidRange]);

  const loadMore = async (): Promise<void> => {
    if (!nextCursor) return;
    const seq = loadSeq.current;
    setLoadingMore(true);
    setMoreError(null);
    try {
      const page = await historyApi.list(filters, nextCursor);
      if (seq !== loadSeq.current) return;
      hasLoadedMoreRef.current = true;
      setEvents((current) => [...current, ...page.events]);
      setNextCursor(page.pagination.next_cursor);
    } catch (error) {
      if (seq === loadSeq.current) setMoreError(apiErrorMessage(error, 'More activity did not load. Try again.'));
    } finally {
      if (seq === loadSeq.current) setLoadingMore(false);
    }
  };

  const filtersResetKey = JSON.stringify(filters);
  useLiveRefresh({
    intervalMs: ACTIVITY_HISTORY_POLL_MS,
    enabled: state.status === 'ready' && !invalidRange,
    paused: refreshing || loadingMore || exporting || searchInput.trim() !== search,
    resetKey: filtersResetKey,
    onRefresh: async (signal) => {
      const seq = loadSeq.current;
      const page = await historyApi.list(filters);
      if (signal.aborted || seq !== loadSeq.current) return;
      if (page.filters) {
        setOptions(page.filters);
      }
      if (hasLoadedMoreRef.current) {
        setEvents((current) => {
          const incomingIds = new Set(page.events.map((item) => item.id));
          const older = current.filter((item) => !incomingIds.has(item.id));
          return [...page.events, ...older];
        });
      } else {
        setEvents(page.events);
        setNextCursor(page.pagination.next_cursor);
      }
    },
  });

  const exportCsv = async (): Promise<void> => {
    setExporting(true);
    setExportStatus(null);
    try {
      const file = await historyApi.exportCsv(filters);
      saveBlob(file.blob, file.filename || `timekeeping-activity-${filters.from_date}-to-${filters.to_date}.csv`);
      setExportStatus({ tone: 'success', message: 'Activity CSV downloaded.' });
    } catch (error) {
      setExportStatus({ tone: 'error', message: apiErrorMessage(error, 'The CSV did not download. Try again.') });
    } finally {
      setExporting(false);
    }
  };

  const heading = (
    <div>
      <h1 className="text-2xl font-semibold">Activity history</h1>
      <p className="text-sm text-neutral-600">
        Every clock, break, correction, review and exception{audience !== 'supervisor' ? ', kiosk lock and access change' : ''} for {audience !== 'supervisor' ? 'the whole company' : 'the people whose time you approve'}, and who made it. Times are Pacific/Guam.
      </p>
    </div>
  );

  const pageClass = (space: 'space-y-4' | 'space-y-6') => (audience !== 'supervisor' ? `${space} p-4 sm:p-6 lg:p-8` : space);

  if (state.status === 'switched_off') {
    return (
      <div className={pageClass('space-y-4')}>
        {heading}
        <Alert tone="warning">
          {audience === 'supervisor' ? 'Team time is not switched on for this company yet.' : 'The phone clock is switched off for this company.'}
        </Alert>
      </div>
    );
  }
  if (state.status === 'denied') {
    return (
      <div className={pageClass('space-y-4')}>
        {heading}
        <Alert tone="error">{state.message}</Alert>
      </div>
    );
  }

  return (
    <div className={pageClass('space-y-6')}>
      {heading}

      <Card>
        <CardContent className="space-y-4 pt-4">
          <Input
            label="Search"
            type="search"
            value={searchInput}
            maxLength={100}
            placeholder="Name, reason or action"
            onChange={(event) => setSearchInput(event.target.value)}
          />
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
            <Input label="From" type="date" value={range.from} onChange={(event) => setRange((current) => ({ ...current, from: event.target.value }))} />
            <Input label="To" type="date" value={range.to} onChange={(event) => setRange((current) => ({ ...current, to: event.target.value }))} />
            <Select label="What changed" value={category} onChange={(event) => setCategory(event.target.value)}>
              <option value="">Everything</option>
              {options?.categories.map((item) => <option key={item.key} value={item.key}>{item.label}</option>)}
            </Select>
            <Select label="Who made it" value={actorId} onChange={(event) => setActorId(event.target.value)}>
              <option value="">Anyone</option>
              {options?.actors.map((actor) => <option key={actor.id} value={actor.id}>{actor.name}</option>)}
            </Select>
            <Select label="Worker" value={employeeId} onChange={(event) => setEmployeeId(event.target.value)}>
              <option value="">All workers</option>
              {options?.workers.map((worker) => <option key={worker.id} value={worker.id}>{worker.name}</option>)}
            </Select>
            <Select label="Review group" value={groupId} onChange={(event) => setGroupId(event.target.value)}>
              <option value="">{audience === 'supervisor' ? 'All my review groups' : 'All review groups'}</option>
              {options?.review_groups.map((group) => <option key={group.id} value={group.id}>{group.name}</option>)}
            </Select>
          </div>
          {invalidRange && <p role="alert" className="text-sm text-danger-700">{invalidRange}</p>}
          <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
            <Button
              type="button"
              variant="outline"
              className="min-h-11"
              loading={exporting}
              disabled={exporting || refreshing || !!invalidRange || state.status !== 'ready'}
              onClick={() => { void exportCsv(); }}
            >
              <Download className="mr-2 h-4 w-4" aria-hidden="true" />
              Download this view (CSV)
            </Button>
            <p aria-live="polite" className={`min-h-5 text-sm ${exportStatus?.tone === 'error' ? 'text-danger-700' : 'text-success-700'}`}>
              {exportStatus?.message ?? ''}
            </p>
          </div>
        </CardContent>
      </Card>

      {state.status === 'error' && <Alert tone="error">{state.message}</Alert>}
      {state.status === 'loading' && <p role="status" className="text-sm text-neutral-600">Loading activity…</p>}

      {state.status === 'ready' && (
        <Card aria-busy={refreshing}>
          <CardContent className={`px-0 pt-0 transition-opacity sm:px-0 ${refreshing ? 'opacity-60' : ''}`}>
            {events.length === 0 ? (
              <p className="px-6 py-6 text-sm text-neutral-600">No activity matches these filters.</p>
            ) : (
              <Table stickyHeader containerClassName="max-h-[40rem]" className="[&_th]:px-4 [&_td]:px-4 [&_td]:whitespace-normal [&_td:first-child]:whitespace-nowrap">
                <TableHeader>
                  <TableRow>
                    <TableHead stickyLeft>When</TableHead>
                    <TableHead>What happened</TableHead>
                    <TableHead>Who</TableHead>
                    <TableHead>Worker</TableHead>
                    <TableHead>Review group</TableHead>
                    <TableHead>Details</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {events.map((event) => (
                    <TableRow key={event.id} className="bg-white">
                      <TableCell stickyLeft className="tabular-nums">{formatGuamDateTimeShort(event.occurred_at)}</TableCell>
                      <TableCell>
                        <span className="block font-medium text-neutral-950">{event.action_label}</span>
                        <span className="block text-xs text-neutral-600">
                          {event.category_label}{event.channel_label ? ` · ${event.channel_label}` : ''}
                        </span>
                      </TableCell>
                      <TableCell>{event.actor.name}</TableCell>
                      <TableCell>{event.worker?.name ?? '—'}</TableCell>
                      <TableCell>{event.review_group?.name ?? '—'}</TableCell>
                      <TableCell className="min-w-[14rem] max-w-[28rem] break-words text-neutral-700">{event.detail ?? ''}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )}
            {(nextCursor || moreError) && (
              <div className="flex flex-col items-center gap-2 border-t border-neutral-200 px-4 py-4">
                <Button type="button" variant="outline" className="min-h-11" loading={loadingMore} disabled={refreshing} onClick={() => { void loadMore(); }}>
                  {moreError ? 'Try again' : 'Load more activity'}
                </Button>
                {/* Reserved line below the button, so an error never pushes it down (UI-07). */}
                <p role={moreError ? 'alert' : undefined} className="min-h-5 text-sm text-danger-700">{moreError ?? ''}</p>
              </div>
            )}
          </CardContent>
        </Card>
      )}
    </div>
  );
}
