import { useCallback, useEffect, useState } from 'react';
import { Link } from 'react-router';
import { Card } from '@/components/ui/card';
import { formatCurrency } from '@/lib/utils';
import { workProfilesPath } from '@/lib/routes';
import { ApplyPayrollTime } from '@/components/payroll/ApplyPayrollTime';
import {
  nativeHoursPreviewApi,
  type NativeHoursDayTrace,
  type NativeHoursPreviewDifference,
  type NativeHoursWorksheetPreviewResponse,
} from '@/services/native-hours-preview';

interface NativeHoursWorksheetPreviewProps {
  payPeriodId: number;
  // True only when the company has dated authorization to pay Payroll time
  // for this period (p2.11). Otherwise the preview stays non-payable.
  payable?: boolean;
  hasStagedChanges?: boolean;
  // Workers left out of this run, and, on a final run, the only workers it
  // pays. Held time of anyone else never blocks Apply for the rest.
  excludedEmployeeIds?: number[];
  payrollEmployeeIds?: number[] | null;
  onApplyingChange?: (applying: boolean) => void;
  onApplied?: () => void | Promise<unknown>;
}

type MealView = NonNullable<NativeHoursWorksheetPreviewResponse['meal_pay_reporting_mode']>;

const MEAL_VIEWS: { value: MealView; label: string }[] = [
  { value: 'separate', label: 'Separate' },
  { value: 'combined', label: 'Combined' },
];

function formatMinutes(seconds: number): string {
  const mins = Math.round(seconds / 60);
  if (mins >= 60) {
    const hrs = Math.floor(mins / 60);
    const rem = mins % 60;
    return rem > 0 ? `${hrs}h ${rem}m` : `${hrs}h`;
  }
  return `${mins}m`;
}

function mealWaiverLabel(day: NativeHoursDayTrace): string | null {
  const waiver = day.meal_waiver;
  if (!waiver || waiver.status === 'none') return null;
  switch (waiver.status) {
    case 'qualifying_effective':
      return 'Qualifying meal waiver (effective)';
    case 'ineligible_over_6h':
      return 'Ineligible meal waiver (workday > 6h)';
    case 'pending_employer_attestation':
      return 'Meal waiver pending employer attestation';
    default:
      return 'Meal waiver recorded (incomplete)';
  }
}

function differenceBadgeClass(severity: NativeHoursPreviewDifference['severity']): string {
  switch (severity) {
    case 'exception':
      return 'border-danger-200 bg-danger-50 text-danger-800';
    case 'warning':
      return 'border-amber-300 bg-amber-50 text-amber-900';
    default:
      return 'border-indigo-200 bg-indigo-50 text-indigo-900';
  }
}

function formatHourlyRate(rate: number): string {
  const rounded2 = Number(rate.toFixed(2));
  if (Math.abs(rate - rounded2) < 0.00005) {
    return formatCurrency(rate);
  }
  return `$${rate.toFixed(4)}`;
}

export function NativeHoursWorksheetPreview({
  payPeriodId,
  payable = false,
  hasStagedChanges = false,
  excludedEmployeeIds = [],
  payrollEmployeeIds = null,
  onApplyingChange,
  onApplied,
}: NativeHoursWorksheetPreviewProps) {
  const [data, setData] = useState<NativeHoursWorksheetPreviewResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [projecting, setProjecting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [expandedEmployeeIds, setExpandedEmployeeIds] = useState<Record<number, boolean>>({});
  // Per view and never saved: starts at the company's setting (memo 4.3). A
  // choice belongs to the pay period it was made on, so switching periods
  // starts again from the setting.
  const [mealViewChoice, setMealViewChoice] = useState<{ payPeriodId: number; view: MealView } | null>(null);
  const mealView: MealView =
    (mealViewChoice?.payPeriodId === payPeriodId ? mealViewChoice.view : null) ?? data?.meal_pay_reporting_mode ?? 'separate';

  // Only held time of workers this run pays can stop Apply, as on the server.
  const runHeldDayCount = (data?.manifest.held_days ?? []).filter(
    (day) => !excludedEmployeeIds.includes(day.employee_id)
      && (payrollEmployeeIds === null || payrollEmployeeIds.includes(day.employee_id)),
  ).length;

  // Safe read-only GET on mount; never mutates DailyTimeRecord.
  const loadPreview = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const response = await nativeHoursPreviewApi.getPreview(payPeriodId);
      setData(response);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to load native hours preview.');
    } finally {
      setLoading(false);
    }
  }, [payPeriodId]);

  // Explicit authorized POST to project/refresh DailyTimeRecord revisions.
  const handleRefreshPreview = useCallback(async () => {
    setProjecting(true);
    setError(null);
    try {
      const response = await nativeHoursPreviewApi.generatePreview(payPeriodId);
      setData(response);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to refresh native hours preview.');
    } finally {
      setProjecting(false);
    }
  }, [payPeriodId]);

  useEffect(() => {
    void loadPreview();
  }, [loadPreview]);

  const toggleEmployee = (employeeId: number) => {
    setExpandedEmployeeIds((prev) => ({ ...prev, [employeeId]: !prev[employeeId] }));
  };

  const busy = loading || projecting;
  const oldClockProblem = data?.old_clock_hours?.status === 'not_final' ? data.old_clock_hours.message : null;

  return (
    <Card className="border-indigo-200 bg-indigo-50/30" aria-label="Native hours preview">
      <div className="flex flex-col gap-3 border-b border-indigo-200/80 p-4 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <div className="flex flex-wrap items-center gap-2">
            <h3 className="font-semibold text-neutral-900">Native Hours Preview</h3>
            <span className="rounded-full border border-indigo-300 bg-indigo-100 px-2 py-0.5 text-xs font-medium text-indigo-800">
              {payable ? 'Demo · Authorized to pay' : 'Demo · Preview only · Non-payable'}
            </span>
          </div>
          <p className="mt-1 text-xs text-neutral-600">
            {payable
              ? 'Reviewed phone clock days, shown the way payroll would pay them. These hours reach payroll only when you apply them below.'
              : 'Read-only trace of reviewed phone clock days. Preview rows cannot pay anyone or modify payroll items.'}
          </p>
          {data && (
            <p className="mt-1 text-xs text-neutral-600" data-testid="native-preview-manifest">
              Manifest <code className="rounded bg-white px-1 py-0.5 font-mono text-[11px]">{data.manifest.manifest_digest.slice(0, 12)}</code>
              {' · '}
              {data.manifest.projected_day_count} approved projected {data.manifest.projected_day_count === 1 ? 'day' : 'days'}
              {data.manifest.pending_projection_day_count > 0 &&
                ` · ${data.manifest.pending_projection_day_count} pending projection`}
              {data.manifest.held_day_count > 0 && ` · ${data.manifest.held_day_count} held ${data.manifest.held_day_count === 1 ? 'day' : 'days'}`}
              {(data.manifest.difference_count ?? 0) > 0 &&
                ` · ${data.manifest.difference_count} policy ${data.manifest.difference_count === 1 ? 'difference' : 'differences'}`}
            </p>
          )}
          {data && (
            <div className="mt-2 flex flex-wrap items-center gap-2 text-xs text-neutral-600">
              <span id="native-preview-meal-view-label" className="font-medium text-neutral-700">Show paid meals:</span>
              <div
                role="group"
                aria-labelledby="native-preview-meal-view-label"
                className="inline-grid grid-cols-2 rounded-lg border border-indigo-300 bg-white p-0.5"
              >
                {MEAL_VIEWS.map((view) => (
                  <button
                    key={view.value}
                    type="button"
                    aria-pressed={mealView === view.value}
                    onClick={() => setMealViewChoice({ payPeriodId, view: view.value })}
                    className={`min-h-9 min-w-[5.5rem] rounded-md px-3 text-xs font-medium transition-colors ${
                      mealView === view.value ? 'bg-indigo-700 text-white' : 'text-indigo-800 hover:bg-indigo-50'
                    }`}
                  >
                    {view.label}
                  </button>
                ))}
              </div>
              <span>Labels only. Pay totals are the same in either view.</span>
            </div>
          )}
        </div>
        <button
          type="button"
          onClick={() => void handleRefreshPreview()}
          disabled={busy}
          className="inline-flex min-h-11 shrink-0 items-center justify-center rounded-lg border border-indigo-300 bg-white px-3.5 py-2 text-xs font-medium text-indigo-800 transition-colors hover:bg-indigo-50 disabled:opacity-50"
        >
          {busy ? 'Refreshing...' : 'Refresh preview'}
        </button>
      </div>

      {payable && (
        <ApplyPayrollTime
          payPeriodId={payPeriodId}
          manifestDigest={data?.manifest.manifest_digest ?? null}
          pendingDayCount={data?.manifest.pending_projection_day_count ?? 0}
          heldDayCount={runHeldDayCount}
          hasStagedChanges={hasStagedChanges}
          previewBusy={busy}
          oldClockMessage={oldClockProblem}
          onApplyingChange={onApplyingChange}
          onApplied={onApplied}
        />
      )}

      <div className="p-4">
        {error && (
          <div role="alert" className="rounded-lg border border-danger-200 bg-danger-50 p-3 text-xs text-danger-800">
            {error}
          </div>
        )}

        {!error && oldClockProblem && (
          <div role="status" className="mb-3 rounded-lg border border-warning-200 bg-warning-50 p-3 text-xs text-warning-900">
            <p className="font-semibold">Overtime can’t be worked out yet</p>
            <p className="mt-0.5">{oldClockProblem}</p>
          </div>
        )}

        {!error && loading && !data && (
          <p className="text-xs text-neutral-600">Loading native hours preview...</p>
        )}

        {!error && data && data.employees.length === 0 && (
          <p className="text-xs text-neutral-600">
            No reviewed native timekeeping days in your review scope for this pay period.
          </p>
        )}

        {!error && data && data.employees.length > 0 && (
          <div className="space-y-3">
            {data.employees.map((emp) => {
              const expanded = Boolean(expandedEmployeeIds[emp.employee_id]);
              return (
                <section
                  key={emp.employee_id}
                  className="rounded-xl border border-neutral-200 bg-white p-3.5"
                  aria-label={`Native hours preview for ${emp.employee_name}`}
                >
                  <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="font-semibold text-neutral-900">{emp.employee_name}</span>
                        <span className="text-xs capitalize text-neutral-600">{emp.employment_type}</span>
                      </div>

                      <div className="flex flex-wrap gap-4 text-xs text-neutral-700">
                        {emp.compensable_hours.allocation_complete &&
                        emp.compensable_hours.regular_hours != null &&
                        emp.compensable_hours.overtime_hours != null ? (
                          <>
                            <span>
                              <strong>Compensable regular:</strong> {emp.compensable_hours.regular_hours.toFixed(2)}h
                            </span>
                            <span>
                              <strong>Compensable OT:</strong> {emp.compensable_hours.overtime_hours.toFixed(2)}h
                              {(emp.compensable_hours.daily_overtime_hours ?? 0) > 0 && (
                                <span className="text-neutral-600">
                                  {' '}
                                  ({(emp.compensable_hours.daily_overtime_hours ?? 0).toFixed(2)}h daily, {(emp.compensable_hours.weekly_overtime_hours ?? 0).toFixed(2)}h weekly · counted once)
                                </span>
                              )}
                            </span>
                          </>
                        ) : (
                          <span className="text-warning-900">
                            <strong>Weekly OT split:</strong>{' '}
                            {emp.workweeks.some((ww) => ww.old_clock && ww.old_clock.hours == null)
                              ? 'Waiting on hours from the old clock'
                              : 'Incomplete workweek context'}
                          </span>
                        )}
                        <span>
                          <strong>Total worked:</strong> {emp.compensable_hours.total_hours.toFixed(2)}h
                        </span>
                      </div>

                      {emp.workweeks.map((ww) =>
                        ww.old_clock && ww.old_clock.hours != null ? (
                          <p key={ww.workweek_started_on} className="text-xs text-neutral-700">
                            {ww.old_clock.message}
                          </p>
                        ) : null,
                      )}

                      <div className="text-xs">
                        {emp.pay_preview.supported && emp.pay_preview.estimated_gross_pay != null ? (
                          emp.pay_preview.rate_profile_status === 'verified_mixed_rate_weighted' ? (
                            <span className="text-neutral-800">
                              <strong>Preview pay estimate:</strong> {formatCurrency(emp.pay_preview.estimated_gross_pay)}
                              {' '}
                              <span className="text-neutral-600">
                                ({emp.pay_preview.effective_regular_rate != null
                                  ? `Weighted avg ${formatHourlyRate(emp.pay_preview.effective_regular_rate)}/hr`
                                  : 'Per-workweek weighted avg'}
                                {' · 29 CFR §778.115 · Straight-time '}
                                {formatCurrency(emp.pay_preview.estimated_straight_time_pay ?? 0)}, 0.5x OT premium{' '}
                                {formatCurrency(emp.pay_preview.estimated_overtime_premium_pay ?? 0)})
                              </span>
                            </span>
                          ) : (
                            <span className="text-neutral-800">
                              <strong>Preview pay estimate:</strong> {formatCurrency(emp.pay_preview.estimated_gross_pay)}
                              {' '}
                              <span className="text-neutral-600">
                                ({emp.pay_preview.pay_rate != null
                                  ? `${formatCurrency(emp.pay_preview.pay_rate)}/hr`
                                  : 'Per-workweek single rate'}
                                {' · Reg '}
                                {formatCurrency(emp.pay_preview.estimated_regular_pay ?? 0)}, OT{' '}
                                {formatCurrency(emp.pay_preview.estimated_overtime_pay ?? 0)})
                              </span>
                            </span>
                          )
                        ) : (
                          <span className="inline-flex flex-wrap items-center gap-1 rounded bg-warning-50 px-2 py-0.5 text-warning-900 border border-warning-200">
                            Pay preview suppressed: {emp.pay_preview.suppression_reason}
                            {emp.pay_preview.rate_profile_status === 'unconfirmed_work_profile' && data.company_id != null && (
                              <Link to={workProfilesPath(data.company_id)} className="font-semibold text-primary-700 underline underline-offset-2">
                                Confirm work profiles
                              </Link>
                            )}
                          </span>
                        )}
                      </div>

                      <div className="flex flex-wrap items-center gap-2 pt-1 text-xs" aria-label="Review disposition">
                        <span className="font-medium text-neutral-600">Review disposition:</span>
                        {emp.review_disposition.all_days_approved ? (
                          <span className="rounded-full bg-emerald-50 px-2 py-0.5 text-emerald-800 border border-emerald-200">
                            {emp.review_disposition.approved_day_count} approved {emp.review_disposition.approved_day_count === 1 ? 'day' : 'days'}
                          </span>
                        ) : (
                          <span className="rounded-full bg-warning-50 px-2 py-0.5 text-warning-900 border border-warning-200">
                            {emp.review_disposition.approved_day_count} approved
                            {emp.review_disposition.held_day_count > 0 && ` · ${emp.review_disposition.held_day_count} held`}
                            {!emp.review_disposition.workweek_allocation_complete && ' · incomplete workweek'}
                          </span>
                        )}
                        {emp.review_disposition.has_pending_overtime_authorization && (
                          <span className="rounded-full bg-amber-50 px-2 py-0.5 text-amber-900 border border-amber-300">
                            Overtime authorization pending (compensable OT still traced)
                          </span>
                        )}
                        {emp.review_disposition.has_denied_overtime_authorization && (
                          <span className="rounded-full bg-danger-50 px-2 py-0.5 text-danger-800 border border-danger-200">
                            Unauthorized OT flagged (compensable OT still traced)
                          </span>
                        )}
                        {(emp.differences?.length ?? 0) > 0 && (
                          <span className="rounded-full bg-indigo-50 px-2 py-0.5 text-indigo-800 border border-indigo-200">
                            {emp.differences!.length} policy {emp.differences!.length === 1 ? 'difference' : 'differences'}
                          </span>
                        )}
                      </div>
                    </div>

                    <button
                      type="button"
                      onClick={() => toggleEmployee(emp.employee_id)}
                      aria-expanded={expanded}
                      className="inline-flex min-h-11 shrink-0 items-center justify-center rounded-lg border border-neutral-300 bg-neutral-50 px-3 py-2 text-xs font-medium text-neutral-700 hover:bg-neutral-100"
                    >
                      {expanded ? 'Hide day & revision trace' : `Trace ${emp.days.length} ${emp.days.length === 1 ? 'day' : 'days'} & revisions`}
                    </button>
                  </div>

                  {expanded && (
                    <div className="mt-3 space-y-3 border-t border-neutral-100 pt-3">
                      {emp.workweeks.length > 0 && (
                        <div className="rounded-lg bg-neutral-50 p-2.5 text-xs text-neutral-700">
                          <p className="font-semibold text-neutral-800">Guam workweek summary</p>
                          <ul className="mt-1 space-y-1">
                            {emp.workweeks.map((ww) => (
                              <li key={ww.workweek_started_on}>
                                Week {ww.workweek_started_on} to {ww.workweek_ended_on}: {ww.worked_hours.toFixed(2)}h total
                                {ww.allocation_complete && ww.regular_hours != null && ww.overtime_hours != null
                                  ? ` (${ww.regular_hours.toFixed(2)}h reg, ${ww.overtime_hours.toFixed(2)}h OT${
                                      (ww.daily_overtime_hours ?? 0) > 0
                                        ? ` [${(ww.daily_overtime_hours ?? 0).toFixed(2)}h daily + ${(ww.weekly_overtime_hours ?? 0).toFixed(2)}h weekly]`
                                        : ''
                                    })`
                                  : ' (OT split incomplete)'}
                                {ww.daily_overtime_threshold_hours != null
                                  ? ` · thresholds: ${ww.daily_overtime_threshold_hours}h daily${
                                      ww.weekly_overtime_threshold_hours != null
                                        ? ` / ${ww.weekly_overtime_threshold_hours}h weekly`
                                        : ''
                                    }${ww.overtime_counted_once ? ' (OT counted once)' : ''}`
                                  : ww.weekly_overtime_threshold_hours != null && ww.weekly_overtime_threshold_hours !== 40
                                    ? ` · threshold: ${ww.weekly_overtime_threshold_hours}h weekly`
                                    : ''}
                                {ww.crosses_period_boundary && ' · spans pay period boundary'}
                              </li>
                            ))}
                          </ul>
                        </div>
                      )}

                      {emp.pay_preview.supported &&
                        ((emp.pay_preview.workweek_rate_calculations?.length ?? 0) > 0 &&
                          (emp.pay_preview.rate_profile_status === 'verified_mixed_rate_weighted' ||
                            emp.pay_preview.pay_rate == null) ||
                          (emp.pay_preview.rate_profile_status === 'verified_mixed_rate_weighted' &&
                            (emp.pay_preview.rate_segments?.length ?? 0) > 0)) && (
                          <div
                            className="rounded-lg border border-indigo-200 bg-indigo-50/50 p-2.5 text-xs text-neutral-800"
                            aria-label="Mixed-rate weighted average breakdown"
                          >
                            <p className="font-semibold text-indigo-950">
                              {emp.pay_preview.rate_profile_status === 'verified_mixed_rate_weighted'
                                ? '29 CFR §778.115 weighted regular rate breakdown'
                                : 'Per-workweek rate breakdown'}
                            </p>
                            {(emp.pay_preview.workweek_rate_calculations?.length ?? 0) > 0 && (
                              <ul className="mt-1 space-y-1 text-[11px] text-neutral-800" aria-label="Per-workweek rate calculations">
                                {emp.pay_preview.workweek_rate_calculations!.map((calc) => (
                                  <li key={`${calc.workweek_started_on}-${calc.workweek_ended_on}`}>
                                    Week {calc.workweek_started_on} to {calc.workweek_ended_on}:{' '}
                                    {calc.workweek_worked_hours.toFixed(2)}h workweek
                                    {calc.effective_regular_rate != null &&
                                      ` · regular rate ${formatHourlyRate(calc.effective_regular_rate)}/hr`}
                                    {' · '}Straight-time {formatCurrency(calc.period_straight_time_pay)}, 0.5x OT premium{' '}
                                    {formatCurrency(calc.period_overtime_premium_pay)}
                                    {calc.prior_period_ot_true_up != null && calc.prior_period_ot_true_up !== 0 &&
                                      ` · prior-period OT delta ${formatCurrency(calc.prior_period_ot_true_up)}`}
                                  </li>
                                ))}
                              </ul>
                            )}
                            {(emp.pay_preview.rate_segments?.length ?? 0) > 0 && (
                              <ul className="mt-1 space-y-1 text-[11px] text-neutral-700">
                                {emp.pay_preview.rate_segments!.map((seg) => (
                                  <li key={`${seg.workweek_started_on}-${seg.employee_wage_rate_id ?? 'base'}-${seg.rate}-${seg.label}-${seg.old_clock ? 'old' : 'payroll'}`}>
                                    Week {seg.workweek_started_on} · {seg.label} at {formatCurrency(seg.rate)}/hr:{' '}
                                    {seg.workweek_worked_hours.toFixed(2)}h workweek ({formatCurrency(seg.workweek_straight_time_pay)} straight-time)
                                    {seg.old_clock && ' · from the old clock, already paid'}
                                    {!seg.old_clock && seg.period_worked_hours !== seg.workweek_worked_hours &&
                                      ` · ${seg.period_worked_hours.toFixed(2)}h in period (${formatCurrency(seg.period_straight_time_pay)})`}
                                  </li>
                                ))}
                              </ul>
                            )}
                          </div>
                        )}

                      {(emp.differences?.length ?? 0) > 0 && (
                        <div
                          className="rounded-lg border border-neutral-200 bg-neutral-50 p-2.5 text-xs"
                          aria-label="Policy differences and exceptions"
                        >
                          <p className="font-semibold text-neutral-800">Policy differences &amp; exceptions</p>
                          <ul className="mt-1.5 space-y-1.5">
                            {emp.differences!.map((diff, idx) => (
                              <li
                                key={`${diff.code}-${diff.work_date ?? diff.workweek_started_on ?? 'period'}-${String(diff.details?.first_shift_id ?? '')}-${String(diff.details?.second_shift_id ?? '')}-${idx}`}
                                className={`rounded border px-2 py-1 text-[11px] ${differenceBadgeClass(diff.severity)}`}
                              >
                                <span className="font-semibold">
                                  {diff.work_date ?? diff.workweek_started_on ?? 'Period'}:
                                </span>{' '}
                                {diff.summary}
                              </li>
                            ))}
                          </ul>
                        </div>
                      )}

                      <div className="space-y-2">
                        {emp.days.map((day) => {
                          const waiverText = mealWaiverLabel(day);
                          const isApproved =
                            day.status === 'approved_projected' || day.status === 'approved_unprojected';
                          return (
                            <div
                              key={day.work_date}
                              className="rounded-lg border border-neutral-200 bg-neutral-50/70 p-2.5 text-xs"
                            >
                              <div className="flex flex-wrap items-center justify-between gap-2">
                                <div className="flex flex-wrap items-center gap-2">
                                  <span className="font-semibold text-neutral-900">{day.work_date}</span>
                                  {day.status === 'approved_projected' ? (
                                    <span className="rounded bg-indigo-100 px-1.5 py-0.5 font-mono text-[11px] text-indigo-900">
                                      DTR #{day.daily_time_record_id} · rev {day.revision}
                                    </span>
                                  ) : day.status === 'approved_unprojected' ? (
                                    <span className="rounded bg-indigo-50 px-1.5 py-0.5 font-medium text-indigo-800 border border-indigo-200">
                                      Ready to project
                                    </span>
                                  ) : (
                                    <span className="rounded bg-warning-100 px-1.5 py-0.5 font-medium text-warning-900">
                                      Held ({(day.hold_reasons || []).join(', ')})
                                    </span>
                                  )}
                                </div>
                                {isApproved && (
                                  <span className="tabular-nums text-neutral-800">
                                    {day.worked_hours.toFixed(2)}h
                                    {day.regular_hours != null && day.overtime_hours != null
                                      ? ` (${day.regular_hours.toFixed(2)}h reg, ${day.overtime_hours.toFixed(2)}h OT${
                                          (day.daily_overtime_hours ?? 0) > 0
                                            ? ` [${(day.daily_overtime_hours ?? 0).toFixed(2)}h daily, ${(day.weekly_overtime_hours ?? 0).toFixed(2)}h weekly]`
                                            : ''
                                        })`
                                      : ' (OT split pending complete workweek)'}
                                  </span>
                                )}
                              </div>

                              {isApproved && (
                                <div className="mt-1.5 flex flex-wrap gap-2 text-[11px] text-neutral-700">
                                  {day.break_summary && day.break_summary.paid_rest_seconds > 0 && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      Paid rest: {formatMinutes(day.break_summary.paid_rest_seconds)}
                                    </span>
                                  )}
                                  {mealView === 'separate' && day.break_summary && day.break_summary.on_duty_meal_seconds > 0 && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      On-duty meal (planned): {formatMinutes(day.break_summary.on_duty_meal_seconds)}
                                    </span>
                                  )}
                                  {mealView === 'separate' && day.break_summary && day.break_summary.paid_meal_seconds > 0 && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      Paid meal (short or worked through): {formatMinutes(day.break_summary.paid_meal_seconds)}
                                    </span>
                                  )}
                                  {mealView === 'combined' && day.break_summary &&
                                    day.break_summary.on_duty_meal_seconds + day.break_summary.paid_meal_seconds > 0 && (
                                      <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                        Paid meals: {formatMinutes(day.break_summary.on_duty_meal_seconds + day.break_summary.paid_meal_seconds)}
                                      </span>
                                    )}
                                  {day.break_summary && day.break_summary.unpaid_meal_seconds > 0 && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      Unpaid meal: {formatMinutes(day.break_summary.unpaid_meal_seconds)}
                                    </span>
                                  )}
                                  {day.break_summary?.unpaid_break_seconds != null &&
                                    day.break_summary.unpaid_break_seconds > day.break_summary.unpaid_meal_seconds && (
                                      <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                        Unpaid break total: {formatMinutes(day.break_summary.unpaid_break_seconds)}
                                      </span>
                                    )}
                                  {day.break_summary?.paid_break_seconds != null && day.break_summary.paid_break_seconds >
                                    day.break_summary.paid_rest_seconds + day.break_summary.paid_meal_seconds + day.break_summary.on_duty_meal_seconds && (
                                      <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                        Paid break total: {formatMinutes(day.break_summary.paid_break_seconds)}
                                      </span>
                                    )}
                                  {waiverText && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      {waiverText}
                                    </span>
                                  )}
                                  {day.split_shift?.detected && (
                                    <span className="rounded bg-white px-1.5 py-0.5 border border-neutral-200">
                                      {day.split_shift.overnight ? 'Overnight split shift' : 'Split shift'}
                                      {day.split_shift.span_seconds != null && ` · span ${formatMinutes(day.split_shift.span_seconds)}`}
                                      {day.split_shift.exceeds_14_hours && (day.split_shift.emergency_approved ? ' · >14h attested' : ' · >14h unattested')}
                                    </span>
                                  )}
                                  {day.overtime_disposition?.any_pending && (
                                    <span className="rounded bg-amber-50 px-1.5 py-0.5 border border-amber-300 text-amber-900">
                                      OT disposition: pending
                                    </span>
                                  )}
                                  {day.overtime_disposition?.any_denied_unauthorized && (
                                    <span className="rounded bg-danger-50 px-1.5 py-0.5 border border-danger-200 text-danger-800">
                                      OT disposition: denied (unauthorized · still compensable)
                                    </span>
                                  )}
                                </div>
                              )}

                              {day.contributing_shifts.length > 0 && (
                                <ul className="mt-1.5 space-y-0.5 text-[11px] text-neutral-600">
                                  {day.contributing_shifts.map((shift) => (
                                    <li key={shift.shift_id}>
                                      Shift #{shift.shift_id} · corr rev {shift.correction_revision}
                                      {shift.decision_id != null
                                        ? ` · decision #${shift.decision_number} (${shift.review_status}${shift.reviewer_name ? ` by ${shift.reviewer_name}` : ''})`
                                        : ' · unreviewed'}
                                      {shift.overtime_authorization_status !== 'not_applicable' &&
                                        ` · OT auth: ${shift.overtime_authorization_status}`}
                                    </li>
                                  ))}
                                </ul>
                              )}
                            </div>
                          );
                        })}
                      </div>
                    </div>
                  )}
                </section>
              );
            })}
          </div>
        )}
      </div>
    </Card>
  );
}
