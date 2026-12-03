import { formatPayRate, nextPayrollRateText, shortPayDate } from '@/lib/pay-change';
import type { PayrollRateExplanation } from '@/types';

export function PayrollRateDetails({ rate }: { rate?: PayrollRateExplanation | null }) {
  if (!rate) return null;

  const amount = formatPayRate(rate.applied_rate, rate.rate_unit);
  const updatedUnit = rate.updated_rate_unit ?? rate.rate_unit;
  const updated = rate.updated_rate != null &&
    (Number(rate.updated_rate) !== Number(rate.applied_rate) || updatedUnit !== rate.rate_unit)
    ? ` to apply ${formatPayRate(rate.updated_rate, updatedUnit)}` : '';
  const recalculation = rate.updated_variable_salary
    ? "Pay changed to a variable salary. Enter this period's salary, then recalculate."
    : `Pay changed. Recalculate this payroll${updated}.`;
  return <div className="mt-1 space-y-1 text-xs leading-5 text-neutral-700">
    {rate.basis === 'period_end' && <p>Rate in effect on {shortPayDate(rate.period_end)} (period end): {amount}</p>}
    {rate.basis === 'saved' && <p>Saved payroll rate: {amount}</p>}
    {rate.basis === 'multiple' && <p>Multiple job rates applied.</p>}
    {rate.next_change && <p className="text-warning-800">{nextPayrollRateText(rate.next_change)} (after this payroll).</p>}
    {rate.recalculation_required && <p className="font-semibold text-danger-700">{recalculation}</p>}
  </div>;
}
