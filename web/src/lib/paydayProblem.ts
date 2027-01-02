import { formatDate, formatDateRange } from './display-date';

export interface ProblemPayday {
  pay_date: string;
  start_date: string;
  end_date: string;
}

/** Which payday it is, and who when it was asked from a person's row. What's wrong is left for them to say. */
export function paydayProblemMessage(payday: ProblemPayday, person?: string | null): { subject: string; body: string } {
  const date = formatDate(payday.pay_date);
  const period = `pay period ${formatDateRange(payday.start_date, payday.end_date)}`;
  return person
    ? { subject: `Something looks wrong: ${person}, ${date} payday`, body: `Something looks wrong with ${person}'s pay on the ${date} payday (${period}). What looks wrong: ` }
    : { subject: `Something looks wrong: ${date} payday`, body: `Something looks wrong with the ${date} payday (${period}). What looks wrong: ` };
}
