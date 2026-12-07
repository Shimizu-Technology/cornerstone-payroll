import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { formatDate } from '@/lib/display-date';
import { useCallback, useEffect, useMemo, useState } from 'react';
import { AlertTriangle, CalendarCheck, CalendarClock, CheckCircle2, History, Scale } from 'lucide-react';
import { MAX_PAY_DATE_OFFSET_DAYS } from '@/components/payroll/PaydayTimingWarning';
import { FIRM_SCHEDULE_NOTE, FirmScheduleDatesList } from '@/components/payroll/FirmSchedule';
import { PaydayCalendarCard } from '@/components/payroll/PaydayCalendarCard';
import { Header } from '@/components/layout/Header';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { payScheduleSettingsApi, type PayScheduleSettingsResponse } from '@/services/api';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany, companyReadOnlyMessage } from '@/lib/company-write-access';

const WEEKDAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

type FormState = {
  effective_on: string;
  frequency: 'weekly' | 'biweekly' | 'semimonthly' | 'monthly';
  period_rule: 'manual' | 'weekly' | 'biweekly' | 'semimonthly';
  period_start_weekday: number;
  period_anchor_date: string;
  pay_date_rule: 'manual' | 'days_after_period_end' | 'semimonthly_15th_and_month_end';
  pay_date_offset_days: number;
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
  const today = new Date();
  const localToday = `${today.getFullYear()}-${String(today.getMonth() + 1).padStart(2, '0')}-${String(today.getDate()).padStart(2, '0')}`;
  if (!current || current < localToday) return localToday;
  const next = new Date(`${current}T12:00:00`);
  next.setDate(next.getDate() + 1);
  return `${next.getFullYear()}-${String(next.getMonth() + 1).padStart(2, '0')}-${String(next.getDate()).padStart(2, '0')}`;
}

function buildForm(data: PayScheduleSettingsResponse): FormState {
  const { pay_schedule: schedule, workweek } = data.pay_schedule_settings;
  return {
    effective_on: nextEffectiveDate([schedule.effective_on, workweek.effective_on].sort().at(-1) || ''),
    frequency: schedule.frequency,
    period_rule: schedule.period_rule,
    period_start_weekday: schedule.period_start_weekday ?? 0,
    period_anchor_date: schedule.period_anchor_date || '',
    pay_date_rule: schedule.pay_date_rule,
    pay_date_offset_days: schedule.pay_date_offset_days ?? 0,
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
  const hasConfigurationAccess = useSelectedCompanyCapability('manage_client_configuration', scopeCompanyId);
  const canConfigure = companyReady && hasConfigurationAccess && canWriteCompany(activeCompany, 'manage_client_configuration');
  const readOnlyReason = !companyReady
    ? 'Access to the selected company is still being checked. You can review the schedule; your entries are preserved.'
    : !hasConfigurationAccess
      ? 'You can review this schedule. Ask an administrator for permission to change client configuration.'
      : companyReadOnlyMessage(activeCompany);
  const [response, setResponse] = useState<PayScheduleSettingsResponse | null>(null);
  const [form, setForm] = useState<FormState | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      setLoading(true);
      setError(null);
      const data = await payScheduleSettingsApi.get();
      setResponse(data);
      setForm(buildForm(data));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load pay schedule settings');
    } finally {
      setLoading(false);
    }
  }, [setError]);

  useEffect(() => { void load(); }, [load]);

  const current = response?.pay_schedule_settings;
  const aireConnected = current?.aire_connected === true;
  const minimumOffset = aireConnected ? 2 : 0;
  const maximumOffset = isSuperAdmin ? 31 : MAX_PAY_DATE_OFFSET_DAYS;
  const requiresException = form?.pay_date_rule === 'days_after_period_end' && form.pay_date_offset_days > MAX_PAY_DATE_OFFSET_DAYS;
  const savedExceptions = [current?.pay_schedule, current?.upcoming_pay_schedule].filter(schedule => schedule?.payday_exception_reason);
  const firmOps = current?.firm_ops_enabled === true;
  const firmDefaults = current?.firm_deadline_defaults ?? { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 };
  const needsConfirmation = current?.pay_schedule.confirmation_status !== 'confirmed' || current?.workweek.confirmation_status !== 'confirmed';
  const sourceLabel = useMemo(() => ({
    operator_confirmed: 'Operator confirmed',
    production_inferred: 'Production inferred',
    legacy_system_default: 'Legacy default',
  }[current?.pay_schedule.source || 'legacy_system_default']), [current?.pay_schedule.source]);

  const reset = () => {
    if (response) setForm(buildForm(response));
    setError(null);
    setSuccess(null);
  };

  const confirmWorkweek = async () => {
    if (!form || saving || !canConfigure) return;
    if (!form.effective_on || form.notes.trim().length < 5) {
      setError('Enter the workweek’s effective date and who confirmed it.');
      return;
    }
    try {
      setSaving(true);
      setError(null);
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
      });
      setResponse(data);
      setForm(buildForm(data));
      setSuccess(`Workweek confirmed from ${formatDate(form.effective_on)}. Open an existing draft and select Use confirmed workweek to apply it there.`);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to confirm the workweek');
    } finally {
      setSaving(false);
    }
  };

  const save = async () => {
    if (!form || saving || !canConfigure) return;
    const cutoffMinutes = timeToMinutes(form.payroll_cutoff_time);
    if (form.notes.trim().length < 5) {
      setError('Add a short confirmation note identifying who confirmed the schedule or what source was used.');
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
      setError('Choose the first day of a known biweekly pay period so alternating weeks stay aligned.');
      return;
    }
    if (form.period_rule === 'biweekly' && new Date(`${form.period_anchor_date}T12:00:00`).getDay() !== form.period_start_weekday) {
      setError(`The biweekly anchor must fall on ${WEEKDAYS[form.period_start_weekday]}.`);
      return;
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
    try {
      setSaving(true);
      setError(null);
      setSuccess(null);
      const data = await payScheduleSettingsApi.update({
        effective_on: form.effective_on,
        pay_schedule: {
          frequency: form.frequency,
          period_rule: form.period_rule,
          period_start_weekday: form.period_rule === 'weekly' || form.period_rule === 'biweekly' ? form.period_start_weekday : null,
          period_anchor_date: form.period_rule === 'biweekly' ? form.period_anchor_date : null,
          pay_date_rule: form.pay_date_rule,
          pay_date_offset_days: form.pay_date_rule === 'days_after_period_end' ? form.pay_date_offset_days : null,
          ...(requiresException ? {
            payday_exception_reason: form.payday_exception_reason.trim(),
            payday_exception_ends_on: form.payday_exception_ends_on || null,
          } : {}),
          payroll_cutoff_days_before: form.payroll_cutoff_days_before,
          time_tracking_cutoff_rule: form.time_tracking_cutoff_rule,
          time_tracking_cutoff_days: form.time_tracking_cutoff_days,
          payroll_cutoff_at_minutes: cutoffMinutes,
          timezone: 'Pacific/Guam',
          notes: form.notes,
          ...(firmOps ? {
            client_files_due_days_before_payday: form.client_files_due_days_before_payday,
            client_approval_due_days_before_payday: form.client_approval_due_days_before_payday,
          } : {}),
        },
        workweek: {
          starts_on_weekday: form.workweek_start_weekday,
          starts_at_minutes: 0,
          timezone: 'Pacific/Guam',
          notes: form.notes,
        },
      });
      setResponse(data);
      setForm(buildForm(data));
      setSuccess('The new effective-dated schedule and legal workweek are confirmed. Existing payroll runs were not changed.');
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save pay schedule settings');
    } finally {
      setSaving(false);
    }
  };

  if (loading || !form || !current) {
    return <div className="p-8 text-center text-neutral-500">Loading pay schedule settings…</div>;
  }

  return (
    <div>
      <Header title="Pay Schedule & Workweek" description="Define payroll cadence separately from the employer’s legal overtime workweek" />
      <div className="space-y-6 p-4 pb-[calc(9rem+env(safe-area-inset-bottom))] sm:p-6 sm:pb-[calc(8rem+env(safe-area-inset-bottom))] lg:p-8 lg:pb-32">
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {success && <ActionFeedback tone="success" message={success} />}

        <Card className={needsConfirmation ? 'border-warning-300 bg-warning-50/40' : 'border-success-200 bg-success-50/30'}>
          <CardContent className="flex flex-col gap-4 py-5 sm:flex-row sm:items-center sm:justify-between">
            <div className="flex items-start gap-3">
              {needsConfirmation ? <AlertTriangle className="mt-0.5 h-5 w-5 text-warning-700" /> : <CheckCircle2 className="mt-0.5 h-5 w-5 text-success-700" />}
              <div>
                <p className="font-semibold text-neutral-950">{needsConfirmation ? 'Employer confirmation is still needed' : 'Current configuration is confirmed'}</p>
                <p className="mt-1 text-sm leading-6 text-neutral-600">The current source is shown explicitly so an inferred or legacy rule is never mistaken for an employer-confirmed schedule.</p>
              </div>
            </div>
            <div className="flex flex-wrap gap-2">
              <Badge variant={needsConfirmation ? 'warning' : 'success'}>{needsConfirmation ? 'Needs confirmation' : 'Confirmed'}</Badge>
              <Badge variant="default">{sourceLabel}</Badge>
            </div>
          </CardContent>
        </Card>

        {savedExceptions.map(schedule => schedule && <div key={schedule.effective_on} className="rounded-xl border border-warning-300 bg-warning-50 px-4 py-3 text-sm text-warning-950">
          <p className="font-semibold">Exception: more than 7 days</p>
          <p className="mt-1 break-words">{schedule.payday_exception_reason}</p>
          <p className="mt-1">Effective {formatDate(schedule.effective_on)}{schedule.payday_exception_ends_on && ` · Applies to periods ending through ${formatDate(schedule.payday_exception_ends_on)}`}</p>
        </div>)}

        {!canConfigure && <p id="pay-schedule-read-only" role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm leading-6 text-neutral-700"><strong>Read-only schedule.</strong> {readOnlyReason}</p>}

        <div className="max-w-xs space-y-2">
          <Label htmlFor="effective-on">Effective date</Label>
          <Input id="effective-on" type="date" disabled={saving || !canConfigure} value={form.effective_on} onChange={(event) => setForm({ ...form, effective_on: event.target.value })} />
        </div>

        <fieldset className="grid min-w-0 gap-6 border-0 p-0 xl:grid-cols-2" disabled={saving || !canConfigure} aria-label="Pay schedule and legal workweek configuration" aria-describedby={!canConfigure ? 'pay-schedule-read-only' : undefined}>
          <Card>
            <CardHeader>
              <div className="flex items-center gap-3"><CalendarClock className="h-5 w-5 text-primary-700" /><CardTitle>Payroll cadence</CardTitle></div>
              <CardDescription>Controls how ordinary earning periods are organized. Manual dates remain available for exceptions and clients whose timing is not yet confirmed.</CardDescription>
            </CardHeader>
            <CardContent className="grid gap-5 sm:grid-cols-2">
              <div className="space-y-2"><Label htmlFor="frequency">Pay frequency</Label><Select id="frequency" value={form.frequency} onChange={(event) => setForm({ ...form, frequency: event.target.value as FormState['frequency'] })}><option value="weekly">Weekly</option><option value="biweekly">Biweekly</option><option value="semimonthly">Semimonthly</option><option value="monthly">Monthly</option></Select></div>
              <div className="space-y-2"><Label htmlFor="period-rule">Period boundary rule</Label><Select id="period-rule" value={form.period_rule} onChange={(event) => setForm({ ...form, period_rule: event.target.value as FormState['period_rule'] })}><option value="manual">Manual dates</option><option value="weekly">Weekly</option><option value="biweekly">Biweekly</option><option value="semimonthly">1st–15th / 16th–month end</option></Select></div>
              {(form.period_rule === 'weekly' || form.period_rule === 'biweekly') && <div className="space-y-2"><Label htmlFor="period-weekday">Period starts on</Label><Select id="period-weekday" value={form.period_start_weekday} onChange={(event) => setForm({ ...form, period_start_weekday: Number(event.target.value) })}>{WEEKDAYS.map((day, index) => <option key={day} value={index}>{day}</option>)}</Select></div>}
              {form.period_rule === 'biweekly' && <div className="space-y-2 sm:col-span-2"><Label htmlFor="period-anchor">Known period start date</Label><Input id="period-anchor" type="date" required value={form.period_anchor_date} onChange={(event) => setForm({ ...form, period_anchor_date: event.target.value })} /><p className="text-xs leading-5 text-neutral-500">Use the first day of any confirmed two-week pay period. This anchors which alternating week begins each cycle.</p></div>}
              <div className="space-y-2"><Label htmlFor="pay-date-rule">Pay-date rule</Label><Select id="pay-date-rule" value={form.pay_date_rule} onChange={(event) => {
                const payDateRule = event.target.value as FormState['pay_date_rule'];
                const offset = Math.min(maximumOffset, Math.max(3, form.pay_date_offset_days));
                setForm(payDateRule === 'days_after_period_end'
                  ? { ...form, pay_date_rule: payDateRule, pay_date_offset_days: offset, time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: offset - 1 }
                  : { ...form, pay_date_rule: payDateRule });
              }}><option value="manual">Manual pay date</option><option value="days_after_period_end">Days after period ends</option>{current?.pay_schedule.pay_date_rule === 'semimonthly_15th_and_month_end' && <option value="semimonthly_15th_and_month_end" disabled>15th and month end (current legacy rule)</option>}</Select></div>
              {form.pay_date_rule === 'days_after_period_end' && <div className="space-y-2"><Label htmlFor="pay-date-offset">Days after period end</Label><NumericInput id="pay-date-offset" inputMode="numeric" value={form.pay_date_offset_days} restoreOnEmpty onValueChange={(days) => {
                if (days == null) return;
                const validOffset = Number.isInteger(days) && days >= minimumOffset && days <= maximumOffset;
                const cutoff = validOffset && form.time_tracking_cutoff_rule === 'before_pay_date' && form.time_tracking_cutoff_days >= days
                  ? Math.max(1, days - 1) : form.time_tracking_cutoff_days;
                setForm({ ...form, pay_date_offset_days: days, time_tracking_cutoff_days: cutoff });
              }} /><p className="text-xs text-neutral-600">Enter {minimumOffset}–{maximumOffset} calendar days.{aireConnected && ' AIRE needs a full calendar day for the lock between period end and payday.'}</p></div>}
              {requiresException && isSuperAdmin && <>
                <div className="space-y-2 sm:col-span-2">
                  <Label htmlFor="payday-exception-reason">Payday exception reason</Label>
                  <Textarea id="payday-exception-reason" required maxLength={1000} value={form.payday_exception_reason} onChange={(event) => setForm({ ...form, payday_exception_reason: event.target.value })} />
                  <p className="text-xs text-neutral-600">Payroll will still warn about a payday more than 7 days after period end.</p>
                </div>
                <div className="space-y-2 sm:col-span-2">
                  <Label htmlFor="payday-exception-ends-on">Exception end date (optional)</Label>
                  <Input id="payday-exception-ends-on" type="date" min={form.effective_on} value={form.payday_exception_ends_on} onChange={(event) => setForm({ ...form, payday_exception_ends_on: event.target.value })} />
                  <p className="text-xs text-neutral-600">Periods ending after this date need a new approval or a schedule of 7 days or fewer.</p>
                </div>
              </>}
              <div className="space-y-2 sm:col-span-2"><Label htmlFor="time-cutoff-rule">Time-tracking lock</Label><Select id="time-cutoff-rule" value={form.time_tracking_cutoff_rule} onChange={(event) => setForm({ ...form, time_tracking_cutoff_rule: event.target.value as FormState['time_tracking_cutoff_rule'] })}><option value="before_pay_date">Before this payroll's pay date</option><option value="after_previous_regular_payday">After the previous regular payday</option></Select><p className="text-xs leading-5 text-neutral-500">The lock determines which submitted hours can enter this payroll. Adjustment runs and check delivery dates do not move it.</p></div>
              <div className="space-y-2"><Label htmlFor="time-cutoff-days">Calendar days {form.time_tracking_cutoff_rule === 'before_pay_date' ? 'before' : 'after'}</Label><NumericInput id="time-cutoff-days" inputMode="numeric" min={0} value={form.time_tracking_cutoff_days} restoreOnEmpty onValueChange={(days) => setForm({ ...form, time_tracking_cutoff_days: days ?? form.time_tracking_cutoff_days })} /></div>
              <div className="space-y-2"><Label htmlFor="cutoff-time">Lock time (Guam)</Label><Input id="cutoff-time" type="time" value={form.payroll_cutoff_time} onChange={(event) => setForm({ ...form, payroll_cutoff_time: event.target.value })} /><p className="text-xs leading-5 text-neutral-500">Cornerstone publishes this exact rule and local time to the connected time-tracking system.</p></div>
            </CardContent>
          </Card>

          <Card>
            <CardHeader>
              <div className="flex items-center gap-3"><Scale className="h-5 w-5 text-primary-700" /><CardTitle>Legal overtime workweek</CardTitle></div>
              <CardDescription>This fixed seven-day window controls overtime analysis. It is independent from weekly, biweekly, or semimonthly payroll dates.</CardDescription>
            </CardHeader>
            <CardContent className="grid gap-5 sm:grid-cols-2">
              <div className="space-y-2"><Label htmlFor="workweek-day">Workweek starts on</Label><Select id="workweek-day" value={form.workweek_start_weekday} onChange={(event) => setForm({ ...form, workweek_start_weekday: Number(event.target.value) })}>{WEEKDAYS.map((day, index) => <option key={day} value={index}>{day}</option>)}</Select></div>
              <div className="space-y-2">
                <Label htmlFor="workweek-time">Start time (Guam)</Label>
                <Input id="workweek-time" type="time" value={form.workweek_start_time} disabled />
                <p className="text-xs leading-5 text-neutral-500">
                  {form.workweek_start_time === '00:00'
                    ? 'Midnight is required while payroll imports contain work dates rather than clock timestamps.'
                    : `This legacy ${form.workweek_start_time} boundary is not supported by date-only records. Saving establishes a midnight boundary.`}
                </p>
              </div>
              <div className="space-y-2 sm:col-span-2"><Label htmlFor="schedule-notes">Confirmation source / notes</Label><Textarea id="schedule-notes" required value={form.notes} onChange={(event) => setForm({ ...form, notes: event.target.value })} placeholder="Who confirmed these settings, and what source was used?" /></div>
              <div className="space-y-2 sm:col-span-2">
                <p className="text-sm text-neutral-600">To confirm a workweek for a draft whose pay period has ended, use the period’s start date. Apply the confirmation from the draft after saving.</p>
                <Button type="button" variant="outline" onClick={() => void confirmWorkweek()}>Confirm workweek only</Button>
              </div>
            </CardContent>
          </Card>
          {firmOps && <Card className="xl:col-span-2">
            <CardHeader>
              <div className="flex items-center gap-3"><CalendarCheck className="h-5 w-5 text-primary-700" /><CardTitle>Firm schedule dates</CardTitle></div>
              <CardDescription>When the client’s payroll files are due and when the client must approve, counted back from payday. A weekend or Guam holiday moves to the business day before, and no date falls before the period ends. These are not statutory tax deposit dates, and the locked 7-day payroll calendar cutoff does not change.</CardDescription>
            </CardHeader>
            <CardContent className="grid gap-5 sm:grid-cols-2">
              <div className="space-y-2">
                <Label htmlFor="files-due-days">Files due (calendar days before payday)</Label>
                <NumericInput id="files-due-days" inputMode="numeric" min={0} max={firmDefaults.max_days_before_payday} className="min-h-11"
                  emptyValue={null} notifyEmptyOnChange
                  placeholder={String(firmDefaults.client_files_due_days_before_payday)} value={form.client_files_due_days_before_payday}
                  onValueChange={(days) => setForm({ ...form, client_files_due_days_before_payday: days })} />
                <p className="text-xs leading-5 text-neutral-600">Leave blank to use {firmDefaults.client_files_due_days_before_payday} days.</p>
              </div>
              <div className="space-y-2">
                <Label htmlFor="approval-due-days">Approve by (calendar days before payday)</Label>
                <NumericInput id="approval-due-days" inputMode="numeric" min={0} max={firmDefaults.max_days_before_payday} className="min-h-11"
                  emptyValue={null} notifyEmptyOnChange
                  placeholder={String(firmDefaults.client_approval_due_days_before_payday)} value={form.client_approval_due_days_before_payday}
                  onValueChange={(days) => setForm({ ...form, client_approval_due_days_before_payday: days })} />
                <p className="text-xs leading-5 text-neutral-600">Leave blank to use {firmDefaults.client_approval_due_days_before_payday} days.</p>
              </div>
              <div className="space-y-2 sm:col-span-2">
                <p className="text-sm font-semibold text-neutral-950">
                  {current.next_firm_schedule ? `Next cycle, ${formatDate(current.next_firm_schedule.start_date)} – ${formatDate(current.next_firm_schedule.end_date)} (saved settings)` : 'Next cycle'}
                </p>
                {current.next_firm_schedule
                  ? <FirmScheduleDatesList dates={current.next_firm_schedule} />
                  : <p className="text-sm leading-6 text-neutral-600">Firm dates appear on each pay period once the schedule sets period boundaries and paydays. {FIRM_SCHEDULE_NOTE}</p>}
              </div>
            </CardContent>
          </Card>}
        </fieldset>

        {activeCompanyId != null && current.pay_schedule.id != null && current.pay_schedule.pay_date_rule !== 'manual' && (
          // Remounts (and refetches) when a save changes the schedule or rule.
          <PaydayCalendarCard key={`${current.pay_schedule.id}-${current.pay_schedule.effective_on}-${current.payday_rule?.rule}-${current.payday_rule?.calendar}`}
            companyId={activeCompanyId} rule={current.payday_rule} />
        )}

        <Card className="border-primary-100 bg-primary-50/30">
          <CardContent className="flex items-start gap-3 py-5"><History className="mt-0.5 h-5 w-5 shrink-0 text-primary-700" /><div><p className="font-semibold text-neutral-950">Saving creates a new effective-dated record</p><p className="mt-1 text-sm leading-6 text-neutral-600">Prior settings and completed payroll remain intact. This confirmation does not recalculate payroll, change historical dates, or add employee hours.</p></div></CardContent>
        </Card>
      </div>

      <div className="fixed inset-x-0 bottom-0 z-30 border-t border-neutral-200 bg-white/95 px-4 py-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] shadow-[0_-16px_40px_-28px_rgba(15,23,42,0.6)] backdrop-blur sm:px-6 lg:left-[var(--sidebar-width,0px)]">
        <div className="mx-auto flex max-w-7xl items-center justify-between gap-3"><p className="hidden text-sm text-neutral-500 sm:block">Existing payroll runs will not be recalculated.</p><div className="ml-auto grid w-full grid-cols-[auto_minmax(0,1fr)] gap-2 sm:flex sm:w-auto"><Button type="button" variant="outline" onClick={reset} disabled={saving}>Cancel</Button><Button className="min-w-0" type="button" onClick={() => void save()} disabled={saving || !canConfigure}>{saving ? 'Saving…' : 'Confirm & save schedule'}</Button></div></div>
      </div>
    </div>
  );
}
