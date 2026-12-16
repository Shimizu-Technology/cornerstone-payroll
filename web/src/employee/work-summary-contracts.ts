// Contract and parser for the pay-period work summary (p2.04):
// GET /api/v1/employee/work_summary for a linked employee and
// GET /api/v1/employee/time_only/summary for a time-only contributor. The API
// builds every number; the screen shows its minutes and hours as sent, so the
// screen, the CSV and the PDF always agree.

export interface WorkSummaryAmount {
  minutes: number;
  hours: string;
}

export interface WorkSummaryPeriod {
  key: string;
  startDate: string;
  endDate: string;
  label: string;
  sourceLabel: string;
  current: boolean;
}

export interface WorkSummaryTask extends WorkSummaryAmount {
  name: string;
  unassigned: boolean;
  adjustment: boolean;
  byStatus: Record<string, WorkSummaryAmount>;
}

export interface WorkSummaryCategory extends WorkSummaryAmount {
  name: string;
  unassigned: boolean;
  tasks: WorkSummaryTask[];
}

export interface WorkSummaryClient extends WorkSummaryAmount {
  name: string;
  internal: boolean;
  unassigned: boolean;
  categories: WorkSummaryCategory[];
}

export interface WorkSummaryState {
  workerName: string;
  kind: 'employee' | 'time_only';
  companyName: string;
  period: WorkSummaryPeriod;
  periods: WorkSummaryPeriod[];
  statuses: Array<{ key: string; label: string }>;
  sources: Array<{ key: string; label: string }>;
  clients: WorkSummaryClient[];
  totals: WorkSummaryAmount & { byStatus: Record<string, WorkSummaryAmount>; bySource: Record<string, WorkSummaryAmount> };
  notes: string[];
}

export function workSummaryFilename(data: WorkSummaryState, format: 'csv' | 'pdf'): string {
  return `work-summary-${data.period.startDate}-to-${data.period.endDate}.${format}`;
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;
const PERIOD_KEY = /^\d{4}-\d{2}-\d{2}\.\.\d{4}-\d{2}-\d{2}$/;
const HOURS = /^-?\d+\.\d{2}$/;

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function text(value: unknown): string | null {
  return typeof value === 'string' ? value : null;
}

function amount(value: unknown): WorkSummaryAmount | null {
  const row = record(value);
  if (!row || typeof row.minutes !== 'number' || !Number.isInteger(row.minutes) || typeof row.hours !== 'string' || !HOURS.test(row.hours)) return null;
  return { minutes: row.minutes, hours: row.hours };
}

function amounts(value: unknown, keys: string[]): Record<string, WorkSummaryAmount> | null {
  const row = record(value);
  if (!row) return null;
  const result: Record<string, WorkSummaryAmount> = {};
  for (const key of keys) {
    const parsed = amount(row[key]);
    if (!parsed) return null;
    result[key] = parsed;
  }
  return result;
}

function list<T>(value: unknown, parse: (row: unknown) => T | null): T[] | null {
  if (!Array.isArray(value)) return null;
  const rows = value.map(parse);
  return rows.every((row): row is T => row !== null) ? rows : null;
}

function parsePeriod(value: unknown): WorkSummaryPeriod | null {
  const row = record(value);
  const key = text(row?.key);
  const startDate = text(row?.start_date);
  const endDate = text(row?.end_date);
  const label = text(row?.label);
  if (!row || !key || !PERIOD_KEY.test(key) || !startDate || !ISO_DATE.test(startDate) || !endDate || !ISO_DATE.test(endDate) || !label) return null;
  return { key, startDate, endDate, label, sourceLabel: text(row.source_label) ?? 'Pay period', current: row.current === true };
}

function parseOption(value: unknown): { key: string; label: string } | null {
  const row = record(value);
  const key = text(row?.key);
  const label = text(row?.label);
  return key && label ? { key, label } : null;
}

export function parseWorkSummary(value: unknown): WorkSummaryState | null {
  const data = record(value);
  const worker = record(data?.worker);
  const company = record(data?.company);
  const period = parsePeriod(data?.period);
  const periods = list(data?.periods, parsePeriod);
  const statuses = list(data?.statuses, parseOption);
  const sources = list(data?.sources, parseOption);
  const kind = worker?.kind;
  if (!data || !worker || !company || !period || !periods || !statuses || !sources || (kind !== 'employee' && kind !== 'time_only')) return null;
  const statusKeys = statuses.map((row) => row.key);

  const withStatus = (row: Record<string, unknown> | null): (WorkSummaryAmount & { byStatus: Record<string, WorkSummaryAmount> }) | null => {
    const total = amount(row);
    const byStatus = amounts(row?.by_status, statusKeys);
    return total && byStatus ? { ...total, byStatus } : null;
  };
  const parseTask = (value: unknown): WorkSummaryTask | null => {
    const row = record(value);
    const base = withStatus(row);
    const name = text(row?.name);
    return row && base && name !== null ? { ...base, name, unassigned: row.unassigned === true, adjustment: row.adjustment === true } : null;
  };
  const parseCategory = (value: unknown): WorkSummaryCategory | null => {
    const row = record(value);
    const base = withStatus(row);
    const name = text(row?.name);
    const tasks = list(row?.tasks, parseTask);
    return row && base && name !== null && tasks ? { ...base, name, unassigned: row.unassigned === true, tasks } : null;
  };
  const parseClient = (value: unknown): WorkSummaryClient | null => {
    const row = record(value);
    const base = withStatus(row);
    const name = text(row?.name);
    const categories = list(row?.categories, parseCategory);
    return row && base && name !== null && categories
      ? { ...base, name, internal: row.internal === true, unassigned: row.unassigned === true, categories } : null;
  };

  const clients = list(data.clients, parseClient);
  const totalsRow = record(data.totals);
  const totals = withStatus(totalsRow);
  const bySource = amounts(totalsRow?.by_source, sources.map((row) => row.key));
  const notes = Array.isArray(data.notes) ? data.notes.filter((note): note is string => typeof note === 'string') : [];
  const workerName = text(worker.name);
  const companyName = text(company.name);
  if (!clients || !totals || !bySource || workerName === null || companyName === null) return null;

  return { workerName, kind, companyName, period, periods, statuses, sources, clients, totals: { ...totals, bySource }, notes };
}
