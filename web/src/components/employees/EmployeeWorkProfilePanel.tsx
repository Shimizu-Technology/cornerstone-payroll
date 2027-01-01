import { formatDate } from '@/lib/display-date';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useEffect, useMemo, useState } from 'react';
import { AlertTriangle, CalendarRange, CheckCircle2, Clock3, History, Scale, Settings2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { employeesApi } from '@/services/api';
import type { Employee, EmployeeOvertimeStatus, EmployeeTimekeepingMode, EmployeeWorkProfile, EmployeeWorkProfileInput } from '@/types';
import { EmployeeTimeRecordsDialog } from '@/components/employees/EmployeeTimeRecordsDialog';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { useCompany } from '@/contexts/CompanyContext';
import { canWriteCompany } from '@/lib/company-write-access';
import { EXEMPT_REASON_PLACEHOLDER, NEEDS_REVIEW_NOTE, NONEXEMPT_SALARY_NOTE, TWO_RATE_OVERTIME_CHOICE, TWO_RATE_OVERTIME_HELP, WEIGHTED_AVERAGE_PAY_BASIS } from '@/components/employees/work-profile-notes';
import { EMPLOYEE_WORK_PROFILE_ID } from '@/lib/routes';

const WEEKDAYS = [
  ['sunday', 'Sun'], ['monday', 'Mon'], ['tuesday', 'Tue'], ['wednesday', 'Wed'],
  ['thursday', 'Thu'], ['friday', 'Fri'], ['saturday', 'Sat'],
] as const;

const STANDARD_SCHEDULE: Record<string, number> = {
  sunday: 0, monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0,
};

// Payroll dates are Guam calendar dates, wherever the browser is.
function todayIsoDate(): string {
  return guamBusinessDate();
}

function nextDate(date: string): string {
  const parsed = new Date(`${date}T00:00:00`);
  parsed.setDate(parsed.getDate() + 1);
  return parsed.toLocaleDateString('en-CA');
}

// A profile that still needs confirmation or an overtime review can be
// confirmed where it stands, keeping its start date, while its pay type
// still matches the employee record. The server also refuses once payroll
// or approved time relied on it.
function confirmableInPlace(employee: Employee): boolean {
  const current = employee.current_work_profile;
  return Boolean(current)
    && (current?.confirmation_status === 'needs_confirmation' || current?.overtime_status === 'needs_review')
    && current?.pay_basis === employee.employment_type;
}

function inPlaceInput(employee: Employee): EmployeeWorkProfileInput {
  const current = employee.current_work_profile as EmployeeWorkProfile;
  const salary = current.pay_basis === 'salary';
  // An unconfirmed or unreviewed choice is never pre-filled: someone decides.
  const trusted = current.confirmation_status === 'confirmed' && current.overtime_status !== 'needs_review';
  const overtime: EmployeeOvertimeStatus = !salary ? 'nonexempt' : (trusted ? current.overtime_status : 'needs_review');
  return {
    effective_on: current.effective_on,
    pay_basis: current.pay_basis,
    overtime_status: overtime,
    mixed_rate_pay_basis: current.pay_basis === 'hourly' ? WEIGHTED_AVERAGE_PAY_BASIS : undefined,
    exemption_category: trusted && overtime === 'exempt' ? (current.exemption_category || '') : '',
    exemption_reason: trusted && overtime === 'exempt' ? (current.exemption_reason || '') : '',
    standard_weekly_hours: current.standard_weekly_hours ? Number(current.standard_weekly_hours) : undefined,
    salary_covers_weekly_hours: trusted && current.salary_covers_weekly_hours != null ? Number(current.salary_covers_weekly_hours) : 40,
    salary_coverage_reason: trusted ? (current.salary_coverage_reason || '') : '',
    daily_schedule: current.daily_schedule || {},
    timekeeping_mode: current.timekeeping_mode,
    source: current.source,
    notes: '',
  };
}

function initialInput(employee: Employee): EmployeeWorkProfileInput {
  const current = employee.current_work_profile;
  const salary = employee.employment_type === 'salary';
  const earliest = current ? nextDate(current.effective_on) : (employee.hire_date || todayIsoDate());
  return {
    effective_on: earliest > todayIsoDate() ? earliest : todayIsoDate(),
    pay_basis: employee.employment_type,
    // Hourly workers and contractors are never exempt.
    overtime_status: salary ? (current?.overtime_status || 'needs_review') : 'nonexempt',
    mixed_rate_pay_basis: employee.employment_type === 'hourly' ? WEIGHTED_AVERAGE_PAY_BASIS : undefined,
    exemption_category: salary ? (current?.exemption_category || '') : '',
    exemption_reason: salary ? (current?.exemption_reason || '') : '',
    standard_weekly_hours: salary ? Number(current?.standard_weekly_hours || 40)
      : (current?.standard_weekly_hours ? Number(current.standard_weekly_hours) : undefined),
    salary_covers_weekly_hours: current?.salary_covers_weekly_hours == null
      ? 40
      : Number(current.salary_covers_weekly_hours),
    salary_coverage_reason: current?.salary_coverage_reason || '',
    daily_schedule: current?.daily_schedule || STANDARD_SCHEDULE,
    timekeeping_mode: current?.timekeeping_mode || (salary ? 'schedule_with_exceptions' : 'manual'),
    source: 'operator_confirmed',
    notes: '',
  };
}

function statusLabel(profile: EmployeeWorkProfile): string {
  if (profile.overtime_status === 'needs_review') return 'Overtime status needs review';
  if (profile.pay_basis === 'contractor') return 'Contractor · paid straight time';
  if (profile.pay_basis === 'hourly') return 'Hourly · overtime eligible';
  return profile.overtime_status === 'exempt' ? 'Salary · overtime exempt' : 'Salary · overtime eligible';
}

interface Props {
  employee: Employee;
  canManage: boolean;
  onUpdated: (profile: EmployeeWorkProfile) => void;
}

export function EmployeeWorkProfilePanel({ employee, canManage: roleCanManage, onUpdated }: Props) {
  const { activeCompany } = useCompany();
  const hasConfigurationAccess = useSelectedCompanyCapability('manage_client_configuration', employee.company_id);
  const canManage = hasConfigurationAccess && roleCanManage && canWriteCompany(activeCompany, 'manage_client_configuration');
  const [open, setOpen] = useState(false);
  // Confirming the current profile where it stands, instead of adding one.
  const [inPlace, setInPlace] = useState(false);
  const { notify } = useFeedback();
  const [timeRecordsOpen, setTimeRecordsOpen] = useState(false);
  const [form, setForm] = useState<EmployeeWorkProfileInput>(() => initialInput(employee));
  const [saving, setSaving] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const current = employee.current_work_profile;
  const salary = employee.employment_type === 'salary';

  useEffect(() => {
    if (!open) return;
    setForm(inPlace ? inPlaceInput(employee) : initialInput(employee));
    setError(null);
  }, [employee, open, inPlace, setError]);

  const openDialog = (confirmExisting: boolean): void => {
    setInPlace(confirmExisting);
    setOpen(true);
  };

  const scheduledTotal = useMemo(
    () => Object.values(form.daily_schedule).reduce((sum, hours) => sum + Number(hours || 0), 0),
    [form.daily_schedule],
  );
  const scheduleMatches = Math.abs(scheduledTotal - Number(form.standard_weekly_hours || 0)) < 0.001;
  const exemptComplete = form.overtime_status !== 'exempt'
    || (Boolean(form.exemption_category) && (form.exemption_reason || '').trim().length >= 10);
  const nonexemptComplete = !salary || form.overtime_status !== 'nonexempt'
    || (Number(form.salary_covers_weekly_hours) >= 40
      && (form.salary_coverage_reason || '').trim().length >= 10);
  const canSubmit = canManage && Boolean(form.effective_on)
    && form.overtime_status !== 'needs_review'
    // Confirming in place keeps the profile's hours and schedule as they are.
    && (inPlace || !salary || Number(form.standard_weekly_hours) > 0)
    && (inPlace || !salary || form.timekeeping_mode !== 'schedule_with_exceptions' || scheduleMatches)
    && exemptComplete
    && nonexemptComplete
    && !saving;

  const submit = async () => {
    if (!canSubmit) return;
    setSaving(true);
    setError(null);
    try {
      if (inPlace && current) {
        const exempt = form.overtime_status === 'exempt';
        const salaryNonexempt = salary && form.overtime_status === 'nonexempt';
        const response = await employeesApi.confirmWorkProfile(employee.id, current.id, {
          overtime_status: form.overtime_status,
          mixed_rate_pay_basis: form.mixed_rate_pay_basis,
          exemption_category: exempt ? form.exemption_category : undefined,
          exemption_reason: exempt ? form.exemption_reason?.trim() : undefined,
          salary_covers_weekly_hours: salaryNonexempt ? Number(form.salary_covers_weekly_hours) : undefined,
          salary_coverage_reason: salaryNonexempt ? form.salary_coverage_reason?.trim() : undefined,
          notes: form.notes || undefined,
        }, current.id);
        onUpdated(response.data);
        setOpen(false);
        notify({ tone: 'success', message: 'Work profile confirmed.' });
        return;
      }
      const response = await employeesApi.createWorkProfile(employee.id, salary ? form : {
        // Only what applies to an hourly worker or contractor.
        effective_on: form.effective_on,
        pay_basis: form.pay_basis,
        overtime_status: 'nonexempt',
        mixed_rate_pay_basis: form.mixed_rate_pay_basis,
        standard_weekly_hours: Number(form.standard_weekly_hours) > 0 ? Number(form.standard_weekly_hours) : undefined,
        daily_schedule: form.timekeeping_mode === 'schedule_with_exceptions' ? form.daily_schedule : {},
        timekeeping_mode: form.timekeeping_mode,
        source: form.source,
        notes: form.notes,
      });
      onUpdated(response.data);
      setOpen(false);
      notify({ tone: 'success', message: 'New work profile saved.' });
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to save the new work profile');
    } finally {
      setSaving(false);
    }
  };

  return (
    <>
      <Card id={EMPLOYEE_WORK_PROFILE_ID} tabIndex={-1} className="mb-6 scroll-mt-28 border-primary-100 bg-primary-50/30">
        <CardHeader>
          <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
            <div className="flex gap-3">
              <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-primary-100 text-primary-800">
                <Clock3 className="h-5 w-5" />
              </div>
              <div>
                <CardTitle>{salary ? 'Salary timekeeping & overtime profile' : 'Timekeeping & overtime profile'}</CardTitle>
                <CardDescription>
                  {salary
                    ? 'Controls informational salary hours, legal workweek allocation, and overtime treatment without changing prior payroll.'
                    : 'Records how this worker’s time is tracked. Clocked hours are paid only while a confirmed profile covers them. Prior payroll is not changed.'}
                </CardDescription>
              </div>
            </div>
            <div className="flex flex-col gap-2 sm:flex-row">
              <Button type="button" variant="outline" onClick={() => setTimeRecordsOpen(true)}><CalendarRange className="mr-2 h-4 w-4" />Review daily time</Button>
              {canManage && confirmableInPlace(employee) && <Button type="button" onClick={() => openDialog(true)}><CheckCircle2 className="mr-2 h-4 w-4" />Confirm this profile</Button>}
              {canManage && <Button type="button" variant="outline" onClick={() => openDialog(false)}><Settings2 className="mr-2 h-4 w-4" />{current ? 'Change profile' : 'Set up profile'}</Button>}
            </div>
          </div>
        </CardHeader>
        <CardContent>
          {current ? (
            <div className="grid gap-3 sm:grid-cols-3">
              <div className="rounded-2xl border border-neutral-200 bg-white p-4">
                <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Classification</p>
                <p className="mt-2 text-sm font-semibold text-neutral-900">{statusLabel(current)}</p>
                <p className="mt-1 text-xs text-neutral-600">Effective {formatDate(current.effective_on)}</p>
                {current.confirmation_status === 'confirmed' && current.pay_basis === 'hourly' && current.overtime_status === 'nonexempt' && (
                  <p className="mt-1 text-xs text-neutral-600">{current.mixed_rate_pay_basis ? 'Two-rate overtime uses the average' : 'Two-rate overtime setting missing'}</p>
                )}
              </div>
              <div className="rounded-2xl border border-neutral-200 bg-white p-4">
                <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Standard time</p>
                <p className="mt-2 text-sm font-semibold text-neutral-900">{current.standard_weekly_hours ? `${Number(current.standard_weekly_hours)} hours / week` : 'No standard hours'}</p>
                <p className="mt-1 text-xs text-neutral-600">{current.timekeeping_mode.replaceAll('_', ' ')}</p>
                {current.pay_basis === 'salary' && current.overtime_status === 'nonexempt' && (
                  <p className="mt-2 text-xs font-medium text-primary-800">
                    Salary covers {Number(current.salary_covers_weekly_hours || 0)} straight-time hours / week
                  </p>
                )}
              </div>
              <div className="rounded-2xl border border-neutral-200 bg-white p-4">
                <p className="text-xs font-semibold uppercase tracking-wide text-neutral-500">Confirmation</p>
                {current.confirmation_status === 'needs_confirmation' ? (
                  <>
                    <p className="mt-2 flex items-center gap-1.5 text-sm font-semibold text-amber-800"><AlertTriangle className="h-4 w-4" />Needs confirmation</p>
                    <p className="mt-1 text-xs text-neutral-600">Clocked hours can’t be paid until a manager confirms a profile.</p>
                  </>
                ) : current.overtime_status === 'needs_review' ? (
                  <>
                    <p className="mt-2 flex items-center gap-1.5 text-sm font-semibold text-amber-800"><AlertTriangle className="h-4 w-4" />Needs review</p>
                    <p className="mt-1 text-xs text-neutral-600">{current.pay_basis === 'salary'
                      ? 'Choose exempt or eligible for overtime before clocked hours can be paid.'
                      : 'Confirm this worker’s profile so their overtime status is recorded before clocked hours can be paid.'}</p>
                  </>
                ) : (
                  <>
                    <p className="mt-2 flex items-center gap-1.5 text-sm font-semibold text-emerald-800"><CheckCircle2 className="h-4 w-4" />Confirmed</p>
                    <p className="mt-1 text-xs text-neutral-600">New changes create a dated record; this one is never overwritten.</p>
                  </>
                )}
              </div>
            </div>
          ) : (
            <div className="flex items-start gap-3 rounded-2xl border border-amber-200 bg-amber-50 p-4 text-amber-950">
              <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />
              {salary ? (
                <div><p className="text-sm font-semibold">Salary work rules are not confirmed</p><p className="mt-1 text-sm leading-6">Payroll dollars keep their existing behavior, but the app will not invent 40 hours or an overtime exemption. A manager must confirm the actual schedule and classification.</p></div>
              ) : (
                <div><p className="text-sm font-semibold">Work profile is not confirmed</p><p className="mt-1 text-sm leading-6">Hours from the clock can’t be paid for this worker until a manager confirms how their time is tracked.</p></div>
              )}
            </div>
          )}
        </CardContent>
      </Card>

      <Dialog open={open} onOpenChange={(nextOpen) => !saving && setOpen(nextOpen)}>
        <DialogContent className="dialog-top max-h-[calc(100dvh-2rem)] max-w-2xl overflow-y-auto rounded-3xl p-0">
          <div className="border-b border-primary-800 bg-primary-950 px-6 py-5 text-white sm:rounded-t-3xl">
            <DialogHeader>
              <div className="mb-3 flex h-10 w-10 items-center justify-center rounded-2xl bg-white/10 ring-1 ring-white/15"><Scale className="h-5 w-5" /></div>
              <DialogTitle className="text-xl text-white">{inPlace ? 'Confirm this work profile' : salary ? 'Confirm a new salary work profile' : 'Confirm a new work profile'}</DialogTitle>
              <DialogDescription className="text-neutral-300">{inPlace
                ? `Keeps its start date of ${formatDate(form.effective_on)}. Only the overtime decision is recorded; hours, schedule and timekeeping stay as they are. To change those, add a new profile instead.`
                : 'The current profile closes the day before this one begins. Existing payroll items, daily records, and reports are not rewritten.'}</DialogDescription>
            </DialogHeader>
          </div>

          <div className="space-y-5 px-6 py-6">
            {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
            <div className="grid gap-4 sm:grid-cols-2">
              <div>
                <label htmlFor="work-profile-date" className="mb-1 block text-sm font-medium text-neutral-800">Effective date {inPlace ? null : <span className="text-danger-600">*</span>}</label>
                {inPlace ? (
                  <p id="work-profile-date" className="flex min-h-11 items-center text-sm text-neutral-800" data-testid="in-place-effective-date">{formatDate(form.effective_on)} <span className="ml-1 text-xs text-neutral-500">(kept)</span></p>
                ) : (
                  <Input id="work-profile-date" type="date" min={current ? nextDate(current.effective_on) : (employee.hire_date || undefined)} value={form.effective_on} onChange={(event) => setForm({ ...form, effective_on: event.target.value })} />
                )}
              </div>
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-800">Overtime status <span className="text-danger-600">*</span></label>
                {!salary ? (
                  <p className="flex min-h-11 items-center text-sm text-neutral-800">{employee.employment_type === 'contractor' ? 'Contractor · paid straight time' : 'Eligible for overtime'}</p>
                ) : (<>
                <Select value={form.overtime_status} onChange={(event) => setForm({ ...form, overtime_status: event.target.value as EmployeeOvertimeStatus })}>
                  <option value="needs_review">Needs legal review</option>
                  <option value="exempt">Exempt from overtime</option>
                  <option value="nonexempt">Eligible for overtime</option>
                </Select>
                {form.overtime_status === 'needs_review' && <p className="mt-1 text-xs text-amber-700">{NEEDS_REVIEW_NOTE}</p>}
                </>)}
              </div>
            </div>

            {form.pay_basis === 'hourly' && form.overtime_status === 'nonexempt' && (
              <div>
                <label className="flex min-h-11 items-center gap-2 text-sm font-medium text-neutral-800">
                  <input type="checkbox" className="h-5 w-5 shrink-0 rounded border-neutral-300" aria-describedby="work-profile-rate-average-help"
                    checked={form.mixed_rate_pay_basis === WEIGHTED_AVERAGE_PAY_BASIS}
                    onChange={(event) => setForm({ ...form, mixed_rate_pay_basis: event.target.checked ? WEIGHTED_AVERAGE_PAY_BASIS : null })} />
                  {TWO_RATE_OVERTIME_CHOICE}
                </label>
                <p id="work-profile-rate-average-help" className="ml-7 text-xs text-neutral-600">{TWO_RATE_OVERTIME_HELP} {current && !inPlace && 'Start the new profile on the first day of the workweek it applies to.'}</p>
              </div>
            )}

            {salary && form.overtime_status === 'exempt' && (
              <div className="grid gap-4 rounded-2xl border border-amber-200 bg-amber-50 p-4 sm:grid-cols-2">
                <div>
                  <label className="mb-1 block text-sm font-medium text-amber-950">Exemption category <span className="text-danger-600">*</span></label>
                  <Select value={form.exemption_category || ''} onChange={(event) => setForm({ ...form, exemption_category: event.target.value })}>
                    <option value="">Select the confirmed duties test</option>
                    <option value="executive">Executive</option><option value="administrative">Administrative</option><option value="professional">Professional</option>
                    <option value="computer">Computer employee</option><option value="outside_sales">Outside sales</option><option value="highly_compensated">Highly compensated</option><option value="other">Other / reviewed separately</option>
                  </Select>
                </div>
                <div>
                  <label className="mb-1 block text-sm font-medium text-amber-950">Basis for exemption <span className="text-danger-600">*</span></label>
                  <Textarea rows={2} value={form.exemption_reason || ''} onChange={(event) => setForm({ ...form, exemption_reason: event.target.value })} placeholder={EXEMPT_REASON_PLACEHOLDER} />
                </div>
              </div>
            )}

            {salary && form.overtime_status === 'nonexempt' && (
              <div className="rounded-2xl border border-primary-200 bg-primary-50 p-4">
                <label className="mb-1 block text-sm font-medium text-primary-950">
                  Weekly hours covered by salary <span className="text-danger-600">*</span>
                </label>
                <NumericInput
                  value={Number(form.salary_covers_weekly_hours || 0)}
                  min={40}
                  max={168}
                  onValueChange={(value) => setForm({ ...form, salary_covers_weekly_hours: value || 0 })}
                />
                <label className="mb-1 mt-4 block text-sm font-medium text-primary-950">
                  Basis or confirmation source <span className="text-danger-600">*</span>
                </label>
                <Textarea
                  rows={2}
                  value={form.salary_coverage_reason || ''}
                  onChange={(event) => setForm({ ...form, salary_coverage_reason: event.target.value })}
                  placeholder="Example: Employment agreement confirms the weekly salary covers 45 straight-time hours."
                />
                <p className="mt-2 text-xs leading-5 text-primary-900">{NONEXEMPT_SALARY_NOTE}</p>
                {Number(form.salary_covers_weekly_hours || 0) < 40 && (
                  <p className="mt-2 text-xs font-medium text-danger-700">Enter at least 40 covered hours.</p>
                )}
                {(form.salary_coverage_reason || '').trim().length < 10 && (
                  <p className="mt-2 text-xs font-medium text-danger-700">Record the agreement or confirmation source.</p>
                )}
              </div>
            )}

            {!inPlace && <div className="grid gap-4 sm:grid-cols-2">
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-800">Timekeeping method <span className="text-danger-600">*</span></label>
                <Select value={form.timekeeping_mode} onChange={(event) => setForm({ ...form, timekeeping_mode: event.target.value as EmployeeTimekeepingMode })}>
                  <option value="schedule_with_exceptions">Standard schedule with exceptions</option>
                  <option value="imported">Imported actual time</option>
                  <option value="manual">Manual actual time</option>
                </Select>
              </div>
              <div>
                <label className="mb-1 block text-sm font-medium text-neutral-800">Standard weekly hours {salary ? <span className="text-danger-600">*</span> : <span className="text-xs font-normal text-neutral-500">(optional)</span>}</label>
                <NumericInput value={salary ? Number(form.standard_weekly_hours || 0) : (form.standard_weekly_hours ?? '')} min={salary ? 0.01 : 0} max={168} onValueChange={(value) => setForm({ ...form, standard_weekly_hours: salary ? (value || 0) : (value ?? undefined) })} />
              </div>
            </div>}

            {!inPlace && form.timekeeping_mode === 'schedule_with_exceptions' && (
              <div>
                <div className="mb-2 flex items-center justify-between gap-3"><label className="text-sm font-medium text-neutral-800">Normal daily schedule {salary ? <span className="text-danger-600">*</span> : <span className="text-xs font-normal text-neutral-500">(optional)</span>}</label>{salary ? <span data-testid="schedule-total" className={`text-xs font-semibold ${scheduleMatches ? 'text-emerald-700' : 'text-danger-700'}`}>{scheduledTotal} / {Number(form.standard_weekly_hours || 0)} hours</span> : null}</div>
                <div className="grid grid-cols-4 gap-2 sm:grid-cols-7">
                  {WEEKDAYS.map(([key, label]) => <div key={key}><label className="mb-1 block text-center text-xs font-medium text-neutral-600">{label}</label><NumericInput value={Number(form.daily_schedule[key] || 0)} min={0} max={24} onValueChange={(value) => setForm({ ...form, daily_schedule: { ...form.daily_schedule, [key]: value || 0 } })} className="text-center" /></div>)}
                </div>
                {salary && !scheduleMatches && <p className="mt-2 text-xs text-danger-700">Daily schedule must total the standard weekly hours.</p>}
              </div>
            )}

            <div>
              <label className="mb-1 block text-sm font-medium text-neutral-800">Internal setup note <span className="text-xs font-normal text-neutral-500">(optional)</span></label>
              <Textarea rows={2} value={form.notes || ''} onChange={(event) => setForm({ ...form, notes: event.target.value })} placeholder="Record the employer confirmation source or policy reference." />
            </div>

            <div className="flex items-start gap-3 rounded-2xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-700"><History className="mt-0.5 h-5 w-5 shrink-0" /><p>Hours are allocated by actual pay-period dates and the company’s confirmed legal workweek. Semi-monthly periods can split a workweek without double-counting time.</p></div>
          </div>

          <DialogFooter className="sticky bottom-0 z-10 border-t border-neutral-200 bg-white/95 px-6 py-4 backdrop-blur-md sm:rounded-b-3xl">
            <Button type="button" variant="outline" onClick={() => setOpen(false)} disabled={saving}>Cancel</Button>
            <Button type="button" onClick={submit} disabled={!canSubmit}>{saving ? 'Saving profile...' : inPlace ? 'Confirm profile' : 'Confirm new profile'}<CalendarRange className="ml-2 h-4 w-4" /></Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <EmployeeTimeRecordsDialog employee={employee} open={timeRecordsOpen} onOpenChange={setTimeRecordsOpen} />
    </>
  );
}
