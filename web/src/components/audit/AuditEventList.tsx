import { useState, type ReactElement } from 'react';
import { ChevronDown } from 'lucide-react';
import {
  auditOrigin,
  auditRowSummary,
  displayAuditGroupAction,
  guamCalendarDay,
  humanizeAuditKey,
  type AuditEntryGroup,
} from '@/lib/audit-display';
import type { AuditLogEntry } from '@/services/api';
import { cn, formatGuamDateTime } from '@/lib/utils';
import { AuditEventDetails } from './AuditEventDetails';

const dayFormat = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', weekday: 'long', month: 'short', day: 'numeric', year: 'numeric' });
const timeFormat = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });

/** Entries in the order given, under the Guam day each happened on. */
function byDay(groups: AuditEntryGroup[]): { day: string; label: string; groups: AuditEntryGroup[] }[] {
  const days: { day: string; label: string; groups: AuditEntryGroup[] }[] = [];
  for (const group of groups) {
    const day = guamCalendarDay(group.primary.created_at);
    const last = days.at(-1);
    if (last?.day === day) last.groups.push(group);
    else days.push({ day, label: dayFormat.format(new Date(group.primary.created_at)), groups: [group] });
  }
  return days;
}

function aboutRecord(log: AuditLogEntry): string {
  return log.display_subject || log.subject_name || humanizeAuditKey(log.record_type || 'General');
}

/**
 * Activity by day, one line an entry. A line opens in place to everything
 * recorded: before and after, who, what it was about, the exact time and where
 * it came from. Several can be open at once, to compare them.
 */
export function AuditEventList({ groups, showClient }: {
  groups: AuditEntryGroup[];
  /** The list covers more than one client, so each line names its own. */
  showClient: boolean;
}): ReactElement {
  const [open, setOpen] = useState<ReadonlySet<number>>(new Set());
  const toggle = (id: number) => setOpen((current) => {
    const next = new Set(current);
    if (!next.delete(id)) next.add(id);
    return next;
  });

  return (
    <div className="divide-y divide-neutral-200">
      {byDay(groups).map(({ day, label, groups: entries }) => (
        <section key={`${day}-${entries[0].key}`} aria-label={label}>
          <h2 className="bg-neutral-50 px-4 py-2 text-sm font-semibold text-neutral-700 sm:px-5">{label}</h2>
          <ul className="divide-y divide-neutral-100">
            {entries.map((group) => (
              <EventLine key={group.key} group={group} showClient={showClient} open={open.has(group.primary.id)} onToggle={() => toggle(group.primary.id)} />
            ))}
          </ul>
        </section>
      ))}
    </div>
  );
}

function EventLine({ group, showClient, open, onToggle }: { group: AuditEntryGroup; showClient: boolean; open: boolean; onToggle: () => void }): ReactElement {
  const log = group.primary;
  const panelId = `audit-entry-${log.id}`;
  const summary = auditRowSummary(log);
  return (
    <li className={cn(open && 'bg-primary-50/40')}>
      <button type="button" aria-expanded={open} aria-controls={panelId} onClick={onToggle}
        className="flex min-h-11 w-full items-start gap-3 px-4 py-2.5 text-left transition-colors hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:items-center sm:px-5">
        <span className="min-w-0 flex-1 sm:flex sm:items-baseline sm:gap-4">
          <span className="hidden w-20 shrink-0 text-sm tabular-nums text-neutral-600 sm:block">{timeFormat.format(new Date(log.created_at))}</span>
          <span className={cn('block min-w-0 text-sm sm:flex-1', !open && 'sm:truncate')}>
            <span className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{displayAuditGroupAction(group)}</span>
            {summary && !open && <span className="mt-0.5 block truncate text-neutral-600 sm:ml-2 sm:inline">{summary}</span>}
          </span>
          <span className="mt-0.5 block text-sm text-neutral-600 sm:hidden">
            {timeFormat.format(new Date(log.created_at))}{showClient && ` · ${log.company_name || 'Whole firm'}`}
          </span>
          {showClient && <span className="hidden w-48 shrink-0 truncate text-sm text-neutral-600 sm:block">{log.company_name || 'Whole firm'}</span>}
        </span>
        <ChevronDown aria-hidden="true" className={cn('mt-0.5 h-5 w-5 shrink-0 text-neutral-500 transition-transform motion-reduce:transition-none sm:mt-0', open && 'rotate-180')} />
      </button>
      {open && (
        <div id={panelId} className="space-y-3 px-4 pb-4 sm:px-5 sm:pl-29">
          <AuditEventDetails group={group} showDetailLines />
          <dl className="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-2">
            <Fact label="Who" value={log.user_name || 'System'} />
            <Fact label="About" value={aboutRecord(log)} />
            <Fact label="When" value={formatGuamDateTime(log.created_at)} />
            <Fact label="Client" value={log.company_name || 'Whole firm'} />
            <Fact label="From" value={auditOrigin(log)} />
          </dl>
        </div>
      )}
    </li>
  );
}

function Fact({ label, value }: { label: string; value: string }): ReactElement {
  return (
    <div className="flex min-w-0 gap-2">
      <dt className="w-14 shrink-0 text-neutral-600">{label}</dt>
      <dd className="min-w-0 break-words text-neutral-900">{value}</dd>
    </div>
  );
}
