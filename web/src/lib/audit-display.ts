import type { AuditLogChange, AuditLogEntry } from '@/services/api';
import { formatDate } from '@/lib/display-date';

export interface AuditChange {
  field: string;
  before: unknown;
  after: unknown;
  redacted: boolean;
}

export interface AuditFact {
  label: string;
  value: string;
}

export interface AuditEntryGroup {
  key: string;
  primary: AuditLogEntry;
  entries: AuditLogEntry[];
}

const ACCESS_GROUP_WINDOW_MS = 10 * 60 * 1_000;

const FIELD_LABELS: Record<string, string> = {
  wage_rates: 'Wage rates',
  pay_rate: 'Pay rate',
  additional_withholding: 'Additional withholding',
  filing_status: 'Filing status',
  employment_type: 'Employment type',
  salary_type: 'Salary type',
  pay_frequency: 'Pay frequency',
  address_line1: 'Address line 1',
  address_line2: 'Address line 2',
  date_of_birth: 'Date of birth',
  hire_date: 'Hire date',
  termination_date: 'Last day on payroll',
  contractor_pay_type: 'Contractor paid by',
  effective_on: 'Starts',
  ssn_encrypted: 'SSN',
  ssn: 'SSN',
  run_purpose: 'Run purpose',
  includes_base_salary: 'Includes base salary',
  includes_recurring_items: 'Includes recurring items',
  parallel_run: 'Parallel comparison',
  approved_at: 'Approved at',
  committed_at: 'Committed at',
};

export function humanizeAuditKey(value: string): string {
  return FIELD_LABELS[value] || value.replace(/[._]/g, ' ').replace(/\b\w/g, (letter) => letter.toUpperCase());
}

// Form names in raw keys ("w4", "w9") read as the form: "W-4", "W-9".
export function formatFormNames(text: string): string {
  return text.replace(/\bw([49])\b/gi, 'W-$1');
}

export function formatAuditAction(action: string): string {
  const [area, verb] = action.split('#');
  const cleanedArea = area.replace(/^client_/, 'client ').replace(/^admin_/, 'admin ').replace(/\//g, ' ').replace(/_/g, ' ');
  return formatFormNames(`${humanizeAuditKey(cleanedArea)} ${verb ? verb.replace(/_/g, ' ') : ''}`.trim());
}

export function displayAuditAction(log: AuditLogEntry): string {
  return log.display_action || formatAuditAction(log.action);
}

export function formatAuditValue(value: unknown): string {
  if (value === null || value === undefined || value === '') return '—';
  if (typeof value === 'boolean') return value ? 'Yes' : 'No';
  if (typeof value === 'number') return Number.isInteger(value) ? String(value) : value.toFixed(2);
  if (typeof value === 'string') return value;
  if (Array.isArray(value)) {
    if (value.length === 0) return 'None';
    return value
      .map((item) => {
        if (typeof item === 'object' && item !== null) {
          return Object.entries(item as Record<string, unknown>)
            .map(([key, nested]) => `${humanizeAuditKey(key)}: ${formatAuditValue(nested)}`)
            .join(' • ');
        }
        return formatAuditValue(item);
      })
      .join('\n');
  }
  if (typeof value === 'object') {
    return Object.entries(value as Record<string, unknown>)
      .map(([key, nested]) => `${humanizeAuditKey(key)}: ${formatAuditValue(nested)}`)
      .join('\n');
  }
  return String(value);
}

function objectValue(value: unknown): Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function stringList(value: unknown): string[] {
  return Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : [];
}

function owns(object: Record<string, unknown>, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(object, key);
}

function valuesDiffer(before: unknown, after: unknown): boolean {
  return JSON.stringify(before) !== JSON.stringify(after);
}

const COMPENSATION_ACTION = 'employee#compensation_changed';
const COMPENSATION_FIELDS = ['pay_rate', 'employment_type', 'salary_type', 'pay_frequency', 'contractor_pay_type'] as const;

function money(value: unknown): string {
  const amount = Number(value);
  if (value === null || value === undefined || value === '' || !Number.isFinite(amount)) return formatAuditValue(value);
  return new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 4 }).format(amount);
}

function rateLines(value: unknown): string {
  if (!Array.isArray(value)) return '—';
  const active = value.filter((row): row is Record<string, unknown> => typeof row === 'object' && row !== null && row.active !== false);
  if (active.length === 0) return 'None';
  return active.map((row) => `${typeof row.label === 'string' && row.label ? row.label : 'Rate'}: ${money(row.rate)}${row.is_primary === true ? ' (primary)' : ''}`).join('\n');
}

/** A pay change records before and after snapshots, not changed_fields: read them field by field. */
function compensationChanges(log: AuditLogEntry): AuditChange[] {
  const before = objectValue(log.metadata?.before);
  const after = objectValue(log.metadata?.after);
  const changes: AuditChange[] = COMPENSATION_FIELDS
    .filter((field) => (owns(before, field) || owns(after, field)) && valuesDiffer(before[field], after[field]))
    .map((field) => ({
      field,
      before: field === 'pay_rate' ? money(before[field]) : humanizeValue(before[field]),
      after: field === 'pay_rate' ? money(after[field]) : humanizeValue(after[field]),
      redacted: false,
    }));
  const beforeRates = rateLines(before.wage_rates);
  const afterRates = rateLines(after.wage_rates);
  if ((owns(before, 'wage_rates') || owns(after, 'wage_rates')) && beforeRates !== afterRates) {
    changes.push({ field: 'wage_rates', before: beforeRates, after: afterRates, redacted: false });
  }
  return changes;
}

function humanizeValue(value: unknown): unknown {
  return typeof value === 'string' ? value.replace(/_/g, ' ').replace(/^\w/, (letter) => letter.toUpperCase()) : value;
}

/**
 * One plain line for a list row: what changed, without opening the details.
 * "Pay rate: $18.00 → $20.00 · starts Dec 1, 2026", or "Changed: Phone, Address line 1".
 */
export function auditChangeSummary(log: AuditLogEntry): string | null {
  if (log.action === COMPENSATION_ACTION) {
    const changes = compensationChanges(log);
    const effective = typeof log.metadata?.effective_on === 'string' ? log.metadata.effective_on : null;
    const parts = changes.slice(0, 2).map((change) => change.field === 'wage_rates'
      ? `${humanizeAuditKey(change.field)} changed`
      : `${humanizeAuditKey(change.field)}: ${formatAuditValue(change.before)} → ${formatAuditValue(change.after)}`);
    if (changes.length > 2) parts.push(`${changes.length - 2} more`);
    if (log.metadata?.cancelled === true) parts.unshift('Cancelled a scheduled change');
    if (effective) parts.push(`starts ${formatDate(effective)}`);
    return parts.length > 0 ? parts.join(' · ') : null;
  }
  const lines = Array.isArray(log.detail_lines) ? log.detail_lines.filter((line) => typeof line === 'string' && line.trim()) : [];
  if (lines.length > 0) return lines.slice(0, 2).join(' · ');
  const changes = meaningfulAuditChanges(log);
  if (changes.length === 0) return null;
  const single = changes.length === 1 ? changes[0] : null;
  if (single && !single.redacted && typeof single.before !== 'object' && typeof single.after !== 'object') {
    return `${humanizeAuditKey(single.field)}: ${formatAuditValue(single.before)} → ${formatAuditValue(single.after)}`;
  }
  const names = changes.slice(0, 4).map((change) => humanizeAuditKey(change.field));
  return `Changed: ${names.join(', ')}${changes.length > 4 ? ` and ${changes.length - 4} more` : ''}`;
}

/** One change as a sentence part: "Pay rate: $15.00 → $16.00", "Weekly alert set to 40 hours". */
function changeText(change: AuditLogChange): string {
  if (change.hidden) return `${change.label} changed`;
  // A side that was never kept comes first, as in AuditChangeLines: "set to null" says nothing.
  if (change.before === null || change.after === null) return `${change.label}: ${change.before === null ? change.after : `was ${change.before}`}`;
  if (isBlank(change.before)) return `${change.label} set to ${change.after}`;
  if (isBlank(change.after)) return `${change.label} cleared, was ${change.before}`;
  return `${change.label}: ${change.before} → ${change.after}`;
}

/** The word payroll records for an empty value, as opposed to null: that side was never kept. */
export function isBlank(value: string | null): boolean {
  return value === 'blank';
}

/** What changed, short enough for the end of a list line. The opened entry lists every change. */
export function auditRowSummary(log: AuditLogEntry): string | null {
  const summary = auditChangeSummary(log);
  // A pay change and a payroll calculation have their own shorter wording.
  if (summary && (log.action === COMPENSATION_ACTION || (log.detail_lines?.length ?? 0) > 0)) return summary;
  const changes = (log.changes?.groups ?? []).flatMap((group) => group.changes);
  if (changes.length > 0) return `${changeText(changes[0])}${changes.length > 1 ? ` · ${changes.length - 1} more` : ''}`;
  return log.changes?.notes[0] ?? summary;
}

/** Where an entry came from: an address, what the server knows about background work, or that nothing was kept. */
export function auditOrigin(log: AuditLogEntry): string {
  const address = log.ip_address ? `IP ${log.ip_address}` : null;
  if (log.written_from) return [log.written_from, address].filter(Boolean).join(' · ');
  return address ?? 'Origin not recorded';
}

export function meaningfulAuditChanges(log: AuditLogEntry): AuditChange[] {
  if (log.action === COMPENSATION_ACTION && !Array.isArray(log.metadata?.changed_fields)) return compensationChanges(log);
  const beforeValues = objectValue(log.metadata?.before_values);
  const afterValues = objectValue(log.metadata?.after_values);
  const redactedFields = new Set(stringList(log.metadata?.redacted_fields));

  return stringList(log.metadata?.changed_fields)
    .filter((field) => field !== 'id')
    .filter((field) => redactedFields.has(field) || (
      (owns(beforeValues, field) || owns(afterValues, field)) &&
      valuesDiffer(beforeValues[field], afterValues[field])
    ))
    .map((field) => ({
      field,
      before: beforeValues[field],
      after: afterValues[field],
      redacted: redactedFields.has(field),
    }));
}

export function auditBusinessFacts(log: AuditLogEntry): AuditFact[] {
  const summary = objectValue(log.metadata?.business_summary);
  const facts: AuditFact[] = [];
  const add = (key: string, label: string, formatter: (value: unknown) => string = formatAuditValue): void => {
    if (!owns(summary, key) || summary[key] === null || summary[key] === undefined || summary[key] === '') return;
    facts.push({ label, value: formatter(summary[key]) });
  };
  const currency = (value: unknown): string => {
    const amount = Number(value);
    if (!Number.isFinite(amount)) return formatAuditValue(value);

    return new Intl.NumberFormat('en-US', {
      style: 'currency',
      currency: 'USD',
    }).format(amount);
  };

  add('employees_processed', 'Processed');
  if (Number(summary.employees_failed) > 0) add('employees_failed', 'Needs attention');
  if (!owns(summary, 'employees_processed')) add('employee_count', 'Employees');
  add('total_gross', 'Gross payroll', currency);
  add('total_net', 'Net payroll', currency);
  add('total_deductions', 'Deductions', currency);
  add('employer_payroll_taxes', 'Employer payroll taxes', currency);
  add('outcome', 'Outcome', (value) => humanizeAuditKey(String(value)));
  add('status', 'Result', (value) => humanizeAuditKey(String(value)));
  return facts;
}

export function isDocumentAccess(log: AuditLogEntry): boolean {
  if (log.event_category === 'document_access') return true;
  if (log.event_category !== 'export') return false;

  const actionVerb = log.action.split('#').at(-1) || log.action;
  return typeof log.metadata?.access_type === 'string'
    || /(download|export|pdf|csv|xlsx|ascii|print|preview)/i.test(actionVerb);
}

function groupIdentity(log: AuditLogEntry): string {
  // Older access records did not retain a pay-period target. They can still be
  // presented as a short burst of similar access activity because every raw
  // occurrence remains available in the expanded evidence list.
  const target = log.metadata?.report_target_key ?? log.metadata?.pay_period_id ?? log.record_id ?? 'legacy-unlinked';
  const report = log.metadata?.report_key ?? log.metadata?.report_name ?? log.action;
  const format = log.metadata?.report_format ?? '';
  // The headline says when someone else was signed in as this person. Those
  // accesses never fold into the person's own, which would hide that.
  return [log.user_id ?? log.actor_email ?? log.user_name, log.company_id, report, format, target, log.display_action ?? ''].join('|');
}

/** The Guam day a moment fell on, as YYYY-MM-DD. */
export function guamCalendarDay(timestamp: string): string {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Pacific/Guam',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(new Date(timestamp));
}

function canJoinAccessGroup(group: AuditEntryGroup, log: AuditLogEntry): boolean {
  if (!isDocumentAccess(group.primary) || !isDocumentAccess(log)) return false;
  if (groupIdentity(group.primary) !== groupIdentity(log)) return false;
  if (guamCalendarDay(group.primary.created_at) !== guamCalendarDay(log.created_at)) return false;

  const previous = group.entries.at(-1) ?? group.primary;
  return Math.abs(new Date(previous.created_at).getTime() - new Date(log.created_at).getTime()) <= ACCESS_GROUP_WINDOW_MS;
}

export function groupAuditEntries(logs: AuditLogEntry[]): AuditEntryGroup[] {
  return logs.reduce<AuditEntryGroup[]>((groups, log) => {
    const current = groups.at(-1);
    if (current && canJoinAccessGroup(current, log)) {
      current.entries.push(log);
      return groups;
    }

    groups.push({ key: `audit-${log.id}`, primary: log, entries: [log] });
    return groups;
  }, []);
}

export function displayAuditGroupAction(group: AuditEntryGroup): string {
  const headline = displayAuditAction(group.primary);
  if (group.entries.length === 1) return headline;

  return `${headline} · ${group.entries.length} access records`;
}
