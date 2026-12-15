import { NumericInput } from '@/components/ui/numeric-input';
import { formatCurrency } from '@/lib/utils';
import {
  formatCarriedOriginShortList,
  formatLoanFullDate,
  formatLoanMonthDay,
  formatLoanMonthName,
} from '@/lib/loan-schedules';
import type { NamedLoanOption } from '@/types';
import type { NamedLoanDraft } from '@/lib/loan-schedules';

export type { NamedLoanDraft } from '@/lib/loan-schedules';

function scheduledBreakdownText(option: NamedLoanOption): string {
  const target = Number(option.target ?? 0);
  const scheduled = Number(option.line_scheduled_amount ?? 0);
  const carried = Number(option.carried_amount ?? 0);
  const originDates = formatCarriedOriginShortList(option.carried_from);
  const coveredMissed = (option.missed ?? []).filter((entry) => entry.covered && Number(entry.amount) > 0);

  if (option.slot_status === 'collect_only') {
    const carriedPart = `Carried ${formatCurrency(carried)}${originDates ? ` (${originDates})` : ''}`;
    return `${carriedPart} = up to ${formatCurrency(target)}`;
  }

  const parts: string[] = [];
  if (scheduled > 0) parts.push(formatCurrency(scheduled));
  coveredMissed.forEach((entry) => {
    const monthName = formatLoanMonthName(entry.month);
    const slotDay = formatLoanMonthDay(entry.slot_pay_date);
    parts.push(`${monthName} ${formatCurrency(Number(entry.amount))} (not taken ${slotDay})`);
  });
  if (carried > 0) {
    parts.push(`carried ${formatCurrency(carried)}${originDates ? ` (${originDates})` : ''}`);
  }

  if (parts.length === 1 && scheduled > 0 && carried === 0 && coveredMissed.length === 0) {
    return formatCurrency(scheduled);
  }
  if (parts.length === 0) return formatCurrency(target);
  return `${parts.join(' + ')} = up to ${formatCurrency(target)}`;
}

export function NamedLoanInputs({ options, drafts, includesRecurring, onChange }: {
  options: NamedLoanOption[];
  drafts: Record<string, NamedLoanDraft>;
  includesRecurring: boolean;
  onChange: (loanId: number, draft: NamedLoanDraft) => void;
}) {
  if (!options.length) return null;
  return <fieldset className="min-w-[210px] space-y-3 rounded-xl border border-slate-200 bg-slate-50 p-3">
    <legend className="px-1 text-xs font-semibold text-slate-700">Linked loan repayments</legend>
    <p className="text-xs text-slate-600">These payments credit the saved loan balance after payroll is finalized.</p>
    {options.map(option => {
      const isScheduled = option.deduction_schedule === 'second_payday_of_month';
      const target = isScheduled ? Number(option.target ?? 0) : Number(option.scheduled_amount ?? 0);
      const defaultAmount = isScheduled ? target : option.scheduled_amount;
      const draft = drafts[String(option.loan_id)] || { mode: option.mode, amount: option.requested_amount ?? defaultAmount };

      if (isScheduled) {
        const hasTarget = target > 0;
        const canOverridePositive = option.eligible && hasTarget;
        const isCollectOnly = option.slot_status === 'collect_only';
        const awaitingDecision = option.slot_status === 'needs_review' || option.slot_status === 'blocked';
        const shortAmount = Number(option.short ?? 0);
        const takenAmount = option.taken;
        const balanceLabel = option.current_balance == null ? 'Balance not tracked' : `Balance ${formatCurrency(option.current_balance)}`;

        return <div key={option.loan_id} className="space-y-1">
          <p className="text-sm font-medium text-slate-900">{option.name} · second payday</p>
          {!option.eligible ? (
            <p role="status" className="text-xs text-amber-800">{option.unavailable_reason || 'This loan is unavailable for this payday.'}</p>
          ) : !hasTarget && awaitingDecision ? (
            <p role="status" className="text-xs text-amber-800">
              Waiting for a decision on this payroll. See the scheduled loan card above.
            </p>
          ) : !hasTarget ? (
            <p role="status" className="text-xs text-slate-600">
              Not deducted this payday
              {option.next_scheduled_payday ? ` · Next: ${formatLoanFullDate(option.next_scheduled_payday)}` : ''}
            </p>
          ) : (
            <p className="text-xs text-slate-700">
              {balanceLabel} · {scheduledBreakdownText(option)}
            </p>
          )}
          {takenAmount != null && shortAmount > 0 && (
            <p role="status" className="text-xs font-medium text-amber-900">
              Taken {formatCurrency(takenAmount)} · Short {formatCurrency(shortAmount)} → carries to{' '}
              {option.next_scheduled_payday ? formatLoanFullDate(option.next_scheduled_payday) : 'next scheduled payday'}
            </p>
          )}
          {(canOverridePositive || (draft.mode === 'override' && Number(draft.amount) > 0)) && (
            <>
              <label className="block text-xs font-medium text-slate-700">{option.name} repayment choice
                <select
                  className="mt-1 min-h-11 w-full rounded-lg border border-slate-300 bg-white px-2"
                  value={draft.mode}
                  onChange={event => onChange(option.loan_id, {
                    mode: event.target.value as NamedLoanDraft['mode'],
                    // Starting an override begins at this payday's target, not a stale amount.
                    amount: canOverridePositive ? (draft.mode === 'override' ? (draft.amount ?? target) : target) : 0,
                  })}
                >
                  <option value="default">
                    {!option.eligible
                      ? 'No repayment — loan unavailable'
                      : !hasTarget
                        ? (awaitingDecision ? 'Waiting for a decision' : 'Not deducted this payday')
                        : isCollectOnly
                          ? `Collect carried amount (${formatCurrency(target)})`
                          : includesRecurring || Number(option.missed_amount ?? 0) > 0
                            ? `Scheduled repayment (${formatCurrency(target)})`
                            : 'No repayment — recurring setup excluded'}
                  </option>
                  <option value="override">
                    {canOverridePositive ? 'Set repayment for this payroll' : 'Skip repayment for this payroll ($0)'}
                  </option>
                </select>
              </label>
              {draft.mode === 'override' && (
                <label className="block text-xs font-medium text-slate-700">{option.name} repayment amount
                  <NumericInput
                    className="mt-1 min-h-11 w-full"
                    value={draft.amount}
                    onValueChange={amount => onChange(option.loan_id, { mode: 'override', amount })}
                    min={0}
                    max={canOverridePositive ? target : 0}
                    emptyValue={null}
                    notifyEmptyOnChange
                    fixedDecimalsOnBlur={2}
                  />
                </label>
              )}
              {!canOverridePositive && draft.mode === 'override' && Number(draft.amount) > 0 && (
                <p role="alert" className="text-xs text-red-800">
                  {!option.eligible
                    ? 'This saved repayment is no longer available. Choose no repayment or enter zero, then recalculate.'
                    : awaitingDecision
                      ? `${option.name} is waiting for a decision on this payroll, so this saved repayment can't be taken yet. Decide on the scheduled loan card above, or choose no repayment or enter zero, then recalculate.`
                      : `${option.name} deducts on the second payday of each month; this payroll isn't one. Choose no repayment or enter zero, then recalculate.`}
                </p>
              )}
              {draft.mode === 'override' && draft.amount === 0 && (
                <p className="text-xs text-slate-600">
                  No repayment from this paycheck. Saved loan setup is unchanged.
                </p>
              )}
            </>
          )}
        </div>;
      }

      return <div key={option.loan_id} className="space-y-1">
        <p className="text-sm font-medium text-slate-900">{option.name}</p>
        <p className="text-xs text-slate-600">{option.current_balance == null ? 'Balance not tracked' : `Balance ${formatCurrency(option.current_balance)}`} · Scheduled {formatCurrency(option.scheduled_amount)}</p>
        {!option.eligible && <p role="status" className="text-xs text-amber-800">{option.unavailable_reason || 'This loan is unavailable for this payday.'}</p>}
        <label className="block text-xs font-medium text-slate-700">{option.name} repayment choice
          <select className="mt-1 min-h-11 w-full rounded-lg border border-slate-300 bg-white px-2" value={draft.mode}
            onChange={event => onChange(option.loan_id, { mode: event.target.value as NamedLoanDraft['mode'], amount: option.eligible ? (draft.amount ?? option.scheduled_amount) : 0 })}>
            <option value="default">{!option.eligible ? 'No repayment — loan unavailable' : includesRecurring ? `Scheduled repayment (${formatCurrency(option.scheduled_amount)})` : 'No repayment — recurring setup excluded'}</option>
            <option value="override">{option.eligible ? 'Set repayment for this payroll' : 'Skip repayment for this payroll ($0)'}</option>
          </select>
        </label>
        {draft.mode === 'override' && <label className="block text-xs font-medium text-slate-700">{option.name} repayment amount
          <NumericInput className="mt-1 min-h-11 w-full" value={draft.amount} onValueChange={amount => onChange(option.loan_id, { mode: 'override', amount })} min={0} emptyValue={null} notifyEmptyOnChange fixedDecimalsOnBlur={2} max={option.eligible ? undefined : 0} />
        </label>}
        {!option.eligible && draft.mode === 'override' && Number(draft.amount) > 0 && <p role="alert" className="text-xs text-red-800">This saved repayment is no longer available. Choose no repayment or enter zero, then recalculate.</p>}
        {draft.mode === 'override' && draft.amount === 0 && <p className="text-xs text-slate-600">No repayment from this paycheck. Saved loan setup is unchanged.</p>}
      </div>;
    })}
  </fieldset>;
}
