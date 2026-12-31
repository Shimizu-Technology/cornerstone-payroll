import { formatCurrency } from '@/lib/utils';
import { parseDecimalHundredths } from '@/lib/extraHoursPreview';
import type { ChangeRow, PickerEmployee, RaisePer } from '@/services/payrollSubmissions';

const PER_WORDS: Record<RaisePer, string> = { hour: ' an hour', year: ' a year', payday: ' each payday', flat_fee: ' flat fee' };
const NEW_PAY_LABELS: Record<RaisePer, string> = { hour: 'New hourly pay ($)', year: 'New yearly pay ($)', payday: 'New pay each payday ($)', flat_fee: 'New flat fee ($)' };

/** "$16.50 an hour", as the server words it (PayrollSubmissions::RaisePay). */
export const raisePayText = (amount: string | number, per?: RaisePer | null): string => `${formatCurrency(Number(amount))}${per ? PER_WORDS[per] : ''}`;
/** "New hourly pay for Avery Sample ($)", read out for a box whose column says only "New pay". */
export const raiseNewPayLabel = (per: RaisePer | null | undefined, name: string): string => (per ? NEW_PAY_LABELS[per] : 'New pay ($)').replace(' ($)', ` for ${name} ($)`);

const SENT_AS: Record<RaisePer, string> = { hour: 'an hourly amount', year: 'a yearly amount', payday: 'an amount each payday', flat_fee: 'a flat fee' };
const PAID_WORDS: Record<RaisePer, string> = { hour: 'by the hour', year: 'a yearly salary', payday: 'a set amount each payday', flat_fee: 'a flat fee' };

/** Whether this line's amount is for something else than how they're paid now, like a year instead of a payday. */
export const raiseBasisChanged = (row: ChangeRow, person?: PickerEmployee): boolean => {
  const now = person?.pay_now;
  return Boolean(row.employee_id && now && ((row.wage_unit && row.wage_unit !== now.unit) || (row.wage_per && row.wage_per !== now.per)));
};

/** Said on that line: an amount never changes what it's for, so the new pay is a new raise. */
export const raiseBasisText = (row: ChangeRow, person: PickerEmployee): string => {
  const sentAs = row.wage_per ? SENT_AS[row.wage_per] : row.wage_unit === 'hourly' ? SENT_AS.hour : 'an amount that isn’t hourly';
  return `This raise is ${sentAs}, and ${person.name} is now paid ${PAID_WORDS[person.pay_now!.per]}. To change it, remove this raise, then type the new pay.`;
};

/** What was typed, as a plain number: "$1,250.00" is 1250.00. */
export const cleanPay = (text?: string): string => (text || '').replace(/[$,\s]/g, '');

/** A typed pay that no raise can be: letters, a "$" alone, or nothing above zero. */
export const badPay = (text?: string): boolean => Boolean(text?.trim()) && !((parseDecimalHundredths(cleanPay(text)) ?? 0) > 0);

/**
 * How well a name answers what was typed in the search, best first: their whole
 * first name ("Mary" is Mary Santos before Mary Jane Castro), a first name
 * starting with it, a last name, then anywhere else.
 */
export function nameRank(name: string, typed: string, firstName = name.split(' ')[0]): number {
  const [full, text] = [name.toLowerCase(), typed.trim().toLowerCase().replace(/\s+/g, ' ')];
  if (full === text || firstName.trim().toLowerCase() === text) return 0;
  if (full.startsWith(text)) return 1;
  return full.includes(` ${text}`) ? 2 : 3;
}

/** The name in pieces, the ones the search found marked. A word's start is preferred to its middle. */
export function nameParts(name: string, words: string[]): { text: string; found: boolean }[] {
  const lower = name.toLowerCase();
  const marked = name.split('').map(() => false);
  words.forEach(word => {
    const at = lower.startsWith(word) ? 0 : lower.includes(` ${word}`) ? lower.indexOf(` ${word}`) + 1 : lower.indexOf(word);
    if (at >= 0) marked.fill(true, at, at + word.length);
  });
  const parts: { text: string; found: boolean }[] = [];
  name.split('').forEach((letter, index) => {
    const last = parts.at(-1);
    if (last && last.found === marked[index]) last.text += letter;
    else parts.push({ text: letter, found: marked[index] });
  });
  return parts;
}

/** An empty pay box: no raise for that person, so nothing is sent for them. */
export const blankRaise = (row: ChangeRow): boolean => row.kind === 'wage_change' && !row.new_wage?.trim();

/**
 * Why a raise can't be sent as it stands, said beside that person, or null.
 * The server checks the same things (ChangeRows#check_raises!). A raise sent
 * before (carried) isn't compared with today's pay: it may be on payroll by now.
 */
export function raiseProblem(row: ChangeRow, earlier: ChangeRow[], employees: PickerEmployee[], carried: boolean): string | null {
  const person = employees.find(employee => employee.id === row.employee_id);
  const name = person?.name || row.employee_name || 'This person';
  if (!row.employee_id) return 'This raise has no one on it. Remove it, then type the new pay beside the person.';
  if (earlier.some(other => other.employee_id === row.employee_id)) return `${name} is on the raises list twice. Remove one of them.`;
  if (!carried && person && raiseBasisChanged(row, person)) return raiseBasisText(row, person);
  const cents = parseDecimalHundredths(cleanPay(row.new_wage));
  if (cents === null || cents <= 0) return `Type ${name}’s new pay as a number, like 16.50.`;
  if (!carried && !row.effective_date) return `Choose when ${name}’s raise starts.`;
  if (!carried && person?.pay_now && cents === parseDecimalHundredths(person.pay_now.amount)) return `That’s what ${name} is paid now. Type the new pay, or leave the box empty for no raise.`;
  return null;
}
