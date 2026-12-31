import { formatCurrency } from '@/lib/utils';
import { parseDecimalHundredths } from '@/lib/extraHoursPreview';
import type { ChangeRow, PickerEmployee, RaisePer } from '@/services/payrollSubmissions';

const PER_WORDS: Record<RaisePer, string> = { hour: ' an hour', year: ' a year', payday: ' each payday', flat_fee: ' flat fee' };
const NEW_PAY_LABELS: Record<RaisePer, string> = { hour: 'New hourly pay ($)', year: 'New yearly pay ($)', payday: 'New pay each payday ($)', flat_fee: 'New flat fee ($)' };

/** "$16.50 an hour", as the server words it (PayrollSubmissions::RaisePay). */
export const raisePayText = (amount: string | number, per?: RaisePer | null): string => `${formatCurrency(Number(amount))}${per ? PER_WORDS[per] : ''}`;
export const raiseNewPayLabel = (per?: RaisePer | null): string => per ? NEW_PAY_LABELS[per] : 'New pay ($)';

/** What was typed, as a plain number: "$1,250.00" is 1250.00. */
export const cleanPay = (text?: string): string => (text || '').replace(/[$,\s]/g, '');

/** Nothing chosen or typed: an empty line that can be left out of what is sent. */
export const blankRaise = (row: ChangeRow): boolean => row.kind === 'wage_change' && !row.employee_id && !cleanPay(row.new_wage) && !row.note;

/**
 * Why a raise can't be sent as it stands, said beside that person, or null.
 * The server checks the same things (ChangeRows#check_raises!). A raise sent
 * before (carried) isn't compared with today's pay: it may be on payroll by now.
 */
export function raiseProblem(row: ChangeRow, earlier: ChangeRow[], employees: PickerEmployee[], carried: boolean): string | null {
  const person = employees.find(employee => employee.id === row.employee_id);
  const name = person?.name || row.employee_name || 'This person';
  if (!row.employee_id) return 'Choose who gets this raise, or remove this line.';
  if (earlier.some(other => other.employee_id === row.employee_id)) return `${name} is already on the raises list. Keep one line for each person.`;
  const cents = parseDecimalHundredths(cleanPay(row.new_wage));
  if (cents === null || cents <= 0) return `Enter ${name}’s new pay as a number, like 16.50.`;
  if (!carried && !row.effective_date) return `Choose when ${name}’s raise starts.`;
  if (!carried && person?.pay_now && cents === parseDecimalHundredths(person.pay_now.amount)) return `That’s what ${name} is paid now. Enter the new pay, or remove this line.`;
  return null;
}
