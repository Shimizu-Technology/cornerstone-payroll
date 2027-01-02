import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { formatDate, parseDay } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import {
  FIRST_PAYDAY_CHOICES,
  SCHEDULE_WEEKDAYS,
  buildNthWeekdayPreviewText,
  buildNthWeekdayReadOnlySummary,
  formatNthWeekdayExampleDate,
  isValidPaydayPair,
  isValidWeekday,
  nextNthWeekdayPeriodStart,
  secondPaydayChoicesFor,
  validateNthWeekdayEffectiveOn,
} from '@/lib/nthWeekdaySchedule';
import { companyOperatingProfilePath } from '@/lib/routes';
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { Link, useInRouterContext, useLocation } from 'react-router';
import { AlertTriangle, CalendarClock, CheckCircle2, Scale } from 'lucide-react';
import { MAX_PAY_DATE_OFFSET_DAYS } from '@/components/payroll/PaydayTimingWarning';
import { CLIENT_DEADLINES_ANCHOR, ClientDeadlinesCard, ComingPaydaysCard, ScrollToHash } from '@/components/payroll/ClientDeadlines';
import { PaydayCalendarCard } from '@/components/payroll/PaydayCalendarCard';
import { PaydayChangePreview, type PaydayFieldProblem } from '@/components/payroll/PaydayChangePreview';
import { Header } from '@/components/layout/Header';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { payScheduleSettingsApi, type CompanyPayScheduleSetting, type OpenCalculatedHistoryRun, type PaydayPreviewParams, type PaydayRuleKey, type PayScheduleChange, type PayScheduleSettingsResponse } from '@/services/api';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';
import { useStepUpPut } from '@/lib/useStepUpPost';

const WEEKDAYS = SCHEDULE_WEEKDAYS;
const HISTORY_REFETCH_DEBOUNCE_MS = 250;
const EFFECTIVE_DATE_BASELINE_ERROR_MESSAGE =
  'Could not check the holiday rule for that date. Retry before saving.';

function isIsoDate(value: string): boolean {
  return /^\d{4}-\d{2}-\d{2}$/.test(value) && parseDay(value) !== null;
}

function draftNeedsEffectiveDateBaseline(
  formState: Pick<FormState, 'effective_on' | 'pay_date_rule'>,
  savedEffectiveOn: string | null | undefined,
): boolean {
  return formState.pay_date_rule !== 'manual'
    && isIsoDate(formState.effective_on)
    && formState.effective_on !== (savedEffectiveOn || null);
}

function defaultHistoryCutoff(data: PayScheduleSettingsResponse): string {
  const settings = data.pay_schedule_settings;
  return settings.pay_schedule.effective_on || settings.upcoming_pay_schedule?.effective_on || guamBusinessDate();
}

const HOLIDAY_RULE_OPTIONS: readonly { value: PaydayRuleKey; label: string; summary: string }[] = [
  {
    value: 'keep_in_calendar_year',
    label: 'Previous business day (same year)',
    summary: 'If a payday falls on a weekend or bank holiday, pay the previous business day, keeping paydays in the same calendar year.',
  },
  {
    value: 'previous_business_day',
    label: 'Previous business day',
    summary: 'If a payday falls on a weekend or bank holiday, pay the previous business day.',
  },
  {
    value: 'next_business_day',
    label: 'Next business day',
    summary: 'If a payday falls on a weekend or bank holiday, pay the next business day (within 7 days of the period end).',
  },
  {
    value: 'no_shift',
    label: 'Keep the date',
    summary: 'If a payday falls on a weekend or bank holiday, keep the scheduled date.',
  },
];

/** What the choice means, beyond its label. */
const HOLIDAY_RULE_HELP: Record<PaydayRuleKey, string> = {
  keep_in_calendar_year: 'Pays a little early, except when that would move a January payday into December.',
  previous_business_day: 'Pays a little early.',
  next_business_day: 'Pays a little late, and never more than 7 days after the pay period ends.',
  no_shift: 'The payday stays on that day, though banks are closed.',
};

function holidayRuleLabel(rule: PaydayRuleKey | undefined): string {
  return HOLIDAY_RULE_OPTIONS.find((option) => option.value === rule)?.label ?? 'Keep the date';
}

const FREQUENCY_LABELS: Record<CompanyPayScheduleSetting['frequency'], string> = {
  weekly: 'Weekly',
  biweekly: 'Biweekly',
  semimonthly: 'Semimonthly',
  monthly: 'Monthly',
};

function buildReadOnlyScheduleSummary(schedule: CompanyPayScheduleSetting): string {
  if (schedule.period_rule === 'semimonthly_nth_weekdays') {
    return buildNthWeekdayReadOnlySummary({
      weekday: schedule.semimonthly_weekday,
      firstPayday: schedule.semimonthly_first_ordinal,
      secondPayday: schedule.semimonthly_second_ordinal,
      daysAfterPeriodEnd: schedule.pay_date_offset_days,
    }) ?? 'Twice a month on set weekdays (24 paydays/year).';
  }

  const payTiming = schedule.pay_date_rule === 'manual'
    ? 'manual pay dates'
    : schedule.pay_date_rule === 'semimonthly_15th_and_month_end'
      ? 'paid on the 15th and month end'
      : (() => {
          const days = schedule.pay_date_offset_days ?? 0;
          if (days === 0) return 'paid on the last day of the period';
          return `paid ${days} ${days === 1 ? 'day' : 'days'} after the period ends`;
        })();

  if (schedule.period_rule === 'manual') {
    const frequency = FREQUENCY_LABELS[schedule.frequency] ?? schedule.frequency;
    return schedule.pay_date_rule === 'manual'
      ? `${frequency} schedule with manual pay period and pay dates.`
      : `${frequency} schedule with manual pay period dates, ${payTiming}.`;
  }
  if (schedule.period_rule === 'weekly' || schedule.period_rule === 'biweekly') {
    const label = schedule.period_rule === 'weekly' ? 'Weekly' : 'Biweekly';
    const day = isValidWeekday(schedule.period_start_weekday) ? WEEKDAYS[schedule.period_start_weekday] : null;
    return day ? `${label}: periods start on ${day}, ${payTiming}.` : `${label}, ${payTiming}.`;
  }
  return `Twice a month: 1st–15th and 16th–month end, ${payTiming}.`;
}

function adjustTimeTrackingCutoff(
  daysAfterPeriodEnd: number,
  rule: FormState['time_tracking_cutoff_rule'],
  currentCutoff: number,
): number {
  if (rule !== 'before_pay_date') return currentCutoff;
  if (daysAfterPeriodEnd === 0) return currentCutoff > 0 ? 0 : currentCutoff;
  return currentCutoff >= daysAfterPeriodEnd ? Math.max(1, daysAfterPeriodEnd - 1) : currentCutoff;
}

function AppLink({ to, className, children }: { to: string; className: string; children: ReactNode }) {
  return useInRouterContext()
    ? <Link to={to} className={className}>{children}</Link>
    : <a href={to} className={className}>{children}</a>;
}

/** Why the box above can't be used. */
function FieldProblem({ id, message }: { id: string; message: string | null }) {
  return message ? <p id={id} role="alert" className="text-sm font-medium text-danger-700">{message}</p> : null;
}

/** ⌘K lands on a section (#client-deadlines, #coming-paydays); only inside a router. */
function HashLanding({ ready, formOpen, onOpenForm }: { ready: boolean; formOpen: boolean; onOpenForm: () => void }) {
  return useInRouterContext() ? <RoutedHashLanding ready={ready} formOpen={formOpen} onOpenForm={onOpenForm} /> : null;
}

function RoutedHashLanding({ ready, formOpen, onOpenForm }: { ready: boolean; formOpen: boolean; onOpenForm: () => void }) {
  const { hash, key } = useLocation();
  const inForm = hash === `#${CLIENT_DEADLINES_ANCHOR}`;
  // Picked again while this page is already open: the deadlines sit in the form, so open it first.
  useEffect(() => { if (inForm) onOpenForm(); }, [inForm, key, onOpenForm]);
  return <ScrollToHash ready={ready && (formOpen || !inForm)} />;
}

type PaydayShape = Pick<FormState, 'period_rule' | 'period_start_weekday' | 'pay_date_rule' | 'pay_date_offset_days'>;

/**
 * The weekday payday always falls on before the weekend and holiday rule,
 * for weekly and every-two-weeks schedules paid a set number of days after
 * the period ends; null when payday isn't on a set weekday.
 */
function setPaydayWeekday(schedule: PaydayShape): number | null {
  if (schedule.period_rule !== 'weekly' && schedule.period_rule !== 'biweekly') return null;
  if (schedule.pay_date_rule !== 'days_after_period_end') return null;
  return (((schedule.period_start_weekday + 6 + schedule.pay_date_offset_days) % 7) + 7) % 7;
}

/** The schedule fields a save sends. The payday preview is made from the same ones. */
function scheduleChange(form: FormState, { firmOps }: { firmOps: boolean }): PayScheduleChange {
  const weeks = form.period_rule === 'weekly' || form.period_rule === 'biweekly';
  const afterPeriodEnd = form.pay_date_rule === 'days_after_period_end';
  return {
    frequency: form.frequency,
    period_rule: form.period_rule,
    period_start_weekday: weeks ? form.period_start_weekday : null,
    period_anchor_date: form.period_rule === 'biweekly' ? form.period_anchor_date : null,
    ...(form.period_rule === 'semimonthly_nth_weekdays' ? {
      semimonthly_weekday: form.semimonthly_weekday,
      semimonthly_first_ordinal: form.semimonthly_first_ordinal,
      semimonthly_second_ordinal: form.semimonthly_second_ordinal,
    } : {}),
    pay_date_rule: form.pay_date_rule,
    pay_date_offset_days: afterPeriodEnd ? form.pay_date_offset_days : null,
    ...(afterPeriodEnd && form.pay_date_offset_days > MAX_PAY_DATE_OFFSET_DAYS ? {
      payday_exception_reason: form.payday_exception_reason.trim(),
      payday_exception_ends_on: form.payday_exception_ends_on || null,
    } : {}),
    payroll_cutoff_days_before: form.payroll_cutoff_days_before,
    time_tracking_cutoff_rule: form.time_tracking_cutoff_rule,
    time_tracking_cutoff_days: form.time_tracking_cutoff_days,
    payroll_cutoff_at_minutes: timeToMinutes(form.payroll_cutoff_time),
    timezone: 'Pacific/Guam',
    notes: form.notes,
    ...(firmOps ? {
      client_files_due_days_before_payday: form.client_files_due_days_before_payday,
      client_approval_due_days_before_payday: form.client_approval_due_days_before_payday,
    } : {}),
  };
}

// What people wrote stays out of the web address. A save needs the exception's
// reason, but no payday depends on it.
const PREVIEW_LEAVES_OUT = new Set(['notes', 'payday_exception_reason']);

/** What a save would send, so a field added to it later counts in the preview too. */
function paydayPreviewParams(form: FormState): PaydayPreviewParams {
  const schedule = scheduleChange(form, { firmOps: false });
  return {
    effective_on: form.effective_on,
    ...(form.pay_date_rule !== 'manual' ? { payday_non_business_day_rule: form.payday_non_business_day_rule } : {}),
    ...Object.fromEntries(Object.entries(schedule).filter(([field, value]) => value != null && value !== '' && !PREVIEW_LEAVES_OUT.has(field))),
    // Sent blank too: an exception without an end date isn't the same as the saved one's.
    ...('payday_exception_ends_on' in schedule ? { payday_exception_ends_on: schedule.payday_exception_ends_on ?? '' } : {}),
  };
}

type FormState = {
  effective_on: string;
  frequency: 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';
  period_rule: 'manual' | 'weekly' | 'biweekly' | 'semimonthly' | 'semimonthly_nth_weekdays';
  period_start_weekday: number;
  period_anchor_date: string;
  semimonthly_weekday: number;
  semimonthly_first_ordinal: number;
  semimonthly_second_ordinal: number;
  pay_date_rule: 'manual' | 'days_after_period_end' | 'semimonthly_15th_and_month_end';
  pay_date_offset_days: number;
  payday_non_business_day_rule: PaydayRuleKey;
  payday_exception_reason: string;
  payday_exception_ends_on: string;
  payroll_cutoff_days_before: number;
  time_tracking_cutoff_rule: 'before_pay_date' | 'after_previous_regular_payday';
  time_tracking_cutoff_days: number;
  payroll_cutoff_time: string;
  workweek_start_weekday: number;
  workweek_start_time: string;
  notes: string;
  // C-01 firm deadlines (payroll.firm_ops); null uses the default.
  client_files_due_days_before_payday: number | null;
  client_approval_due_days_before_payday: number | null;
};

function minutesToTime(minutes: number) {
  return `${String(Math.floor(minutes / 60)).padStart(2, '0')}:${String(minutes % 60).padStart(2, '0')}`;
}

function timeToMinutes(value: string) {
  const [hours, minutes] = value.split(':').map(Number);
  return (hours * 60) + minutes;
}

function nextEffectiveDate(current: string) {
  const today = guamBusinessDate();
  if (!current || current < today) return today;
  const next = new Date(`${current}T12:00:00Z`);
  next.setUTCDate(next.getUTCDate() + 1);
  return next.toISOString().slice(0, 10);
}

function buildForm(data: PayScheduleSettingsResponse): FormState {
  const { pay_schedule: schedule, upcoming_pay_schedule: upcoming, workweek, payday_rule: paydayRule } = data.pay_schedule_settings;
  const firstChoice = schedule.semimonthly_first_ordinal === 1 || schedule.semimonthly_first_ordinal === 2
    ? schedule.semimonthly_first_ordinal : 2;
  const secondChoice = isValidPaydayPair(firstChoice, schedule.semimonthly_second_ordinal)
    ? schedule.semimonthly_second_ordinal! : secondPaydayChoicesFor(firstChoice)[0].value;
  const weekday = isValidWeekday(schedule.semimonthly_weekday) ? schedule.semimonthly_weekday : 3;
  const daysAfter = schedule.pay_date_offset_days ?? 0;
  const baseEffective = nextEffectiveDate([schedule.effective_on, upcoming?.effective_on, workweek.effective_on].filter(Boolean).sort().at(-1) || '');
  const effectiveOn = schedule.period_rule === 'semimonthly_nth_weekdays'
    ? (nextNthWeekdayPeriodStart({
        weekday,
        firstPayday: firstChoice,
        secondPayday: secondChoice,
        daysAfterPeriodEnd: daysAfter,
      }, baseEffective) ?? baseEffective)
    : baseEffective;
  return {
    effective_on: effectiveOn,
    frequency: schedule.frequency,
    period_rule: schedule.period_rule,
    period_start_weekday: schedule.period_start_weekday ?? 0,
    period_anchor_date: schedule.period_anchor_date || '',
    semimonthly_weekday: weekday,
    semimonthly_first_ordinal: firstChoice,
    semimonthly_second_ordinal: secondChoice,
    pay_date_rule: schedule.pay_date_rule,
    pay_date_offset_days: daysAfter,
    payday_non_business_day_rule: paydayRule?.rule ?? 'keep_in_calendar_year',
    payday_exception_reason: '',
    payday_exception_ends_on: '',
    payroll_cutoff_days_before: schedule.payroll_cutoff_days_before ?? 7,
    time_tracking_cutoff_rule: schedule.time_tracking_cutoff_rule ?? 'before_pay_date',
    time_tracking_cutoff_days: schedule.time_tracking_cutoff_days ?? 7,
    payroll_cutoff_time: minutesToTime(schedule.payroll_cutoff_at_minutes ?? 1020),
    workweek_start_weekday: workweek.starts_on_weekday,
    workweek_start_time: minutesToTime(workweek.starts_at_minutes),
    notes: schedule.notes || '',
    client_files_due_days_before_payday: schedule.client_files_due_days_before_payday ?? null,
    client_approval_due_days_before_payday: schedule.client_approval_due_days_before_payday ?? null,
  };
}

export function PayScheduleSettings() {
  const { isLoading: authLoading, isSuperAdmin } = useAuth();
  const { activeCompany, activeCompanyId, loading: companyLoading } = useCompany();
  const companyReady = !authLoading && !companyLoading && activeCompany != null && activeCompanyId != null && activeCompany.id === activeCompanyId;
  const [scopeCompanyId] = useState(activeCompanyId);
  // Changing the time-tracking lock rule while the time cutoff is on asks for a fresh sign-in check.
  const putWithStepUp = useStepUpPut();
  const hasConfigurationAccess = useSelectedCompanyCapability('manage_client_configuration', scopeCompanyId);
  const canConfigure = companyReady && hasConfigurationAccess && canWriteCompany(activeCompany, 'manage_client_configuration');
  const isReadOnlySummaryOnly = companyReady && !hasConfigurationAccess;
  const readOnlyReason = !companyReady
    ? 'Access to the selected company is still being checked. You can review the schedule; your entries are preserved.'
    : !hasConfigurationAccess
      ? 'You can review this schedule. Ask an administrator for permission to change client configuration.'
      : companyReadOnlyMessage(activeCompany);
  const [response, setResponse] = useState<PayScheduleSettingsResponse | null>(null);
  const [historyRuns, setHistoryRuns] = useState<OpenCalculatedHistoryRun[]>([]);
  const [effectiveDateRuleBaseline, setEffectiveDateRuleBaseline] = useState<{
    effectiveOn: string;
    rule: PaydayRuleKey;
  } | null>(null);
  const [effectiveDateBaselineError, setEffectiveDateBaselineError] = useState<{
    effectiveOn: string;
    message: string;
  } | null>(null);
  const [effectiveDateBaselineRetryCount, setEffectiveDateBaselineRetryCount] = useState(0);
  const effectiveDateRuleBaselineRef = useRef<{
    effectiveOn: string;
    rule: PaydayRuleKey;
  } | null>(null);
  const failedEffectiveOnRef = useRef<string | null>(null);
  const immediateBaselineFetchRef = useRef(false);
  const effectiveDateFetchGenRef = useRef(0);
  const fetchedHistoryCutoffRef = useRef<string | null>(null);
  const settingsRequestGenRef = useRef(0);
  const conflictReloadAbortRef = useRef<AbortController | null>(null);
  const holidayRuleTouchedRef = useRef(false);
  const [form, setForm] = useState<FormState | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  // A confirmed schedule stays a short summary until someone asks to change it.
  const [editing, setEditing] = useState(() => typeof window !== 'undefined' && window.location.hash === `#${CLIENT_DEADLINES_ANCHOR}`);
  const openForm = useCallback(() => setEditing(true), []);
  const [reloadingConflict, setReloadingConflict] = useState(false);
  const [holidayRuleTouched, setHolidayRuleTouched] = useState(false);
  const [errorConflict, setErrorConflict] = useState(false);
  const [conflictReloadSummary, setConflictReloadSummary] = useState<string | null>(null);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);

  const updateEffectiveDateRuleBaseline = useCallback((
    next: { effectiveOn: string; rule: PaydayRuleKey } | null,
  ) => {
    effectiveDateRuleBaselineRef.current = next;
    setEffectiveDateRuleBaseline(next);
  }, []);

  const load = useCallback(async () => {
    const requestGen = ++settingsRequestGenRef.current;
    effectiveDateFetchGenRef.current += 1;
    conflictReloadAbortRef.current?.abort();
    conflictReloadAbortRef.current = null;
    setReloadingConflict(false);
    try {
      setLoading(true);
      setError(null);
      setErrorConflict(false);
      setConflictReloadSummary(null);
      failedEffectiveOnRef.current = null;
      immediateBaselineFetchRef.current = false;
      setEffectiveDateBaselineError(null);
      updateEffectiveDateRuleBaseline(null);
      holidayRuleTouchedRef.current = false;
      setHolidayRuleTouched(false);
      const data = await payScheduleSettingsApi.get();
      if (requestGen !== settingsRequestGenRef.current) return;
      const nextForm = buildForm(data);
      fetchedHistoryCutoffRef.current = defaultHistoryCutoff(data);
      immediateBaselineFetchRef.current = draftNeedsEffectiveDateBaseline(
        nextForm,
        data.pay_schedule_settings.pay_schedule.effective_on,
      );
      setHistoryRuns(data.pay_schedule_settings.open_calculated_history_runs ?? []);
      setResponse(data);
      setForm(nextForm);
    } catch (err) {
      if (requestGen !== settingsRequestGenRef.current) return;
      setError(err instanceof Error ? err.message : 'Failed to load pay schedule settings');
    } finally {
      if (requestGen === settingsRequestGenRef.current) {
        setLoading(false);
      }
    }
  }, [setError, updateEffectiveDateRuleBaseline]);

  const reloadLatestAfterConflict = useCallback(async () => {
    if (reloadingConflict || saving) return;
    const requestGen = ++settingsRequestGenRef.current;
    effectiveDateFetchGenRef.current += 1;
    conflictReloadAbortRef.current?.abort();
    const controller = new AbortController();
    conflictReloadAbortRef.current = controller;
    try {
      setReloadingConflict(true);
      const draftEffectiveOn = form?.effective_on && isIsoDate(form.effective_on) ? form.effective_on : undefined;
      const latest = await payScheduleSettingsApi.get(
        draftEffectiveOn ? { effective_on: draftEffectiveOn } : undefined,
        { signal: controller.signal },
      );
      if (requestGen !== settingsRequestGenRef.current || controller.signal.aborted) return;
      const prev = response?.pay_schedule_settings;
      const next = latest.pay_schedule_settings;
      const changes: string[] = [];
      const prevEffectiveRule = draftEffectiveOn && effectiveDateRuleBaseline?.effectiveOn === draftEffectiveOn
        ? effectiveDateRuleBaseline.rule
        : prev?.payday_rule?.rule;
      const nextEffectiveRule = next.payday_rule_at_effective_on?.rule ?? next.payday_rule?.rule;
      if (nextEffectiveRule && nextEffectiveRule !== prevEffectiveRule) {
        changes.push(`Holiday rule is now ${holidayRuleLabel(nextEffectiveRule)}.`);
      }
      if (
        prev
        && (next.pay_schedule.effective_on !== prev.pay_schedule.effective_on
          || next.pay_schedule.period_rule !== prev.pay_schedule.period_rule)
      ) {
        changes.push(`Saved schedule is now effective ${formatDate(next.pay_schedule.effective_on)}.`);
      }
      if (
        prev
        && next.upcoming_pay_schedule?.effective_on
        && next.upcoming_pay_schedule.effective_on !== prev.upcoming_pay_schedule?.effective_on
      ) {
        changes.push(`Upcoming schedule is now effective ${formatDate(next.upcoming_pay_schedule.effective_on)}.`);
      }
      if (prev && next.workweek.starts_on_weekday !== prev.workweek.starts_on_weekday) {
        changes.push(`Overtime workweek now starts on ${WEEKDAYS[next.workweek.starts_on_weekday]}.`);
      }
      const nextBaseline = draftEffectiveOn && next.payday_rule_at_effective_on?.rule
        ? { effectiveOn: draftEffectiveOn, rule: next.payday_rule_at_effective_on.rule }
        : null;
      const needsDraftBaseline = Boolean(
        draftEffectiveOn
        && form?.pay_date_rule !== 'manual'
        && draftEffectiveOn !== (next.pay_schedule.effective_on || null),
      );
      fetchedHistoryCutoffRef.current = nextBaseline || !needsDraftBaseline
        ? (draftEffectiveOn ?? defaultHistoryCutoff(latest))
        : null;
      setHistoryRuns(next.open_calculated_history_runs ?? []);
      updateEffectiveDateRuleBaseline(nextBaseline);
      if (needsDraftBaseline && !nextBaseline && draftEffectiveOn) {
        failedEffectiveOnRef.current = draftEffectiveOn;
        setEffectiveDateBaselineError({
          effectiveOn: draftEffectiveOn,
          message: EFFECTIVE_DATE_BASELINE_ERROR_MESSAGE,
        });
      } else {
        failedEffectiveOnRef.current = null;
        setEffectiveDateBaselineError(null);
      }
      setResponse(latest);
      setErrorConflict(false);
      setError(null);
      setConflictReloadSummary(
        changes.length > 0
          ? `Latest settings loaded. ${changes.join(' ')} Your draft changes were kept — review and save again.`
          : 'Latest settings loaded. Your draft changes were kept — review and save again.',
      );
    } catch (err) {
      if (requestGen !== settingsRequestGenRef.current || controller.signal.aborted) return;
      setError(err instanceof Error ? err.message : 'Failed to reload latest pay schedule settings');
    } finally {
      if (conflictReloadAbortRef.current === controller) {
        conflictReloadAbortRef.current = null;
        setReloadingConflict(false);
      }
    }
  }, [effectiveDateRuleBaseline, form?.effective_on, form?.pay_date_rule, reloadingConflict, response, saving, setError, updateEffectiveDateRuleBaseline]);

  useEffect(() => {
    void load();
    return () => {
      conflictReloadAbortRef.current?.abort();
      conflictReloadAbortRef.current = null;
    };
  }, [load]);

  const current = response?.pay_schedule_settings;
  const savedEffectiveOn = current?.pay_schedule.effective_on || null;
  const savedWasNthWeekday = current?.pay_schedule.period_rule === 'semimonthly_nth_weekdays';

  useEffect(() => {
    if (!canConfigure || isReadOnlySummaryOnly || saving || reloadingConflict || !response) return;
    const effectiveOn = form?.effective_on ?? '';
    const payDateRule = form?.pay_date_rule;
    if (!isIsoDate(effectiveOn)) return;
    const needsBaseline = Boolean(
      payDateRule
      && payDateRule !== 'manual'
      && effectiveOn !== savedEffectiveOn,
    );
    const hasBaseline = effectiveDateRuleBaselineRef.current?.effectiveOn === effectiveOn;
    const hasHistoryForEffectiveOn = fetchedHistoryCutoffRef.current !== null
      && fetchedHistoryCutoffRef.current >= effectiveOn;
    if (hasHistoryForEffectiveOn && (!needsBaseline || hasBaseline)) return;
    if (failedEffectiveOnRef.current === effectiveOn) return;

    let cancelled = false;
    const requestGen = settingsRequestGenRef.current;
    const fetchGen = ++effectiveDateFetchGenRef.current;
    const controller = new AbortController();
    const immediate = needsBaseline && immediateBaselineFetchRef.current;
    if (immediate) {
      immediateBaselineFetchRef.current = false;
    }

    const runFetch = () => {
      void payScheduleSettingsApi
        .get({ effective_on: effectiveOn }, { signal: controller.signal })
        .then((data) => {
          if (
            cancelled
            || controller.signal.aborted
            || requestGen !== settingsRequestGenRef.current
            || fetchGen !== effectiveDateFetchGenRef.current
          ) {
            return;
          }
          setHistoryRuns(data.pay_schedule_settings.open_calculated_history_runs ?? []);
          const effectiveRule = data.pay_schedule_settings.payday_rule_at_effective_on?.rule;
          if (effectiveRule) {
            fetchedHistoryCutoffRef.current = effectiveOn;
            failedEffectiveOnRef.current = null;
            setEffectiveDateBaselineError(null);
            updateEffectiveDateRuleBaseline({ effectiveOn, rule: effectiveRule });
            setForm((prevForm) => {
              if (!prevForm || prevForm.effective_on !== effectiveOn) return prevForm;
              if (holidayRuleTouchedRef.current) return prevForm;
              const autoDefaultedLagZero = !savedWasNthWeekday
                && prevForm.period_rule === 'semimonthly_nth_weekdays'
                && prevForm.pay_date_offset_days === 0;
              if (autoDefaultedLagZero) return prevForm;
              if (prevForm.payday_non_business_day_rule === effectiveRule) return prevForm;
              return { ...prevForm, payday_non_business_day_rule: effectiveRule };
            });
          } else if (needsBaseline) {
            failedEffectiveOnRef.current = effectiveOn;
            setEffectiveDateBaselineError({
              effectiveOn,
              message: EFFECTIVE_DATE_BASELINE_ERROR_MESSAGE,
            });
          } else {
            fetchedHistoryCutoffRef.current = effectiveOn;
          }
        })
        .catch(() => {
          if (
            cancelled
            || controller.signal.aborted
            || requestGen !== settingsRequestGenRef.current
            || fetchGen !== effectiveDateFetchGenRef.current
          ) {
            return;
          }
          if (needsBaseline) {
            failedEffectiveOnRef.current = effectiveOn;
            setEffectiveDateBaselineError({
              effectiveOn,
              message: EFFECTIVE_DATE_BASELINE_ERROR_MESSAGE,
            });
          }
        });
    };

    if (immediate) {
      runFetch();
      return () => {
        cancelled = true;
        controller.abort();
      };
    }

    const timer = window.setTimeout(runFetch, HISTORY_REFETCH_DEBOUNCE_MS);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [
    canConfigure,
    effectiveDateBaselineRetryCount,
    form?.effective_on,
    form?.pay_date_rule,
    isReadOnlySummaryOnly,
    reloadingConflict,
    response,
    savedEffectiveOn,
    savedWasNthWeekday,
    saving,
    updateEffectiveDateRuleBaseline,
  ]);

  const aireConnected = current?.aire_connected === true;
  const minimumOffset = aireConnected ? 2 : 0;
  const maximumOffset = isSuperAdmin ? 31 : MAX_PAY_DATE_OFFSET_DAYS;
  // What the payday preview refused, shown beside the box it came from.
  const [previewProblem, setPreviewProblem] = useState<PaydayFieldProblem | null>(null);
  const problemWith = (field: PaydayFieldProblem['field']) => previewProblem?.field === field ? previewProblem.message : null;
  const offsetProblem = problemWith('pay_date_offset_days');
  const cutoffProblem = problemWith('time_tracking_cutoff_days');
  const exceptionEndProblem = problemWith('payday_exception_ends_on');
  const requiresException = form?.pay_date_rule === 'days_after_period_end' && form.pay_date_offset_days > MAX_PAY_DATE_OFFSET_DAYS;
  const savedExceptions = [current?.pay_schedule, current?.upcoming_pay_schedule].filter(schedule => schedule?.payday_exception_reason);
  const firmOps = current?.firm_ops_enabled === true;
  const firmDefaults = current?.firm_deadline_defaults ?? { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 };
  const needsConfirmation = current?.pay_schedule.confirmation_status !== 'confirmed' || current?.workweek.confirmation_status !== 'confirmed';
  const sourceLabel = useMemo(() => ({
    operator_confirmed: 'Confirmed by your firm',
    production_inferred: 'Worked out from past payrolls',
    legacy_system_default: 'Not set up yet',
  }[current?.pay_schedule.source || 'legacy_system_default']), [current?.pay_schedule.source]);

  const openHistoryBeforeEffective = useMemo(() => {
    if (historyRuns.length === 0) return [];
    if (isReadOnlySummaryOnly) return historyRuns;
    if (!form?.effective_on) return [];
    return historyRuns.filter((run) => run.start_date < form.effective_on);
  }, [historyRuns, form?.effective_on, isReadOnlySummaryOnly]);
  const latestEffectiveOn = useMemo(
    () => [
      current?.pay_schedule.effective_on,
      current?.upcoming_pay_schedule?.effective_on,
      current?.workweek.effective_on,
    ].filter(Boolean).sort().at(-1) || null,
    [
      current?.pay_schedule.effective_on,
      current?.upcoming_pay_schedule?.effective_on,
      current?.workweek.effective_on,
    ],
  );
  const isNthWeekday = form?.period_rule === 'semimonthly_nth_weekdays';
  const secondPaydayOptions = useMemo(
    () => secondPaydayChoicesFor(form?.semimonthly_first_ordinal ?? 2),
    [form?.semimonthly_first_ordinal],
  );
  const previewReferenceDate = useMemo(() => {
    const today = guamBusinessDate();
    if (!form?.effective_on || form.effective_on < today) return today;
    return form.effective_on;
  }, [form?.effective_on]);
  const nthWeekdayPreview = useMemo(() => {
    if (!form || form.period_rule !== 'semimonthly_nth_weekdays') return null;
    const daysAfter = form.pay_date_rule === 'days_after_period_end' ? form.pay_date_offset_days : 0;
    return buildNthWeekdayPreviewText({
      weekday: form.semimonthly_weekday,
      firstPayday: form.semimonthly_first_ordinal,
      secondPayday: form.semimonthly_second_ordinal,
      daysAfterPeriodEnd: daysAfter,
    }, previewReferenceDate);
  }, [form, previewReferenceDate]);
  const nthWeekdayEffectiveValidation = useMemo(() => {
    if (!form || form.period_rule !== 'semimonthly_nth_weekdays' || form.pay_date_rule !== 'days_after_period_end') {
      return null;
    }
    return validateNthWeekdayEffectiveOn({
      weekday: form.semimonthly_weekday,
      firstPayday: form.semimonthly_first_ordinal,
      secondPayday: form.semimonthly_second_ordinal,
      daysAfterPeriodEnd: form.pay_date_offset_days,
    }, form.effective_on, latestEffectiveOn);
  }, [form, latestEffectiveOn]);
  const readOnlyScheduleSummary = useMemo(
    () => (current ? buildReadOnlyScheduleSummary(current.pay_schedule) : null),
    [current],
  );
  const savedHolidayOption = useMemo(
    () => HOLIDAY_RULE_OPTIONS.find((option) => option.value === current?.payday_rule?.rule),
    [current?.payday_rule?.rule],
  );
  const bankClosureLabel = current?.payday_rule?.calendar === 'fed_only'
    ? 'Federal Reserve holidays only'
    : 'Federal Reserve and Guam holidays';

  const busy = saving || reloadingConflict;
  const currentEffectiveOn = form?.effective_on ?? '';
  const differsFromSavedEffectiveOn = Boolean(
    form
    && isIsoDate(currentEffectiveOn)
    && currentEffectiveOn !== savedEffectiveOn,
  );
  const requiresEffectiveDateBaseline = Boolean(
    canConfigure
    && !isReadOnlySummaryOnly
    && form
    && form.pay_date_rule !== 'manual'
    && differsFromSavedEffectiveOn,
  );
  const hasBaselineForCurrentEffectiveOn = Boolean(
    isIsoDate(currentEffectiveOn)
    && effectiveDateRuleBaseline?.effectiveOn === currentEffectiveOn,
  );
  const baselineErrorForCurrentEffectiveOn =
    effectiveDateBaselineError?.effectiveOn === currentEffectiveOn
      ? effectiveDateBaselineError.message
      : null;
  const baselinePending = Boolean(
    requiresEffectiveDateBaseline
    && !hasBaselineForCurrentEffectiveOn
    && !baselineErrorForCurrentEffectiveOn,
  );
  const baselineFailed = Boolean(
    requiresEffectiveDateBaseline
    && !hasBaselineForCurrentEffectiveOn
    && Boolean(baselineErrorForCurrentEffectiveOn),
  );
  const baselineBlocksSave = requiresEffectiveDateBaseline && !hasBaselineForCurrentEffectiveOn;

  const clearEffectiveDateBaselineError = () => {
    failedEffectiveOnRef.current = null;
    setEffectiveDateBaselineError(null);
  };

  const handleEffectiveOnChange = (nextEffectiveOn: string) => {
    immediateBaselineFetchRef.current = false;
    clearEffectiveDateBaselineError();
    setForm((prevForm) => {
      if (!prevForm) return prevForm;
      const returningToSaved = savedEffectiveOn !== null && nextEffectiveOn === savedEffectiveOn;
      const autoDefaultedLagZero = !savedWasNthWeekday
        && prevForm.period_rule === 'semimonthly_nth_weekdays'
        && prevForm.pay_date_offset_days === 0;
      const restoredRule = returningToSaved && !holidayRuleTouchedRef.current && !autoDefaultedLagZero
        ? (current?.payday_rule?.rule ?? 'keep_in_calendar_year')
        : prevForm.payday_non_business_day_rule;
      return {
        ...prevForm,
        effective_on: nextEffectiveOn,
        payday_non_business_day_rule: restoredRule,
      };
    });
  };

  const retryEffectiveDateBaseline = () => {
    if (busy || !canConfigure) return;
    failedEffectiveOnRef.current = null;
    fetchedHistoryCutoffRef.current = null;
    immediateBaselineFetchRef.current = true;
    setEffectiveDateBaselineError(null);
    setEffectiveDateBaselineRetryCount((count) => count + 1);
  };

  const reset = () => {
    if (busy) return;
    effectiveDateFetchGenRef.current += 1;
    failedEffectiveOnRef.current = null;
    if (response) {
      const nextForm = buildForm(response);
      setForm(nextForm);
      fetchedHistoryCutoffRef.current = defaultHistoryCutoff(response);
      immediateBaselineFetchRef.current = draftNeedsEffectiveDateBaseline(
        nextForm,
        response.pay_schedule_settings.pay_schedule.effective_on,
      );
      setEffectiveDateBaselineRetryCount((count) => count + 1);
    } else {
      immediateBaselineFetchRef.current = false;
    }
    updateEffectiveDateRuleBaseline(null);
    setEffectiveDateBaselineError(null);
    holidayRuleTouchedRef.current = false;
    setHolidayRuleTouched(false);
    setErrorConflict(false);
    setConflictReloadSummary(null);
    setError(null);
    setSuccess(null);
    setEditing(false);
  };

  const confirmWorkweek = async () => {
    if (!form || busy || !canConfigure) return;
    if (!form.effective_on || form.notes.trim().length < 5) {
      setError('Enter the workweek’s effective date and who confirmed it.');
      return;
    }
    const requestGen = ++settingsRequestGenRef.current;
    effectiveDateFetchGenRef.current += 1;
    conflictReloadAbortRef.current?.abort();
    conflictReloadAbortRef.current = null;
    setReloadingConflict(false);
    try {
      setSaving(true);
      setError(null);
      setConflictReloadSummary(null);
      setSuccess(null);
      const data = await payScheduleSettingsApi.update({
        effective_on: form.effective_on,
        workweek_only: true,
        workweek: {
          starts_on_weekday: form.workweek_start_weekday,
          starts_at_minutes: 0,
          timezone: 'Pacific/Guam',
          notes: form.notes.trim(),
        },
      }, putWithStepUp);
      if (requestGen !== settingsRequestGenRef.current) return;
      const nextForm = buildForm(data);
      fetchedHistoryCutoffRef.current = defaultHistoryCutoff(data);
      setHistoryRuns(data.pay_schedule_settings.open_calculated_history_runs ?? []);
      failedEffectiveOnRef.current = null;
      immediateBaselineFetchRef.current = draftNeedsEffectiveDateBaseline(
        nextForm,
        data.pay_schedule_settings.pay_schedule.effective_on,
      );
      setEffectiveDateBaselineError(null);
      updateEffectiveDateRuleBaseline(null);
      setResponse(data);
      setForm(nextForm);
      holidayRuleTouchedRef.current = false;
      setHolidayRuleTouched(false);
      setErrorConflict(false);
      setSuccess(`Workweek confirmed from ${formatDate(form.effective_on)}. Open an existing draft and select Use confirmed workweek to apply it there.`);
    } catch (err) {
      if (requestGen !== settingsRequestGenRef.current) return;
      setError(err instanceof Error ? err.message : 'Failed to confirm the workweek');
    } finally {
      if (requestGen === settingsRequestGenRef.current) {
        setSaving(false);
      }
    }
  };

  const save = async () => {
    if (!form || busy || !canConfigure || baselineBlocksSave) return;
    const cutoffMinutes = timeToMinutes(form.payroll_cutoff_time);
    if (form.notes.trim().length < 5) {
      setError('Say who confirmed this schedule, or where it came from, under “Who told you this?”');
      return;
    }
    if (!Number.isInteger(cutoffMinutes) || cutoffMinutes < 0 || cutoffMinutes > 1439) {
      setError('Choose a valid Guam payroll cutoff time.');
      return;
    }
    if ((form.period_rule === 'weekly' || form.period_rule === 'biweekly') && Number.isNaN(form.period_start_weekday)) {
      setError('Choose the weekday when the payroll period starts.');
      return;
    }
    if (form.period_rule === 'biweekly' && !form.period_anchor_date) {
      setError('Pick the first day of any two-week pay period you’re sure of.');
      return;
    }
    if (form.period_rule === 'biweekly' && new Date(`${form.period_anchor_date}T12:00:00`).getDay() !== form.period_start_weekday) {
      setError(`The known period start date has to be a ${WEEKDAYS[form.period_start_weekday]}.`);
      return;
    }
    if (form.period_rule === 'semimonthly_nth_weekdays') {
      if (!isValidWeekday(form.semimonthly_weekday)) {
        setError('Choose a payday weekday.');
        return;
      }
      if (!isValidPaydayPair(form.semimonthly_first_ordinal, form.semimonthly_second_ordinal)) {
        setError('Choose two paydays at least two weeks apart.');
        return;
      }
      if (form.frequency !== 'semimonthly') {
        setError('Twice a month on set weekdays requires a semimonthly pay frequency.');
        return;
      }
      if (form.pay_date_rule !== 'days_after_period_end') {
        setError('Twice a month on set weekdays requires Days after period ends.');
        return;
      }
      if (nthWeekdayEffectiveValidation && !nthWeekdayEffectiveValidation.valid && nthWeekdayEffectiveValidation.message) {
        setError(nthWeekdayEffectiveValidation.message);
        return;
      }
    }
    if (form.pay_date_rule === 'semimonthly_15th_and_month_end') {
      setError('Choose a different pay-date rule for the new schedule. The current legacy schedule can continue until the change takes effect.');
      return;
    }
    if (form.pay_date_rule === 'days_after_period_end' && aireConnected && form.pay_date_offset_days < minimumOffset) {
      setError('AIRE needs payday at least 2 days after period end.');
      return;
    }
    if (form.pay_date_rule === 'days_after_period_end' && (
      !Number.isInteger(form.pay_date_offset_days) || form.pay_date_offset_days < minimumOffset || form.pay_date_offset_days > maximumOffset
    )) {
      setError(`Choose between ${minimumOffset} and ${maximumOffset} calendar days after the period ends.`);
      return;
    }
    if (requiresException && !form.payday_exception_reason.trim()) {
      setError('Enter a reason for the payday exception.');
      return;
    }
    if (form.payroll_cutoff_days_before !== 7) {
      setError('Payroll cutoff must be seven calendar days before the pay date.');
      return;
    }
    if (!Number.isInteger(form.time_tracking_cutoff_days) || form.time_tracking_cutoff_days < 0 || form.time_tracking_cutoff_days > 31) {
      setError('Choose a time-tracking cutoff between zero and 31 calendar days.');
      return;
    }
    const filesDueDays = form.client_files_due_days_before_payday ?? firmDefaults.client_files_due_days_before_payday;
    const approvalDueDays = form.client_approval_due_days_before_payday ?? firmDefaults.client_approval_due_days_before_payday;
    if (firmOps && [filesDueDays, approvalDueDays].some(days => !Number.isInteger(days) || days < 0 || days > firmDefaults.max_days_before_payday)) {
      setError(`Choose Files due and Approve by between 0 and ${firmDefaults.max_days_before_payday} calendar days before payday.`);
      return;
    }
    if (firmOps && filesDueDays < approvalDueDays) {
      setError('Files due must be at least as many days before payday as Approve by.');
      return;
    }
    const hasBaselineForEffectiveOn = effectiveDateRuleBaseline?.effectiveOn === form.effective_on;
    if (requiresEffectiveDateBaseline && !hasBaselineForEffectiveOn) {
      return;
    }
    const requestGen = ++settingsRequestGenRef.current;
    effectiveDateFetchGenRef.current += 1;
    conflictReloadAbortRef.current?.abort();
    conflictReloadAbortRef.current = null;
    setReloadingConflict(false);
    try {
      setSaving(true);
      setError(null);
      setErrorConflict(false);
      setConflictReloadSummary(null);
      setSuccess(null);
      const baselineHolidayRule = hasBaselineForEffectiveOn
        ? effectiveDateRuleBaseline.rule
        : (current?.payday_rule?.rule ?? 'keep_in_calendar_year');
      const includeHolidayRule = form.pay_date_rule !== 'manual'
        && (
          hasBaselineForEffectiveOn
            ? form.payday_non_business_day_rule !== baselineHolidayRule
            : (holidayRuleTouched || form.payday_non_business_day_rule !== baselineHolidayRule)
        );
      const data = await payScheduleSettingsApi.update({
        effective_on: form.effective_on,
        ...(includeHolidayRule ? {
          payday_non_business_day_rule: form.payday_non_business_day_rule,
          operating_profile_lock_version: current?.operating_profile_lock_version ?? 0,
        } : {}),
        pay_schedule: scheduleChange(form, { firmOps }),
        workweek: {
          starts_on_weekday: form.workweek_start_weekday,
          starts_at_minutes: 0,
          timezone: 'Pacific/Guam',
          notes: form.notes,
        },
      }, putWithStepUp);
      if (requestGen !== settingsRequestGenRef.current) return;
      const nextForm = buildForm(data);
      fetchedHistoryCutoffRef.current = defaultHistoryCutoff(data);
      setHistoryRuns(data.pay_schedule_settings.open_calculated_history_runs ?? []);
      failedEffectiveOnRef.current = null;
      immediateBaselineFetchRef.current = draftNeedsEffectiveDateBaseline(
        nextForm,
        data.pay_schedule_settings.pay_schedule.effective_on,
      );
      setEffectiveDateBaselineError(null);
      updateEffectiveDateRuleBaseline(null);
      setResponse(data);
      setForm(nextForm);
      holidayRuleTouchedRef.current = false;
      setHolidayRuleTouched(false);
      setErrorConflict(false);
      setEditing(false);
      setSuccess(`Saved. This schedule and workweek start ${formatDate(form.effective_on)}. Payrolls already made didn’t change.`);
    } catch (err) {
      if (requestGen !== settingsRequestGenRef.current) return;
      const status = typeof err === 'object' && err !== null && 'status' in err
        ? (err as { status?: unknown }).status
        : undefined;
      if (status === 409) {
        setErrorConflict(true);
        setError('Someone else updated this client’s holiday rule or schedule while you were editing. Reload the latest settings and review them before saving again.');
      } else {
        setErrorConflict(false);
        setError(err instanceof Error ? err.message : 'Failed to save pay schedule settings');
      }
    } finally {
      if (requestGen === settingsRequestGenRef.current) {
        setSaving(false);
      }
    }
  };

  if (loading || !form || !current) {
    return <div className="p-8 text-center text-neutral-500">Loading pay schedule settings…</div>;
  }

  const historyNotice = openHistoryBeforeEffective.length > 0 && (
    <div role="status" aria-label="Prior-provider history notice" className="flex items-start gap-3 rounded-xl border border-warning-300 bg-warning-50 px-4 py-3 text-sm leading-6 text-warning-950">
      <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" aria-hidden="true" />
      <div className="min-w-0 space-y-1">
        <p className="break-words font-medium">Older history entries are still open. Record them as prior-provider history before the first live payroll.</p>
        {activeCompanyId != null && (
          <AppLink
            to={`/companies/${activeCompanyId}/prior-provider-history`}
            className="inline-flex min-h-11 items-center font-semibold text-warning-950 underline underline-offset-4 hover:text-warning-800"
          >
            Open Prior-provider history
          </AppLink>
        )}
      </div>
    </div>
  );

  // Paydays shown in the deadline preview come from the saved schedule.
  const savedSchedule = current.pay_schedule;
  const scheduleChanged = form.frequency !== savedSchedule.frequency || form.period_rule !== savedSchedule.period_rule
    || form.pay_date_rule !== savedSchedule.pay_date_rule
    || ((form.period_rule === 'weekly' || form.period_rule === 'biweekly') && form.period_start_weekday !== (savedSchedule.period_start_weekday ?? 0))
    || (form.period_rule === 'biweekly' && form.period_anchor_date !== (savedSchedule.period_anchor_date || ''))
    || (form.pay_date_rule === 'days_after_period_end' && form.pay_date_offset_days !== (savedSchedule.pay_date_offset_days ?? 0))
    || (form.period_rule === 'semimonthly_nth_weekdays' && (form.semimonthly_weekday !== savedSchedule.semimonthly_weekday
      || form.semimonthly_first_ordinal !== savedSchedule.semimonthly_first_ordinal
      || form.semimonthly_second_ordinal !== savedSchedule.semimonthly_second_ordinal))
    // The holiday rule a save would send, compared as the save compares it.
    || (form.pay_date_rule !== 'manual' && form.payday_non_business_day_rule !== (
      effectiveDateRuleBaseline?.effectiveOn === form.effective_on ? effectiveDateRuleBaseline.rule : (current.payday_rule?.rule ?? 'keep_in_calendar_year')));
  // The holiday rule is left out here: picking a date fills it in by itself,
  // and scheduleChanged already compares it with the rule on that date.
  const savedForm = buildForm(response!);
  const hasChanges = scheduleChanged || (Object.keys(savedForm) as (keyof FormState)[])
    .some(field => field !== 'payday_non_business_day_rule' && form[field] !== savedForm[field]);
  const canSave = hasChanges || needsConfirmation;
  const formOpen = editing || needsConfirmation || hasChanges || !canConfigure;
  // The bar stays on screen only while there is something to save.
  const barFixed = formOpen && canConfigure && canSave;
  // The last day to send hours, and when an exception ends, can move a payday
  // off a closed day too.
  const showPaydayPreview = canConfigure && isIsoDate(form.effective_on) && hasChanges
    && (scheduleChanged || (['effective_on', 'time_tracking_cutoff_rule', 'time_tracking_cutoff_days', 'payday_exception_ends_on'] as const)
      .some(field => form[field] !== savedForm[field]));
  const savedPaydayShape: PaydayShape = {
    period_rule: current.pay_schedule.period_rule,
    period_start_weekday: current.pay_schedule.period_start_weekday ?? 0,
    pay_date_rule: current.pay_schedule.pay_date_rule,
    pay_date_offset_days: current.pay_schedule.pay_date_offset_days ?? 0,
  };
  const deadlinesCard = (
    filesDue: number | null,
    approvalDue: number | null,
    onChange: (values: { filesDue: number | null; approvalDue: number | null }) => void,
    shape: PaydayShape,
    effectiveOn: string,
    changed: boolean,
  ) => (
    <ClientDeadlinesCard
      firmOps={firmOps}
      defaults={firmDefaults}
      filesDue={filesDue}
      approvalDue={approvalDue}
      savedFilesDue={current?.pay_schedule.client_files_due_days_before_payday ?? null}
      savedApprovalDue={current?.pay_schedule.client_approval_due_days_before_payday ?? null}
      onChange={onChange}
      paydayWeekday={setPaydayWeekday(shape)}
      weekRange={shape.period_rule === 'weekly' ? 7 : 14}
      effectiveOn={effectiveOn}
      scheduleChanged={changed}
      refreshKey={response}
      turnOnLink={activeCompanyId != null ? (
        <AppLink to={companyOperatingProfilePath(activeCompanyId)} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">
          Open How this client runs
        </AppLink>
      ) : null}
    />
  );
  const comingPaydays = activeCompanyId != null && (
    <ComingPaydaysCard
      companyId={activeCompanyId}
      // Any reload, including a future schedule or holiday calendar from a conflict reload.
      refreshKey={response}
    />
  );

  const paydayCalendar = activeCompanyId != null && current.pay_schedule.id != null && current.pay_schedule.pay_date_rule !== 'manual' && (
    // Remounts (and refetches) when a save changes the schedule or rule.
    <PaydayCalendarCard
      key={`${current.pay_schedule.id}-${current.pay_schedule.effective_on}-${current.payday_rule?.rule}-${current.payday_rule?.calendar}`}
      companyId={activeCompanyId}
      rule={current.payday_rule}
    />
  );

  const editableDeadlines = deadlinesCard(
    form.client_files_due_days_before_payday,
    form.client_approval_due_days_before_payday,
    ({ filesDue, approvalDue }) => setForm({ ...form, client_files_due_days_before_payday: filesDue, client_approval_due_days_before_payday: approvalDue }),
    form,
    form.effective_on,
    scheduleChanged,
  );

  if (isReadOnlySummaryOnly) {
    return (
      <div className="min-w-0">
        <Header title="Pay schedule & workweek" description="Set when people are paid, what’s due before each payday, and the week used for overtime" />
        <div className="space-y-6 p-4 sm:p-6 lg:p-8">
          {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}

          <Card aria-label="Current pay schedule summary" className="border-primary-100 bg-primary-50/30">
            <CardContent className="space-y-3 py-5 text-sm leading-6 text-neutral-800">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <p className="font-semibold text-neutral-950">{readOnlyScheduleSummary}</p>
                <div className="flex flex-wrap gap-2">
                  <Badge variant={needsConfirmation ? 'warning' : 'success'}>{needsConfirmation ? 'Needs confirmation' : 'Confirmed'}</Badge>
                  <Badge variant="default">{sourceLabel}</Badge>
                </div>
              </div>
              {current.pay_schedule.effective_on && (
                <p className="text-neutral-700">
                  Pay schedule effective {formatDate(current.pay_schedule.effective_on)}.
                </p>
              )}
              {current.pay_schedule.pay_date_rule !== 'manual' && savedHolidayOption && (
                <p>{savedHolidayOption.summary}</p>
              )}
              <p>
                Overtime workweek starts on {WEEKDAYS[current.workweek.starts_on_weekday]}.
                {current.workweek.effective_on && ` Workweek effective ${formatDate(current.workweek.effective_on)}.`}
              </p>
              <p id="pay-schedule-read-only" role="status" className="border-t border-primary-100 pt-3 text-neutral-600">
                <strong>Read-only schedule.</strong> {readOnlyReason}
              </p>
            </CardContent>
          </Card>

          {savedExceptions.map(schedule => schedule && <div key={schedule.effective_on} className="rounded-xl border border-warning-300 bg-warning-50 px-4 py-3 text-sm text-warning-950">
            <p className="font-semibold">Exception: more than 7 days</p>
            <p className="mt-1 break-words">{schedule.payday_exception_reason}</p>
            <p className="mt-1">Effective {formatDate(schedule.effective_on)}{schedule.payday_exception_ends_on && ` · Applies to periods ending through ${formatDate(schedule.payday_exception_ends_on)}`}</p>
          </div>)}

          {historyNotice}
          {comingPaydays}
          <HashLanding ready formOpen={formOpen} onOpenForm={openForm} />
          <fieldset disabled className="min-w-0 border-0 p-0" aria-label="Files due and Approve by (read-only)">
            {deadlinesCard(
              current.pay_schedule.client_files_due_days_before_payday ?? null,
              current.pay_schedule.client_approval_due_days_before_payday ?? null,
              () => {},
              savedPaydayShape,
              '',
              false,
            )}
          </fieldset>
          {paydayCalendar}
        </div>
      </div>
    );
  }

  return (
    <div className="min-w-0">
      <Header title="Pay schedule & workweek" description="Set when people are paid, what’s due before each payday, and the week used for overtime" />
      <div className={`space-y-6 p-4 ${barFixed ? 'pb-[calc(9rem+env(safe-area-inset-bottom))] sm:p-6 sm:pb-[calc(8rem+env(safe-area-inset-bottom))] lg:p-8 lg:pb-32' : 'sm:p-6 lg:p-8'}`}>
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error}>
            <div>
              <p>{error}</p>
              {errorConflict && (
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  className="mt-2 min-h-11"
                  disabled={busy}
                  onClick={() => void reloadLatestAfterConflict()}
                >
                  {reloadingConflict ? 'Reloading…' : 'Reload latest settings'}
                </Button>
              )}
            </div>
          </ActionFeedback>
        )}
        {conflictReloadSummary && (
          <div role="status" className="rounded-xl border border-blue-200 bg-blue-50 px-4 py-3 text-sm leading-6 text-blue-950">
            {conflictReloadSummary}
          </div>
        )}
        {success && <ActionFeedback tone="success" message={success} />}

        <Card className={needsConfirmation ? 'border-warning-300 bg-warning-50/40' : 'border-success-200 bg-success-50/30'}>
          <CardContent className="flex flex-col gap-4 py-5 sm:flex-row sm:items-center sm:justify-between">
            <div className="flex items-start gap-3">
              {needsConfirmation ? <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" /> : <CheckCircle2 className="mt-0.5 h-5 w-5 shrink-0 text-success-700" />}
              <div className="min-w-0">
                <p className="font-semibold text-neutral-950">{readOnlyScheduleSummary}</p>
                <p className="mt-1 text-sm leading-6 text-neutral-600">{needsConfirmation
                  ? 'Nobody has confirmed this schedule with the client yet. Check each part below with them, then choose Confirm & save schedule.'
                  : 'This schedule is confirmed. Change it only if the client’s paydays change.'}</p>
              </div>
            </div>
            <div className="flex flex-wrap gap-2">
              <Badge variant={needsConfirmation ? 'warning' : 'success'}>{needsConfirmation ? 'Needs confirmation' : 'Confirmed'}</Badge>
              {needsConfirmation && <Badge variant="default">{sourceLabel}</Badge>}
              {!formOpen && <Button type="button" variant="outline" className="min-h-11" onClick={() => { setSuccess(null); setEditing(true); }}>Change schedule or workweek</Button>}
            </div>
          </CardContent>
        </Card>

        {savedExceptions.map(schedule => schedule && <div key={schedule.effective_on} className="rounded-xl border border-warning-300 bg-warning-50 px-4 py-3 text-sm text-warning-950">
          <p className="font-semibold">Exception: more than 7 days</p>
          <p className="mt-1 break-words">{schedule.payday_exception_reason}</p>
          <p className="mt-1">Effective {formatDate(schedule.effective_on)}{schedule.payday_exception_ends_on && ` · Applies to periods ending through ${formatDate(schedule.payday_exception_ends_on)}`}</p>
        </div>)}

        {!canConfigure && <p id="pay-schedule-read-only" role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm leading-6 text-neutral-700"><strong>Read-only schedule.</strong> {readOnlyReason}</p>}

        {historyNotice}
        {comingPaydays}

        {formOpen && <>
        <fieldset className="grid min-w-0 gap-6 border-0 p-0" disabled={busy || !canConfigure} aria-label="Pay schedule and legal workweek configuration" aria-describedby={!canConfigure ? 'pay-schedule-read-only' : undefined}>
          {firmOps && editableDeadlines}
          <Card className="min-w-0">
            <CardHeader>
              <div className="flex items-center gap-3"><CalendarClock className="h-5 w-5 shrink-0 text-primary-700" /><CardTitle>Pay schedule</CardTitle></div>
              <CardDescription>When pay periods start and end, and when people are paid.</CardDescription>
            </CardHeader>
            <CardContent className="grid min-w-0 gap-5 sm:grid-cols-2">
              <div className="min-w-0 space-y-2 sm:col-span-2">
                <Label htmlFor="effective-on">Effective date</Label>
                <Input
                  id="effective-on"
                  type="date"
                  className="min-h-11 max-w-sm"
                  disabled={busy || !canConfigure}
                  aria-invalid={Boolean(isNthWeekday && nthWeekdayEffectiveValidation && !nthWeekdayEffectiveValidation.valid)}
                  aria-describedby={[
                    isNthWeekday && nthWeekdayEffectiveValidation && !nthWeekdayEffectiveValidation.valid ? 'effective-on-error' : null,
                    baselinePending ? 'effective-on-baseline-status' : null,
                    baselineFailed && baselineErrorForCurrentEffectiveOn ? 'effective-on-baseline-error' : null,
                    isNthWeekday ? 'effective-on-help' : null,
                  ].filter(Boolean).join(' ') || undefined}
                  value={form.effective_on}
                  onChange={(event) => handleEffectiveOnChange(event.target.value)}
                />
                <p className="text-sm leading-6 text-neutral-600">Changes start on this date. Payrolls already made stay the same.</p>
                {isNthWeekday && nthWeekdayEffectiveValidation && !nthWeekdayEffectiveValidation.valid && nthWeekdayEffectiveValidation.message && (
                  <div id="effective-on-error" role="alert" className="space-y-2 rounded-xl border border-red-300 bg-red-50 px-3.5 py-2.5 text-xs leading-5 text-red-900">
                    <p>{nthWeekdayEffectiveValidation.message}</p>
                    {nthWeekdayEffectiveValidation.suggestedDate && (
                      <Button
                        type="button"
                        variant="outline"
                        size="sm"
                        className="min-h-11 bg-white"
                        disabled={busy || !canConfigure}
                        onClick={() => handleEffectiveOnChange(nthWeekdayEffectiveValidation.suggestedDate!)}
                      >
                        Use {formatNthWeekdayExampleDate(nthWeekdayEffectiveValidation.suggestedDate)}
                      </Button>
                    )}
                  </div>
                )}
                {baselinePending && (
                  <p id="effective-on-baseline-status" role="status" aria-live="polite" className="text-xs leading-5 text-neutral-600">
                    Checking the holiday rule for that date…
                  </p>
                )}
                {baselineFailed && baselineErrorForCurrentEffectiveOn && (
                  <div id="effective-on-baseline-error" role="alert" className="space-y-2 rounded-xl border border-red-300 bg-red-50 px-3.5 py-2.5 text-xs leading-5 text-red-900">
                    <p>{baselineErrorForCurrentEffectiveOn}</p>
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      className="min-h-11 bg-white"
                      disabled={busy || !canConfigure}
                      onClick={retryEffectiveDateBaseline}
                    >
                      Retry
                    </Button>
                  </div>
                )}
                {isNthWeekday && (
                  <p id="effective-on-help" className="text-xs leading-5 text-neutral-600">
                    Use the first day of the pay period where this schedule starts (for example, the day after the last prior payday).
                  </p>
                )}
              </div>
              <div className="min-w-0 space-y-2">
                <Label htmlFor="frequency">Pay frequency</Label>
                <Select
                  id="frequency"
                  className="min-h-11 w-full max-w-full"
                  disabled={isNthWeekday}
                  aria-describedby={isNthWeekday ? 'frequency-nth-help' : undefined}
                  value={form.frequency}
                  onChange={(event) => setForm({ ...form, frequency: event.target.value as FormState['frequency'] })}
                >
                  <option value="weekly">Weekly</option>
                  <option value="biweekly">Biweekly</option>
                  <option value="semimonthly">Semimonthly</option>
                  <option value="monthly">Monthly</option>
                </Select>
                {isNthWeekday && (
                  <p id="frequency-nth-help" className="text-xs leading-5 text-neutral-600">
                    Twice a month on set weekdays always uses semimonthly (24 paydays/year).
                  </p>
                )}
              </div>
              <div className="min-w-0 space-y-2">
                <Label htmlFor="period-rule">How pay periods are set</Label>
                <Select
                  id="period-rule"
                  className="min-h-11 w-full max-w-full"
                  value={form.period_rule}
                  onChange={(event) => {
                    const nextRule = event.target.value as FormState['period_rule'];
                    if (nextRule === 'semimonthly_nth_weekdays') {
                      const nextDays = form.period_rule === 'semimonthly_nth_weekdays'
                        ? form.pay_date_offset_days
                        : (aireConnected ? minimumOffset : 0);
                      const nextWeekday = isValidWeekday(form.semimonthly_weekday) ? form.semimonthly_weekday : 3;
                      const nextFirst = form.semimonthly_first_ordinal === 1 || form.semimonthly_first_ordinal === 2
                        ? form.semimonthly_first_ordinal : 2;
                      const nextSecond = isValidPaydayPair(nextFirst, form.semimonthly_second_ordinal)
                        ? form.semimonthly_second_ordinal : secondPaydayChoicesFor(nextFirst)[0].value;
                      const nextHolidayRule = !savedWasNthWeekday && nextDays === 0 && !holidayRuleTouched
                        ? 'next_business_day'
                        : form.payday_non_business_day_rule;
                      const nextCutoff = adjustTimeTrackingCutoff(nextDays, form.time_tracking_cutoff_rule, form.time_tracking_cutoff_days);
                      const baseEffective = nextEffectiveDate(latestEffectiveOn ?? '');
                      const nextEffective = nextNthWeekdayPeriodStart({
                        weekday: nextWeekday,
                        firstPayday: nextFirst,
                        secondPayday: nextSecond,
                        daysAfterPeriodEnd: nextDays,
                      }, baseEffective) ?? form.effective_on;
                      if (nextEffective !== form.effective_on) {
                        immediateBaselineFetchRef.current = false;
                        clearEffectiveDateBaselineError();
                      }
                      setForm({
                        ...form,
                        effective_on: nextEffective,
                        frequency: 'semimonthly',
                        period_rule: nextRule,
                        period_anchor_date: '',
                        semimonthly_weekday: nextWeekday,
                        semimonthly_first_ordinal: nextFirst,
                        semimonthly_second_ordinal: nextSecond,
                        pay_date_rule: 'days_after_period_end',
                        pay_date_offset_days: nextDays,
                        time_tracking_cutoff_days: nextCutoff,
                        payday_non_business_day_rule: nextHolidayRule,
                      });
                    } else {
                      setForm({ ...form, period_rule: nextRule });
                    }
                  }}
                >
                  <option value="manual">Manual dates</option>
                  <option value="weekly">Weekly</option>
                  <option value="biweekly">Biweekly</option>
                  <option value="semimonthly">1st–15th / 16th–month end</option>
                  <option value="semimonthly_nth_weekdays">Twice a month on set weekdays</option>
                </Select>
              </div>
              {(form.period_rule === 'weekly' || form.period_rule === 'biweekly') && (
                <div className="min-w-0 space-y-2">
                  <Label htmlFor="period-weekday">Period starts on</Label>
                  <Select id="period-weekday" className="min-h-11 w-full max-w-full" value={form.period_start_weekday} onChange={(event) => setForm({ ...form, period_start_weekday: Number(event.target.value) })}>
                    {WEEKDAYS.map((day, index) => <option key={day} value={index}>{day}</option>)}
                  </Select>
                </div>
              )}
              {form.period_rule === 'biweekly' && (
                <div className="min-w-0 space-y-2 sm:col-span-2">
                  <Label htmlFor="period-anchor">Known period start date</Label>
                  <Input id="period-anchor" type="date" className="min-h-11" required value={form.period_anchor_date} onChange={(event) => setForm({ ...form, period_anchor_date: event.target.value })} />
                  <p className="text-xs leading-5 text-neutral-500">Pick the first day of any two-week pay period you’re sure of. The rest are counted from it.</p>
                </div>
              )}
              {isNthWeekday && (
                <>
                  <div className="min-w-0 space-y-2 sm:col-span-2">
                    <Label htmlFor="semimonthly-weekday">Payday weekday</Label>
                    <Select
                      id="semimonthly-weekday"
                      className="min-h-11 w-full max-w-full"
                      aria-describedby={form.semimonthly_weekday === 0 || form.semimonthly_weekday === 6 ? 'semimonthly-weekend-note' : undefined}
                      value={form.semimonthly_weekday}
                      onChange={(event) => setForm({ ...form, semimonthly_weekday: Number(event.target.value) })}
                    >
                      {WEEKDAYS.map((day, index) => <option key={day} value={index}>{day}</option>)}
                    </Select>
                    {(form.semimonthly_weekday === 0 || form.semimonthly_weekday === 6) && (
                      <p id="semimonthly-weekend-note" className="text-xs leading-5 text-warning-800">
                        Unless “Keep the date” is selected, this client’s holiday rule may propose a different date or ask for confirmation for weekend paydays.
                      </p>
                    )}
                  </div>
                  <div className="min-w-0 space-y-2">
                    <Label htmlFor="semimonthly-first-payday">First payday of the month</Label>
                    <Select
                      id="semimonthly-first-payday"
                      className="min-h-11 w-full max-w-full"
                      value={form.semimonthly_first_ordinal}
                      onChange={(event) => {
                        const nextFirst = Number(event.target.value);
                        const nextSecond = isValidPaydayPair(nextFirst, form.semimonthly_second_ordinal)
                          ? form.semimonthly_second_ordinal
                          : secondPaydayChoicesFor(nextFirst)[0].value;
                        setForm({
                          ...form,
                          semimonthly_first_ordinal: nextFirst,
                          semimonthly_second_ordinal: nextSecond,
                        });
                      }}
                    >
                      {FIRST_PAYDAY_CHOICES.map((choice) => <option key={choice.value} value={choice.value}>{choice.label}</option>)}
                    </Select>
                  </div>
                  <div className="min-w-0 space-y-2">
                    <Label htmlFor="semimonthly-second-payday">Second payday of the month</Label>
                    <Select
                      id="semimonthly-second-payday"
                      className="min-h-11 w-full max-w-full"
                      value={form.semimonthly_second_ordinal}
                      onChange={(event) => setForm({ ...form, semimonthly_second_ordinal: Number(event.target.value) })}
                    >
                      {secondPaydayOptions.map((choice) => <option key={choice.value} value={choice.value}>{choice.label}</option>)}
                    </Select>
                  </div>
                  {nthWeekdayPreview && (
                    <div role="status" aria-live="polite" className="min-w-0 rounded-xl border border-primary-100 bg-primary-50/50 px-4 py-3 text-sm leading-6 text-neutral-800 sm:col-span-2">
                      <p className="break-words">{nthWeekdayPreview}</p>
                    </div>
                  )}
                </>
              )}
              <div className="min-w-0 space-y-2">
                <Label htmlFor="pay-date-rule">Pay-date rule</Label>
                <Select
                  id="pay-date-rule"
                  className="min-h-11 w-full max-w-full"
                  disabled={isNthWeekday}
                  aria-describedby={isNthWeekday ? 'pay-date-rule-nth-help' : undefined}
                  value={form.pay_date_rule}
                  onChange={(event) => {
                    const payDateRule = event.target.value as FormState['pay_date_rule'];
                    const offset = Math.min(maximumOffset, Math.max(3, form.pay_date_offset_days));
                    setForm(payDateRule === 'days_after_period_end'
                      ? { ...form, pay_date_rule: payDateRule, pay_date_offset_days: offset, time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: offset - 1 }
                      : { ...form, pay_date_rule: payDateRule });
                  }}
                >
                  <option value="manual">Manual pay date</option>
                  <option value="days_after_period_end">Days after period ends</option>
                  {current?.pay_schedule.pay_date_rule === 'semimonthly_15th_and_month_end' && <option value="semimonthly_15th_and_month_end" disabled>15th and month end (current legacy rule)</option>}
                </Select>
                {isNthWeekday && (
                  <p id="pay-date-rule-nth-help" className="text-xs leading-5 text-neutral-600">
                    Twice a month on set weekdays always uses Days after period ends.
                  </p>
                )}
              </div>
              {form.pay_date_rule === 'days_after_period_end' && (
                <div className="min-w-0 space-y-2">
                  <Label htmlFor="pay-date-offset">Days after period end</Label>
                  <NumericInput
                    id="pay-date-offset"
                    inputMode="numeric"
                    className="min-h-11"
                    aria-invalid={offsetProblem ? true : undefined}
                    aria-describedby={offsetProblem ? 'pay-date-offset-problem pay-date-offset-help' : 'pay-date-offset-help'}
                    value={form.pay_date_offset_days}
                    restoreOnEmpty
                    onValueChange={(days) => {
                      if (days == null) return;
                      const validOffset = Number.isInteger(days) && days >= minimumOffset && days <= maximumOffset;
                      const cutoff = validOffset
                        ? adjustTimeTrackingCutoff(days, form.time_tracking_cutoff_rule, form.time_tracking_cutoff_days)
                        : form.time_tracking_cutoff_days;
                      const nextHolidayRule = !savedWasNthWeekday && form.period_rule === 'semimonthly_nth_weekdays' && days === 0 && !holidayRuleTouched
                        ? 'next_business_day'
                        : form.payday_non_business_day_rule;
                      setForm({
                        ...form,
                        pay_date_offset_days: days,
                        time_tracking_cutoff_days: cutoff,
                        payday_non_business_day_rule: nextHolidayRule,
                      });
                    }}
                  />
                  <FieldProblem id="pay-date-offset-problem" message={offsetProblem} />
                  <p id="pay-date-offset-help" className="text-xs leading-5 text-neutral-600">
                    Enter {minimumOffset}–{maximumOffset} calendar days.
                    {minimumOffset === 0 && ' Enter 0 if payday is the last day of the pay period.'}
                    {aireConnected && ' AIRE needs a full calendar day for the lock between period end and payday.'}
                  </p>
                </div>
              )}
              {form.pay_date_rule === 'days_after_period_end' && form.pay_date_offset_days === 0 && (
                <div className="min-w-0 rounded-xl border border-neutral-200 bg-neutral-50 px-3.5 py-2.5 text-xs leading-5 text-neutral-700 sm:col-span-2">
                  <p className="break-words">
                    Because payday is the last day of the period, connected time-tracking calendar sync can't be used with this schedule. Set at least 1 day after the period ends if you need it.
                  </p>
                </div>
              )}
              {form.pay_date_rule !== 'manual' && (
                <div className="min-w-0 space-y-2 sm:col-span-2">
                  <Label htmlFor="payday-holiday-rule">If a payday falls on a weekend or bank holiday</Label>
                  <Select
                    id="payday-holiday-rule"
                    className="min-h-11 w-full max-w-full"
                    aria-describedby="payday-holiday-rule-help"
                    value={form.payday_non_business_day_rule}
                    onChange={(event) => {
                      holidayRuleTouchedRef.current = true;
                      setHolidayRuleTouched(true);
                      setForm({ ...form, payday_non_business_day_rule: event.target.value as PaydayRuleKey });
                    }}
                  >
                    {HOLIDAY_RULE_OPTIONS.map((option) => (
                      <option key={option.value} value={option.value}>{option.label}</option>
                    ))}
                  </Select>
                  <p id="payday-holiday-rule-help" className="text-xs leading-5 text-neutral-600">
                    {HOLIDAY_RULE_HELP[form.payday_non_business_day_rule]}{' '}
                    Closed days are {bankClosureLabel}. Change that under{' '}
                    {activeCompanyId != null ? (
                      <AppLink
                        to={companyOperatingProfilePath(activeCompanyId)}
                        className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0"
                      >
                        How this client runs → Paydays
                      </AppLink>
                    ) : (
                      'How this client runs → Paydays'
                    )}.
                  </p>
                </div>
              )}
              {requiresException && isSuperAdmin && <>
                <div className="min-w-0 space-y-2 sm:col-span-2">
                  <Label htmlFor="payday-exception-reason">Payday exception reason</Label>
                  <Textarea id="payday-exception-reason" required maxLength={1000} value={form.payday_exception_reason} onChange={(event) => setForm({ ...form, payday_exception_reason: event.target.value })} />
                  <p className="text-xs text-neutral-600">Payroll will still warn about a payday more than 7 days after period end.</p>
                </div>
                <div className="min-w-0 space-y-2 sm:col-span-2">
                  <Label htmlFor="payday-exception-ends-on">Exception end date (optional)</Label>
                  <Input id="payday-exception-ends-on" type="date" className="min-h-11" aria-invalid={exceptionEndProblem ? true : undefined} aria-describedby={exceptionEndProblem ? 'payday-exception-ends-on-problem' : undefined} min={form.effective_on} value={form.payday_exception_ends_on} onChange={(event) => setForm({ ...form, payday_exception_ends_on: event.target.value })} />
                  <FieldProblem id="payday-exception-ends-on-problem" message={exceptionEndProblem} />
                  <p className="text-xs text-neutral-600">Periods ending after this date need a new approval or a schedule of 7 days or fewer.</p>
                </div>
              </>}
              <div className="min-w-0 space-y-2 sm:col-span-2"><Label htmlFor="time-cutoff-rule">Last day to send hours</Label><Select id="time-cutoff-rule" className="min-h-11 w-full max-w-full" value={form.time_tracking_cutoff_rule} onChange={(event) => setForm({ ...form, time_tracking_cutoff_rule: event.target.value as FormState['time_tracking_cutoff_rule'] })}><option value="before_pay_date">Before this payroll's pay date</option><option value="after_previous_regular_payday">After the previous regular payday</option></Select><p className="text-xs leading-5 text-neutral-500">Hours from the time clock that come in after this wait for a later payroll. Adjustment payrolls and check delivery dates don’t move it.</p></div>
              <div className="min-w-0 space-y-2"><Label htmlFor="time-cutoff-days">Calendar days {form.time_tracking_cutoff_rule === 'before_pay_date' ? 'before' : 'after'}</Label><NumericInput id="time-cutoff-days" inputMode="numeric" className="min-h-11" min={0} aria-invalid={cutoffProblem ? true : undefined} aria-describedby={cutoffProblem ? 'time-cutoff-days-problem' : undefined} value={form.time_tracking_cutoff_days} restoreOnEmpty onValueChange={(days) => setForm({ ...form, time_tracking_cutoff_days: days ?? form.time_tracking_cutoff_days })} /><FieldProblem id="time-cutoff-days-problem" message={cutoffProblem} /></div>
              <div className="min-w-0 space-y-2"><Label htmlFor="cutoff-time">Time of day (Guam)</Label><Input id="cutoff-time" type="time" className="min-h-11" value={form.payroll_cutoff_time} onChange={(event) => setForm({ ...form, payroll_cutoff_time: event.target.value })} />{aireConnected && <p className="text-xs leading-5 text-neutral-600">The connected time clock uses this same day and time.</p>}</div>
            </CardContent>
          </Card>

          <Card className="min-w-0">
            <CardHeader>
              <div className="flex items-center gap-3"><Scale className="h-5 w-5 shrink-0 text-primary-700" /><CardTitle>Week used for overtime</CardTitle></div>
              <CardDescription>The law counts overtime over the same seven days every week, whatever the pay period is.</CardDescription>
            </CardHeader>
            <CardContent className="grid min-w-0 gap-5 sm:grid-cols-2">
              <div className="min-w-0 space-y-2"><Label htmlFor="workweek-day">Workweek starts on</Label><Select id="workweek-day" className="min-h-11 w-full max-w-full" value={form.workweek_start_weekday} onChange={(event) => setForm({ ...form, workweek_start_weekday: Number(event.target.value) })}>{WEEKDAYS.map((day, index) => <option key={day} value={index}>{day}</option>)}</Select></div>
              <div className="min-w-0 space-y-2">
                <Label htmlFor="workweek-time">Start time (Guam)</Label>
                <Input id="workweek-time" type="time" className="min-h-11" value={form.workweek_start_time} disabled />
                <p className="text-xs leading-5 text-neutral-500">
                  {form.workweek_start_time === '00:00'
                    ? 'Always midnight.'
                    : `This is an old ${form.workweek_start_time} start. Saving changes it to midnight.`}
                </p>
              </div>
              <div className="min-w-0 space-y-2 sm:col-span-2"><Label htmlFor="schedule-notes">Who told you this?</Label><Textarea id="schedule-notes" required value={form.notes} onChange={(event) => setForm({ ...form, notes: event.target.value })} placeholder="For example: the owner, by phone on Jan 4" /></div>
              <div className="min-w-0 space-y-2 sm:col-span-2">
                <p className="text-sm text-neutral-600">A draft payroll says its workweek isn’t confirmed? Set Effective date to that pay period’s first day, then confirm just the workweek. The pay schedule stays as it is.</p>
                <Button type="button" variant="outline" className="min-h-11" onClick={() => void confirmWorkweek()}>Confirm workweek only</Button>
              </div>
            </CardContent>
          </Card>
        </fieldset>
        {showPaydayPreview && <PaydayChangePreview params={paydayPreviewParams(form)} onFieldProblem={setPreviewProblem} />}
        </>}

        {paydayCalendar}
        {!firmOps && editableDeadlines}
        <HashLanding ready formOpen={formOpen} onOpenForm={openForm} />
      </div>

      {formOpen && <div className={barFixed
        ? 'fixed inset-x-0 bottom-0 z-30 border-t border-neutral-200 bg-white/95 px-4 py-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] shadow-[0_-16px_40px_-28px_rgba(15,23,42,0.6)] backdrop-blur sm:px-6 lg:left-[var(--sidebar-width,0px)]'
        : 'border-t border-neutral-200 px-4 py-4 sm:px-6 lg:px-8'}>
        <div className="mx-auto flex max-w-7xl flex-wrap items-center justify-between gap-x-3 gap-y-2">
          <p className={`text-sm text-neutral-600 ${canSave ? 'hidden sm:block' : ''}`}>{canSave || !canConfigure ? 'Payrolls already made won’t change.' : 'Nothing to save yet.'}</p>
          <div className="ml-auto grid w-full grid-cols-[auto_minmax(0,1fr)] gap-2 sm:flex sm:w-auto">
            <Button type="button" variant="outline" onClick={reset} disabled={busy}>Cancel</Button>
            <Button className="min-w-0" type="button" onClick={() => void save()} disabled={busy || !canConfigure || !canSave || baselineBlocksSave}>{saving ? 'Saving…' : 'Confirm & save schedule'}</Button>
          </div>
        </div>
      </div>}
    </div>
  );
}
