import { formatDate, parseDay, shortDate } from '@/lib/display-date';

export const SCHEDULE_WEEKDAYS = [
  'Sunday',
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
] as const;

export const FIRST_PAYDAY_CHOICES = [
  { value: 1, label: '1st' },
  { value: 2, label: '2nd' },
] as const;

const ALL_SECOND_PAYDAY_CHOICES = [
  { value: 3, label: '3rd' },
  { value: 4, label: '4th' },
  { value: -1, label: 'Last' },
] as const;

const PLACE_LABELS: Record<number, string> = {
  1: '1st',
  2: '2nd',
  3: '3rd',
  4: '4th',
  [-1]: 'last',
};

const PERIOD_LENGTH_DESCRIPTIONS: Record<string, string> = {
  '1,3': '14 or 21 days',
  '2,4': '14 or 21 days',
  '2,-1': '14 or 21 days',
  '1,4': '7, 14, or 21 days',
  '1,-1': '7, 21, or 28 days',
};

export interface NthWeekdayConfig {
  weekday: number;
  firstPayday: number;
  secondPayday: number;
  daysAfterPeriodEnd: number;
}

export interface PreviewPaydayPeriod {
  startDate: string;
  endDate: string;
  nominalPayDate: string;
}

/** Allowed second-payday options for the selected first payday of the month. */
export function secondPaydayChoicesFor(firstPayday: number): readonly { value: number; label: string }[] {
  return ALL_SECOND_PAYDAY_CHOICES.filter((choice) => isValidPaydayPair(firstPayday, choice.value));
}

export function isValidPaydayPair(firstPayday: number | null | undefined, secondPayday: number | null | undefined): boolean {
  if (firstPayday !== 1 && firstPayday !== 2) return false;
  if (secondPayday !== 3 && secondPayday !== 4 && secondPayday !== -1) return false;
  return secondPayday === -1 || secondPayday >= firstPayday + 2;
}

export function isValidWeekday(weekday: number | null | undefined): weekday is number {
  return typeof weekday === 'number' && Number.isInteger(weekday) && weekday >= 0 && weekday <= 6;
}

function toIsoUtc(date: Date): string {
  const y = date.getUTCFullYear();
  const m = String(date.getUTCMonth() + 1).padStart(2, '0');
  const d = String(date.getUTCDate()).padStart(2, '0');
  return `${y}-${m}-${d}`;
}

function addDaysUtc(date: Date, days: number): Date {
  return new Date(Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate() + days));
}

function monthShift(year: number, monthIndex: number, deltaMonths: number): { year: number; monthIndex: number } {
  const shifted = new Date(Date.UTC(year, monthIndex + deltaMonths, 1));
  return { year: shifted.getUTCFullYear(), monthIndex: shifted.getUTCMonth() };
}

/** Resolve one weekday occurrence in (year, monthIndex 0..11). */
export function resolveWeekdayOccurrence(year: number, monthIndex: number, weekday: number, place: number): Date {
  if (place === -1) {
    const last = new Date(Date.UTC(year, monthIndex + 1, 0));
    const back = ((last.getUTCDay() - weekday) % 7 + 7) % 7;
    return addDaysUtc(last, -back);
  }
  const first = new Date(Date.UTC(year, monthIndex, 1));
  const forward = ((weekday - first.getUTCDay()) % 7 + 7) % 7;
  return addDaysUtc(first, forward + (place - 1) * 7);
}

function buildPeriodForNominal(
  year: number,
  monthIndex: number,
  which: 'first' | 'second',
  config: NthWeekdayConfig,
): PreviewPaydayPeriod {
  const nominal = resolveWeekdayOccurrence(
    year,
    monthIndex,
    config.weekday,
    which === 'first' ? config.firstPayday : config.secondPayday,
  );
  const prevNominal = which === 'second'
    ? resolveWeekdayOccurrence(year, monthIndex, config.weekday, config.firstPayday)
    : (() => {
        const prev = monthShift(year, monthIndex, -1);
        return resolveWeekdayOccurrence(prev.year, prev.monthIndex, config.weekday, config.secondPayday);
      })();

  const periodEnd = addDaysUtc(nominal, -config.daysAfterPeriodEnd);
  const periodStart = addDaysUtc(prevNominal, -config.daysAfterPeriodEnd + 1);
  return {
    startDate: toIsoUtc(periodStart),
    endDate: toIsoUtc(periodEnd),
    nominalPayDate: toIsoUtc(nominal),
  };
}

/** Find the on-grid period containing `referenceIso` (YYYY-MM-DD), mirroring PaySchedule::NthWeekdayCalendar. */
export function periodContainingDate(config: NthWeekdayConfig, referenceIso: string): PreviewPaydayPeriod | null {
  const ref = parseDay(referenceIso);
  if (!ref || !isValidWeekday(config.weekday) || !isValidPaydayPair(config.firstPayday, config.secondPayday)) {
    return null;
  }
  if (!Number.isInteger(config.daysAfterPeriodEnd) || config.daysAfterPeriodEnd < 0) return null;

  const shifted = addDaysUtc(ref, config.daysAfterPeriodEnd);
  const baseYear = shifted.getUTCFullYear();
  const baseMonth = shifted.getUTCMonth();

  for (let delta = -1; delta <= 2; delta += 1) {
    const { year, monthIndex } = monthShift(baseYear, baseMonth, delta);
    for (const which of ['first', 'second'] as const) {
      const period = buildPeriodForNominal(year, monthIndex, which, config);
      if (period.startDate <= referenceIso && referenceIso <= period.endDate) {
        return period;
      }
    }
  }
  return null;
}

/** Return the current (or next) two scheduled pay periods starting on or after `referenceIso`. */
export function nextTwoPaydayPeriods(config: NthWeekdayConfig, referenceIso: string): PreviewPaydayPeriod[] {
  const ref = parseDay(referenceIso);
  if (!ref || !isValidWeekday(config.weekday) || !isValidPaydayPair(config.firstPayday, config.secondPayday)) {
    return [];
  }
  if (!Number.isInteger(config.daysAfterPeriodEnd) || config.daysAfterPeriodEnd < 0) return [];

  const shifted = addDaysUtc(ref, config.daysAfterPeriodEnd);
  const baseYear = shifted.getUTCFullYear();
  const baseMonth = shifted.getUTCMonth();

  const periods: PreviewPaydayPeriod[] = [];
  for (let delta = -1; delta <= 3; delta += 1) {
    const { year, monthIndex } = monthShift(baseYear, baseMonth, delta);
    periods.push(buildPeriodForNominal(year, monthIndex, 'first', config));
    periods.push(buildPeriodForNominal(year, monthIndex, 'second', config));
  }

  return periods
    .filter((period) => period.endDate >= referenceIso)
    .slice(0, 2);
}

/** e.g. "2nd and 4th Wednesday" */
export function describeNthWeekdayRule(
  firstPayday: number | null | undefined,
  secondPayday: number | null | undefined,
  weekday: number | null | undefined,
): string | null {
  if (!isValidWeekday(weekday) || !isValidPaydayPair(firstPayday, secondPayday)) return null;
  const firstLabel = PLACE_LABELS[firstPayday!];
  const secondLabel = PLACE_LABELS[secondPayday!];
  const dayName = SCHEDULE_WEEKDAYS[weekday];
  return `${firstLabel} and ${secondLabel} ${dayName}`;
}

/** Short label for banners, e.g. "2nd & 4th Wednesday". */
export function describeNthWeekdayShort(
  firstPayday: number | null | undefined,
  secondPayday: number | null | undefined,
  weekday: number | null | undefined,
): string | null {
  if (!isValidWeekday(weekday) || !isValidPaydayPair(firstPayday, secondPayday)) return null;
  const firstLabel = PLACE_LABELS[firstPayday!];
  const secondLabel = PLACE_LABELS[secondPayday!];
  const dayName = SCHEDULE_WEEKDAYS[weekday];
  return `${firstLabel} & ${secondLabel} ${dayName}`;
}

function formatPreviewRange(startIso: string, endIso: string): string {
  const start = parseDay(startIso);
  const end = parseDay(endIso);
  if (!start || !end) return `${startIso} – ${endIso}`;
  if (start.getUTCFullYear() !== end.getUTCFullYear()) {
    return `${formatDate(startIso)} – ${formatDate(endIso)}`;
  }
  return `${shortDate(startIso)} – ${shortDate(endIso)}`;
}

/** Plain-English live preview of a twice-a-month weekday schedule and its next two paydays. */
export function buildNthWeekdayPreviewText(config: NthWeekdayConfig, referenceIso: string): string | null {
  const pairText = describeNthWeekdayRule(config.firstPayday, config.secondPayday, config.weekday);
  if (!pairText) return null;
  if (!Number.isInteger(config.daysAfterPeriodEnd) || config.daysAfterPeriodEnd < 0) return null;

  const endWeekday = ((config.weekday - config.daysAfterPeriodEnd) % 7 + 7) % 7;
  const startWeekday = (endWeekday + 1) % 7;
  const lengths = PERIOD_LENGTH_DESCRIPTIONS[`${config.firstPayday},${config.secondPayday}`] ?? '14 or 21 days';
  const nextTwo = nextTwoPaydayPeriods(config, referenceIso);

  const timing = config.daysAfterPeriodEnd === 0
    ? `Periods run ${SCHEDULE_WEEKDAYS[startWeekday]} through ${SCHEDULE_WEEKDAYS[endWeekday]} (${lengths}).`
    : `Periods run ${SCHEDULE_WEEKDAYS[startWeekday]} through ${SCHEDULE_WEEKDAYS[endWeekday]} (${lengths}), paid ${config.daysAfterPeriodEnd} ${config.daysAfterPeriodEnd === 1 ? 'day' : 'days'} after the period ends.`;

  const base = `Paid on the ${pairText} of each month (24 paydays/year). ${timing}`;
  if (nextTwo.length < 2) return base;

  const firstText = `${formatDate(nextTwo[0].nominalPayDate, { includeWeekday: true })} (${formatPreviewRange(nextTwo[0].startDate, nextTwo[0].endDate)})`;
  const secondText = `${formatDate(nextTwo[1].nominalPayDate, { includeWeekday: true })} (${formatPreviewRange(nextTwo[1].startDate, nextTwo[1].endDate)})`;
  return `${base} Next two: ${firstText} and ${secondText}.`;
}

/** Plain-English read-only summary for accountants viewing a saved twice-a-month weekday schedule. */
export function buildNthWeekdayReadOnlySummary(config: {
  weekday: number | null | undefined;
  firstPayday: number | null | undefined;
  secondPayday: number | null | undefined;
  daysAfterPeriodEnd: number | null | undefined;
}): string | null {
  const pairText = describeNthWeekdayRule(config.firstPayday, config.secondPayday, config.weekday);
  if (!pairText) return null;
  const days = config.daysAfterPeriodEnd ?? 0;
  const timing = days === 0
    ? 'paid on the last day of the period'
    : `paid ${days} ${days === 1 ? 'day' : 'days'} after the period ends`;
  return `Twice a month: ${pairText}, ${timing} (24 paydays/year).`;
}
