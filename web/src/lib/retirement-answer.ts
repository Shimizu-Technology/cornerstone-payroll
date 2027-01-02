import { formatCurrency, formatDate } from '@/lib/utils';
import type { Employee } from '@/types';

type Row = Pick<Employee, 'current_retirement_election' | 'upcoming_retirement_election' | 'retirement_rate' | 'roth_retirement_rate' | 'employer_retirement_match_rate' | 'employer_roth_match_rate'>;

const percent = (rate: number | string | null | undefined): string => `${Number((Number(rate || 0) * 100).toFixed(2))}%`;

/** One line for what retirement does to this person's paychecks, and whether they are in a plan at all. */
export function retirementAnswer(employee: Row): { inPlan: boolean; text: string } {
  const { current_retirement_election: current, upcoming_retirement_election: upcoming } = employee;
  if (upcoming?.eligible && upcoming.participating) {
    return { inPlan: true, text: `A change starts with the ${formatDate(upcoming.effective_on)} payday` };
  }
  if (current) {
    if (!current.eligible || !current.participating) return { inPlan: false, text: 'Not in a retirement plan' };
    const part = (type: string | undefined, amount: unknown, rate: number | string | null | undefined) => type === 'fixed'
      ? Number(amount) > 0 ? formatCurrency(Number(amount)) : null
      : Number(rate) > 0 ? `${percent(rate)} of pay` : null;
    const parts = [
      [part(current.traditional_contribution_type, current.traditional_amount, current.traditional_rate), 'before tax'],
      [part(current.roth_contribution_type, current.roth_amount, current.roth_rate), 'Roth'],
    ].flatMap(([value, label]) => value ? [`${value} ${label}`] : []);
    return { inPlan: true, text: parts.length ? `${parts.join(' and ')} each payroll` : 'In a plan, with nothing taken from their pay' };
  }
  const taken = [
    Number(employee.retirement_rate) > 0 && `${percent(employee.retirement_rate)} of pay before tax`,
    Number(employee.roth_retirement_rate) > 0 && `${percent(employee.roth_retirement_rate)} of pay Roth`,
  ].filter(Boolean);
  if (taken.length) return { inPlan: true, text: `${taken.join(' and ')} each payroll` };
  const matched = Number(employee.employer_retirement_match_rate) > 0 || Number(employee.employer_roth_match_rate) > 0;
  return matched ? { inPlan: true, text: 'Employer match only' } : { inPlan: false, text: 'Not in a retirement plan' };
}
