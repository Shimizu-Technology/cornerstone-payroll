import type { PrintHistoryData, PrintHistoryEntry, PrintHistoryLatest } from '@/services/api';

const GUAM = 'Pacific/Guam';
const part = (at: string, options: Intl.DateTimeFormatOptions): string =>
  new Intl.DateTimeFormat('en-US', { timeZone: GUAM, ...options }).format(new Date(at));
const guamDay = (at: string): string => part(at, { year: 'numeric', month: 'numeric', day: 'numeric' });

/** "Dec 30, 6:44 AM", with the year once it isn't this year. */
export function historyTime(at: string, now: Date = new Date()): string {
  const thisYear = part(at, { year: 'numeric' }) === part(now.toISOString(), { year: 'numeric' });
  return part(at, { month: 'short', day: 'numeric', ...(thisYear ? {} : { year: 'numeric' }), hour: 'numeric', minute: '2-digit' });
}

/**
 * What a row says. The app sees a file saved or a print window opened, never
 * paper coming out, so nothing here says "Printed". Older rows didn't record
 * why the file was opened.
 */
export function historyAction(entry: Pick<PrintHistoryEntry, 'purpose'>): string {
  switch (entry.purpose) {
    case 'print': return 'Print window opened';
    case 'save': return 'File saved';
    case 'made': return 'File made';
    default: return 'File opened';
  }
}

const DONE = { save: 'saved', made: 'made', view: 'opened' } as const;

function firstSentence(entry: PrintHistoryEntry, now?: Date): string {
  const when = `${historyTime(entry.at, now)} by ${entry.who}`;
  return entry.purpose === 'print'
    ? `${entry.file}: print window opened ${when}.`
    : `${entry.file} ${DONE[entry.purpose ?? 'view']} ${when}.`;
}

function nextSentence(entry: PrintHistoryEntry, after: PrintHistoryEntry, now?: Date): string {
  const time = guamDay(entry.at) === guamDay(after.at) ? part(entry.at, { hour: 'numeric', minute: '2-digit' }) : historyTime(entry.at, now);
  return `${historyAction(entry)} ${time}${entry.who === after.who ? '' : ` by ${entry.who}`}.`;
}

function latestLine({ made, saved, print, opened, unsure }: PrintHistoryLatest, now?: Date): string | null {
  const used = [saved, print].filter((entry): entry is PrintHistoryEntry => entry !== null)
    .sort((a, b) => Date.parse(a.at) - Date.parse(b.at));
  if (used.length) return used.map((entry, index) => index ? nextSentence(entry, used[0], now) : firstSentence(entry, now)).join(' ');

  const first = made ?? opened;
  if (!first) return null;
  // An older opening may have been a print, so only say it was opened.
  // Otherwise say what was recorded: a print's own record can fail to save.
  if (unsure) return firstSentence(first, now) + (made && opened ? ` ${nextSentence(opened, made, now)}` : '');
  return `${firstSentence(first, now)} No print window recorded.`;
}

/** Files from before the app recorded which run they were made from. */
export const UNMATCHED_NOTE = 'Some older files couldn’t be matched to a pay run, so they aren’t listed.';

/** The quiet lines on the pay run: the latest checks file, then the latest pay stubs. */
export function historyLines(history: PrintHistoryData, now?: Date): string[] {
  const lines = [history.checks, history.stubs].flatMap((latest) => (latest && latestLine(latest, now)) || []);
  const unmatched = history.unmatched_older_files;
  const voidedNote = 'The checks file made for the voided pay run isn’t for this one.';
  if (history.voided_run_file && !history.checks) {
    return [`${unmatched ? 'No checks are recorded here.' : 'No checks printed or saved for this pay run yet.'} ${voidedNote}`, ...lines];
  }
  if (lines.length) return lines;
  if (unmatched) return [`No checks or pay stubs are recorded here. ${UNMATCHED_NOTE}`];
  return [history.entries.length ? 'No checks or pay stubs printed or saved yet.' : 'Nothing printed or saved yet.'];
}
