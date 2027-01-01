import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { CheckCircle2 } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { EXEMPT_REASON_PLACEHOLDER, NEEDS_REVIEW_NOTE, NONEXEMPT_SALARY_NOTE, TWO_RATE_OVERTIME_CHOICE, TWO_RATE_OVERTIME_HELP, WEIGHTED_AVERAGE_PAY_BASIS } from '@/components/employees/work-profile-notes';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { formatDate } from '@/lib/display-date';
import { employeeEditPath, employeesPath, employeeWorkProfilePath, workProfilesPath } from '@/lib/routes';
import { formatCurrency } from '@/lib/utils';
import {
  isStaleError,
  rowErrorsFrom,
  workProfileReviewsApi,
  type WorkProfileReviewList,
  type WorkProfileReviewRow,
  type WorkProfileReviewStatus,
} from '@/services/work-profile-reviews';
import type { EmployeeOvertimeStatus, EmployeeTimekeepingMode, EmployeeWorkProfile, EmployeeWorkProfileInput } from '@/types';

// Review and confirm many workers' work profiles at once. A worker can't be
// paid from Cornerstone's own clock until their profile is confirmed.
// Suggestions come from the employee record and are never saved by
// themselves; confirming runs every selected row through the same rules as
// the single-profile panel, and saves all of them or none.

type Filter = 'needs' | 'missing_rate_average' | WorkProfileReviewStatus | 'all';

const WEEKDAYS = [
  ['sunday', 'Sun'], ['monday', 'Mon'], ['tuesday', 'Tue'], ['wednesday', 'Wed'],
  ['thursday', 'Thu'], ['friday', 'Fri'], ['saturday', 'Sat'],
] as const;

const STATUS_ORDER: Record<WorkProfileReviewStatus, number> = { needs_confirmation: 0, suggested: 1, confirmed: 2 };

const STATUS_BADGE: Record<WorkProfileReviewStatus, { label: string; variant: 'success' | 'warning' | 'info' }> = {
  confirmed: { label: 'Confirmed', variant: 'success' },
  needs_confirmation: { label: 'Needs confirmation', variant: 'warning' },
  suggested: { label: 'Suggested', variant: 'info' },
};

const TIMEKEEPING_LABELS: Record<EmployeeTimekeepingMode, string> = {
  manual: 'Manual actual time',
  imported: 'Imported actual time',
  schedule_with_exceptions: 'Schedule with exceptions',
};

const EXEMPTION_CATEGORIES = [
  ['executive', 'Executive'], ['administrative', 'Administrative'], ['professional', 'Professional'],
  ['computer', 'Computer employee'], ['outside_sales', 'Outside sales'], ['highly_compensated', 'Highly compensated'],
  ['other', 'Other / reviewed separately'],
] as const;

function scheduleTotal(schedule: Record<string, number> | undefined): number {
  return Object.values(schedule ?? {}).reduce((sum, hours) => sum + Number(hours || 0), 0);
}

function isSalaryNonexempt(draft: EmployeeWorkProfileInput): boolean {
  return draft.pay_basis === 'salary' && draft.overtime_status === 'nonexempt';
}

function isHourlyNonexempt(profile: Pick<EmployeeWorkProfileInput, 'pay_basis' | 'overtime_status'>): boolean {
  return profile.pay_basis === 'hourly' && profile.overtime_status === 'nonexempt';
}

function missingRateAverage(row: WorkProfileReviewRow): boolean {
  const profile = row.current_profile;
  return row.status === 'confirmed' && row.employment_type === 'hourly' && profile?.confirmation_status === 'confirmed'
    && isHourlyNonexempt(profile) && !profile.mixed_rate_pay_basis;
}

// The same checks the single-profile panel makes before it lets someone
// save. The server checks again and has the final word.
function draftProblems(row: WorkProfileReviewRow, draft: EmployeeWorkProfileInput): string[] {
  const problems: string[] = [];
  const inPlace = row.mode === 'confirm_existing';
  if (!inPlace && !draft.effective_on) problems.push('Choose a start date.');
  else if (!inPlace && row.earliest_effective_on && draft.effective_on < row.earliest_effective_on) problems.push(`Start on or after ${formatDate(row.earliest_effective_on)}.`);
  if (draft.overtime_status === 'needs_review') problems.push('Choose an overtime status.');
  if (draft.overtime_status === 'exempt') {
    if (draft.pay_basis !== 'salary') problems.push('Only salaried workers can be exempt.');
    if (!draft.exemption_category) problems.push('Choose the exemption category.');
    if ((draft.exemption_reason ?? '').trim().length < 10) problems.push('Record the basis for the exemption.');
  }
  if (isSalaryNonexempt(draft)) {
    if (Number(draft.salary_covers_weekly_hours || 0) < 40) problems.push('Enter at least 40 hours covered by salary.');
    if ((draft.salary_coverage_reason ?? '').trim().length < 10) problems.push('Record where the covered hours come from.');
  }
  // Confirming in place keeps the profile's hours and schedule as they are.
  if (draft.pay_basis === 'salary' && !inPlace) {
    if (!(Number(draft.standard_weekly_hours) > 0)) problems.push('Enter standard weekly hours.');
    else if (draft.timekeeping_mode === 'schedule_with_exceptions'
      && Math.abs(scheduleTotal(draft.daily_schedule) - Number(draft.standard_weekly_hours)) > 0.001) {
      problems.push('The daily schedule must add up to the weekly hours.');
    }
  }
  return problems;
}

// What confirming a row does and what its draft was built from: the action,
// the profile it acts on or replaces, and the suggested pay type.
function rowTarget(row: WorkProfileReviewRow): string {
  return [row.mode, row.profile_id ?? '', row.current_profile?.id ?? '', row.suggestion?.pay_basis ?? ''].join(':');
}

// The earliest start that needs no warning: the coverage start, or during a
// go-live the suggested start when that is earlier (a mid-workweek go-live
// suggests the go-live workweek's first day for a clean replacement).
function backdateFrom(row: WorkProfileReviewRow, coverageStart: string, goLive: boolean): string {
  const suggested = row.suggested_effective_on;
  return goLive && suggested && suggested < coverageStart ? suggested : coverageStart;
}

// What confirming the selection will do: new dated profiles, profiles
// confirmed where they stand, or both.
function confirmDialogSummary(rows: WorkProfileReviewRow[]): string {
  const inPlace = rows.filter((row) => row.mode === 'confirm_existing').length;
  const replaced = rows.length - inPlace;
  if (inPlace === 0) return 'Each worker gets a new dated profile from the start date shown.';
  if (replaced === 0) {
    return inPlace === 1
      ? 'The existing profile is confirmed as it stands, keeping its start date; only the overtime decision is recorded.'
      : 'Each existing profile is confirmed as it stands, keeping its start date; only the overtime decision is recorded.';
  }
  return `${replaced} ${replaced === 1 ? 'worker gets' : 'workers get'} a new dated profile from the start date shown, and `
    + `${inPlace} existing ${inPlace === 1 ? 'profile is' : 'profiles are'} confirmed as ${inPlace === 1 ? 'it stands' : 'they stand'}, keeping ${inPlace === 1 ? 'its' : 'their'} start ${inPlace === 1 ? 'date' : 'dates'}.`;
}

// Confirming in place sends only the overtime decision and its fields; the
// server keeps the profile's start date, pay type, hours and schedule.
function confirmPayloadFor(draft: EmployeeWorkProfileInput): Partial<EmployeeWorkProfileInput> {
  const { overtime_status, mixed_rate_pay_basis, exemption_category, exemption_reason, salary_covers_weekly_hours, salary_coverage_reason } = payloadFor(draft);
  return { overtime_status, mixed_rate_pay_basis, exemption_category, exemption_reason, salary_covers_weekly_hours, salary_coverage_reason };
}

// Only the fields that apply to the choice made, so a hidden field never
// carries a stale value into the saved profile.
function payloadFor(draft: EmployeeWorkProfileInput): EmployeeWorkProfileInput {
  const exempt = draft.overtime_status === 'exempt';
  const salaryNonexempt = isSalaryNonexempt(draft);
  const weekly = Number(draft.standard_weekly_hours);
  return {
    effective_on: draft.effective_on,
    pay_basis: draft.pay_basis,
    overtime_status: draft.overtime_status,
    mixed_rate_pay_basis: isHourlyNonexempt(draft) ? draft.mixed_rate_pay_basis : undefined,
    exemption_category: exempt ? draft.exemption_category : undefined,
    exemption_reason: exempt ? draft.exemption_reason?.trim() : undefined,
    standard_weekly_hours: weekly > 0 ? weekly : undefined,
    salary_covers_weekly_hours: salaryNonexempt ? Number(draft.salary_covers_weekly_hours) : undefined,
    salary_coverage_reason: salaryNonexempt ? draft.salary_coverage_reason?.trim() : undefined,
    daily_schedule: draft.timekeeping_mode === 'schedule_with_exceptions' ? draft.daily_schedule : {},
    timekeeping_mode: draft.timekeeping_mode,
    source: 'operator_confirmed',
  };
}

function draftFrom(row: WorkProfileReviewRow): EmployeeWorkProfileInput | null {
  const suggestion = row.suggestion;
  if (!suggestion) return null;
  return {
    ...suggestion,
    mixed_rate_pay_basis: isHourlyNonexempt(suggestion) ? WEIGHTED_AVERAGE_PAY_BASIS : undefined,
    exemption_category: suggestion.exemption_category ?? '',
    exemption_reason: suggestion.exemption_reason ?? '',
    salary_coverage_reason: suggestion.salary_coverage_reason ?? '',
    standard_weekly_hours: suggestion.standard_weekly_hours == null ? undefined : Number(suggestion.standard_weekly_hours),
    salary_covers_weekly_hours: suggestion.salary_covers_weekly_hours == null ? undefined : Number(suggestion.salary_covers_weekly_hours),
    daily_schedule: suggestion.daily_schedule ?? {},
  };
}

function payLabel(row: WorkProfileReviewRow): string {
  const rate = row.pay_rate == null ? null : Number(row.pay_rate);
  if (row.employment_type === 'hourly') return rate == null ? 'Hourly' : `Hourly · ${formatCurrency(rate)}/hr`;
  if (row.employment_type === 'salary') {
    if (row.salary_type === 'variable') return 'Salary · varies';
    if (rate == null) return 'Salary';
    return `Salary · ${formatCurrency(rate)}${row.salary_type === 'per_period' ? ' a pay period' : ' a year'}`;
  }
  return 'Contractor';
}

function overtimeLabel(profile: Pick<EmployeeWorkProfile, 'pay_basis' | 'overtime_status'>): string {
  if (profile.pay_basis === 'contractor') return 'Contractor · straight time';
  if (profile.overtime_status === 'exempt') return 'Exempt from overtime';
  if (profile.overtime_status === 'nonexempt') return 'Eligible for overtime';
  return 'Overtime status needs review';
}

function matchesFilter(row: WorkProfileReviewRow, filter: Filter): boolean {
  if (filter === 'all') return true;
  if (filter === 'needs') return row.status !== 'confirmed';
  if (filter === 'missing_rate_average') return missingRateAverage(row);
  return row.status === filter;
}

export function WorkProfilesPage(): ReactElement {
  const { activeCompany, activeCompanyId } = useCompany();
  if (!activeCompanyId) return <Header title="Work profiles" description="Choose a company first." />;
  const canWrite = canWriteCompany(activeCompany, 'manage_client_configuration');
  return <CompanyWorkProfiles key={activeCompanyId} companyId={activeCompanyId}
    companyName={activeCompany?.name ?? 'this company'} canWrite={canWrite}
    readOnlyMessage={canWrite ? null : companyReadOnlyMessage(activeCompany)} />;
}

function CompanyWorkProfiles({ companyId, companyName, canWrite, readOnlyMessage }: {
  companyId: number; companyName: string; canWrite: boolean; readOnlyMessage: string | null;
}): ReactElement {
  const [list, setList] = useState<WorkProfileReviewList | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [drafts, setDrafts] = useState<Record<number, EmployeeWorkProfileInput>>({});
  const [selected, setSelected] = useState<Set<number>>(new Set());
  const [filter, setFilter] = useState<Filter>('needs');
  const [query, setQuery] = useState('');
  const [rowErrors, setRowErrors] = useState<Record<number, string[]>>({});
  const [notice, setNotice] = useState<{ tone: 'success' | 'error'; text: string; refresh?: boolean } | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [saving, setSaving] = useState(false);
  const loadSeq = useRef(0);
  // Each draft's row action (mode and profile), so a refresh that changes
  // what confirming does rebuilds the draft instead of keeping stale fields.
  const draftTargets = useRef<Record<number, string>>({});

  const load = useCallback(async (signal?: AbortSignal) => {
    const seq = ++loadSeq.current;
    try {
      const { data } = await workProfileReviewsApi.list(companyId, signal);
      if (signal?.aborted || seq !== loadSeq.current) return;
      setList(data);
      setLoadError(null);
      // Keep what someone already typed for a row that still needs it and
      // whose action didn't change; a changed action starts over, unselected.
      const previousTargets = draftTargets.current;
      const targets: Record<number, string> = {};
      const changed = new Set<number>();
      data.rows.forEach((row) => {
        targets[row.employee_id] = rowTarget(row);
        if (previousTargets[row.employee_id] !== undefined && previousTargets[row.employee_id] !== targets[row.employee_id]) {
          changed.add(row.employee_id);
        }
      });
      draftTargets.current = targets;
      setDrafts((current) => {
        const next: Record<number, EmployeeWorkProfileInput> = {};
        data.rows.forEach((row) => {
          const draft = (changed.has(row.employee_id) ? undefined : current[row.employee_id]) ?? draftFrom(row);
          if (draft && row.fixable) next[row.employee_id] = draft;
        });
        return next;
      });
      setSelected((current) => new Set([...current].filter((id) => !changed.has(id)
        && data.rows.some((row) => row.employee_id === id && row.fixable))));
    } catch (error) {
      if (signal?.aborted || seq !== loadSeq.current) return;
      setLoadError(error instanceof Error ? error.message : 'Work profiles could not be loaded.');
    }
  }, [companyId]);

  useEffect(() => {
    const controller = new AbortController();
    void load(controller.signal);
    return () => controller.abort();
  }, [load]);

  const canConfirm = Boolean(list?.can_confirm) && canWrite;
  const rows = useMemo(() => [...(list?.rows ?? [])].sort((a, b) =>
    STATUS_ORDER[a.status] - STATUS_ORDER[b.status] || a.name.localeCompare(b.name)), [list]);
  const needle = query.trim().toLowerCase();
  const shown = rows.filter((row) => matchesFilter(row, filter)
    && (!needle || [row.name, row.job_title, row.department_name].some((value) => value?.toLowerCase().includes(needle))));
  const selectableShown = canConfirm ? shown.filter((row) => row.fixable) : [];
  const allShownSelected = selectableShown.length > 0 && selectableShown.every((row) => selected.has(row.employee_id));
  const selectedRows = rows.filter((row) => selected.has(row.employee_id) && drafts[row.employee_id]);
  const incomplete = selectedRows.filter((row) => draftProblems(row, drafts[row.employee_id]).length > 0);
  const hiddenSelected = selectedRows.filter((row) => !shown.includes(row)).length;
  const maxRows = list?.max_rows ?? 200;
  const overLimit = selectedRows.length > maxRows;

  // Counted from the rows on screen, so a confirmation applied locally moves
  // its workers between filters straight away.
  const counts = rows.reduce<Partial<Record<WorkProfileReviewStatus, number>>>((all, row) => ({ ...all, [row.status]: (all[row.status] ?? 0) + 1 }), {});
  const missingAverageCount = rows.filter(missingRateAverage).length;
  const chips: Array<{ value: Filter; label: string; count: number }> = [
    { value: 'needs', label: 'Needs action', count: (counts.needs_confirmation ?? 0) + (counts.suggested ?? 0) },
    { value: 'needs_confirmation', label: 'Needs confirmation', count: counts.needs_confirmation ?? 0 },
    { value: 'suggested', label: 'Suggested', count: counts.suggested ?? 0 },
    { value: 'confirmed', label: 'Confirmed', count: counts.confirmed ?? 0 },
    { value: 'all', label: 'All', count: rows.length },
  ];

  const updateDraft = (employeeId: number, patch: Partial<EmployeeWorkProfileInput>) => {
    setDrafts((current) => ({ ...current, [employeeId]: { ...current[employeeId], ...patch } }));
    setRowErrors((current) => {
      if (!current[employeeId]) return current;
      const next = { ...current };
      delete next[employeeId];
      return next;
    });
  };

  const toggle = (employeeId: number) => setSelected((current) => {
    const next = new Set(current);
    if (next.has(employeeId)) next.delete(employeeId);
    else next.add(employeeId);
    return next;
  });

  const toggleAllShown = () => setSelected((current) => {
    const next = new Set(current);
    selectableShown.forEach((row) => (allShownSelected ? next.delete(row.employee_id) : next.add(row.employee_id)));
    return next;
  });

  const submit = async () => {
    if (saving || selectedRows.length === 0 || incomplete.length > 0 || overLimit) return;
    setSaving(true);
    let saved = false;
    try {
      const { data } = await workProfileReviewsApi.confirm(companyId, selectedRows.map((row) => ({
        employee_id: row.employee_id,
        expected_current_profile_id: row.current_profile?.id ?? null,
        ...(row.mode === 'confirm_existing' && row.profile_id
          ? { mode: 'confirm_existing' as const, profile_id: row.profile_id, work_profile: confirmPayloadFor(drafts[row.employee_id]) }
          : { mode: 'replace' as const, work_profile: payloadFor(drafts[row.employee_id]) }),
      })));
      const count = data.confirmed.length;
      // Show what was saved right away, so a failed reload can't leave
      // confirmed workers looking unconfirmed (and confirmable again).
      const savedIds = new Set(data.confirmed.map((entry) => entry.employee_id));
      setList((current) => current && {
        ...current,
        rows: current.rows.map((row) => {
          const entry = data.confirmed.find((item) => item.employee_id === row.employee_id);
          return entry ? { ...row, status: 'confirmed', status_reason: null, fixable: false, suggestion: null, current_profile: entry.profile } : row;
        }),
      });
      setDrafts((current) => Object.fromEntries(Object.entries(current).filter(([id]) => !savedIds.has(Number(id)))));
      setConfirming(false);
      setSelected(new Set());
      setRowErrors({});
      setNotice({ tone: 'success', text: `Confirmed ${count} work ${count === 1 ? 'profile' : 'profiles'}.` });
      saved = true;
    } catch (error) {
      const errors = rowErrorsFrom(error);
      const stale = isStaleError(error);
      setConfirming(false);
      setRowErrors(Object.fromEntries(errors.map((row) => [row.employee_id, [row.error]])));
      setNotice({
        tone: 'error',
        refresh: stale,
        text: stale && error instanceof Error ? error.message
          : errors.length > 0
            ? `Nothing was saved. ${errors.length} ${errors.length === 1 ? 'row has a problem' : 'rows have problems'}; see the rows marked below.`
            : error instanceof Error ? error.message : 'The work profiles could not be confirmed.',
      });
    } finally {
      setSaving(false);
    }
    if (saved) await load();
  };

  const selectedSummary = useMemo(() => {
    const summary = { hourly: 0, rateAverage: 0, exempt: 0, nonexempt: 0, contractor: 0 };
    selectedRows.forEach((row) => {
      const draft = drafts[row.employee_id];
      if (draft.pay_basis === 'contractor') summary.contractor += 1;
      else if (draft.pay_basis === 'hourly') {
        summary.hourly += 1;
        if (draft.mixed_rate_pay_basis === WEIGHTED_AVERAGE_PAY_BASIS) summary.rateAverage += 1;
      }
      else if (draft.overtime_status === 'exempt') summary.exempt += 1;
      else summary.nonexempt += 1;
    });
    return summary;
  }, [selectedRows, drafts]);

  return (
    <div>
      <Header
        title="Work profiles"
        description={`How each worker at ${companyName} is paid and tracked: pay type, overtime status, and timekeeping. Hours from the clock can be paid only for workers with a confirmed profile.`}
        actions={<ButtonLink variant="outline" to={employeesPath(companyId)}>Back to employees</ButtonLink>}
      />
      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        {loadError && (
          <Alert tone="error" className="flex items-start justify-between gap-3">
            <span>{loadError}</span>
            <button type="button" className="shrink-0 font-semibold underline-offset-2 hover:underline" onClick={() => { void load(); }}>Try again</button>
          </Alert>
        )}
        {!list && !loadError && <p className="text-sm text-neutral-600" role="status">Loading work profiles…</p>}

        {list && (
          <>
            {notice && (
              <Alert tone={notice.tone} className="flex items-start justify-between gap-3">
                <span>{notice.text}</span>
                {notice.refresh ? (
                  <button type="button" className="shrink-0 font-semibold underline-offset-2 hover:underline"
                    onClick={() => { setNotice(null); setRowErrors({}); void load(); }}>Refresh</button>
                ) : (
                  <button type="button" className="shrink-0 font-semibold underline-offset-2 hover:underline" onClick={() => setNotice(null)}>Dismiss</button>
                )}
              </Alert>
            )}
            {!canConfirm && (
              <Alert tone="info">
                {readOnlyMessage ?? 'You can review work profiles here. Confirming them needs client configuration access for this company.'}
              </Alert>
            )}
            {canConfirm && (counts.suggested ?? 0) > 0 && (
              <Alert tone="info">
                Suggested profiles come from each worker&apos;s employee record. Nothing is saved until you select a worker and confirm.
                Salary alone never makes someone exempt: choose their overtime status yourself.
              </Alert>
            )}

            <div className="space-y-3">
              {rows.some((row) => row.employment_type === 'hourly') && (
                <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 rounded-xl border border-neutral-200 bg-white px-4 py-3">
                  <div className="flex-1 basis-72 text-sm text-neutral-700" id="two-rate-overtime-help">
                    <p className="font-semibold text-neutral-900">Overtime at two pay rates</p>
                    <p>{TWO_RATE_OVERTIME_CHOICE} {TWO_RATE_OVERTIME_HELP}</p>
                  </div>
                  {missingAverageCount > 0 && (
                    <Button variant="outline" aria-pressed={filter === 'missing_rate_average'}
                      onClick={() => setFilter(filter === 'missing_rate_average' ? 'all' : 'missing_rate_average')}>
                      Not set ({missingAverageCount})
                    </Button>
                  )}
                </div>
              )}
              <div
                data-testid="work-profile-filter-chips"
                data-scroll-row
                role="tablist"
                aria-label="Filter work profiles"
                className="-mx-4 flex flex-nowrap items-center gap-2 overflow-x-auto whitespace-nowrap px-4 py-0.5 [scroll-padding-inline:1rem] [scroll-snap-type:x_proximity] [scrollbar-width:none] sm:mx-0 sm:px-0 [&::-webkit-scrollbar]:hidden"
              >
                {chips.map((chip) => (
                  <button
                    key={chip.value}
                    type="button"
                    role="tab"
                    aria-selected={filter === chip.value}
                    onClick={() => setFilter(chip.value)}
                    className={`inline-flex min-h-11 shrink-0 items-center gap-1.5 rounded-full border px-3.5 text-sm font-medium [scroll-snap-align:start] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${
                      filter === chip.value ? 'border-primary-600 bg-primary-600 text-white' : 'border-neutral-300 bg-white text-neutral-800 hover:bg-neutral-50'
                    }`}
                  >
                    {chip.label}
                    <span className={filter === chip.value ? 'text-white/85' : 'text-neutral-500'}>{chip.count}</span>
                  </button>
                ))}
              </div>
              <div className="flex flex-wrap items-center gap-3">
                <label className="sr-only" htmlFor="work-profile-search">Search by name, job title, or department</label>
                <input
                  id="work-profile-search"
                  type="search"
                  value={query}
                  onChange={(event) => setQuery(event.target.value)}
                  placeholder="Search by name"
                  className="min-h-11 w-full rounded-lg border border-neutral-300 px-3 text-sm sm:w-64"
                />
                {selectableShown.length > 0 && (
                  <label className="inline-flex min-h-11 items-center gap-2 text-sm font-medium text-neutral-800">
                    <input type="checkbox" className="h-5 w-5 rounded border-neutral-300" checked={allShownSelected} onChange={toggleAllShown} />
                    Select all shown ({selectableShown.length})
                  </label>
                )}
              </div>
            </div>

            <Card>
              <CardContent className="p-0">
                {shown.length === 0 ? (
                  <p className="p-6 text-sm text-neutral-600">
                    {needle
                      ? 'No one matches your search.'
                      : filter === 'needs' && rows.length > 0 ? 'Every active worker has a confirmed work profile.' : 'No one matches this filter.'}
                  </p>
                ) : (
                  <>
                    <div aria-hidden="true" className="hidden gap-3 border-b border-neutral-200 bg-neutral-50 px-4 py-2.5 text-xs font-semibold uppercase tracking-wide text-neutral-500 lg:flex">
                      <span className="w-5 shrink-0" />
                      <div className="grid min-w-0 flex-1 gap-4 lg:grid-cols-[minmax(0,1.3fr)_minmax(0,0.95fr)_minmax(0,1.25fr)_minmax(0,1.5fr)_minmax(0,0.6fr)]">
                        <span>Worker</span>
                        <span>Starts on</span>
                        <span>Overtime</span>
                        <span>Timekeeping</span>
                        <span>Hours / week</span>
                      </div>
                    </div>
                    <ul className="divide-y divide-neutral-200" aria-label="Workers and their work profiles">
                      {shown.map((row) => (
                        <ProfileRow
                          key={row.employee_id}
                          row={row}
                          companyId={companyId}
                          draft={drafts[row.employee_id]}
                          editable={canConfirm && row.fixable}
                          canConfirm={canConfirm}
                          coverageStart={list.coverage_start}
                          hasOpenPeriod={Boolean(list.open_period_start)}
                          goLive={Boolean(list.go_live_effective_on)}
                          selected={selected.has(row.employee_id)}
                          serverErrors={rowErrors[row.employee_id]}
                          onToggle={() => toggle(row.employee_id)}
                          onChange={(patch) => updateDraft(row.employee_id, patch)}
                        />
                      ))}
                    </ul>
                  </>
                )}
              </CardContent>
            </Card>

            {canConfirm && selected.size > 0 && (
              <div className="sticky bottom-3 z-10 flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-neutral-200 bg-white/95 p-3 shadow-sm backdrop-blur">
                <p className="text-sm text-neutral-700" aria-live="polite">
                  {selectedRows.length} selected
                  {incomplete.length > 0 && <span className="font-medium text-danger-700"> · {incomplete.length} {incomplete.length === 1 ? 'needs' : 'need'} more details</span>}
                  {overLimit && <span className="block font-medium text-danger-700">Confirm at most {maxRows} workers at a time. Clear some and confirm the rest after.</span>}
                  {hiddenSelected > 0 && (
                    <span className="block text-neutral-600">
                      {hiddenSelected} of them {hiddenSelected === 1 ? 'isn’t' : 'aren’t'} shown in this view.{' '}
                      <button type="button" className="font-semibold text-primary-700 underline-offset-2 hover:underline"
                        onClick={() => { setFilter('all'); setQuery(''); }}>Show all</button>
                    </span>
                  )}
                </p>
                <div className="flex flex-wrap gap-2">
                  <Button variant="ghost" size="sm" onClick={() => setSelected(new Set())}>Clear</Button>
                  <Button size="sm" disabled={selectedRows.length === 0 || incomplete.length > 0 || overLimit || saving} onClick={() => setConfirming(true)}>
                    <CheckCircle2 className="mr-1.5 h-4 w-4" aria-hidden="true" />Confirm selected ({selectedRows.length})
                  </Button>
                </div>
              </div>
            )}
          </>
        )}
      </div>

      <Dialog open={confirming} onOpenChange={(open) => { if (!saving) setConfirming(open); }}>
        <DialogContent className="max-w-lg">
          <DialogHeader>
            <DialogTitle>Confirm {selectedRows.length} work {selectedRows.length === 1 ? 'profile' : 'profiles'}?</DialogTitle>
            <DialogDescription>
              {confirmDialogSummary(selectedRows)} Payroll already paid is not changed.
              If any row has a problem, nothing is saved.
            </DialogDescription>
          </DialogHeader>
          <ul className="space-y-1 text-sm text-neutral-800">
            {selectedSummary.hourly > 0 && <li>{selectedSummary.hourly} hourly, eligible for overtime · {selectedSummary.rateAverage} with the two-rate overtime setting</li>}
            {selectedSummary.nonexempt > 0 && <li>{selectedSummary.nonexempt} salaried, eligible for overtime</li>}
            {selectedSummary.exempt > 0 && <li>{selectedSummary.exempt} salaried, exempt from overtime</li>}
            {selectedSummary.contractor > 0 && <li>{selectedSummary.contractor} {selectedSummary.contractor === 1 ? 'contractor' : 'contractors'}, paid straight time</li>}
          </ul>
          <DialogFooter>
            <Button variant="outline" onClick={() => setConfirming(false)} disabled={saving}>Cancel</Button>
            <Button onClick={() => { void submit(); }} disabled={saving}>{saving ? 'Confirming…' : `Confirm ${selectedRows.length}`}</Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}

function ProfileRow({ row, companyId, coverageStart, hasOpenPeriod, goLive, draft, editable, canConfirm, selected, serverErrors, onToggle, onChange }: {
  row: WorkProfileReviewRow;
  companyId: number;
  coverageStart: string;
  hasOpenPeriod: boolean;
  goLive: boolean;
  draft: EmployeeWorkProfileInput | undefined;
  editable: boolean;
  canConfirm: boolean;
  selected: boolean;
  serverErrors?: string[];
  onToggle: () => void;
  onChange: (patch: Partial<EmployeeWorkProfileInput>) => void;
}): ReactElement {
  const badge = STATUS_BADGE[row.status];
  const problems = editable && draft && selected ? draftProblems(row, draft) : [];
  const nameId = `work-profile-${row.employee_id}-name`;
  return (
    <li className={`flex gap-3 px-4 py-4 ${serverErrors ? 'bg-danger-50/40' : selected ? 'bg-primary-50/30' : ''}`} data-testid="work-profile-row" aria-labelledby={nameId}>
      <div className="w-5 shrink-0 pt-0.5">
        {editable && <RowCheckbox row={row} selected={selected} onToggle={onToggle} />}
      </div>
      <div className="min-w-0 flex-1">
      <div className="grid gap-4 lg:grid-cols-[minmax(0,1.3fr)_minmax(0,0.95fr)_minmax(0,1.25fr)_minmax(0,1.5fr)_minmax(0,0.6fr)] lg:items-start">
        <div className="min-w-0 space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <span id={nameId} className="font-semibold text-neutral-900 [overflow-wrap:anywhere]">{row.name}</span>
            <Badge variant={badge.variant}>{badge.label}</Badge>
            {row.multiple_hourly_rates && <Badge variant="info">Multiple pay rates</Badge>}
          </div>
          <p className="text-xs text-neutral-600 [overflow-wrap:anywhere]">
            {[payLabel(row), row.job_title, row.department_name].filter(Boolean).join(' · ')}
          </p>
          {row.status_reason && row.status !== 'suggested' && <p className="text-xs text-warning-800">{row.status_reason}</p>}
          {row.status === 'suggested' && editable && <p className="text-xs text-neutral-600">Suggested from the employee record. Not saved yet.</p>}
        </div>

        {editable && draft ? (
          <EditableFields row={row} draft={draft} onChange={onChange} />
        ) : (
          <ProfileSummary row={row} companyId={companyId} canConfirm={canConfirm} />
        )}
      </div>

      {editable && draft && row.mode === 'confirm_existing' && (
        <p className="mt-3 rounded-xl border border-primary-200 bg-primary-50 px-3 py-2 text-xs leading-5 text-primary-900" data-testid="confirm-in-place-note">
          Confirms the existing profile and keeps its start date of {formatDate(draft.effective_on)}. Only the overtime decision is recorded; to change hours or the schedule, add a new profile from the employee page.
        </p>
      )}
      {editable && draft && row.mode !== 'confirm_existing' && draft.effective_on && draft.effective_on < backdateFrom(row, coverageStart, goLive) && (
        <p className="mt-3 rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-900" data-testid="backdate-warning">
          This starts before {goLive ? 'the go-live date' : hasOpenPeriod ? "the open pay period's first workweek" : 'this workweek'} ({formatDate(coverageStart)}). Payroll already committed is not recalculated.
        </p>
      )}
      {editable && draft && <DetailFields row={row} draft={draft} onChange={onChange} />}

      {(problems.length > 0 || serverErrors) && (
        <div className="mt-3 space-y-1 text-xs font-medium text-danger-700" role={serverErrors ? 'alert' : undefined}>
          {serverErrors?.map((message) => <p key={message}>{message}</p>)}
          {problems.map((message) => <p key={message}>{message}</p>)}
        </div>
      )}
      </div>
    </li>
  );
}

function RowCheckbox({ row, selected, onToggle }: { row: WorkProfileReviewRow; selected: boolean; onToggle: () => void }): ReactElement {
  return (
    <input
      type="checkbox"
      className="h-5 w-5 rounded border-neutral-300"
      checked={selected}
      onChange={onToggle}
      aria-label={`Select ${row.name}`}
    />
  );
}

function ProfileSummary({ row, companyId, canConfirm }: { row: WorkProfileReviewRow; companyId: number; canConfirm: boolean }): ReactElement {
  const profile = row.current_profile ?? (row.suggestion ? { ...row.suggestion } : null);
  const missingAverage = missingRateAverage(row);
  const fixAverage = missingAverage && canConfirm;
  const editLink = fixAverage
    ? <ButtonLink variant="outline" size="sm" to={employeeWorkProfilePath(companyId, row.employee_id, { returnTo: workProfilesPath(companyId) })}>Set two-rate overtime</ButtonLink>
    : <ButtonLink variant="ghost" size="sm" to={employeeEditPath(companyId, row.employee_id)}>Open employee</ButtonLink>;
  if (!profile) return <div className="lg:col-span-4">{editLink}</div>;
  return (
    <div className="grid grid-cols-2 gap-3 text-sm text-neutral-800 lg:col-span-4 lg:grid-cols-[minmax(0,0.95fr)_minmax(0,1.25fr)_minmax(0,1.5fr)_minmax(0,0.6fr)]">
      <SummaryField label="Starts on" value={formatDate(profile.effective_on)} />
      <SummaryField label="Overtime" value={overtimeLabel(profile)} />
      <SummaryField label="Timekeeping" value={TIMEKEEPING_LABELS[profile.timekeeping_mode]} />
      <SummaryField label="Hours / week" value={profile.standard_weekly_hours ? Number(profile.standard_weekly_hours) : '—'} />
      <div className="col-span-2 lg:col-span-4">
        {missingAverage && <p className={`mb-1 text-xs font-medium ${row.multiple_hourly_rates ? 'text-warning-800' : 'text-neutral-600'}`}>Two-rate overtime not set</p>}
        {editLink}
        {row.status === 'confirmed' && canConfirm && !fixAverage && <span className="ml-1 text-xs text-neutral-600">to change a confirmed profile.</span>}
      </div>
    </div>
  );
}

function SummaryField({ label, value }: { label: string; value: string | number }): ReactElement {
  return (
    <div className="min-w-0">
      <p className="text-xs font-semibold text-neutral-600 lg:sr-only">{label}</p>
      <p className="[overflow-wrap:anywhere]">{value}</p>
    </div>
  );
}

function EditableFields({ row, draft, onChange }: {
  row: WorkProfileReviewRow; draft: EmployeeWorkProfileInput; onChange: (patch: Partial<EmployeeWorkProfileInput>) => void;
}): ReactElement {
  const id = row.employee_id;
  const salary = draft.pay_basis === 'salary';
  const inPlace = row.mode === 'confirm_existing';
  return (
    <div className="grid grid-cols-[minmax(0,3fr)_minmax(0,2fr)] items-end gap-3 lg:col-span-4 lg:items-start lg:grid-cols-[minmax(0,0.95fr)_minmax(0,1.25fr)_minmax(0,1.5fr)_minmax(0,0.6fr)] lg:gap-4">
      <div className="min-w-0 lg:col-start-1 lg:row-start-1">
        <label htmlFor={`wp-${id}-start`} className="mb-1 block text-xs font-semibold text-neutral-600 lg:sr-only">Starts on</label>
        {inPlace ? (
          <p id={`wp-${id}-start`} className="flex min-h-11 items-center text-sm text-neutral-800" aria-label={`Start date for ${row.name}`}>
            {formatDate(draft.effective_on)} <span className="ml-1 text-xs text-neutral-500">(kept)</span>
          </p>
        ) : (
          <Input id={`wp-${id}-start`} type="date" min={row.earliest_effective_on ?? undefined} value={draft.effective_on}
            aria-label={`Start date for ${row.name}`}
            onChange={(event) => onChange({ effective_on: event.target.value })} />
        )}
      </div>
      <div className="min-w-0 lg:col-start-4 lg:row-start-1">
        <label htmlFor={`wp-${id}-hours`} className="mb-1 block text-xs font-semibold text-neutral-600 lg:sr-only">Hours / week{salary ? '' : ' (optional)'}</label>
        {inPlace ? (
          <p id={`wp-${id}-hours`} className="flex min-h-11 items-center text-sm text-neutral-800">{draft.standard_weekly_hours ? Number(draft.standard_weekly_hours) : '—'}</p>
        ) : (
          <NumericInput id={`wp-${id}-hours`} aria-label={`Standard weekly hours for ${row.name}`}
            value={draft.standard_weekly_hours ?? ''} min={0} max={168}
            onValueChange={(value) => onChange({ standard_weekly_hours: value ?? undefined })} />
        )}
      </div>
      <div className="col-span-2 min-w-0 lg:col-span-1 lg:col-start-2 lg:row-start-1">
        <label htmlFor={`wp-${id}-overtime`} className="mb-1 block text-xs font-semibold text-neutral-600 lg:sr-only">Overtime</label>
        {salary ? (
          <Select id={`wp-${id}-overtime`} aria-label={`Overtime status for ${row.name}`} value={draft.overtime_status}
            onChange={(event) => onChange({ overtime_status: event.target.value as EmployeeOvertimeStatus })}>
            <option value="needs_review">Choose status</option>
            <option value="exempt">Exempt from overtime</option>
            <option value="nonexempt">Eligible for overtime</option>
          </Select>
        ) : (
          <p id={`wp-${id}-overtime`} className="flex min-h-11 items-center text-sm text-neutral-800">{overtimeLabel(draft)}</p>
        )}
        {isHourlyNonexempt(draft) && (
          <label className="flex min-h-11 items-center gap-2 text-sm text-neutral-800">
            <input type="checkbox" className="h-5 w-5 shrink-0 rounded border-neutral-300"
              aria-label={`Use average for ${row.name}`} aria-describedby="two-rate-overtime-help"
              checked={draft.mixed_rate_pay_basis === WEIGHTED_AVERAGE_PAY_BASIS}
              onChange={(event) => onChange({ mixed_rate_pay_basis: event.target.checked ? WEIGHTED_AVERAGE_PAY_BASIS : null })} />
            Use average
          </label>
        )}
      </div>
      <div className="col-span-2 min-w-0 lg:col-span-1 lg:col-start-3 lg:row-start-1">
        <label htmlFor={`wp-${id}-mode`} className="mb-1 block text-xs font-semibold text-neutral-600 lg:sr-only">Timekeeping</label>
        {inPlace ? (
          <p id={`wp-${id}-mode`} className="flex min-h-11 items-center text-sm text-neutral-800">{TIMEKEEPING_LABELS[draft.timekeeping_mode]}</p>
        ) : (
          <Select id={`wp-${id}-mode`} aria-label={`Timekeeping method for ${row.name}`} value={draft.timekeeping_mode}
            onChange={(event) => onChange({ timekeeping_mode: event.target.value as EmployeeTimekeepingMode })}>
            {(Object.keys(TIMEKEEPING_LABELS) as EmployeeTimekeepingMode[]).map((mode) => (
              <option key={mode} value={mode}>{TIMEKEEPING_LABELS[mode]}</option>
            ))}
          </Select>
        )}
      </div>
    </div>
  );
}

// Extra fields a choice needs, each with the same plain-words note the
// single-profile panel shows.
function DetailFields({ row, draft, onChange }: {
  row: WorkProfileReviewRow; draft: EmployeeWorkProfileInput; onChange: (patch: Partial<EmployeeWorkProfileInput>) => void;
}): ReactElement | null {
  const id = row.employee_id;
  const salary = draft.pay_basis === 'salary';
  // Confirming in place keeps the schedule; only a new profile changes it.
  const showSchedule = salary && draft.timekeeping_mode === 'schedule_with_exceptions' && row.mode !== 'confirm_existing';
  if (!salary) return null;
  const total = scheduleTotal(draft.daily_schedule);
  const weekly = Number(draft.standard_weekly_hours || 0);
  return (
    <div className="mt-3 space-y-3">
      {draft.overtime_status === 'needs_review' && (
        <p className="rounded-xl border border-amber-200 bg-amber-50 px-3 py-2 text-xs leading-5 text-amber-900">{NEEDS_REVIEW_NOTE}</p>
      )}
      {draft.overtime_status === 'exempt' && (
        <div className="grid gap-3 rounded-xl border border-amber-200 bg-amber-50 p-3 sm:grid-cols-2">
          <div>
            <label htmlFor={`wp-${id}-category`} className="mb-1.5 block text-sm font-medium text-amber-950">Exemption category</label>
            <Select id={`wp-${id}-category`} value={draft.exemption_category || ''}
              onChange={(event) => onChange({ exemption_category: event.target.value })}>
              <option value="">Select the confirmed duties test</option>
              {EXEMPTION_CATEGORIES.map(([value, label]) => <option key={value} value={value}>{label}</option>)}
            </Select>
          </div>
          <div>
            <label htmlFor={`wp-${id}-exempt-reason`} className="mb-1.5 block text-sm font-medium text-amber-950">Basis for exemption</label>
            <Textarea id={`wp-${id}-exempt-reason`} rows={2} value={draft.exemption_reason || ''} placeholder={EXEMPT_REASON_PLACEHOLDER}
              onChange={(event) => onChange({ exemption_reason: event.target.value })} />
          </div>
        </div>
      )}
      {draft.overtime_status === 'nonexempt' && (
        <div className="grid gap-3 rounded-xl border border-primary-200 bg-primary-50 p-3 sm:grid-cols-[10rem_minmax(0,1fr)]">
          <div>
            <label htmlFor={`wp-${id}-covers`} className="mb-1.5 block text-sm font-medium text-primary-950">Hours covered by salary</label>
            <NumericInput id={`wp-${id}-covers`} value={draft.salary_covers_weekly_hours ?? ''} min={40} max={168}
              onValueChange={(value) => onChange({ salary_covers_weekly_hours: value ?? undefined })} />
          </div>
          <div>
            <label htmlFor={`wp-${id}-covers-reason`} className="mb-1.5 block text-sm font-medium text-primary-950">Basis or confirmation source</label>
            <Textarea id={`wp-${id}-covers-reason`} rows={2} value={draft.salary_coverage_reason || ''}
              placeholder="Example: Employment agreement confirms the weekly salary covers 45 straight-time hours."
              onChange={(event) => onChange({ salary_coverage_reason: event.target.value })} />
          </div>
          <p className="text-xs leading-5 text-primary-900 sm:col-span-2">{NONEXEMPT_SALARY_NOTE}</p>
        </div>
      )}
      {showSchedule && (
        <fieldset>
          <legend className="mb-1.5 flex w-full items-center justify-between gap-3 text-sm font-medium text-neutral-800">
            <span>Normal daily schedule</span>
            <span className={`text-xs font-semibold ${Math.abs(total - weekly) < 0.001 ? 'text-emerald-700' : 'text-danger-700'}`}>{total} / {weekly} hours</span>
          </legend>
          <div className="grid grid-cols-4 gap-2 sm:max-w-xl sm:grid-cols-7">
            {WEEKDAYS.map(([key, label]) => (
              <div key={key} className="min-w-0">
                <label htmlFor={`wp-${id}-${key}`} className="mb-1 block text-center text-xs font-medium text-neutral-600">{label}</label>
                <NumericInput id={`wp-${id}-${key}`} className="px-1 text-center" value={Number(draft.daily_schedule?.[key] || 0)} min={0} max={24}
                  onValueChange={(value) => onChange({ daily_schedule: { ...draft.daily_schedule, [key]: value || 0 } })} />
              </div>
            ))}
          </div>
        </fieldset>
      )}
    </div>
  );
}
