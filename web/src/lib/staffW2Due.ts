// When a client's staff W-2GUs are due, by the rule the year-end checklist and
// the employee app use (api: YearEnd::FilingProgress.due_date and
// EmployeeProfiles::TaxFormsDue): January 31 after the tax year, moved to the
// next weekday when it falls on a weekend.

/** Search's "Where are my staff's W-2s?" opens Reports at this card. */
export const STAFF_W2_ANCHOR = 'staff-w2s';

/** The due date for one tax year's W-2GUs, as YYYY-MM-DD. */
export function w2DueOn(taxYear: number): string {
  const due = new Date(Date.UTC(taxYear + 1, 0, 31));
  while (due.getUTCDay() === 0 || due.getUTCDay() === 6) due.setUTCDate(due.getUTCDate() + 1);
  return due.toISOString().slice(0, 10);
}

/**
 * The tax year a client asks about, from today's Guam date (YYYY-MM-DD), and
 * whether its date has passed. Until a year's date passes, that year's forms
 * are the ones coming. From then through June, people still ask about the year
 * just ended, so the card keeps talking about it ("were due"); from July, the
 * current year's forms are the coming ones. (The employee app has its own rule.)
 */
export function staffW2Year(today: string): { year: number; past: boolean } {
  const year = Number(today.slice(0, 4)) - 1;
  if (today <= w2DueOn(year)) return { year, past: false };
  return Number(today.slice(5, 7)) <= 6 ? { year, past: true } : { year: year + 1, past: false };
}
