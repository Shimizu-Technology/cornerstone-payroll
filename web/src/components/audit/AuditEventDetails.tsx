import { ChevronDown, ShieldCheck } from 'lucide-react';
import type { ReactElement, ReactNode } from 'react';
import {
  auditBusinessFacts,
  formatAuditValue,
  humanizeAuditKey,
  meaningfulAuditChanges,
  type AuditEntryGroup,
} from '@/lib/audit-display';
import { formatGuamDateTime } from '@/lib/utils';
import { AuditChangeLines } from './AuditChangeLines';

interface AuditEventDetailsProps {
  group: AuditEntryGroup;
  /** Every sentence the entry kept, for a list that only shows the first ones. */
  showDetailLines?: boolean;
}

export function AuditEventDetails({ group, showDetailLines = false }: AuditEventDetailsProps): ReactElement {
  const log = group.primary;
  const detailLines = showDetailLines ? log.detail_lines ?? [] : [];
  // The server keeps a set number of lines, and the full count.
  const linesNotKept = detailLines.length > 0 ? Math.max(Number(log.metadata?.input_change_count ?? 0) - detailLines.length, 0) : 0;
  const facts = auditBusinessFacts(log);
  const hasChangeLines = Boolean(log.changes?.groups.length || log.changes?.notes.length);
  const changes = hasChangeLines ? [] : meaningfulAuditChanges(log);
  const hasTechnicalEvidence = group.entries.some((entry) => Boolean(
    entry.action || entry.ip_address || entry.request_id || entry.user_agent
  ));

  return (
    <div className="space-y-3">
      {hasChangeLines && (
        <section aria-label="What changed" className="rounded-xl border border-neutral-200 bg-white p-3">
          <h3 className="text-sm font-semibold text-neutral-700">What changed</h3>
          <AuditChangeLines log={log} />
        </section>
      )}

      {detailLines.length > 0 && (
        <section aria-label="Entries that changed" className="rounded-xl border border-neutral-200 bg-white p-3">
          <h3 className="text-sm font-semibold text-neutral-700">Entries that changed</h3>
          <ul className="mt-1 space-y-1 text-sm text-neutral-800">
            {detailLines.map((line, index) => <li key={`${log.id}-${index}`} className="break-words">{line}</li>)}
            {linesNotKept > 0 && <li className="text-neutral-600">and {linesNotKept} more</li>}
          </ul>
        </section>
      )}

      {(facts.length > 0 || changes.length > 0) && (
        <Disclosure label="What happened">
          {facts.length > 0 && (
            <dl className="grid grid-cols-2 gap-px overflow-hidden rounded-xl border border-neutral-200 bg-neutral-200 sm:grid-cols-3">
              {facts.map((fact) => (
                <div className="bg-neutral-50 px-3 py-3" key={fact.label}>
                  <dt className="text-xs font-bold text-neutral-600">{fact.label}</dt>
                  <dd className="mt-1 text-sm font-semibold text-neutral-900">{fact.value}</dd>
                </div>
              ))}
            </dl>
          )}
          {changes.length > 0 && (
            <div className="mt-3 space-y-2">
              {changes.map((change) => (
                <div className="overflow-hidden rounded-xl border border-neutral-200" key={change.field}>
                  <p className="bg-neutral-50 px-3 py-2 text-xs font-extrabold text-neutral-600">
                    {humanizeAuditKey(change.field)}
                  </p>
                  {change.redacted ? (
                    <div className="flex items-start gap-3 border-t border-neutral-100 px-3 py-3 text-sm leading-6 text-neutral-600">
                      <ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
                      This value changed, but its contents are hidden to protect sensitive information.
                    </div>
                  ) : (
                    <dl className="grid border-t border-neutral-100 sm:grid-cols-2">
                      <ValueCell label="Before" value={change.before} />
                      <ValueCell className="border-t border-neutral-100 sm:border-l sm:border-t-0" label="After" value={change.after} />
                    </dl>
                  )}
                </div>
              ))}
            </div>
          )}
        </Disclosure>
      )}

      {group.entries.length > 1 && (
        <Disclosure label={`${group.entries.length} access records`}>
          <ol className="divide-y divide-neutral-100 overflow-hidden rounded-xl border border-neutral-200">
            {group.entries.map((entry, index) => (
              <li className="px-3 py-3 text-sm" key={entry.id}>
                <div className="flex items-start justify-between gap-3">
                  <span className="font-medium text-neutral-800">Access {index + 1}</span>
                  <time className="text-right text-neutral-500" dateTime={entry.created_at}>{formatGuamDateTime(entry.created_at)}</time>
                </div>
                {entry.request_id && <p className="mt-1 break-all text-xs text-neutral-600">Request {entry.request_id}</p>}
              </li>
            ))}
          </ol>
        </Disclosure>
      )}

      {hasTechnicalEvidence && (
        <Disclosure label="Technical details">
          <div className="space-y-3 rounded-xl bg-neutral-50 p-4 text-sm">
            {group.entries.map((entry) => (
              <dl className="grid gap-x-6 gap-y-3 sm:grid-cols-2" key={entry.id}>
                <TechnicalDetail label="Action" value={entry.action} />
                <TechnicalDetail label="Category" value={humanizeAuditKey(entry.event_category)} />
                <TechnicalDetail label="IP address" value={entry.ip_address} />
                <TechnicalDetail label="Request ID" value={entry.request_id} />
                <ClerkSignInDetails value={entry.metadata?.clerk_sign_in_as} />
                <TechnicalDetail className="sm:col-span-2" label="Browser or device signature" value={entry.user_agent} />
              </dl>
            ))}
          </div>
        </Disclosure>
      )}
    </div>
  );
}

function Disclosure({ label, children }: { label: string; children: ReactNode }): ReactElement {
  return (
    <details className="group rounded-xl border border-neutral-200 bg-white">
      <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-3 px-3 py-2 text-sm font-semibold text-neutral-700 transition hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300">
        {label}
        <ChevronDown className="h-4 w-4 shrink-0 transition-transform group-open:rotate-180" aria-hidden="true" />
      </summary>
      <div className="border-t border-neutral-100 p-3">{children}</div>
    </details>
  );
}

function ValueCell({ label, value, className = '' }: { label: string; value: unknown; className?: string }): ReactElement {
  return (
    <div className={`px-3 py-3 ${className}`}>
      <dt className="text-xs font-bold text-neutral-600">{label}</dt>
      <dd className="mt-1 whitespace-pre-wrap break-words text-sm leading-6 text-neutral-800">{formatAuditValue(value)}</dd>
    </div>
  );
}

function ClerkSignInDetails({ value }: { value: unknown }): ReactElement | null {
  if (!value || typeof value !== 'object') return null;

  const details = value as Record<string, unknown>;
  return (
    <>
      <TechnicalDetail label="Clerk account ID" value={details.account_id} />
      <TechnicalDetail label="Clerk actor session ID" value={details.actor_session_id} />
      <TechnicalDetail label="Clerk sign-in session ID" value={details.session_id} />
    </>
  );
}

function TechnicalDetail({ label, value, className = '' }: { label: string; value: unknown; className?: string }): ReactElement | null {
  if (typeof value !== 'string' || !value) return null;
  return (
    <div className={className}>
      <dt className="text-xs font-bold text-neutral-600">{label}</dt>
      <dd className="mt-1 break-all text-neutral-700">{value}</dd>
    </div>
  );
}
