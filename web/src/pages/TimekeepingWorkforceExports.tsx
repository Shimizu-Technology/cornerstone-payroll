import { formatDate, formatDateRange } from '@/lib/display-date';
import { useEffect, useMemo, useRef, useState, type ReactElement, type SetStateAction } from 'react';
import { Download } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableFooter, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useCompany } from '@/contexts/CompanyContext';
import { saveBlob } from '@/lib/save-blob';
import {
  ACCESS_ERROR_CODES,
  apiErrorCode,
  apiErrorMessage,
  quickRanges,
  rangeError,
  type DateRange,
} from '@/lib/timekeeping-workforce';
import { useGuamToday } from '@/lib/useGuamToday';
import { formatSecondsAsHours } from '@/services/timekeeping-reviews';
import {
  timekeepingWorkforceExportsApi,
  clientTimekeepingWorkforceExportsApi,
  type TimekeepingWorkforceExportsApi,
  type WorkforceExportKind,
  type WorkforceHoursPreview,
  type WorkforceHoursRow,
  type WorkforceHoursScope,
  type WorkforceHoursTotals,
} from '@/services/timekeeping-workforce-exports';

const MAX_RANGE_DAYS = 62;
const WORKER_COLUMNS = ['Shifts', 'Regular', 'Overtime', 'Worked', 'Approved', 'Waiting', 'Needs a fix'];

const DOWNLOADS: { key: WorkforceExportKind; label: string; note: string }[] = [
  { key: 'hours_summary_pdf', label: 'Hours summary', note: 'PDF, totals by worker' },
  { key: 'timesheet_pdf', label: 'Signable timesheets', note: 'PDF, one per worker with signature lines' },
  { key: 'detailed_csv', label: 'Detailed shifts', note: 'CSV, one row per shift' },
  { key: 'summary_csv', label: 'Summary by worker', note: 'CSV, one row per worker' },
];

type LoadState =
  | { status: 'loading' }
  | { status: 'ready'; preview: WorkforceHoursPreview; scopeKey: string }
  | { status: 'switched_off' }
  | { status: 'denied'; message: string }
  | { status: 'error'; message: string };

interface TimekeepingWorkforceExportsProps {
  audience?: 'staff' | 'supervisor' | 'client';
  exportsApi?: TimekeepingWorkforceExportsApi;
  /** Render inside Review shifts (?tab=report) without a duplicate page <h1> or outer page padding. */
  embedded?: boolean;
}

function SummaryFigure({
  label,
  value,
  note,
  tone = 'default',
}: {
  label: string;
  value: string;
  note?: string;
  tone?: 'default' | 'success';
}): ReactElement {
  return (
    <Card className="min-w-0">
      <CardContent className="min-w-0 pt-4">
        <p className="text-xs font-medium text-neutral-600">{label}</p>
        <p
          className={`mt-0.5 text-2xl font-semibold tabular-nums ${
            tone === 'success' ? 'text-success-700' : 'text-neutral-950'
          }`}
        >
          {value}
        </p>
        {note && <p className="mt-0.5 break-words text-xs text-neutral-600">{note}</p>}
      </CardContent>
    </Card>
  );
}

function figureCells(totals: WorkforceHoursTotals): string[] {
  return [
    String(totals.shift_count), totals.regular_hours, totals.overtime_hours, totals.worked_hours,
    totals.approved_hours, totals.pending_hours, totals.needs_correction_hours,
  ];
}

/**
 * Workforce hours exports (#883): one scope (dates or a pay period, review
 * group, worker) and four downloads the API builds from the same numbers.
 * The API decides every company and review group question; a time
 * supervisor's files never carry pay rates or pay basis. Switching company
 * remounts the page, so no scope, preview or status carries over.
 */
export default function TimekeepingWorkforceExports(props: TimekeepingWorkforceExportsProps = {}): ReactElement {
  const { activeCompanyId } = useCompany();
  return <WorkforceExportsPage key={activeCompanyId ?? 'no-company'} {...props} />;
}

function WorkforceExportsPage({
  audience = 'staff',
  exportsApi = audience === 'client' ? clientTimekeepingWorkforceExportsApi : timekeepingWorkforceExportsApi,
  embedded = false,
}: TimekeepingWorkforceExportsProps): ReactElement {
  const today = useGuamToday();
  const [quickPayPeriods, setQuickPayPeriods] = useState<WorkforceHoursPreview['quick_pay_periods']>(undefined);
  const ranges = useMemo(() => quickRanges(today, quickPayPeriods), [today, quickPayPeriods]);
  const [range, setRange] = useState<DateRange>(() => quickRanges(today).find((option) => option.key === 'last_14')!.range);
  const [pickedKey, setPickedKey] = useState('last_14');
  const [payPeriodId, setPayPeriodId] = useState('');
  const [groupId, setGroupId] = useState('');
  const [employeeId, setEmployeeId] = useState('');
  const [state, setState] = useState<LoadState>({ status: 'loading' });
  const [reviewGroupOptions, setReviewGroupOptions] = useState<{ id: number; name: string }[]>([]);
  const [workerOptions, setWorkerOptions] = useState<{ id: number; name: string }[]>([]);
  const [downloading, setDownloading] = useState<WorkforceExportKind | null>(null);
  // Reserved line under the download buttons, so feedback never moves them (UI-07).
  const [downloadStatus, setDownloadStatus] = useState<{ tone: 'success' | 'error'; message: string } | null>(null);
  const loadSeq = useRef(0);
  // A supervisor's hours open on this pay period, whose dates come with the first answer. Dates they
  // picked before it arrived stay.
  const openingRangeSettledRef = useRef(audience !== 'supervisor');

  // Early in a pay period, "This pay period" and "This week" can be the same dates: only the one picked lights up.
  const sameDates = ranges.filter((option) => option.range.from === range.from && option.range.to === range.to);
  const activeKey = payPeriodId ? undefined : (sameDates.find((option) => option.key === pickedKey) ?? sameDates[0])?.key;

  const invalidRange = payPeriodId ? null : rangeError(range, MAX_RANGE_DAYS);
  const scope = useMemo<WorkforceHoursScope>(() => ({
    from_date: range.from,
    to_date: range.to,
    pay_period_id: payPeriodId ? Number(payPeriodId) : undefined,
    review_group_id: groupId ? Number(groupId) : undefined,
    employee_id: employeeId ? Number(employeeId) : undefined,
  }), [range, payPeriodId, groupId, employeeId]);
  const scopeKey = useMemo(() => JSON.stringify(scope), [scope]);

  useEffect(() => {
    if (invalidRange) {
      // Drop any request still in flight, so it cannot replace the page for dates that are no longer asked for.
      loadSeq.current += 1;
      return;
    }
    const seq = ++loadSeq.current;
    setState((current) => (current.status === 'ready' ? current : { status: 'loading' }));
    exportsApi.preview(scope).then(
      (preview) => {
        if (seq !== loadSeq.current) return;
        setReviewGroupOptions(preview.review_group_options);
        if (preview.quick_pay_periods) setQuickPayPeriods(preview.quick_pay_periods);
        if (!openingRangeSettledRef.current) {
          openingRangeSettledRef.current = true;
          const opening = quickRanges(today, preview.quick_pay_periods).find((option) => option.key === 'this_pay_period');
          if (opening && !rangeError(opening.range, MAX_RANGE_DAYS)) {
            setPickedKey(opening.key);
            if (opening.range.from !== scope.from_date || opening.range.to !== scope.to_date) {
              setRange(opening.range);
              return;
            }
          }
        }
        setState({ status: 'ready', preview, scopeKey });
        if (!scope.employee_id) {
          setWorkerOptions(preview.workers.flatMap((worker) => (worker.employee_id ? [{ id: worker.employee_id, name: worker.name }] : [])));
        }
      },
      (error: unknown) => {
        if (seq !== loadSeq.current) return;
        const code = apiErrorCode(error);
        if (code === 'module_switched_off') setState({ status: 'switched_off' });
        else if (code && ACCESS_ERROR_CODES.has(code)) setState({ status: 'denied', message: apiErrorMessage(error, 'You cannot see hours for this company.') });
        else setState({ status: 'error', message: apiErrorMessage(error, 'Hours did not load. Try again.') });
      },
    );
  }, [exportsApi, scope, scopeKey, invalidRange, today]);

  const pickRange = (next: SetStateAction<DateRange>): void => {
    openingRangeSettledRef.current = true;
    setRange(next);
  };

  const download = async (kind: WorkforceExportKind, label: string): Promise<void> => {
    setDownloading(kind);
    setDownloadStatus(null);
    try {
      const file = await exportsApi.download(kind, scope);
      saveBlob(file.blob, file.filename || `${kind}.${kind.endsWith('_pdf') ? 'pdf' : 'csv'}`);
      setDownloadStatus({ tone: 'success', message: `${label} downloaded.` });
    } catch (error) {
      setDownloadStatus({ tone: 'error', message: apiErrorMessage(error, `${label} did not download. Try again.`) });
    } finally {
      setDownloading(null);
    }
  };

  const title = audience === 'supervisor' ? 'Team hours' : 'Hours exports';
  const hoursDescription = audience === 'supervisor'
    ? 'Hours for the teams you review, in Guam time.'
    : 'Hours for the whole company, including shifts with no team assigned, in Guam time.';
  const heading = embedded ? (
    <div className="rounded-2xl border border-neutral-200 bg-gradient-to-br from-success-50/60 via-white to-primary-50/50 p-4 sm:p-5">
      <h2 className="text-base font-semibold tracking-tight text-neutral-900">
        Period hours &amp; payroll readiness
      </h2>
      <p className="mt-1 text-sm text-neutral-600">
        {hoursDescription} Approved hours are ready for payroll. Paid hours are set when payroll is final.
        All four downloads match these exact totals.
      </p>
    </div>
  ) : (
    <div>
      <h1 className="text-2xl font-semibold">{title}</h1>
      <p className="text-sm text-neutral-600">
        {hoursDescription} Approved hours are ready for payroll. Paid hours are set when payroll is final.
        All four downloads come from the same numbers, so their totals always agree.
      </p>
    </div>
  );

  const pageClass = (space: 'space-y-4' | 'space-y-6') =>
    embedded ? space : audience !== 'supervisor' ? `${space} p-4 sm:p-6 lg:p-8` : space;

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

  const preview = state.status === 'ready' ? state.preview : null;
  const totals = preview?.totals;
  const stillIn = [...new Set((preview?.open_shifts ?? []).map((shift) => shift.worker_name))];
  const missingClockOuts = preview?.rows.filter((row) => row.clock_out_missing) ?? [];
  const missingByWorker = new Map<number, WorkforceHoursRow[]>();
  for (const row of missingClockOuts) {
    const workerRows = missingByWorker.get(row.clock_subject_id);
    if (workerRows) workerRows.push(row);
    else missingByWorker.set(row.clock_subject_id, [row]);
  }
  const countedMissingClockOuts = missingClockOuts.filter((row) => row.counted);
  const estimatedSeconds = countedMissingClockOuts.reduce((sum, row) => sum + row.worked_seconds, 0);
  // The exact-seconds totals round once, so a total can differ by a hundredth from the rows added up: say so beside it.
  const roundingNote = preview?.notes.find((note) => /rounded/i.test(note))?.split(' The seconds columns')[0];
  // The files are built for the scope on screen: hold them while it loads, is invalid or no longer matches the preview.
  const previewIsCurrent = state.status === 'ready' && state.scopeKey === scopeKey;
  const downloadsDisabled = downloading !== null || !previewIsCurrent || !!invalidRange;

  return (
    <div className={pageClass('space-y-6')}>
      {heading}

      <Card>
        <CardContent className="space-y-4 pt-4">
          <div className="grid grid-cols-2 gap-2 sm:flex sm:flex-wrap" aria-label="Quick date ranges">
            {ranges.map((option) => {
              const active = option.key === activeKey;
              return (
                <Button
                  key={option.key}
                  type="button"
                  variant={active ? 'primary' : 'outline'}
                  size="sm"
                  className="min-h-11 shrink-0"
                  aria-pressed={active}
                  onClick={() => { setPayPeriodId(''); setPickedKey(option.key); pickRange(option.range); }}
                >
                  {option.dates ? (
                    <span className="flex flex-col items-start leading-tight">
                      <span>{option.label}</span>
                      <span className={`text-xs font-normal ${active ? 'text-white/85' : 'text-neutral-600'}`}>{option.dates}</span>
                    </span>
                  ) : option.label}
                </Button>
              );
            })}
          </div>
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
            {audience !== 'supervisor' && (preview?.pay_periods.length ?? 0) > 0 && (
              <Select label="Pay period" value={payPeriodId} onChange={(event) => setPayPeriodId(event.target.value)}>
                <option value="">Custom dates</option>
                {preview?.pay_periods.map((period) => (
                  <option key={period.id} value={period.id}>{formatDateRange(period.start_date, period.end_date)}</option>
                ))}
              </Select>
            )}
            <Input
              label="From"
              type="date"
              value={payPeriodId && preview ? preview.scope.from_date : range.from}
              disabled={!!payPeriodId}
              onChange={(event) => { const from = event.target.value; pickRange((current) => ({ ...current, from })); }}
            />
            <Input
              label="To"
              type="date"
              value={payPeriodId && preview ? preview.scope.to_date : range.to}
              disabled={!!payPeriodId}
              onChange={(event) => { const to = event.target.value; pickRange((current) => ({ ...current, to })); }}
            />
            <Select
              label="Team"
              value={groupId}
              onChange={(event) => {
                // A worker picked under one group may not be in the next.
                setGroupId(event.target.value);
                setEmployeeId('');
                setWorkerOptions([]);
              }}
            >
              <option value="">{audience === 'supervisor' ? 'All teams you review' : 'All teams'}</option>
              {reviewGroupOptions.map((group) => <option key={group.id} value={group.id}>{group.name}</option>)}
            </Select>
            <Select label="Worker" value={employeeId} onChange={(event) => setEmployeeId(event.target.value)}>
              <option value="">All workers</option>
              {workerOptions.map((worker) => <option key={worker.id} value={worker.id}>{worker.name}</option>)}
            </Select>
          </div>
          {invalidRange && <p role="alert" className="text-sm text-danger-700">{invalidRange}</p>}
        </CardContent>
      </Card>

      {state.status === 'error' && <Alert tone="error">{state.message}</Alert>}
      {state.status === 'loading' && <p role="status" className="text-sm text-neutral-600">Loading hours…</p>}
      {state.status === 'ready' && !previewIsCurrent && !invalidRange && (
        <p role="status" className="text-sm text-neutral-600">Updating hours…</p>
      )}

      {preview && totals && (
        <>
          {countedMissingClockOuts.length > 0 && (
            <Alert tone="warning">
              {countedMissingClockOuts.length === 1 ? '1 shift is missing a clock-out.' : `${countedMissingClockOuts.length} shifts are missing a clock-out.`}{' '}
              The clock filled in an estimated end time. Check the actual time before approving.
            </Alert>
          )}
          <div data-testid="hours-coverage" className="space-y-1 text-sm text-neutral-700">
            <p className="font-medium text-neutral-900">
              {formatDateRange(preview.scope.from_date, preview.scope.to_date)}
              {preview.scope.to_date === today ? ' (hours so far, through today)' : ''}
            </p>
            {stillIn.length > 0 && (
              <p>Not counted yet: {stillIn.length > 1 ? `${stillIn.slice(0, -1).join(', ')} and ${stillIn[stillIn.length - 1]}` : stillIn[0]} {stillIn.length === 1 ? 'hasn’t' : 'haven’t'} clocked out. Those hours are added after they do.</p>
            )}
          </div>
          <section aria-label="Totals" className="grid grid-cols-2 gap-3 md:grid-cols-4">
            <SummaryFigure
              label="Worked hours"
              value={totals.worked_hours}
              note={estimatedSeconds > 0
                ? `Includes ${formatSecondsAsHours(estimatedSeconds)} of unconfirmed time`
                : `${totals.shift_count} ${totals.shift_count === 1 ? 'shift' : 'shifts'} counted`}
            />
            <SummaryFigure label="Regular" value={totals.regular_hours} />
            <SummaryFigure label="Overtime" value={totals.overtime_hours} note="Denied shifts don’t count toward overtime here, even if they appear in the weekly total in Review shifts." />
            <SummaryFigure
              label="Approved"
              value={totals.approved_hours}
              tone="success"
              note={`Ready for payroll · Waiting ${totals.pending_hours} · Needs a fix ${totals.needs_correction_hours}`}
            />
          </section>

          <Card>
            <CardHeader>
              <CardTitle>Downloads</CardTitle>
              <p className="break-words text-sm text-neutral-600">
                {preview.scope.from_date} to {preview.scope.to_date} · {preview.scope.review_groups.map((group) => group.name).join(', ')}
                {preview.scope.unassigned_included ? `${preview.scope.review_groups.length > 0 ? ', ' : ''}shifts with no team assigned` : ''}.
                Every file shows reference <span className="font-mono">{preview.reference}</span>.
              </p>
            </CardHeader>
            <CardContent>
              <div className="grid gap-3 sm:grid-cols-2">
                {DOWNLOADS.map((item) => (
                  <Button
                    key={item.key}
                    type="button"
                    variant="outline"
                    className="min-h-11 justify-start whitespace-normal text-left"
                    loading={downloading === item.key}
                    disabled={downloadsDisabled}
                    onClick={() => { void download(item.key, item.label); }}
                  >
                    <Download className="mr-2 h-4 w-4 shrink-0" aria-hidden="true" />
                    <span>
                      <span className="block">{item.label}</span>
                      <span className="block text-xs font-normal text-neutral-600">{item.note}</span>
                    </span>
                  </Button>
                ))}
              </div>
              <p
                aria-live="polite"
                className={`mt-3 min-h-5 text-sm ${downloadStatus?.tone === 'error' ? 'text-danger-700' : 'text-success-700'}`}
              >
                {downloadStatus?.message ?? ''}
              </p>
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <CardTitle>By worker</CardTitle>
            </CardHeader>
            <CardContent className="px-0 sm:px-0">
              {preview.workers.length === 0 ? (
                <p className="px-6 text-sm text-neutral-600">No shifts in this scope.</p>
              ) : (
                <Table stickyHeader containerClassName="md:max-h-[32rem]" role="table" className="block md:table">
                  <TableHeader role="rowgroup" className="sr-only md:not-sr-only">
                    <TableRow>
                      <TableHead stickyLeft>Worker</TableHead>
                      {WORKER_COLUMNS.map((label) => (
                        <TableHead key={label} className="text-right">{label}</TableHead>
                      ))}
                    </TableRow>
                  </TableHeader>
                  <TableBody role="rowgroup" className="block space-y-3 px-3 md:table-row-group md:space-y-0 md:px-0">
                    {preview.workers.map((worker) => (
                      <TableRow key={worker.clock_subject_id} role="row" className="grid grid-cols-2 rounded-lg border bg-white md:table-row">
                        <TableCell stickyLeft role="cell" className="col-span-2 whitespace-normal! font-medium [overflow-wrap:anywhere]">
                          {worker.name}
                          {worker.open_shift_count > 0 && (
                            <span className="block text-xs font-normal text-neutral-600">
                              {worker.open_shift_count === 1 ? '1 open shift' : `${worker.open_shift_count} open shifts`}, not counted
                            </span>
                          )}
                          {missingByWorker.get(worker.clock_subject_id)?.map((shift) => (
                            <p key={shift.shift_id} className="text-xs font-medium text-warning-800">
                              {formatDate(shift.work_date)} · Clock-out missing · {shift.counted ? `${formatSecondsAsHours(shift.worked_seconds)} estimated` : 'Denied, not counted'}
                            </p>
                          ))}
                        </TableCell>
                        {figureCells(worker.totals).map((value, index) => (
                          <TableCell key={index} role="cell" className="flex min-w-0 justify-between gap-1 whitespace-normal! text-right tabular-nums md:table-cell">
                            <span className="text-xs text-neutral-600 md:hidden">{WORKER_COLUMNS[index]}</span>
                            {value}
                          </TableCell>
                        ))}
                      </TableRow>
                    ))}
                  </TableBody>
                  <TableFooter role="rowgroup" className="block border-t-0 px-3 pb-3 md:table-footer-group md:px-0 md:pb-0">
                    <TableRow role="row" className="grid grid-cols-2 rounded-lg border bg-neutral-50 md:table-row">
                      <TableCell stickyLeft role="cell" className="col-span-2 whitespace-normal! font-semibold">
                        Total
                        {estimatedSeconds > 0 && <p className="text-xs font-medium text-warning-800">Includes unconfirmed time</p>}
                      </TableCell>
                      {figureCells(totals).map((value, index) => (
                        <TableCell key={index} role="cell" className="flex min-w-0 justify-between gap-1 whitespace-normal! text-right font-semibold tabular-nums md:table-cell">
                          <span className="text-xs font-normal text-neutral-600 md:hidden">{WORKER_COLUMNS[index]}</span>
                          {value}
                        </TableCell>
                      ))}
                    </TableRow>
                  </TableFooter>
                </Table>
              )}
              {roundingNote && (
                <p data-testid="team-hours-rounding-note" className="px-6 pt-3 text-sm text-neutral-600">{roundingNote}</p>
              )}
              {totals.denied_shift_count > 0 && (
                <p className="px-6 pt-3 text-sm text-neutral-600">
                  {totals.denied_shift_count} denied {totals.denied_shift_count === 1 ? 'shift is' : 'shifts are'} listed in the files but not counted ({totals.denied_hours} hours).
                </p>
              )}
            </CardContent>
          </Card>

          <ul className="list-disc space-y-1 pl-5 text-xs text-neutral-600">
            {preview.notes.filter((note) => !/rounded/i.test(note)).map((note) => <li key={note}>{note}</li>)}
          </ul>
        </>
      )}
    </div>
  );
}
