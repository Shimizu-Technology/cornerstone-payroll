// Unsaved work lines (p2.03): Log my day and session splits survive a refresh
// before they're submitted (UX-05). They live in this tab's sessionStorage,
// keyed by the employee link, the way the clock keeps a pending punch, and
// sign-out removes them so comments never outlast the person who typed them.

import { newLineKey, type WorkLineDraft } from '@/lib/work-lines';

export interface DayDraft {
  workDate: string;
  lines: WorkLineDraft[];
  /** Reused when a lost response is retried, so the API saves the log once. */
  actionKey: string | null;
  /** True after an uncertain failure (offline/network/5xx/rate-limit) until retried or explicitly discarded. */
  unconfirmed?: boolean;
}

export interface SplitDraft {
  lines: WorkLineDraft[];
  actionKey: string | null;
}

export interface WorkLineDrafts {
  day: DayDraft | null;
  splits: Record<string, SplitDraft>;
}

const PREFIX = 'emp-work-lines-draft:';
const EMPTY: WorkLineDrafts = { day: null, splits: {} };

function storage(): Storage | null {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

function text(value: unknown): string {
  return typeof value === 'string' ? value : '';
}

function parseLine(value: unknown): WorkLineDraft | null {
  if (!value || typeof value !== 'object') return null;
  const row = value as Record<string, unknown>;
  return {
    key: text(row.key) || newLineKey(),
    hours: text(row.hours),
    minutes: text(row.minutes),
    clientId: text(row.clientId),
    categoryId: text(row.categoryId),
    taskId: text(row.taskId),
    period: text(row.period),
    description: text(row.description),
  };
}

function parseLines(value: unknown): WorkLineDraft[] {
  return Array.isArray(value) ? value.map(parseLine).filter((line): line is WorkLineDraft => line !== null) : [];
}

function actionKey(value: unknown): string | null {
  return typeof value === 'string' && /^[A-Za-z0-9._:-]{1,128}$/.test(value) ? value : null;
}

export function readWorkLineDrafts(linkId: string): WorkLineDrafts {
  try {
    const raw = storage()?.getItem(`${PREFIX}${linkId}`);
    if (!raw) return EMPTY;
    const parsed = JSON.parse(raw) as { day?: Record<string, unknown> | null; splits?: Record<string, Record<string, unknown>> };
    const dayKey = parsed.day && typeof parsed.day === 'object' ? actionKey(parsed.day.actionKey) : null;
    const day = parsed.day && typeof parsed.day === 'object' && /^\d{4}-\d{2}-\d{2}$/.test(text(parsed.day.workDate))
      ? {
          workDate: text(parsed.day.workDate),
          lines: parseLines(parsed.day.lines),
          actionKey: dayKey,
          ...(dayKey && parsed.day.unconfirmed === true ? { unconfirmed: true } : {}),
        }
      : null;
    const splits: Record<string, SplitDraft> = {};
    Object.entries(parsed.splits && typeof parsed.splits === 'object' ? parsed.splits : {}).forEach(([shiftId, draft]) => {
      if (/^[1-9]\d{0,18}$/.test(shiftId) && draft && typeof draft === 'object') {
        splits[shiftId] = { lines: parseLines(draft.lines), actionKey: actionKey(draft.actionKey) };
      }
    });
    return { day: day && day.lines.length ? day : null, splits };
  } catch {
    return EMPTY;
  }
}

export function writeWorkLineDrafts(linkId: string, drafts: WorkLineDrafts): void {
  try {
    const store = storage();
    if (!store) return;
    if (!drafts.day && Object.keys(drafts.splits).length === 0) store.removeItem(`${PREFIX}${linkId}`);
    else store.setItem(`${PREFIX}${linkId}`, JSON.stringify(drafts));
  } catch {
    // Quota or privacy mode: the draft still lives in the screen's state.
  }
}

/** Removes every saved work line draft from this tab (sign-out). */
export function forgetWorkLineDrafts(): void {
  try {
    const store = storage();
    if (!store) return;
    const keys: string[] = [];
    for (let index = 0; index < store.length; index += 1) {
      const key = store.key(index);
      if (key?.startsWith(PREFIX)) keys.push(key);
    }
    keys.forEach((key) => store.removeItem(key));
  } catch {
    // Nothing was stored.
  }
}
