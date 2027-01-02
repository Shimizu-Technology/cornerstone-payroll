import { ArrowRight, ShieldCheck } from 'lucide-react';
import type { ReactElement } from 'react';
import { isBlank } from '@/lib/audit-display';
import type { AuditLogChange, AuditLogEntry } from '@/services/api';

interface AuditChangeLinesProps {
  log: AuditLogEntry;
  /** A list row shows the first few and counts the rest. */
  limit?: number;
}

/** Every value an entry changed, as "Pay rate: 15.00 → 16.00", under the record it belongs to. */
export function AuditChangeLines({ log, limit = Infinity }: AuditChangeLinesProps): ReactElement | null {
  const groups = log.changes?.groups ?? [];
  const notes = log.changes?.notes ?? [];
  if (groups.length === 0 && notes.length === 0) return null;

  const total = groups.reduce((sum, group) => sum + Math.max(group.changes.length, 1), 0);
  let room = limit;
  const shown = groups.flatMap((group) => {
    if (room <= 0) return [];
    const changes = group.changes.slice(0, room);
    room -= Math.max(changes.length, 1);
    return [{ ...group, changes }];
  });
  const left = total - shown.reduce((sum, group) => sum + Math.max(group.changes.length, 1), 0);

  return (
    <div className="mt-1 space-y-1.5 text-sm text-neutral-800">
      {shown.map((group, index) => (
        <div key={`${group.record ?? 'entry'}-${index}`}>
          {group.record && <p className="break-words font-medium text-neutral-600">{group.event} {group.record}</p>}
          {group.changes.length > 0 && (
            <ul className="space-y-0.5">
              {group.changes.map((change, line) => (
                <li key={`${change.label}-${line}`} className="break-words"><ChangeLine change={change} /></li>
              ))}
            </ul>
          )}
        </div>
      ))}
      {left > 0 && <p className="text-neutral-600">and {left} more</p>}
      {notes.map((note) => <p key={note} className="break-words text-neutral-600">{note}</p>)}
    </div>
  );
}

function ChangeLine({ change }: { change: AuditLogChange }): ReactElement {
  if (change.hidden) {
    return (
      <span className="inline-flex items-start gap-1.5">
        <ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
        {change.label} changed
      </span>
    );
  }
  if (change.before === null || change.after === null) {
    return <>{change.label}: {change.before === null ? change.after : `was ${change.before}`}</>;
  }
  // An empty value reads as what happened, not as the word "blank" beside an arrow.
  if (isBlank(change.before)) return <>{change.label} set to <span className="font-semibold">{change.after}</span></>;
  if (isBlank(change.after)) return <>{change.label} cleared, was <span className="text-neutral-600">{change.before}</span></>;
  return (
    <>
      {change.label}: <span className="text-neutral-600">{change.before}</span>
      <ArrowRight className="mx-1 inline h-3.5 w-3.5 text-neutral-500" role="img" aria-label="changed to" />
      <span className="font-semibold">{change.after}</span>
    </>
  );
}
