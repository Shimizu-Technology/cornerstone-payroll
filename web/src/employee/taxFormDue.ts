// The due-date sentence for the W-2GU and 1099-NEC, from the server's date
// (EmployeeProfiles::TaxFormsDue). Shared by Tax forms and Help.
import { formatDate } from '@/lib/display-date';
import type { EmployeeContextInfo } from './contracts';

export type TaxFormKind = 'w2gu' | 'form_1099_nec';

const FORM_NAME: Record<TaxFormKind, string> = { w2gu: 'W-2GU', form_1099_nec: '1099-NEC' };

/** "Your 2026 W-2GU is due to you by Mon, Feb 1, 2027. Jan 31 is a Sunday this time, so it moves to Monday." */
export function taxFormDueText(kind: TaxFormKind, due: NonNullable<EmployeeContextInfo['taxFormsDue']>): string {
  const text = `Your ${due.taxYear} ${FORM_NAME[kind]} is due to you by ${formatDate(due.dueOn, { includeWeekday: true })}.`;
  if (due.dueOn.endsWith('-01-31')) return text;
  const jan31 = new Date(`${due.dueOn.slice(0, 4)}-01-31T00:00:00Z`).getUTCDay();
  const weekend = jan31 === 0 ? 'Sunday' : jan31 === 6 ? 'Saturday' : null;
  return weekend ? `${text} Jan 31 is a ${weekend} this time, so it moves to the next weekday.` : text;
}

