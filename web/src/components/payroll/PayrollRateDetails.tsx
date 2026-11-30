import { nextPayrollRateText, shortPayDate } from '@/lib/pay-change';
import { formatCurrency } from '@/lib/utils';
import type { PayrollRateExplanation } from '@/types';

export function PayrollRateDetails({ rate }: { rate?: PayrollRateExplanation | null }) {
  if (!rate) return null;

  const formatRate = (value: string | number) => [formatCurrency(Number(value)), rate.rate_unit].filter(Boolean).join(' ');
  const amount = formatRate(rate.applied_rate);
  const updated = rate.updated_rate != null && Number(rate.updated_rate) !== Number(rate.applied_rate)
    ? ` to apply ${formatRate(rate.updated_rate)}` : '';
  return <div className="mt-1 space-y-1 text-xs leading-5 text-neutral-700">
    {rate.basis === 'period_end' && <p>Rate in effect on {shortPayDate(rate.period_end)} (period end): {amount}</p>}
    {rate.basis === 'saved' && <p>Saved payroll rate: {amount}</p>}
    {rate.basis === 'multiple' && <p>Multiple job rates applied.</p>}
    {rate.next_change && <p className="text-warning-800">{nextPayrollRateText(rate.next_change, rate.rate_unit)} (after this payroll).</p>}
    {rate.recalculation_required && <p className="font-semibold text-danger-700">Pay changed. Recalculate this payroll{updated}.</p>}
  </div>;
}
