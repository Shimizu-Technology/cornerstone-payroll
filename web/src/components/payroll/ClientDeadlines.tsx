import { useEffect, useState, type ReactElement, type ReactNode } from 'react';
import { useLocation } from 'react-router';
import { CalendarCheck, CalendarDays } from 'lucide-react';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Label } from '@/components/ui/label';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { SCHEDULE_WEEKDAYS } from '@/lib/nthWeekdaySchedule';
import { payScheduleSettingsApi, type UpcomingPayday } from '@/services/api';

/** Anchors ⌘K lands on (navigation.ts). */
export const CLIENT_DEADLINES_ANCHOR = 'client-deadlines';
export const COMING_PAYDAYS_ANCHOR = 'coming-paydays';
const PREVIEW_COUNT = 4;
const PREVIEW_DEBOUNCE_MS = 300;
const NO_PAYDAYS_MESSAGE = 'No coming paydays are set yet.';

export type DeadlineDefaults = { client_files_due_days_before_payday: number; client_approval_due_days_before_payday: number; max_days_before_payday: number };

function daysBefore(days: number): string {
  if (days === 0) return 'payday itself';
  return `${days} ${days === 1 ? 'day' : 'days'} before payday`;
}

const weekdayOf = (paydayWeekday: number, days: number): number => (((paydayWeekday - days) % 7) + 7) % 7;
const onWeekend = (weekday: number): boolean => weekday === 0 || weekday === 6;

/**
 * "Tuesday (3 days before payday)" for a payday that is always the same
 * weekday. A deadline on a weekend moves back to the Friday before, as the
 * server works it out, so it is named by that Friday.
 */
function weekdayLabel(days: number, paydayWeekday: number): string {
  const weekday = weekdayOf(paydayWeekday, days);
  const back = weekday === 0 ? 2 : weekday === 6 ? 1 : 0;
  const shown = SCHEDULE_WEEKDAYS[weekdayOf(paydayWeekday, days + back)];
  const reason = back ? ` is a ${SCHEDULE_WEEKDAYS[weekday]}` : '';
  const weeksBack = Math.floor((days + back) / 7);
  const week = weeksBack === 1 ? ' the week before' : weeksBack === 2 ? ' two weeks before' : weeksBack > 2 ? ` ${weeksBack} weeks before` : '';
  return `${shown}${week} (${daysBefore(days)}${reason})`;
}

/**
 * The weekday most of these paydays fall on. A holiday can move some of them
 * (Christmas and New Year on Fridays move two to Thursday), so on a tie the
 * schedule's own payday weekday wins.
 */
function usualWeekday(rows: UpcomingPayday[], scheduled: number): number {
  const tally = new Map<number, number>();
  rows.forEach(row => {
    const day = new Date(`${row.pay_date}T00:00:00Z`).getUTCDay();
    tally.set(day, (tally.get(day) ?? 0) + 1);
  });
  let best = scheduled;
  let bestCount = tally.get(scheduled) ?? 0;
  for (const [day, count] of tally) {
    if (count > bestCount) { best = day; bestCount = count; }
  }
  return best;
}

/** Scrolls to and focuses the element named by the URL's #hash once the page has drawn it. */
export function ScrollToHash({ ready }: { ready: boolean }): null {
  const { hash } = useLocation();
  useEffect(() => {
    if (!ready || !hash) return;
    const target = document.getElementById(decodeURIComponent(hash.slice(1)));
    if (!target) return;
    target.scrollIntoView?.({ block: 'start' });
    const field = target.querySelector<HTMLElement>('select:not([disabled]), input:not([disabled]), a[href]');
    (field ?? target).focus({ preventScroll: true });
  }, [hash, ready]);
  return null;
}

function DayPicker({ id, label, value, defaultDays, max, paydayWeekday, weekRange, onChange }: {
  id: string;
  label: string;
  value: number | null;
  defaultDays: number;
  max: number;
  /** Set when payday is always this weekday (weekly, every two weeks). */
  paydayWeekday: number | null;
  /** Weekdays offered: 7 for weekly, 14 for every two weeks. */
  weekRange: number;
  onChange: (days: number | null) => void;
}): ReactElement {
  if (paydayWeekday === null) {
    return <div className="space-y-2">
      <Label htmlFor={id}>{label} (days before payday)</Label>
      <NumericInput id={id} inputMode="numeric" min={0} max={max} className="min-h-11"
        emptyValue={null} notifyEmptyOnChange placeholder={String(defaultDays)} value={value}
        onValueChange={onChange} />
      <p className="text-xs leading-5 text-neutral-600">Calendar days. Leave blank to use {defaultDays}.</p>
    </div>;
  }
  // A weekend day lands on the Friday before, the same date as a Friday choice, so it isn't offered.
  const choices = Array.from({ length: Math.min(weekRange, max + 1) }, (_, days) => days)
    .filter(days => !onWeekend(weekdayOf(paydayWeekday, days)));
  if (value !== null && !choices.includes(value)) choices.push(value);
  choices.sort((a, b) => a - b);
  return <div className="space-y-2">
    <Label htmlFor={id}>{label}</Label>
    <Select id={id} className="min-h-11 w-full max-w-full" value={value === null ? '' : String(value)}
      onChange={event => onChange(event.target.value === '' ? null : Number(event.target.value))}>
      <option value="">Usual: {weekdayLabel(defaultDays, paydayWeekday)}</option>
      {choices.map(days => <option key={days} value={days}>{days < weekRange ? weekdayLabel(days, paydayWeekday) : daysBefore(days)}</option>)}
    </Select>
    <p className="text-xs leading-5 text-neutral-600">Payday is usually a {SCHEDULE_WEEKDAYS[paydayWeekday]}.</p>
  </div>;
}

function PreviewList({ rows, deadlines }: { rows: UpcomingPayday[]; deadlines: boolean }): ReactElement {
  return <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
    {rows.map(row => <li key={row.start_date} className="grid gap-1 px-3 py-2 text-sm sm:grid-cols-[minmax(0,1.2fr)_repeat(3,minmax(0,1fr))] sm:items-baseline sm:gap-3">
      <span className="text-neutral-600">{formatDateRange(row.start_date, row.end_date)}</span>
      {deadlines && <span><span className="text-xs text-neutral-600 sm:hidden">Files due </span><span className="font-medium text-neutral-950">{row.files_due_on ? formatDate(row.files_due_on, { includeWeekday: true }) : '—'}</span></span>}
      {deadlines && <span><span className="text-xs text-neutral-600 sm:hidden">Approve by </span><span className="font-medium text-neutral-950">{row.approval_due_on ? formatDate(row.approval_due_on, { includeWeekday: true }) : '—'}</span></span>}
      <span><span className="text-xs text-neutral-600 sm:hidden">Payday </span><span className="font-semibold text-neutral-950">{formatDate(row.pay_date, { includeWeekday: true })}</span>
        {row.schedule_pay_date && <span className="block text-xs leading-5 text-neutral-600">Set by hand. The schedule says {formatDate(row.schedule_pay_date, { includeWeekday: true })}.</span>}</span>
    </li>)}
  </ul>;
}

function PreviewHeader({ deadlines }: { deadlines: boolean }): ReactElement {
  return <div aria-hidden="true" className="hidden px-3 text-xs font-medium text-neutral-500 sm:grid sm:grid-cols-[minmax(0,1.2fr)_repeat(3,minmax(0,1fr))] sm:gap-3">
    <span>Pay period</span>{deadlines && <><span>Files due</span><span>Approve by</span></>}<span>Payday</span>
  </div>;
}

interface ClientDeadlinesCardProps {
  firmOps: boolean;
  defaults: DeadlineDefaults;
  filesDue: number | null;
  approvalDue: number | null;
  /** The saved Files due and Approve by. While the form matches them, the dates shown are the saved ones. */
  savedFilesDue: number | null;
  savedApprovalDue: number | null;
  onChange: (values: { filesDue: number | null; approvalDue: number | null }) => void;
  /** Weekly or every two weeks with a payday on a set weekday; null otherwise. */
  paydayWeekday: number | null;
  weekRange: number;
  effectiveOn: string;
  /** The form changes when paydays fall, so the preview's paydays are the saved ones. */
  scheduleChanged: boolean;
  /** Where an admin turns the tools on; shown while they are off. */
  turnOnLink: ReactNode;
  /** Changes whenever the saved settings load again (a save or a conflict reload), so the preview refetches. */
  refreshKey: unknown;
}

/**
 * Files due and Approve by, first in the pay schedule settings: picked as a
 * weekday when payday is always the same weekday, otherwise as days before
 * payday, with the next few dates shown before saving. The saved value is
 * always a count of days before payday, so a client who changes nothing
 * keeps the same value and the same dates.
 */
export function ClientDeadlinesCard({ firmOps, defaults, filesDue, approvalDue, savedFilesDue, savedApprovalDue, onChange, paydayWeekday, weekRange, effectiveOn, scheduleChanged, turnOnLink, refreshKey }: ClientDeadlinesCardProps): ReactElement {
  const [preview, setPreview] = useState<UpcomingPayday[] | null>(null);
  const [previewError, setPreviewError] = useState<string | null>(null);
  // Unchanged deadlines read the saved dates: a preview would put these
  // offsets on a later saved schedule's paydays too, which have their own.
  const changed = filesDue !== savedFilesDue || approvalDue !== savedApprovalDue;
  const previewFrom = changed ? effectiveOn || undefined : undefined;

  useEffect(() => {
    if (!firmOps) return;
    // Dates for the last choices never stand in for the new ones while these load.
    setPreview(null);
    setPreviewError(null);
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      payScheduleSettingsApi.upcomingPaydays(changed ? {
        count: PREVIEW_COUNT, effective_on: previewFrom,
        files_due_days: filesDue ?? '', approval_due_days: approvalDue ?? '',
      } : { count: PREVIEW_COUNT }, { signal: controller.signal })
        .then(response => {
          if (controller.signal.aborted) return;
          setPreview(response.upcoming_paydays);
          setPreviewError(response.upcoming_paydays.length ? null : response.reason || NO_PAYDAYS_MESSAGE);
        })
        .catch((error: unknown) => {
          if (controller.signal.aborted) return;
          setPreview(null);
          setPreviewError(error instanceof Error ? error.message : 'The coming dates didn’t load.');
        });
    }, PREVIEW_DEBOUNCE_MS);
    return () => { window.clearTimeout(timer); controller.abort(); };
  }, [firmOps, filesDue, approvalDue, changed, previewFrom, refreshKey]);

  const weekday = paydayWeekday !== null && !scheduleChanged && preview?.length ? usualWeekday(preview, paydayWeekday) : paydayWeekday;

  return <Card id={CLIENT_DEADLINES_ANCHOR} tabIndex={-1} className="min-w-0 scroll-mt-24 xl:col-span-2">
    <CardHeader>
      <div className="flex items-center gap-3"><CalendarCheck className="h-5 w-5 shrink-0 text-primary-700" /><CardTitle>Files due and Approve by</CardTitle></div>
      <CardDescription>
        {firmOps
          ? 'When the client’s payroll files are due, and when they have to approve each payroll. A weekend or Guam holiday moves the date to the business day before, but never before the pay period ends. These aren’t tax deposit dates.'
          : 'These dates are off for this client.'}
      </CardDescription>
    </CardHeader>
    <CardContent className="grid min-w-0 gap-5 sm:grid-cols-2">
      {firmOps ? <>
        <DayPicker id="files-due-days" label="Files due" value={filesDue} defaultDays={defaults.client_files_due_days_before_payday}
          max={defaults.max_days_before_payday} paydayWeekday={weekday} weekRange={weekRange}
          onChange={days => onChange({ filesDue: days, approvalDue })} />
        <DayPicker id="approval-due-days" label="Approve by" value={approvalDue} defaultDays={defaults.client_approval_due_days_before_payday}
          max={defaults.max_days_before_payday} paydayWeekday={weekday} weekRange={weekRange}
          onChange={days => onChange({ filesDue, approvalDue: days })} />
        <div className="min-w-0 space-y-2 sm:col-span-2" aria-live="polite">
          {changed && <p className="text-sm font-semibold text-neutral-950">The next {PREVIEW_COUNT} paydays with these dates</p>}
          {scheduleChanged && changed && !!preview?.length && <p className="text-xs leading-5 text-neutral-600">Paydays here are from the saved schedule. Save the schedule change to see its new paydays.</p>}
          {changed && (preview?.length ? <><PreviewHeader deadlines /><PreviewList rows={preview} deadlines /></>
            : <p className="text-sm text-neutral-600">{previewError ?? 'Loading the coming dates…'}</p>)}
          {[...new Set((preview ?? []).flatMap(row => row.warnings ?? []))].map(warning => (
            <p key={warning} className="rounded-lg border border-warning-300 bg-warning-50 px-3 py-2 text-sm text-warning-950">{warning}</p>
          ))}
          <p className="text-xs leading-5 text-neutral-600">{changed ? 'Nothing changes until you save.' : 'Coming paydays, above, lists the dates these make. Change either one to see the new dates here before you save.'} A date set by hand on one pay period stays as it is.</p>
        </div>
      </> : (
        <div className="space-y-2 text-sm leading-6 text-neutral-700 sm:col-span-2">
          <p>The firm payroll tools also add the Payroll runs board in the Inbox, worksheet autosave, the steps after a payroll is finished, the client’s home page summary and payday reminders, so turning them on changes more than these dates.</p>
          <p>An owner or admin at your firm turns them on for this client under How this client runs, Modules: “Run deadlines &amp; cycle reminders”.</p>
          {turnOnLink}
        </div>
      )}
    </CardContent>
  </Card>;
}

/** The next paydays from the saved schedule, with Files due and Approve by while the firm tools are on. */
/** refreshKey changes whenever the saved settings load again (a save or a conflict reload), so the list refetches. */
export function ComingPaydaysCard({ companyId, refreshKey }: { companyId: number; refreshKey: unknown }): ReactElement {
  const [rows, setRows] = useState<UpcomingPayday[] | null>(null);
  const [deadlines, setDeadlines] = useState(false);
  const [message, setMessage] = useState<string | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    setMessage(null);
    payScheduleSettingsApi.upcomingPaydays({ count: 6 }, { signal: controller.signal })
      .then(response => {
        if (controller.signal.aborted) return;
        setRows(response.upcoming_paydays);
        setDeadlines(response.firm_ops_enabled);
        if (!response.upcoming_paydays.length) setMessage(response.reason || NO_PAYDAYS_MESSAGE);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setRows(null);
        setMessage(error instanceof Error ? error.message : 'The coming paydays didn’t load.');
      });
    return () => controller.abort();
  }, [companyId, refreshKey]);

  return <Card id={COMING_PAYDAYS_ANCHOR} tabIndex={-1} className="scroll-mt-24">
    <CardHeader>
      <div className="flex items-center gap-3"><CalendarDays className="h-5 w-5 shrink-0 text-primary-700" /><CardTitle>Coming paydays</CardTitle></div>
      <CardDescription>From the saved schedule. Weekends and bank holidays are already counted.</CardDescription>
    </CardHeader>
    <CardContent className="space-y-2">
      {rows?.length ? <><PreviewHeader deadlines={deadlines} /><PreviewList rows={rows} deadlines={deadlines} /></>
        : <p className="text-sm text-neutral-600">{message ?? 'Loading coming paydays…'}</p>}
    </CardContent>
  </Card>;
}
