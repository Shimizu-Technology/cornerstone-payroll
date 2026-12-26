import { Fragment, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router';
import { AlertTriangle, ChevronDown, ChevronRight, Download, FileText, History, Loader2, Pencil, RefreshCw } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { ShortLunchNote } from '@/components/timekeeping/ShortLunchNote';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { controlClassName } from '@/components/ui/field-styles';
import { WorkLinesCorrectionForm, type CorrectionSubmit } from '@/components/timekeeping/WorkLinesCorrection';
import { EXPORT_CONFIRM_LABEL, EXPORT_CONFIRM_MISSING, errorText } from '@/lib/work-line-corrections';
import { ApiError } from '@/services/api';
import {
  timekeepingHoursReportApi,
  type ExportKind,
  type HoursFlag,
  type HoursReportPayload,
  type HoursReportWorkspace,
  type HoursRow,
  type HoursSums,
  type HoursTarget,
  type PeriodChoice,
  type SavedExport,
} from '@/services/timekeeping-hours-report';
import { durationLabel, parseCatalog, type WorkChoiceCatalog, type WorkRules } from '@/lib/work-lines';
import { saveBlob } from '@/lib/save-blob';
import { cn } from '@/lib/utils';

type View = 'overview' | 'people' | 'daily' | 'review';
type ReviewFilter = 'all' | HoursFlag;

const VIEWS: View[] = ['overview', 'people', 'daily', 'review'];
const FLAG_FILTERS: HoursFlag[] = ['uncategorized', 'client_less', 'overlapping', 'unresolved'];
const REASON_LABELS: Record<string, string> = {
  pending_review: 'Waiting for shift review',
  needs_correction: 'Shift review asked for a correction',
  missing_details: 'Missing a required client, category or task',
  split_total_changed: 'Session time changed after it was split',
  day_log_pending: 'Log my day waiting for review',
  open_session: 'Clock session still open',
  clock_overlap: 'Clock sessions overlap',
  day_log_and_clock: 'Log my day on a day with clock sessions',
  repeated_day_log: 'More than one Log my day that day',
  over_24_hours: 'More than 24 hours recorded that day',
};
const NEW_TIME_LABELS: Array<{ key: keyof NonNullable<SavedExport['status']>['new_time']; one: string; many: string }> = [
  { key: 'clock_sessions', one: 'clock session closed', many: 'clock sessions closed' },
  { key: 'recovered_sessions', one: 'session recovered', many: 'sessions recovered' },
  { key: 'open_sessions', one: 'session opened', many: 'sessions opened' },
  { key: 'worker_splits', one: 'session split by its worker', many: 'sessions split by their workers' },
  { key: 'day_logs', one: 'Log my day', many: 'Log my day entries' },
  { key: 'time_only_entries', one: 'time-for-costing entry', many: 'time-for-costing entries' },
];
const SOURCE_LABELS = { clock: 'Clock session', day_log: 'Log my day', time_only: 'Time for costing' } as const;
const EXPORT_BUTTONS: Array<{ kind: Exclude<ExportKind, 'timesheet_pdf'>; label: string }> = [
  { kind: 'payroll_hours_pdf', label: 'Payroll-hours PDF' },
  { kind: 'detail_csv', label: 'Detailed CSV' },
  { kind: 'summary_csv', label: 'Summary CSV' },
];

function dayLabel(isoDay: string): string {
  const [year, month, day] = isoDay.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' })
    .format(new Date(Date.UTC(year, month - 1, day)));
}

function timeLabel(iso: string): string {
  return new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone: 'Pacific/Guam' })
    .format(new Date(iso));
}

function signedHours(sums: { minutes: number; hours: string }): string {
  return sums.minutes > 0 ? `+${sums.hours}` : sums.hours;
}

function rowAllocation(row: HoursRow): string {
  if (row.source === 'time_only') return row.description ?? 'Time for costing';
  return [row.client?.name ?? 'No client', row.category?.name ?? 'No category', row.task?.name].filter(Boolean).join(' · ');
}

function choiceFromParams(params: URLSearchParams): PeriodChoice {
  const from = params.get('from') ?? undefined;
  const to = params.get('to') ?? undefined;
  if (from || to) return { from, to };
  const period = params.get('period') ?? undefined;
  return period ? { period } : {};
}

function StatusAmounts({ sums, statuses }: { sums: HoursSums; statuses: HoursReportPayload['statuses'] }) {
  return (
    <>
      {statuses.map((status) => <td key={status.key} className="px-3 py-2 text-right tabular-nums">{sums.by_status[status.key]?.hours ?? '0.00'}</td>)}
    </>
  );
}

function FlagBadges({ flags, labels }: { flags: HoursFlag[]; labels: Record<HoursFlag, string> }) {
  if (flags.length === 0) return null;
  return <span className="flex flex-wrap gap-1">{flags.map((flag) => <Badge key={flag} variant="warning">{labels[flag]}</Badge>)}</span>;
}

/** Pay period or custom dates. Changes are kept in the address, so a reload or the back button keeps them. */
function PeriodPicker({ workspace, choice, onChoose, onRefresh, refreshing }: {
  workspace: HoursReportWorkspace; choice: PeriodChoice; onChoose: (choice: PeriodChoice) => void; onRefresh: () => void; refreshing: boolean;
}) {
  const custom = workspace.period.source === 'custom';
  const [from, setFrom] = useState(choice.from ?? workspace.period.start_date);
  const [to, setTo] = useState(choice.to ?? workspace.period.end_date);
  useEffect(() => { setFrom(workspace.period.start_date); setTo(workspace.period.end_date); }, [workspace.period.start_date, workspace.period.end_date]);
  const invalid = !from || !to || from > to;

  return (
    <div className="flex flex-col gap-3 text-sm lg:flex-row lg:items-end">
      <label className="font-medium text-neutral-800">Pay period
        <select className={controlClassName('mt-1 min-w-64')} value={custom ? '' : workspace.period.key}
          onChange={(event) => { if (event.target.value) onChoose({ period: event.target.value }); }}>
          {custom && <option value="">Custom dates</option>}
          {workspace.periods.map((period) => (
            <option key={period.key} value={period.key}>{period.label} · {period.source_label}{period.current ? ' (current)' : ''}</option>
          ))}
        </select>
      </label>
      <form className="flex flex-wrap items-end gap-3" aria-label="Custom dates" onSubmit={(event) => { event.preventDefault(); if (!invalid) onChoose({ from, to }); }}>
        <label className="font-medium text-neutral-800">From
          <input type="date" className={controlClassName('mt-1')} value={from} max={to || undefined} onChange={(event) => setFrom(event.target.value)} />
        </label>
        <label className="font-medium text-neutral-800">To
          <input type="date" className={controlClassName('mt-1')} value={to} min={from || undefined} onChange={(event) => setTo(event.target.value)} />
        </label>
        <Button type="submit" size="sm" variant="outline" disabled={invalid}>Use these dates</Button>
      </form>
      {/* The label never changes, so the button keeps its width while it loads. */}
      <Button type="button" size="sm" variant="ghost" onClick={onRefresh} disabled={refreshing} aria-busy={refreshing}>
        <RefreshCw aria-hidden="true" className={cn('mr-1 size-4', refreshing && 'animate-spin')} />
        Refresh
        <span className="sr-only" role="status">{refreshing ? 'Refreshing' : ''}</span>
      </Button>
    </div>
  );
}

function Metric({ label, value, detail, tone }: { label: string; value: string; detail?: string; tone?: 'warning' }) {
  return (
    <div className={cn('rounded-xl border p-3', tone === 'warning' ? 'border-warning-200 bg-warning-50' : 'border-neutral-200 bg-white')}>
      <p className="text-xs font-medium text-neutral-600">{label}</p>
      <p className="mt-1 text-xl font-semibold tabular-nums">{value}</p>
      {detail && <p className="mt-0.5 text-xs text-neutral-600">{detail}</p>}
    </div>
  );
}

function Overview({ report, onFlag }: { report: HoursReportPayload; onFlag: (flag: HoursFlag) => void }) {
  const breakdown = (title: string, rows: HoursReportPayload['clients']) => (
    <section aria-label={title}>
      <h3 className="mb-2 font-semibold">{title}</h3>
      {rows.length === 0 ? <p className="text-sm text-neutral-600">No hours in this period.</p> : (
        <div className="overflow-x-auto rounded-xl border">
          <table className="w-full min-w-[36rem] text-sm">
            <thead className="sticky top-0 z-20 bg-neutral-50 text-left text-xs text-neutral-600">
              <tr><th className="sticky left-0 z-20 bg-neutral-50 px-3 py-2">Name</th><th className="px-3 py-2 text-right">Hours</th>
                {report.statuses.map((status) => <th key={status.key} className="px-3 py-2 text-right">{status.label}</th>)}</tr>
            </thead>
            <tbody className="divide-y">
              {rows.map((row) => (
                <tr key={row.name}>
                  <th scope="row" className="sticky left-0 z-10 bg-white px-3 py-2 text-left font-medium [overflow-wrap:anywhere]">{row.name}</th>
                  <td className="px-3 py-2 text-right font-semibold tabular-nums">{row.hours}</td>
                  <StatusAmounts sums={row} statuses={report.statuses} />
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );

  return (
    <div className="space-y-6">
      <section aria-label="Data quality">
        <h3 className="mb-2 font-semibold">Data quality</h3>
        <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
          {report.flags.map((flag) => {
            const value = report.totals.by_flag[flag.key];
            return (
              <button key={flag.key} type="button" onClick={() => onFlag(flag.key)}
                className="min-h-11 rounded-xl border border-neutral-200 bg-white p-3 text-left hover:border-warning-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500">
                <span className="flex items-center justify-between gap-2">
                  <span className="font-semibold">{flag.label}</span>
                  <span className="text-xl font-semibold tabular-nums">{value.count}</span>
                </span>
                <span className="mt-1 block text-xs text-neutral-600">{flag.note}</span>
              </button>
            );
          })}
        </div>
      </section>
      {breakdown('Hours by client', report.clients)}
      {breakdown('Hours by category', report.categories)}
    </div>
  );
}

function People({ report, onTimesheet, exporting }: { report: HoursReportPayload; onTimesheet: (personKey: string) => void; exporting: string | null }) {
  const [open, setOpen] = useState<string | null>(null);
  const flagLabels = Object.fromEntries(report.flags.map((flag) => [flag.key, flag.label])) as Record<HoursFlag, string>;
  if (report.people.length === 0) return <p className="text-sm text-neutral-600">No one has hours in this period.</p>;

  return (
    <div className="overflow-x-auto rounded-xl border">
      <table className="w-full min-w-[48rem] text-sm">
        <thead className="sticky top-0 z-20 bg-neutral-50 text-left text-xs text-neutral-600">
          <tr>
            <th className="sticky left-0 z-20 bg-neutral-50 px-3 py-2">Person</th>
            <th className="px-3 py-2 text-right">Days</th>
            <th className="px-3 py-2 text-right">Hours</th>
            {report.statuses.map((status) => <th key={status.key} className="px-3 py-2 text-right">{status.label}</th>)}
            <th className="px-3 py-2">Timesheet</th>
          </tr>
        </thead>
        <tbody className="divide-y">
          {report.people.map((person) => {
            const flagged = Object.values(person.by_flag).reduce((sum, value) => sum + value.count, 0);
            const rows = report.rows.filter((row) => row.person.key === person.key);
            const expanded = open === person.key;
            return (
              <Fragment key={person.key}>
                <tr>
                  <th scope="row" className="sticky left-0 z-10 bg-white px-3 py-2 text-left font-medium">
                    <button type="button" className="flex min-h-11 items-center gap-1 text-left" aria-expanded={expanded}
                      onClick={() => setOpen(expanded ? null : person.key)}>
                      {expanded ? <ChevronDown aria-hidden="true" className="size-4" /> : <ChevronRight aria-hidden="true" className="size-4" />}
                      <span className="[overflow-wrap:anywhere]">{person.name}</span>
                    </button>
                    {person.kind === 'time_only' && <span className="block text-xs font-normal text-neutral-600">Time for costing, not paid time</span>}
                    {flagged > 0 && <span className="block text-xs font-normal text-warning-800">{flagged} flagged</span>}
                  </th>
                  <td className="px-3 py-2 text-right tabular-nums">{person.days}</td>
                  <td className="px-3 py-2 text-right font-semibold tabular-nums">{person.hours}</td>
                  <StatusAmounts sums={person} statuses={report.statuses} />
                  <td className="px-3 py-2">
                    <Button type="button" size="sm" variant="outline" disabled={exporting !== null} onClick={() => onTimesheet(person.key)}
                      aria-label={`Download timesheet PDF for ${person.name}`}>
                      <FileText aria-hidden="true" className="mr-1 size-4" /> PDF
                    </Button>
                  </td>
                </tr>
                {expanded && (
                  <tr>
                    <td colSpan={4 + report.statuses.length} className="bg-neutral-50 px-3 py-2">
                      <ul className="divide-y text-sm" aria-label={`${person.name}'s time`}>
                        {rows.map((row) => (
                          <li key={row.key} className="flex flex-wrap items-start justify-between gap-2 py-2">
                            <span className="min-w-0">
                              <span className="font-medium">{dayLabel(row.work_date)}</span> · {SOURCE_LABELS[row.source]} · {row.status === 'submitted' ? 'Time for costing' : report.statuses.find((status) => status.key === row.status)?.label}
                              <span className="block text-neutral-600 [overflow-wrap:anywhere]">{rowAllocation(row)}</span>
                              <FlagBadges flags={row.flags} labels={flagLabels} />
                            </span>
                            <span className="font-semibold tabular-nums">{durationLabel(row.minutes)}</span>
                          </li>
                        ))}
                      </ul>
                    </td>
                  </tr>
                )}
              </Fragment>
            );
          })}
          <tr className="bg-success-50 font-semibold">
            <th scope="row" className="sticky left-0 z-10 bg-success-50 px-3 py-2 text-left">Total</th>
            <td className="px-3 py-2" />
            <td className="px-3 py-2 text-right tabular-nums">{report.totals.hours}</td>
            <StatusAmounts sums={report.totals} statuses={report.statuses} />
            <td className="px-3 py-2" />
          </tr>
        </tbody>
      </table>
    </div>
  );
}

function Daily({ report }: { report: HoursReportPayload }) {
  const flagLabels = Object.fromEntries(report.flags.map((flag) => [flag.key, flag.label])) as Record<HoursFlag, string>;
  if (report.daily.length === 0) return <p className="text-sm text-neutral-600">No hours in this period.</p>;
  return (
    <ul className="space-y-3" aria-label="Hours by day">
      {report.daily.map((day) => (
        <li key={day.date} className="rounded-xl border p-3">
          <div className="flex flex-wrap items-baseline justify-between gap-2">
            <h3 className="font-semibold">{dayLabel(day.date)}</h3>
            <p className="text-sm tabular-nums"><span className="font-semibold">{day.hours} h</span>{day.flagged_count > 0 && <span className="text-warning-800"> · {day.flagged_count} flagged</span>}</p>
          </div>
          <ul className="mt-2 divide-y text-sm">
            {day.people.map((person) => (
              <li key={person.key} className="flex flex-wrap items-start justify-between gap-2 py-1.5">
                <span className="min-w-0 [overflow-wrap:anywhere]">{person.name} <FlagBadges flags={person.flags} labels={flagLabels} /></span>
                <span className="font-semibold tabular-nums">{person.hours} h</span>
              </li>
            ))}
          </ul>
        </li>
      ))}
    </ul>
  );
}

function ReviewItem({ target, rows, report, catalog, rules, onCorrected, onConflict }: {
  target: HoursTarget | null; rows: HoursRow[]; report: HoursReportPayload; catalog: WorkChoiceCatalog | null; rules: WorkRules;
  onCorrected: (message: string) => void; onConflict: () => void;
}) {
  const [open, setOpen] = useState(false);
  const first = rows[0];
  const flags = Array.from(new Set(rows.flatMap((row) => row.flags)));
  const reasons = Array.from(new Set(rows.flatMap((row) => [...row.reasons, ...row.overlap_reasons])));
  const flagLabels = Object.fromEntries(report.flags.map((flag) => [flag.key, flag.label])) as Record<HoursFlag, string>;
  const flaggedMinutes = rows.reduce((sum, row) => sum + row.minutes, 0);
  // The whole session or day log, so a flag on one line never reads as the session's total.
  const sessionMinutes = target?.total_minutes ?? flaggedMinutes;
  const clockIssue = reasons.some((reason) => ['pending_review', 'needs_correction', 'clock_overlap'].includes(reason));
  const canCorrect = Boolean(target && catalog && !target.self_review_blocked);

  async function save(body: CorrectionSubmit, confirmed: boolean) {
    if (!target) return;
    await timekeepingHoursReportApi.correct({
      ...body, target_kind: target.kind, target_id: (target.kind === 'shift' ? target.shift_id : target.work_log_id) ?? '',
      expected_version: target.version, export_acknowledged: confirmed,
    });
  }

  return (
    <li className="py-3" data-testid={`review-${first.target_key ?? first.key}`}>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0">
          <p className="font-semibold">{first.person.name} · {dayLabel(first.work_date)}</p>
          <p className="text-sm text-neutral-600">
            {SOURCE_LABELS[first.source]} · {durationLabel(sessionMinutes)}
            {flaggedMinutes !== sessionMinutes && <> · {durationLabel(flaggedMinutes)} flagged</>}
          </p>
          <div className="mt-1"><FlagBadges flags={flags} labels={flagLabels} /></div>
          {reasons.length > 0 && <p className="mt-1 text-sm text-neutral-700">{reasons.map((reason) => REASON_LABELS[reason] ?? reason).join('. ')}.</p>}
          {target?.covered_by_export && (
            <p className="mt-1 flex items-center gap-1 text-sm text-warning-800"><AlertTriangle aria-hidden="true" className="size-4" /> In a saved export</p>
          )}
          {target?.self_review_blocked && <p className="text-sm text-neutral-600">This is your own time, so someone else has to correct it.</p>}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          {clockIssue && first.source === 'clock' && (
            <Link to="../timekeeping-review" relative="path" className="inline-flex min-h-9 items-center rounded-lg px-3 text-sm font-medium text-primary-700 hover:bg-primary-50">
              Open shift review
            </Link>
          )}
          {canCorrect && (
            <Button type="button" size="sm" variant="outline" onClick={() => setOpen((value) => !value)} aria-expanded={open}>
              <Pencil aria-hidden="true" className="mr-1 size-4" />
              {open ? 'Close' : 'Correct'}
            </Button>
          )}
        </div>
      </div>
      <ul className="mt-2 divide-y text-sm">
        {rows.map((row) => (
          <li key={row.key} className="flex items-start justify-between gap-3 py-1">
            <span className="min-w-0 [overflow-wrap:anywhere]">{rowAllocation(row)}</span>
            <span className="shrink-0 font-semibold tabular-nums">{durationLabel(row.minutes)}</span>
          </li>
        ))}
      </ul>
      {open && target && catalog && (
        <WorkLinesCorrectionForm label={`Correct ${target.person.name} on ${target.work_date}`} lines={target.lines} workDate={target.work_date}
          totalMinutes={target.total_minutes} catalog={catalog} rules={rules} save={save} onConflict={onConflict}
          onDone={() => { setOpen(false); onCorrected(`Corrected ${target.person.name}'s time for ${dayLabel(target.work_date)}.`); }}
          confirm={target.covered_by_export ? { label: EXPORT_CONFIRM_LABEL, missing: EXPORT_CONFIRM_MISSING } : undefined}>
          {target.covered_by_export && (
            <Alert tone="warning">This time is in a saved export. Your correction and reason will be listed against it so its new totals can be explained.</Alert>
          )}
        </WorkLinesCorrectionForm>
      )}
    </li>
  );
}

function Review({ report, filter, onFilter, catalog, rules, onCorrected, onConflict }: {
  report: HoursReportPayload; filter: ReviewFilter; onFilter: (filter: ReviewFilter) => void; catalog: WorkChoiceCatalog | null; rules: WorkRules;
  onCorrected: (message: string) => void; onConflict: () => void;
}) {
  const flagged = report.rows.filter((row) => row.flags.length > 0 && (filter === 'all' || row.flags.includes(filter)));
  // One item per session or day log, so a correction covers all of its lines.
  const groups = useMemo(() => {
    const map = new Map<string, HoursRow[]>();
    flagged.forEach((row) => {
      const key = row.target_key ?? row.key;
      map.set(key, [...(map.get(key) ?? []), row]);
    });
    return Array.from(map.entries());
  }, [flagged]);
  const showOpen = filter === 'all' || filter === 'unresolved';
  // Short unpaid lunches are a note, not a flag: they never change the time or the export.
  const shortLunches = filter === 'all'
    ? Object.values(report.targets).flatMap((target) => (target.short_lunches ?? []).map((lunch) => ({ target, lunch })))
      .sort((a, b) => a.lunch.started_at.localeCompare(b.lunch.started_at))
    : [];
  const chips: Array<{ key: ReviewFilter; label: string; count: number }> = [
    { key: 'all', label: 'All flags', count: report.rows.filter((row) => row.flags.length > 0).length + report.open_sessions.length },
    ...report.flags.map((flag) => ({ key: flag.key as ReviewFilter, label: flag.label, count: report.totals.by_flag[flag.key].count })),
  ];

  return (
    <div className="space-y-4">
      <div role="group" aria-label="Show flags" className="-mx-1 flex gap-2 overflow-x-auto px-1 pb-1" data-scroll-row>
        {chips.map((chip) => (
          <button key={chip.key} type="button" aria-pressed={filter === chip.key} onClick={() => onFilter(chip.key)}
            className={cn('min-h-11 shrink-0 rounded-full border px-4 text-sm font-medium',
              filter === chip.key ? 'border-primary-600 bg-primary-50 text-primary-800' : 'border-neutral-300 bg-white text-neutral-700')}>
            {chip.label} <span className="tabular-nums">({chip.count})</span>
          </button>
        ))}
      </div>
      {showOpen && report.open_sessions.length > 0 && (
        <section aria-label="Open sessions" className="rounded-xl border border-warning-200 bg-warning-50 p-3 text-sm">
          <h3 className="font-semibold">Open clock sessions (not counted)</h3>
          <ul className="mt-1 space-y-1">
            {report.open_sessions.map((session) => (
              <li key={session.key} className="flex flex-wrap items-center justify-between gap-2">
                <span>{session.person.name} · clocked in {timeLabel(session.clocked_in_at)}</span>
                <Link to="../timekeeping-review" relative="path" className="font-medium text-primary-700">Open shift review</Link>
              </li>
            ))}
          </ul>
        </section>
      )}
      {shortLunches.length > 0 && (
        <section aria-label="Short lunches" className="space-y-2">
          <h3 className="text-sm font-semibold">Short lunches</h3>
          <ul className="space-y-2">
            {shortLunches.map(({ target, lunch }) => (
              <li key={lunch.break_id}>
                <ShortLunchNote
                  lunch={lunch}
                  prefix={`${target.person.name} · ${dayLabel(lunch.work_date)}`}
                  canMarkPaid={!target.self_review_blocked}
                >
                  <Link
                    to="../timekeeping-review"
                    relative="path"
                    aria-label={`Open shift review for ${target.person.name}, ${dayLabel(lunch.work_date)}`}
                    className="inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-medium text-primary-700 hover:bg-primary-50"
                  >
                    Open shift review
                  </Link>
                </ShortLunchNote>
              </li>
            ))}
          </ul>
        </section>
      )}
      {groups.length === 0 && !(showOpen && report.open_sessions.length > 0) ? (
        <p className="text-sm text-neutral-600">Nothing flagged here. The recorded time has a client and category, doesn&apos;t overlap, and is settled.</p>
      ) : (
        <ul className="divide-y" aria-label="Flagged time">
          {groups.map(([key, rows]) => (
            <ReviewItem key={key} target={rows[0].target_key ? report.targets[rows[0].target_key] ?? null : null} rows={rows} report={report}
              catalog={catalog} rules={rules} onCorrected={onCorrected} onConflict={onConflict} />
          ))}
        </ul>
      )}
    </div>
  );
}

function ExportStatusDetail({ saved }: { saved: SavedExport }) {
  const status = saved.status;
  if (!status) return null;
  if (!status.stale) return <p className="text-sm text-success-800">Matches the current time for this period.</p>;
  const newTime = status.new_time;
  const added = NEW_TIME_LABELS.filter(({ key }) => (newTime[key] ?? 0) > 0)
    .map(({ key, one, many }) => `${newTime[key]} ${newTime[key] === 1 ? one : many}`);
  return (
    <div className="mt-2 space-y-2 rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm">
      <p>
        Saved {status.saved_totals.hours} h, now {status.current_totals.hours} h
        {status.delta.minutes !== 0 && <> ({signedHours(status.delta)} h)</>}.
        {status.delta.minutes === 0 && ' The total is the same, but the time behind it changed.'}
      </p>
      {status.changes.length > 0 && (
        <ul className="space-y-1" aria-label={`Changes after ${saved.reference}`}>
          {status.changes.map((change, index) => (
            <li key={`${change.kind}-${change.at}-${index}`}>
              <span className="font-medium">{change.label}</span>{change.person && <> for {change.person}</>}{change.work_date && <> on {dayLabel(change.work_date)}</>}
              {' '}by {change.actor ?? 'someone'}, {timeLabel(change.at)}{change.reason && <>: “{change.reason}”</>}
            </li>
          ))}
        </ul>
      )}
      {status.changes_truncated && <p>More changes were made than are listed here.</p>}
      {added.length > 0 && <p>Recorded or changed after this export: {added.join(', ')}.</p>}
      {(status.evidence_changes ?? 0) > 0 && (
        <p>Breaks, punches or other evidence on this period&apos;s sessions changed {status.evidence_changes} {status.evidence_changes === 1 ? 'time' : 'times'}. Open the shift review for the details.</p>
      )}
      {status.other_changes_detected && status.changes.length === 0 && added.length === 0 && !status.evidence_changes && (
        <p>The time behind this export differs, but the change isn&apos;t one of the listed kinds (for example a correction written outside the review screens). Check the shift review and the audit trail.</p>
      )}
    </div>
  );
}

function ExportsCard({ workspace, exporting, onExport, onDownload, downloadError }: {
  workspace: HoursReportWorkspace; exporting: string | null; onExport: (kind: ExportKind, personKey?: string) => void;
  onDownload: (saved: SavedExport) => void; downloadError: string;
}) {
  const report = workspace.report;
  const [person, setPerson] = useState(report.people[0]?.key ?? '');
  const [history, setHistory] = useState<SavedExport[] | null>(null);
  const [historyError, setHistoryError] = useState('');
  // Once the reviewer has opened the full list, a newly saved export shows up in it too.
  const historyOpen = useRef(false);
  useEffect(() => { setPerson(report.people[0]?.key ?? ''); }, [report.people]);

  const loadHistory = useCallback(async () => {
    setHistoryError('');
    try {
      setHistory((await timekeepingHoursReportApi.getHistory()).exports);
      historyOpen.current = true;
    } catch (err) {
      setHistoryError(errorText(err, 'Could not load earlier exports.'));
    }
  }, []);
  useEffect(() => { if (historyOpen.current) void loadHistory(); }, [workspace.exports, loadHistory]);

  return (
    <Card>
      <CardHeader><CardTitle>Exports</CardTitle></CardHeader>
      <CardContent className="space-y-4 text-sm">
        <p className="text-neutral-600">Each download is saved with a checksum of its exact file. If time in the period changes later, the saved file stays as it was and is marked stale with what changed.</p>
        <div className="flex flex-wrap items-end gap-2">
          {EXPORT_BUTTONS.map((button) => (
            <Button key={button.kind} type="button" variant="outline" disabled={exporting !== null || (!workspace.reviewer_scope && !workspace.time_only_included)}
              aria-busy={exporting === button.kind} onClick={() => onExport(button.kind)}>
              {exporting === button.kind ? <Loader2 aria-hidden="true" className="mr-1 size-4 animate-spin" /> : <Download aria-hidden="true" className="mr-1 size-4" />}
              {button.label}
            </Button>
          ))}
          <span className="flex flex-wrap items-end gap-2">
            <label className="font-medium text-neutral-800">Timesheet for
              <select className={controlClassName('mt-1')} value={person} onChange={(event) => setPerson(event.target.value)} disabled={report.people.length === 0}>
                {report.people.length === 0 && <option value="">No one this period</option>}
                {report.people.map((row) => <option key={row.key} value={row.key}>{row.name}</option>)}
              </select>
            </label>
            <Button type="button" variant="outline" disabled={exporting !== null || !person} aria-busy={exporting === 'timesheet_pdf'}
              onClick={() => onExport('timesheet_pdf', person)}>
              {exporting === 'timesheet_pdf' ? <Loader2 aria-hidden="true" className="mr-1 size-4 animate-spin" /> : <FileText aria-hidden="true" className="mr-1 size-4" />}
              Timesheet PDF
            </Button>
          </span>
        </div>
        {/* Below the buttons, with room for the message, so showing it never moves them. */}
        <div className="min-h-12" aria-live="polite">
          {exporting ? <p className="text-neutral-600" role="status">Preparing {exporting === 'timesheet_pdf' ? 'the timesheet' : 'the export'}…</p> : downloadError && <Alert tone="error">{downloadError}</Alert>}
        </div>
        <section aria-label="Saved exports for this period">
          <h3 className="mb-2 font-semibold">Saved for this period</h3>
          {workspace.exports.length === 0 ? <p className="text-neutral-600">Nothing saved for these dates yet.</p> : (
            <ul className="divide-y">
              {workspace.exports.map((saved) => (
                <li key={saved.id} className="py-3" data-testid={`export-${saved.reference}`}>
                  <div className="flex flex-wrap items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="font-semibold">
                        {saved.kind_label}{saved.person_name && <> · {saved.person_name}</>}{' '}
                        {saved.status?.stale ? <Badge variant="warning">Stale</Badge> : <Badge variant="success">Current</Badge>}
                        {saved.readiness === 'draft' && <Badge variant="outline" className="ml-1">Draft</Badge>}
                      </p>
                      <p className="text-neutral-600">{saved.reference} · {saved.totals.hours} h · by {saved.created_by ?? 'someone'}, {timeLabel(saved.created_at)}</p>
                      <p className="font-mono text-xs text-neutral-600 [overflow-wrap:anywhere]" title="SHA-256 of the saved file">SHA-256 {saved.content_sha256}</p>
                    </div>
                    <Button type="button" size="sm" variant="ghost" onClick={() => onDownload(saved)} aria-label={`Download saved ${saved.kind_label} ${saved.reference}`}>
                      <Download aria-hidden="true" className="mr-1 size-4" /> Original
                    </Button>
                  </div>
                  <ExportStatusDetail saved={saved} />
                </li>
              ))}
            </ul>
          )}
        </section>
        <section aria-label="Earlier exports">
          {history === null ? (
            <Button type="button" size="sm" variant="ghost" onClick={() => void loadHistory()}>
              <History aria-hidden="true" className="mr-1 size-4" /> Show all saved exports
            </Button>
          ) : (
            <>
              <h3 className="mb-2 font-semibold">All saved exports</h3>
              <ul className="divide-y">
                {history.map((saved) => (
                  <li key={saved.id} className="flex flex-wrap items-center justify-between gap-2 py-2">
                    <span className="min-w-0">{saved.kind_label}{saved.person_name && <> · {saved.person_name}</>} · {dayLabel(saved.period.start_date)} – {dayLabel(saved.period.end_date)} · {saved.reference}</span>
                    <Button type="button" size="sm" variant="ghost" onClick={() => onDownload(saved)} aria-label={`Download saved ${saved.kind_label} ${saved.reference}`}>
                      <Download aria-hidden="true" className="mr-1 size-4" /> Original
                    </Button>
                  </li>
                ))}
              </ul>
            </>
          )}
          {historyError && <Alert tone="error">{historyError}</Alert>}
        </section>
      </CardContent>
    </Card>
  );
}

export default function TimekeepingHoursReport() {
  const [searchParams, setSearchParams] = useSearchParams();
  const view: View = VIEWS.includes(searchParams.get('view') as View) ? searchParams.get('view') as View : 'overview';
  // Anything in the address that isn't one of the flags is the unfiltered list.
  const rawFlag = searchParams.get('flag');
  const filter: ReviewFilter = FLAG_FILTERS.includes(rawFlag as HoursFlag) ? (rawFlag as HoursFlag) : 'all';
  const choice = useMemo(() => choiceFromParams(searchParams), [searchParams]);
  const choiceKey = JSON.stringify(choice);
  const [workspace, setWorkspace] = useState<HoursReportWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [switchedOff, setSwitchedOff] = useState(false);
  const [feedback, setFeedback] = useState('');
  const [exporting, setExporting] = useState<string | null>(null);
  const [downloadError, setDownloadError] = useState('');
  const choiceRef = useRef(choice);
  choiceRef.current = choice;
  // Only the newest request may change the screen: switching periods quickly can't leave an older period's hours showing.
  const requestRef = useRef(0);

  const load = useCallback(async () => {
    const request = ++requestRef.current;
    setLoading(true);
    setError('');
    try {
      const loaded = await timekeepingHoursReportApi.getWorkspace(choiceRef.current);
      if (request === requestRef.current) setWorkspace(loaded);
    } catch (err) {
      if (request !== requestRef.current) return;
      if (err instanceof ApiError && err.status === 404 && (err.data as { code?: string } | undefined)?.code === 'module_switched_off') setSwitchedOff(true);
      else setError(errorText(err, 'Unable to load staff hours.'));
    } finally {
      if (request === requestRef.current) setLoading(false);
    }
  }, []);

  useEffect(() => { void load(); }, [load, choiceKey]);

  const update = (changes: Record<string, string | null>) => {
    const next = new URLSearchParams(searchParams);
    Object.entries(changes).forEach(([key, value]) => { if (value === null) next.delete(key); else next.set(key, value); });
    setSearchParams(next);
  };
  const choose = (next: PeriodChoice) => update({ period: next.period ?? null, from: next.from ?? null, to: next.to ?? null });

  async function download(saved: SavedExport) {
    setDownloadError('');
    try {
      const file = await timekeepingHoursReportApi.downloadExport(saved.id);
      saveBlob(file.blob, file.filename ?? saved.file_name);
    } catch (err) {
      setDownloadError(errorText(err, 'Could not download the saved export.'));
    }
  }

  async function exportFile(kind: ExportKind, personKey?: string) {
    setExporting(kind);
    setDownloadError('');
    setFeedback('');
    try {
      // The period on screen, not whatever the address says by now, so the file is the one the totals above describe.
      const shown = workspace?.period;
      const pinned: PeriodChoice = !shown ? choiceRef.current : shown.source === 'custom' ? { from: shown.start_date, to: shown.end_date } : { period: shown.key };
      const { export: saved, reused } = await timekeepingHoursReportApi.createExport({ ...pinned, kind, ...(personKey ? { person_key: personKey } : {}) });
      await download(saved);
      setFeedback(reused ? `Nothing changed since ${saved.kind_label} ${saved.reference} was saved, so that file was downloaded again.` : `Saved ${saved.kind_label} ${saved.reference}.`);
      void load();
    } catch (err) {
      setDownloadError(errorText(err, 'Could not prepare the export.'));
    } finally {
      setExporting(null);
    }
  }

  if (loading && !workspace && !switchedOff) return <div className="p-6 text-sm text-muted-foreground">Loading staff hours…</div>;
  if (switchedOff) return <div className="p-6"><Alert tone="warning">Phone clock is switched off for this company, so there are no staff hours to report.</Alert></div>;
  if (!workspace) {
    return (
      <div className="space-y-3 p-6">
        <Alert tone="error">{error || 'Unable to load staff hours.'}</Alert>
        <Button type="button" variant="outline" onClick={() => { void load(); }} disabled={loading}>
          <RefreshCw aria-hidden="true" className={cn('mr-1 size-4', loading && 'animate-spin')} />
          Retry
        </Button>
      </div>
    );
  }

  const report = workspace.report;
  const catalog = workspace.enabled ? parseCatalog(workspace.choices) : null;
  const rules: WorkRules = { requiredFrom: workspace.rules.required_from, taskRequired: workspace.rules.task_required };
  const flaggedCount = report.rows.filter((row) => row.flags.length > 0).length + report.open_sessions.length;
  const tabs: Array<{ key: View; label: string }> = [
    { key: 'overview', label: 'Overview' },
    { key: 'people', label: `People (${report.people.length})` },
    { key: 'daily', label: `Daily (${report.daily.length})` },
    { key: 'review', label: `Review (${flaggedCount})` },
  ];
  const changed = (message: string) => { setFeedback(message); void load(); };

  return (
    <div className="space-y-6 p-4 sm:p-6">
      <div>
        <h1 className="text-2xl font-semibold">Staff hours</h1>
        <p className="mt-1 text-sm text-neutral-600">Check the period&apos;s hours by person and day, fix flagged time with a reason, and download the payroll-hours PDF, timesheets and CSVs.</p>
      </div>
      <div className="min-h-12" aria-live="polite">
        {error ? <Alert tone="error">{error}</Alert> : feedback && <Alert tone="success">{feedback}</Alert>}
      </div>
      <Card>
        <CardContent className="space-y-4 pt-6">
          <PeriodPicker workspace={workspace} choice={choice} onChoose={choose} onRefresh={() => { void load(); }} refreshing={loading} />
          <p className="text-sm text-neutral-600">{workspace.period.source_label}: {dayLabel(workspace.period.start_date)} – {dayLabel(workspace.period.end_date)}</p>
          {!workspace.reviewer_scope && (
            <Alert tone="info">You aren&apos;t assigned to a timekeeping review group here, so no employee time is shown{workspace.time_only_included ? ', only time for costing' : ''}.</Alert>
          )}
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-5">
            <Metric label="Total hours" value={report.totals.hours} detail={`${report.totals.people_count} ${report.totals.people_count === 1 ? 'person' : 'people'}`} />
            <Metric label="Approved" value={report.totals.by_status.approved.hours} />
            <Metric label="Pending review" value={report.totals.by_status.pending.hours} />
            <Metric label="Needs correction or denied" value={((report.totals.by_status.needs_correction.minutes + report.totals.by_status.denied.minutes) / 60).toFixed(2)} />
            <Metric label={report.readiness === 'complete' ? 'Ready' : 'Not ready'} value={report.readiness === 'complete' ? 'Complete' : `${report.totals.by_flag.unresolved.count} unresolved`}
              tone={report.readiness === 'complete' ? undefined : 'warning'} detail={workspace.time_only_included ? `${report.totals.by_status.submitted.hours} h for costing` : undefined} />
          </div>
        </CardContent>
      </Card>
      <div role="tablist" aria-label="Staff hours views" className="-mx-1 flex gap-2 overflow-x-auto px-1 pb-1" data-scroll-row>
        {tabs.map((tab) => (
          <button key={tab.key} type="button" role="tab" aria-selected={view === tab.key} onClick={() => update({ view: tab.key })}
            className={cn('min-h-11 shrink-0 rounded-full border px-4 text-sm font-medium',
              view === tab.key ? 'border-primary-600 bg-primary-600 text-white' : 'border-neutral-300 bg-white text-neutral-700')}>
            {tab.label}
          </button>
        ))}
      </div>
      <section role="tabpanel" aria-label={tabs.find((tab) => tab.key === view)?.label}>
        {view === 'overview' && <Overview report={report} onFlag={(flag) => update({ view: 'review', flag })} />}
        {view === 'people' && <People report={report} exporting={exporting} onTimesheet={(key) => { void exportFile('timesheet_pdf', key); }} />}
        {view === 'daily' && <Daily report={report} />}
        {view === 'review' && (
          <Review report={report} filter={filter} onFilter={(next) => update({ flag: next === 'all' ? null : next })} catalog={catalog} rules={rules}
            onCorrected={changed} onConflict={() => { setFeedback(''); void load(); }} />
        )}
      </section>
      <ExportsCard workspace={workspace} exporting={exporting} onExport={(kind, key) => { void exportFile(kind, key); }} onDownload={(saved) => { void download(saved); }}
        downloadError={downloadError} />
    </div>
  );
}

