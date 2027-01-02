import { expect, it } from 'vitest';
import type { EmployeeRetirementElection } from '@/types';
import { retirementAnswer } from './retirement-answer';

const none = { current_retirement_election: null, upcoming_retirement_election: null, retirement_rate: 0, roth_retirement_rate: 0, employer_retirement_match_rate: 0, employer_roth_match_rate: 0 };
const election = (over: Partial<EmployeeRetirementElection>) => ({ eligible: true, participating: true, effective_on: '2026-02-06',
  traditional_contribution_type: 'percentage', traditional_rate: 0, traditional_amount: 0, roth_contribution_type: 'percentage', roth_rate: 0, roth_amount: 0, ...over }) as EmployeeRetirementElection;

it.each([
  ['nothing set up', none, false, 'Not in a retirement plan'],
  ['a percentage from the edit page', { ...none, retirement_rate: 0.035 }, true, '3.5% of pay before tax each payroll'],
  ['only an employer match', { ...none, employer_roth_match_rate: 0.02 }, true, 'Employer match only'],
  ['stopped taking part', { ...none, current_retirement_election: election({ participating: false, traditional_rate: 0.05 }) }, false, 'Not in a retirement plan'],
  ['a fixed amount and a Roth percentage', { ...none, current_retirement_election: election({ traditional_contribution_type: 'fixed', traditional_amount: 50, roth_rate: 0.02 }) }, true, '$50.00 before tax and 2% of pay Roth each payroll'],
  ['a plan that starts later', { ...none, upcoming_retirement_election: election({ effective_on: '2026-03-06', traditional_rate: 0.05 }) }, true, 'A change starts with the Mar 6, 2026 payday'],
] as const)('says %s in one line', (_case, employee, inPlan, text) => {
  expect(retirementAnswer(employee)).toEqual({ inPlan, text });
});
