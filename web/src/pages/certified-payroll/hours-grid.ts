import type { CertifiedTimeEntry, CertifiedTimeEntryInput } from '@/services/certified-payroll';

/**
 * One editable line in the weekly grid. project_id '' is private or shop work. sequence is the saved
 * sequence_in_day (null for a new line), kept on save while the day's order is unchanged.
 */
export interface GridLine {
  key: string;
  sequence: number | null;
  work_date: string;
  project_id: string;
  classification_id: string;
  /** '' is the employee's single active rate or hourly rate. */
  wage_rate_id: string;
  hours: string;
  start_time: string;
}

let nextKey = 0;
export function newLineKey(): string {
  nextKey += 1;
  return `line-${nextKey}`;
}

/** A year of days: far longer than any pay period, and a stop for a malformed range. */
export const MAX_PERIOD_DAYS = 366;

/** Every date of the pay period, first to last, as YYYY-MM-DD. */
export function periodDates(start: string, end: string): string[] {
  const dates: string[] = [];
  const cursor = new Date(`${start}T00:00:00Z`);
  const last = new Date(`${end}T00:00:00Z`);
  while (cursor <= last && dates.length < MAX_PERIOD_DAYS) {
    dates.push(cursor.toISOString().slice(0, 10));
    cursor.setUTCDate(cursor.getUTCDate() + 1);
  }
  return dates;
}

/** "Wed Jun 10" for a YYYY-MM-DD date, read as a calendar date (no timezone shift). */
export function dayLabel(date: string): string {
  return new Date(`${date}T00:00:00Z`).toLocaleDateString('en-US', { timeZone: 'UTC', weekday: 'short', month: 'short', day: 'numeric' });
}

/** An employee's saved entries as grid lines, keeping the server's day order. */
export function linesFromEntries(entries: CertifiedTimeEntry[], employeeId: number): GridLine[] {
  return entries.filter((entry) => entry.employee_id === employeeId).map((entry) => ({
    key: newLineKey(),
    sequence: entry.sequence_in_day,
    work_date: entry.work_date,
    project_id: entry.project_id === null ? '' : String(entry.project_id),
    classification_id: entry.classification_id === null ? '' : String(entry.classification_id),
    wage_rate_id: entry.employee_wage_rate_id === null ? '' : String(entry.employee_wage_rate_id),
    hours: entry.hours_worked,
    start_time: entry.start_time ?? '',
  }));
}

/** The lines of one day, in the order they appear in the grid. */
export function linesOn(lines: GridLine[], date: string): GridLine[] {
  return lines.filter((line) => line.work_date === date);
}

/**
 * A day's sequence numbers in grid order. Saved numbers stay as they are while they still rise in grid order
 * (a CSV may number a day 10, 20), so an unchanged save writes the same rows; otherwise the day is numbered 1, 2, ….
 */
function daySequences(day: GridLine[]): number[] {
  const saved = day.map((line) => line.sequence);
  const keep = saved.every((value, index) => value !== null && (index === 0 || value > (saved[index - 1] as number)));
  return keep ? (saved as number[]) : day.map((_line, index) => index + 1);
}

/**
 * What the grid sends: day by day in date order, each day's lines in grid order with their sequence (see daySequences).
 * keys[i] is the grid line behind payload line i + 1, so the server's line errors map back to it.
 */
export function gridPayload(lines: GridLine[], dates: string[]): { entries: CertifiedTimeEntryInput[]; keys: string[] } {
  const entries: CertifiedTimeEntryInput[] = [];
  const keys: string[] = [];
  for (const date of dates) {
    const day = linesOn(lines, date);
    const sequences = daySequences(day);
    day.forEach((line, index) => {
      entries.push({
        work_date: date,
        sequence_in_day: sequences[index],
        start_time: line.start_time.trim() === '' ? null : line.start_time.trim(),
        project_id: line.project_id === '' ? null : Number(line.project_id),
        classification_id: line.classification_id === '' ? null : Number(line.classification_id),
        employee_wage_rate_id: line.wage_rate_id === '' ? null : Number(line.wage_rate_id),
        hours_worked: line.hours.trim(),
      });
      keys.push(line.key);
    });
  }
  return { entries, keys };
}

/** Moves a line one place earlier or later among the lines of its own day. */
export function moveWithinDay(lines: GridLine[], key: string, direction: -1 | 1): GridLine[] {
  const line = lines.find((candidate) => candidate.key === key);
  if (!line) return lines;
  const day = linesOn(lines, line.work_date);
  const target = day[day.indexOf(line) + direction];
  if (!target) return lines;
  const from = lines.indexOf(line);
  const to = lines.indexOf(target);
  const next = [...lines];
  next[from] = target;
  next[to] = line;
  return next;
}

/** Hours as a number for totals; blank or unreadable counts as 0. */
export function hoursValue(text: string): number {
  const value = Number(text);
  return Number.isFinite(value) ? value : 0;
}

/** A total without float noise: "46", "7.5". */
export function formatHours(value: number): string {
  return String(Math.round(value * 10000) / 10000);
}
