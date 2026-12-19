import { useId, useMemo, useState } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import type {
  Form941xAmendedScheduleBInput,
  Form941xDepositorSchedule,
  Form941xScheduleBEvaluation,
  Form941xScheduleBMode,
  Form941xScheduleBMonthMeta,
} from '@/services/form-941x';

const SCHEDULE_B_MODE_LABELS: Record<Form941xScheduleBMode, string> = {
  not_applicable_monthly: 'Not applicable (monthly depositor)',
  omitted_timely_increase: 'Omitted — timely underreported increase',
  omitted_decrease_no_ftd_penalty: 'Omitted — tax decrease without assessed FTD penalty',
  reconciled_amended_schedule_b: 'Reconciled Amended Schedule B required',
  manual_cpa_schedule_b: 'Manual CPA Schedule B required',
};

const MONTH_NAMES = [
  '', 'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

function quarterMonths(taxYear: number, quarter: number): Form941xScheduleBMonthMeta[] {
  return [1, 2, 3].map(slot => {
    const month = ((quarter - 1) * 3) + slot;
    const daysInMonth = new Date(Date.UTC(taxYear, month, 0)).getUTCDate();
    return {
      key: `month_${slot}` as 'month_1' | 'month_2' | 'month_3',
      slot,
      month,
      name: MONTH_NAMES[month],
      days_in_month: daysInMonth,
    };
  });
}

function toCents(raw: string | undefined | null): number | null {
  const cleaned = raw?.trim().replace(/,/g, '') ?? '';
  if (!cleaned) return null;
  if (!/^-?\d+(?:\.\d{1,2})?$/.test(cleaned)) return null;
  const negative = cleaned.startsWith('-');
  const unsigned = negative ? cleaned.slice(1) : cleaned;
  const [whole, frac = ''] = unsigned.split('.');
  const cents = (Number(whole) * 100) + Number(frac.padEnd(2, '0'));
  return negative ? -cents : cents;
}

function centsToDecimal(cents: number): string {
  const sign = cents < 0 ? '-' : '';
  const abs = Math.abs(cents);
  return `${sign}${Math.floor(abs / 100)}.${String(abs % 100).padStart(2, '0')}`;
}

function modeBadgeVariant(mode: Form941xScheduleBMode | null) {
  if (mode === 'manual_cpa_schedule_b') return 'danger' as const;
  if (mode === 'reconciled_amended_schedule_b') return 'warning' as const;
  if (mode) return 'success' as const;
  return 'outline' as const;
}

interface ScheduleBEditorPanelProps {
  taxYear: number;
  quarter: number;
  totalTaxCorrection: string;
  value: Form941xAmendedScheduleBInput;
  evaluation?: Form941xScheduleBEvaluation;
  suggestedDepositorSchedule?: Form941xDepositorSchedule;
  onChange: (next: Form941xAmendedScheduleBInput) => void;
}

export function ScheduleBEditorPanel({
  taxYear,
  quarter,
  totalTaxCorrection,
  value,
  evaluation,
  suggestedDepositorSchedule,
  onChange,
}: ScheduleBEditorPanelProps) {
  const depositorHelperId = useId();
  const months = useMemo(
    () => (evaluation?.month_metadata?.length === 3 ? evaluation.month_metadata : quarterMonths(taxYear, quarter)),
    [evaluation?.month_metadata, taxYear, quarter],
  );
  const [draftDay, setDraftDay] = useState<Record<string, string>>({ month_1: '15', month_2: '15', month_3: '15' });
  const [draftAmount, setDraftAmount] = useState<Record<string, string>>({ month_1: '', month_2: '', month_3: '' });

  const setField = <K extends keyof Form941xAmendedScheduleBInput>(key: K, fieldValue: Form941xAmendedScheduleBInput[K]) => {
    onChange({ ...value, [key]: fieldValue });
  };

  const daily = useMemo(() => value.daily_liabilities ?? {}, [value.daily_liabilities]);

  const setDayLiability = (monthKey: 'month_1' | 'month_2' | 'month_3', day: string, amount: string) => {
    const nextMonth = { ...(daily[monthKey] ?? {}) };
    nextMonth[day] = amount;
    onChange({
      ...value,
      daily_liabilities: { ...daily, [monthKey]: nextMonth },
    });
  };

  const removeDayLiability = (monthKey: 'month_1' | 'month_2' | 'month_3', day: string) => {
    const nextMonth = { ...(daily[monthKey] ?? {}) };
    delete nextMonth[day];
    onChange({
      ...value,
      daily_liabilities: { ...daily, [monthKey]: nextMonth },
    });
  };

  const addDayLiability = (monthKey: 'month_1' | 'month_2' | 'month_3') => {
    const day = draftDay[monthKey] || '1';
    const amount = draftAmount[monthKey]?.trim() ?? '';
    if (!amount) {
      removeDayLiability(monthKey, day);
      return;
    }
    setDayLiability(monthKey, day, amount);
    setDraftAmount(current => ({ ...current, [monthKey]: '' }));
  };

  const monthCents = useMemo(() => {
    const totals: Record<'month_1' | 'month_2' | 'month_3', number> = { month_1: 0, month_2: 0, month_3: 0 };
    months.forEach(meta => {
      const entries = daily[meta.key] ?? {};
      totals[meta.key] = Object.values(entries).reduce((sum, raw) => sum + (toCents(raw) ?? 0), 0);
    });
    return totals;
  }, [daily, months]);

  const quarterCents = monthCents.month_1 + monthCents.month_2 + monthCents.month_3;
  const origLine12Cents = toCents(value.original_line_12_total_tax);
  const taxCorrCents = toCents(totalTaxCorrection) ?? 0;
  const explicitTargetCents = toCents(value.target_total_liability);
  const targetCents = origLine12Cents !== null ? (origLine12Cents + taxCorrCents) : explicitTargetCents;
  const diffCents = targetCents !== null ? (quarterCents - targetCents) : null;
  const reconciled = diffCents !== null && targetCents !== null && targetCents >= 0 && diffCents === 0;

  const mode = evaluation?.mode ?? null;
  const showDailyGrid = mode === 'reconciled_amended_schedule_b';

  return (
    <fieldset className="space-y-4 rounded-lg border border-neutral-200 p-3" data-testid="schedule-b-editor">
      <legend className="px-1 text-sm font-semibold text-neutral-950">Schedule B (Form 941) &amp; Depositor Rules</legend>

      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-[14rem] flex-1">
          <Select
            label="Federal depositor schedule"
            value={value.depositor_schedule ?? ''}
            placeholder="Choose monthly or semiweekly"
            aria-describedby={depositorHelperId}
            onChange={event => setField('depositor_schedule', event.target.value as Form941xDepositorSchedule | '')}
            options={[
              { value: 'monthly', label: 'Monthly schedule depositor' },
              { value: 'semiweekly', label: 'Semiweekly schedule depositor' },
            ]}
          />
          <p id={depositorHelperId} className="mt-1.5 text-xs text-neutral-600">
            {suggestedDepositorSchedule
              ? `Confirmed ${taxYear} deposit schedule on file: ${suggestedDepositorSchedule}.`
              : 'Determines whether Schedule B applies; decoupled from payment-by-filing interest-free timing.'}
          </p>
        </div>
        <div className="pt-5">
          <Badge variant={modeBadgeVariant(mode)} data-testid="schedule-b-mode-badge">
            {mode ? SCHEDULE_B_MODE_LABELS[mode] : 'Schedule B mode pending'}
          </Badge>
        </div>
      </div>

      <div className="grid gap-2.5 sm:grid-cols-2">
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={value.has_assessed_ftd_penalty === true}
            onChange={event => {
              const checked = event.target.checked;
              onChange({
                ...value,
                has_assessed_ftd_penalty: checked,
                ...(checked ? {} : { ftd_penalty_caused_by_schedule_b_error: false }),
              });
            }}
          />
          <span>
            <span className="font-medium text-neutral-900">Assessed FTD penalty for this quarter</span>
            <span className="block text-xs text-neutral-600">
              For semiweekly decreases, requires a reconciled Amended Schedule B. On timely increases, unrelated FTD penalties do not force Schedule B.
            </span>
          </span>
        </label>
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={value.ftd_penalty_caused_by_schedule_b_error === true}
            onChange={event => {
              const checked = event.target.checked;
              onChange({
                ...value,
                ftd_penalty_caused_by_schedule_b_error: checked,
                ...(checked ? { has_assessed_ftd_penalty: true } : {}),
              });
            }}
          />
          <span>
            <span className="font-medium text-neutral-900">FTD penalty caused by an incorrect, incomplete, or missing Schedule B</span>
            <span className="block text-xs text-neutral-600">
              On a timely underreported increase, routes to manual CPA Schedule B preparation (excluding the timely increase).
            </span>
          </span>
        </label>
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={value.prior_ftd_abatement_or_interest_free === true}
            onChange={event => setField('prior_ftd_abatement_or_interest_free', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">Prior FTD penalty abatement or prior interest-free assessment</span>
            <span className="block text-xs text-neutral-600">Routes Schedule B reconciliation to manual CPA review.</span>
          </span>
        </label>
        <label className="flex items-start gap-2 text-sm">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={value.schedule_b_contested_or_uncertain === true}
            onChange={event => setField('schedule_b_contested_or_uncertain', event.target.checked)}
          />
          <span>
            <span className="font-medium text-neutral-900">Schedule B penalty basis or allocation is contested / uncertain</span>
            <span className="block text-xs text-neutral-600">Routes Schedule B handling to manual CPA review.</span>
          </span>
        </label>
      </div>

      {evaluation?.disposition_explanation && (
        <p className="rounded-md bg-neutral-50 px-3 py-2 text-xs text-neutral-700" data-testid="schedule-b-disposition">
          {evaluation.disposition_explanation}
        </p>
      )}

      {showDailyGrid && (
        <div className="space-y-4 border-t border-neutral-200 pt-3" data-testid="schedule-b-daily-grid">
          <div className="grid gap-3 sm:grid-cols-2">
            <Input
              label="Original Form 941 Line 12 total tax"
              inputMode="decimal"
              value={value.original_line_12_total_tax ?? ''}
              helperText={`Target = Original Line 12 + Line 27 (${formatForm941xMoney(totalTaxCorrection)}).`}
              onChange={event => setField('original_line_12_total_tax', event.target.value)}
            />
            <Input
              label="Verified corrected Line 12 target (alternative if Line 12 not entered)"
              inputMode="decimal"
              value={value.target_total_liability ?? ''}
              helperText="Use as an alternative to Original Line 12 when entering the verified corrected Line 12 liability target directly; if both are entered, they must match."
              onChange={event => setField('target_total_liability', event.target.value)}
            />
          </div>

          <div
            className="flex flex-wrap items-center justify-between gap-2 rounded-md border border-neutral-200 bg-neutral-50 px-3 py-2 text-xs"
            data-testid="schedule-b-reconciliation"
          >
            <div className="flex flex-wrap gap-4">
              <span>
                Amended Schedule B total:{' '}
                <strong className="tabular-nums text-neutral-950">{formatForm941xMoney(centsToDecimal(quarterCents))}</strong>
              </span>
              <span>
                Target Line 12:{' '}
                <strong className="tabular-nums text-neutral-950">
                  {targetCents !== null ? formatForm941xMoney(centsToDecimal(targetCents)) : 'Not set'}
                </strong>
              </span>
              <span>
                Difference:{' '}
                <strong className={`tabular-nums ${reconciled ? 'text-success-700' : 'text-danger-700'}`}>
                  {diffCents !== null ? formatForm941xMoney(centsToDecimal(diffCents)) : '—'}
                </strong>
              </span>
            </div>
            <Badge variant={reconciled ? 'success' : 'danger'}>
              {reconciled ? 'Reconciled ($0.00)' : 'Must reconcile to $0.00'}
            </Badge>
          </div>

          <div className="grid gap-3 lg:grid-cols-3">
            {months.map(meta => {
              const entries = Object.entries(daily[meta.key] ?? {}).sort((a, b) => Number(a[0]) - Number(b[0]));
              return (
                <div key={meta.key} className="space-y-2 rounded-lg border border-neutral-200 bg-white p-3">
                  <div className="flex items-baseline justify-between gap-2 border-b border-neutral-100 pb-1.5">
                    <h4 className="text-xs font-semibold text-neutral-900">Month {meta.slot} · {meta.name}</h4>
                    <span className="text-xs font-semibold tabular-nums text-neutral-800">
                      {formatForm941xMoney(centsToDecimal(monthCents[meta.key]))}
                    </span>
                  </div>

                  {entries.length > 0 ? (
                    <ul className="space-y-1.5">
                      {entries.map(([day, amount]) => (
                        <li key={day} className="flex items-center gap-1.5">
                          <span className="w-14 shrink-0 text-xs text-neutral-700">Day {day}</span>
                          <Input
                            aria-label={`${meta.name} day ${day} liability`}
                            inputMode="decimal"
                            value={amount}
                            onChange={event => setDayLiability(meta.key, day, event.target.value)}
                          />
                          <Button
                            type="button"
                            variant="ghost"
                            size="sm"
                            aria-label={`Remove ${meta.name} day ${day}`}
                            onClick={() => removeDayLiability(meta.key, day)}
                          >
                            <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                          </Button>
                        </li>
                      ))}
                    </ul>
                  ) : (
                    <p className="text-xs text-neutral-500">No daily liabilities entered yet.</p>
                  )}

                  <div className="flex items-end gap-1.5 border-t border-neutral-100 pt-2">
                    <div className="w-20 shrink-0">
                      <Select
                        label="Day"
                        aria-label={`${meta.name} day`}
                        value={draftDay[meta.key] ?? '1'}
                        onChange={event => setDraftDay(current => ({ ...current, [meta.key]: event.target.value }))}
                        options={Array.from({ length: meta.days_in_month }, (_, i) => ({
                          value: String(i + 1),
                          label: String(i + 1),
                        }))}
                      />
                    </div>
                    <div className="min-w-0 flex-1">
                      <Input
                        label="Liability"
                        aria-label={`${meta.name} amount`}
                        inputMode="decimal"
                        placeholder="0.00"
                        value={draftAmount[meta.key] ?? ''}
                        onChange={event => setDraftAmount(current => ({ ...current, [meta.key]: event.target.value }))}
                      />
                    </div>
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      aria-label={`Add ${meta.name} liability`}
                      onClick={() => addDayLiability(meta.key)}
                    >
                      <Plus className="h-3.5 w-3.5" aria-hidden="true" />
                    </Button>
                  </div>
                </div>
              );
            })}
          </div>
        </div>
      )}
    </fieldset>
  );
}

export function ScheduleBSummaryPanel({ evaluation }: { evaluation: Form941xScheduleBEvaluation }) {
  const mode = evaluation.mode;
  const activeMonths = evaluation.month_metadata ?? [];
  return (
    <section
      aria-label="Schedule B summary"
      data-testid="detail-schedule-b-panel"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3 text-sm"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-sm font-semibold text-neutral-950">Schedule B (Form 941)</h3>
        <Badge variant={modeBadgeVariant(mode)} data-testid="detail-schedule-b-mode">
          {mode ? SCHEDULE_B_MODE_LABELS[mode] : 'Not determined'}
        </Badge>
      </div>
      <p className="text-xs text-neutral-700">{evaluation.disposition_explanation}</p>
      <div className="grid gap-1 text-xs text-neutral-600 sm:grid-cols-2">
        <p>Depositor schedule: <span className="font-medium text-neutral-900">{evaluation.depositor_schedule ?? 'Not selected'}</span></p>
        <p>Assessed FTD penalty: <span className="font-medium text-neutral-900">{evaluation.has_assessed_ftd_penalty ? 'Yes' : 'No'}</span></p>
        <p>FTD penalty caused by Schedule B error: <span className="font-medium text-neutral-900">{evaluation.ftd_penalty_caused_by_schedule_b_error ? 'Yes' : 'No'}</span></p>
        <p>Prior FTD abatement / interest-free: <span className="font-medium text-neutral-900">{evaluation.prior_ftd_abatement_or_interest_free ? 'Yes' : 'No'}</span></p>
      </div>

      {mode === 'reconciled_amended_schedule_b' && (
        <div className="space-y-2 rounded-md border border-neutral-200 bg-white p-3">
          <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
            <span>
              Quarter total: <strong className="tabular-nums">{formatForm941xMoney(evaluation.quarter_total)}</strong>
              {' · '}Target Line 12: <strong className="tabular-nums">{evaluation.resolved_target_total_liability ? formatForm941xMoney(evaluation.resolved_target_total_liability) : 'Not set'}</strong>
              {evaluation.reconciliation_difference !== null && (
                <> · Variance: <strong className="tabular-nums">{formatForm941xMoney(evaluation.reconciliation_difference)}</strong></>
              )}
            </span>
            <Badge variant={evaluation.reconciled ? 'success' : 'danger'}>
              {evaluation.reconciled ? 'Reconciled ($0.00)' : 'Out of balance'}
            </Badge>
          </div>
          {!evaluation.reconciled && (
            <Alert tone="warning" className="text-xs">
              Amended Schedule B must reconcile penny-for-penny to the corrected Form 941 Line 12 target before review.
            </Alert>
          )}
          <div className="grid gap-2 sm:grid-cols-3">
            {activeMonths.map(meta => {
              const entries = Object.entries(evaluation.daily_liabilities?.[meta.key] ?? {}).sort((a, b) => Number(a[0]) - Number(b[0]));
              return (
                <div key={meta.key} className="rounded border border-neutral-100 bg-neutral-50/50 p-2 text-xs">
                  <div className="flex justify-between font-medium text-neutral-900">
                    <span>Month {meta.slot} ({meta.name})</span>
                    <span className="tabular-nums">{formatForm941xMoney(evaluation.month_totals?.[meta.key] ?? '0.00')}</span>
                  </div>
                  {entries.length > 0 ? (
                    <ul className="mt-1 space-y-0.5 text-neutral-700">
                      {entries.map(([day, amt]) => (
                        <li key={day} className="flex justify-between tabular-nums">
                          <span>Day {day}</span>
                          <span>{formatForm941xMoney(amt)}</span>
                        </li>
                      ))}
                    </ul>
                  ) : (
                    <p className="mt-1 text-neutral-500">No entries</p>
                  )}
                </div>
              );
            })}
          </div>
        </div>
      )}
    </section>
  );
}
