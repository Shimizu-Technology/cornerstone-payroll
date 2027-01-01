// Work lines for Cornerstone practice time (p2.03): the rules the employee
// editor and the staff correction share. The API checks the same rules
// (Timekeeping::WorkLines); these only let the screen say so before a save.
//
// A line is duration-only: time, then Client -> Category -> Task -> service
// period -> comments. From the company's "required from" date, a line needs a
// client and a category, and a task only when the task setting is on and the
// category has active tasks.

import { workDurationParts } from './work-duration';

export type PeriodType = 'month' | 'quarter' | 'year';
export type MissingDetail = 'client' | 'category' | 'task';

export interface CatalogClient { id: string; name: string; internal: boolean }
export interface CatalogCategory { id: string; name: string; internal: boolean; hasActiveTasks: boolean }
export interface CatalogTask { id: string; categoryId: string; name: string }

export interface WorkChoiceCatalog {
  clients: CatalogClient[];
  categories: CatalogCategory[];
  tasks: CatalogTask[];
}

export interface WorkRules {
  requiredFrom: string | null;
  taskRequired: boolean;
}

/** A line as the editor holds it: text the person typed, ids they picked. */
export interface WorkLineDraft {
  key: string;
  hours: string;
  minutes: string;
  clientId: string;
  categoryId: string;
  taskId: string;
  /** `${type}:${firstDay}`, for example "month:2026-11-01", or '' for none. */
  period: string;
  description: string;
}

/** The body the API takes for one line. */
export interface WorkLineInput {
  minutes: number;
  client_id: string | null;
  category_id: string | null;
  task_id: string | null;
  period_type: PeriodType | null;
  period_start: string | null;
  description: string | null;
}

export const MAX_LINE_MINUTES = 1440;
export const MAX_LINES = 30;
export const MAX_COMMENT_LENGTH = 500;
const ISO_DAY = /^\d{4}-\d{2}-\d{2}$/;

let keySeed = 0;

export function newLineKey(): string {
  keySeed += 1;
  return `line-${Date.now().toString(36)}-${keySeed}`;
}

export function newDraftLine(fields: Partial<Omit<WorkLineDraft, 'key'>> = {}): WorkLineDraft {
  return { key: newLineKey(), hours: '', minutes: '', clientId: '', categoryId: '', taskId: '', period: '', description: '', ...fields };
}

/** Splits whole minutes into the hours and minutes boxes. */
export function minutesToFields(total: number): Pick<WorkLineDraft, 'hours' | 'minutes'> {
  const hours = Math.floor(total / 60);
  const minutes = total % 60;
  return { hours: hours ? String(hours) : '', minutes: minutes || !hours ? String(minutes) : '' };
}

/** Whole digits only, so "-1", "1.5" and "1e2" are refused. Blank counts as 0. */
function wholeNumber(value: string): number | null {
  const trimmed = value.trim();
  if (trimmed === '') return 0;
  return /^\d{1,4}$/.test(trimmed) ? Number(trimmed) : null;
}

/** The line's time in minutes, or null when the boxes don't hold a valid time. */
export function draftMinutes(line: Pick<WorkLineDraft, 'hours' | 'minutes'>): number | null {
  const hours = wholeNumber(line.hours);
  const minutes = wholeNumber(line.minutes);
  if (hours === null || minutes === null || hours > 24 || minutes > 59) return null;
  const total = hours * 60 + minutes;
  return total >= 1 && total <= MAX_LINE_MINUTES ? total : null;
}

/** Whole hours and minutes, with one leading minus for a negative total ("-1 h 30 min", never "-1 h -30 min"). */
export function durationLabel(minutes: number): string {
  const { negative, hours, minutes: rest } = workDurationParts(minutes * 60);
  const sign = negative ? '-' : '';
  if (hours === 0) return `${sign}${rest} min`;
  return rest === 0 ? `${sign}${hours} h` : `${sign}${hours} h ${rest} min`;
}

export function rulesApply(rules: WorkRules | null, workDate: string): boolean {
  return Boolean(rules?.requiredFrom && ISO_DAY.test(workDate) && workDate >= rules.requiredFrom);
}

/** What a line still needs under the rule for its work date. */
export function missingDetails(line: Pick<WorkLineDraft, 'clientId' | 'categoryId' | 'taskId'>, catalog: WorkChoiceCatalog | null, rules: WorkRules | null, workDate: string): MissingDetail[] {
  if (!rulesApply(rules, workDate)) return [];
  const missing: MissingDetail[] = [];
  if (!line.clientId) missing.push('client');
  if (!line.categoryId) missing.push('category');
  const category = catalog?.categories.find((row) => row.id === line.categoryId);
  if (rules?.taskRequired && category?.hasActiveTasks && !line.taskId) missing.push('task');
  return missing;
}

export function missingSentence(missing: MissingDetail[]): string {
  const names = missing.map((item) => (item === 'client' ? 'a client' : item === 'category' ? 'a category' : 'a task'));
  if (names.length <= 1) return `Needs ${names[0] ?? 'details'}.`;
  return `Needs ${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}.`;
}

/** Tax's rule: Internal – Cornerstone takes the internal categories, every other client the client-work ones. */
export function categoriesForClient(catalog: WorkChoiceCatalog | null, clientId: string): CatalogCategory[] {
  if (!catalog) return [];
  const client = catalog.clients.find((row) => row.id === clientId);
  if (!client) return catalog.categories;
  return catalog.categories.filter((row) => row.internal === client.internal);
}

export function tasksForCategory(catalog: WorkChoiceCatalog | null, categoryId: string): CatalogTask[] {
  return catalog?.tasks.filter((row) => row.categoryId === categoryId) ?? [];
}

/**
 * An edit to one line. A client that takes other categories (or none) clears
 * the category, and a category that doesn't hold the task (or none) clears the
 * task, so clearing a parent never leaves its children behind.
 */
export function applyLinePatch(catalog: WorkChoiceCatalog | null, line: WorkLineDraft, patch: Partial<WorkLineDraft>): WorkLineDraft {
  const next = { ...line, ...patch };
  if (patch.clientId !== undefined && (!next.clientId || !categoriesForClient(catalog, next.clientId).some((row) => row.id === next.categoryId))) {
    next.categoryId = '';
  }
  if ((patch.clientId !== undefined || patch.categoryId !== undefined)
    && (!next.categoryId || !tasksForCategory(catalog, next.categoryId).some((row) => row.id === next.taskId))) {
    next.taskId = '';
  }
  return next;
}

/** The line with only the picks the catalog still offers (it holds active choices only), and what hung off a dropped one cleared too. */
export function usableLine(catalog: WorkChoiceCatalog, line: WorkLineDraft): WorkLineDraft {
  const clientId = catalog.clients.some((row) => row.id === line.clientId) ? line.clientId : '';
  const categoryId = clientId && categoriesForClient(catalog, clientId).some((row) => row.id === line.categoryId) ? line.categoryId : '';
  const taskId = categoryId && tasksForCategory(catalog, categoryId).some((row) => row.id === line.taskId) ? line.taskId : '';
  return clientId === line.clientId && categoryId === line.categoryId && taskId === line.taskId ? line : { ...line, clientId, categoryId, taskId };
}

/** usableLine for each line; the same array back when nothing changed, so a screen's keys and memos hold. */
export function usableLines(catalog: WorkChoiceCatalog, lines: WorkLineDraft[]): WorkLineDraft[] {
  const next = lines.map((line) => usableLine(catalog, line));
  return next.every((line, index) => line === lines[index]) ? lines : next;
}

export interface LineCheck {
  /** Per line key: what's wrong, in plain words, already joined. */
  problems: Record<string, string>;
  totalMinutes: number;
  /** For a split: minutes still to allocate (negative when over). Null for a day log. */
  remainingMinutes: number | null;
  ok: boolean;
}

/** Everything the save would refuse, line by line, before it is sent. */
export function checkLines(
  lines: WorkLineDraft[],
  { catalog, rules, workDate, targetMinutes }: { catalog: WorkChoiceCatalog | null; rules: WorkRules | null; workDate: string; targetMinutes: number | null },
): LineCheck {
  const problems: Record<string, string> = {};
  let total = 0;
  lines.forEach((line) => {
    const minutes = draftMinutes(line);
    const parts: string[] = [];
    if (minutes === null) parts.push('Enter between 1 minute and 24 hours.');
    else total += minutes;
    if (line.description.trim().length > MAX_COMMENT_LENGTH) parts.push(`Keep comments to ${MAX_COMMENT_LENGTH} characters.`);
    const missing = missingDetails(line, catalog, rules, workDate);
    if (missing.length) parts.push(missingSentence(missing));
    if (parts.length) problems[line.key] = parts.join(' ');
  });
  const remaining = targetMinutes === null ? null : targetMinutes - total;
  const fitsTotal = targetMinutes === null ? total >= 1 && total <= MAX_LINE_MINUTES : remaining === 0;
  return { problems, totalMinutes: total, remainingMinutes: remaining, ok: lines.length > 0 && Object.keys(problems).length === 0 && fitsTotal };
}

export function toApiLine(line: WorkLineDraft): WorkLineInput {
  const [type, start] = line.period.split(':');
  const hasPeriod = isPeriodType(type) && ISO_DAY.test(start ?? '');
  const description = line.description.trim();
  return {
    minutes: draftMinutes(line) ?? 0,
    client_id: line.clientId || null,
    category_id: line.categoryId || null,
    task_id: line.taskId || null,
    period_type: hasPeriod ? type as PeriodType : null,
    period_start: hasPeriod ? start : null,
    description: description || null,
  };
}

export function isPeriodType(value: unknown): value is PeriodType {
  return value === 'month' || value === 'quarter' || value === 'year';
}

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const QUARTERS = ['1st', '2nd', '3rd', '4th'];

function pad(value: number): string {
  return String(value).padStart(2, '0');
}

/** "November 2026", "4th Quarter 2026", "Year 2026", or null when there's no period. */
export function periodLabel(type: string | null | undefined, start: string | null | undefined): string | null {
  if (!isPeriodType(type) || !start || !ISO_DAY.test(start)) return null;
  const [year, month] = start.split('-').map(Number);
  if (type === 'month') return `${MONTHS[month - 1]} ${year}`;
  if (type === 'quarter') return `${QUARTERS[Math.floor((month - 1) / 3)]} Quarter ${year}`;
  return `Year ${year}`;
}

export interface PeriodOptionGroup {
  label: string;
  options: { value: string; label: string }[];
}

/**
 * The one service period dropdown, newest first around the work date: next
 * month back 12 months, next quarter back 4 quarters, next year back 2 years
 * (the ranges Tax offers). A value outside them stays at the top of its group.
 */
export function periodOptionGroups(referenceDate: string, current = ''): PeriodOptionGroup[] {
  const [year, month] = (ISO_DAY.test(referenceDate) ? referenceDate : new Date().toISOString().slice(0, 10)).split('-').map(Number);
  const monthIndex = year * 12 + (month - 1);
  const monthStart = (index: number) => `${Math.floor(index / 12)}-${pad((index % 12) + 1)}-01`;
  const quarterIndex = monthIndex - (monthIndex % 3);
  const build = (type: PeriodType, starts: string[]) => starts.map((start) => ({ value: `${type}:${start}`, label: periodLabel(type, start) ?? start }));
  const groups: (PeriodOptionGroup & { type: PeriodType })[] = [
    { label: 'Months', type: 'month', options: build('month', Array.from({ length: 14 }, (_, step) => monthStart(monthIndex + 1 - step))) },
    { label: 'Quarters', type: 'quarter', options: build('quarter', Array.from({ length: 6 }, (_, step) => monthStart(quarterIndex + 3 - step * 3))) },
    { label: 'Years', type: 'year', options: build('year', Array.from({ length: 4 }, (_, step) => `${year + 1 - step}-01-01`)) },
  ];
  const [currentType, currentStart] = current.split(':');
  if (isPeriodType(currentType) && currentStart) {
    const group = groups.find((item) => item.type === currentType);
    if (group && !group.options.some((option) => option.value === current)) {
      group.options.unshift({ value: current, label: periodLabel(currentType, currentStart) ?? currentStart });
    }
  }
  return groups.map(({ label, options }) => ({ label, options }));
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

const ID = /^[1-9]\d{0,18}$/;

/** The practice choices as the API serves them (with has_active_tasks per category). */
export function parseCatalog(value: unknown): WorkChoiceCatalog | null {
  const data = record(value);
  if (!data) return null;
  const list = (key: string) => (Array.isArray(data[key]) ? data[key] as unknown[] : []);
  const clients = list('clients').flatMap((item) => {
    const row = record(item);
    return row && typeof row.id === 'string' && ID.test(row.id) && typeof row.name === 'string'
      ? [{ id: row.id, name: row.name, internal: row.internal === true }] : [];
  });
  const categories = list('categories').flatMap((item) => {
    const row = record(item);
    return row && typeof row.id === 'string' && ID.test(row.id) && typeof row.name === 'string'
      ? [{ id: row.id, name: row.name, internal: row.internal === true, hasActiveTasks: row.has_active_tasks === true }] : [];
  });
  const tasks = list('tasks').flatMap((item) => {
    const row = record(item);
    return row && typeof row.id === 'string' && ID.test(row.id) && typeof row.name === 'string' && typeof row.category_id === 'string'
      ? [{ id: row.id, categoryId: row.category_id, name: row.name }] : [];
  });
  return { clients, categories, tasks };
}

export function parseRules(value: unknown): WorkRules | null {
  const data = record(value);
  if (!data) return null;
  const from = data.required_from;
  return { requiredFrom: typeof from === 'string' && ISO_DAY.test(from) ? from : null, taskRequired: data.task_required === true };
}

/** A saved line, as the API returns it with its recorded names. */
export interface SavedWorkLine {
  position: number;
  minutes: number;
  client: { id: string; name: string; status: string | null; internal: boolean } | null;
  category: { id: string; name: string; status: string | null } | null;
  task: { id: string; name: string; status: string | null } | null;
  periodType: PeriodType | null;
  periodStart: string | null;
  description: string | null;
  missing: MissingDetail[];
  /** A session that was never split, shown as one line under its clock-in choice. */
  implicit: boolean;
}

function namedChoice(value: unknown): { id: string; name: string; status: string | null } | null {
  const row = record(value);
  if (!row || typeof row.id !== 'string' || typeof row.name !== 'string') return null;
  return { id: row.id, name: row.name, status: typeof row.status === 'string' ? row.status : null };
}

export function parseSavedLine(value: unknown): SavedWorkLine | null {
  const row = record(value);
  if (!row || typeof row.minutes !== 'number' || typeof row.position !== 'number') return null;
  const client = namedChoice(row.client);
  return {
    position: row.position,
    minutes: row.minutes,
    client: client ? { ...client, internal: record(row.client)?.internal === true } : null,
    category: namedChoice(row.category),
    task: namedChoice(row.task),
    periodType: isPeriodType(row.period_type) ? row.period_type : null,
    periodStart: typeof row.period_start === 'string' && ISO_DAY.test(row.period_start) ? row.period_start : null,
    description: typeof row.description === 'string' ? row.description : null,
    missing: Array.isArray(row.missing) ? row.missing.filter((item): item is MissingDetail => item === 'client' || item === 'category' || item === 'task') : [],
    implicit: row.implicit === true,
  };
}

/**
 * A saved line back into the editor, for a correction that starts from it.
 * A choice Tax archived or merged since is dropped (the person must choose
 * again), unless keepRetired: a reviewer fixing one line keeps what the other
 * lines already hold. Whatever hangs off a dropped parent is dropped with it.
 */
export function draftFromSaved(line: SavedWorkLine, { keepRetired = false }: { keepRetired?: boolean } = {}): WorkLineDraft {
  const keep = (choice: { id: string; status: string | null } | null): string => (choice && (keepRetired || choice.status === 'active') ? choice.id : '');
  const clientId = keep(line.client);
  const categoryId = clientId ? keep(line.category) : '';
  const taskId = categoryId ? keep(line.task) : '';
  return newDraftLine({
    ...minutesToFields(line.minutes),
    clientId,
    categoryId,
    taskId,
    period: line.periodType && line.periodStart ? `${line.periodType}:${line.periodStart}` : '',
    description: line.description ?? '',
  });
}
