import { useEffect, useId, useState, type FormEvent, type ReactNode } from 'react';
import { AppWindow, Building2, RefreshCw, Smartphone, ToggleRight } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTime } from '@/lib/utils';
import {
  EMPLOYEE_APP_PART_LABELS, downgradeItemCount, moduleLabel,
  type EntitlementConflicts, type EntitlementFailure, type OperatingProfileConflict,
} from '@/services/platform-entitlements';

export const REASON_MAX_LENGTH = 500;

export interface DowngradeConfirmationModalProps {
  /** Whose package is changing, for the title: a company or organization name. */
  subject: string;
  /** One line on what the change is, such as "Portals & HR to Base". */
  changeSummary?: ReactNode;
  conflicts: EntitlementConflicts;
  initialReason?: string;
  /** The confirmed list went stale and this is the refreshed one. */
  refreshed?: boolean;
  busy: boolean;
  failure: EntitlementFailure | null;
  onConfirm: (reason: string) => void;
  /** Resend the same confirmed change after a lock conflict. */
  onRetry: () => void;
  onCancel: () => void;
}

function profileParts(item: OperatingProfileConflict): string {
  const parts = [
    item.client_portal_enabled && 'Client portal',
    item.employee_portal_enabled && 'Employee portal',
    ...item.employee_app_switch_keys.filter((key) => key !== 'employee_portal_enabled').map((key) => EMPLOYEE_APP_PART_LABELS[key] ?? key),
  ].filter(Boolean);
  return [...new Set(parts)].join(', ');
}

function Surface({ icon, title, count, children }: { icon: ReactNode; title: string; count: number; children: ReactNode }) {
  const headingId = useId();
  if (count === 0) return null;
  return (
    <section aria-labelledby={headingId} className="rounded-xl border border-neutral-200 p-3">
      <h3 id={headingId} className="flex items-center gap-2 text-sm font-semibold text-neutral-900">
        <span aria-hidden="true" className="text-neutral-500">{icon}</span>
        <span className="min-w-0 flex-1">{title}</span>
        <span className="flex-none rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-semibold tabular-nums text-neutral-700">{count}</span>
      </h3>
      <ul className="mt-2 space-y-1.5 text-sm text-neutral-700">{children}</ul>
    </section>
  );
}

/**
 * The typed downgrade confirmation for a platform entitlement write. Lists
 * every active item the change turns off across the four surfaces the API
 * confirms (organization switches, company switches, Employee App
 * activations, Client and Employee Portal profiles), says that records are
 * kept, and needs an explicit acknowledgement and a reason.
 */
export function DowngradeConfirmationModal({
  subject, changeSummary, conflicts, initialReason = '', refreshed = false, busy, failure, onConfirm, onRetry, onCancel,
}: DowngradeConfirmationModalProps) {
  const reasonId = useId();
  const acknowledgeId = useId();
  const [reason, setReason] = useState(initialReason);
  const [acknowledged, setAcknowledged] = useState(false);
  const total = downgradeItemCount(conflicts);

  // A refreshed list is a different list: confirm it again.
  useEffect(() => {
    if (refreshed) setAcknowledged(false);
  }, [refreshed, conflicts]);

  const lockConflict = failure?.kind === 'lock_conflict';
  const canConfirm = acknowledged && reason.trim().length > 0 && !busy;

  function submit(event: FormEvent) {
    event.preventDefault();
    if (canConfirm) onConfirm(reason.trim());
  }

  return (
    <Dialog open dismissOnEscape={!busy} onOpenChange={(open) => { if (!open && !busy) onCancel(); }}>
      <DialogContent className="max-h-[90dvh] w-full overflow-y-auto sm:max-w-xl">
        <form className="space-y-4" onSubmit={submit} aria-busy={busy || undefined}>
          <DialogHeader>
            <DialogTitle>Turn off {total} {total === 1 ? 'item' : 'items'} for {subject}?</DialogTitle>
            <DialogDescription>
              {changeSummary ? <>{changeSummary}. </> : null}
              This change takes away modules that are in use, so these turn off when you save.
            </DialogDescription>
          </DialogHeader>

          {refreshed && failure?.kind === 'confirmation_stale' && (
            <Alert tone="warning" role="alert" className="flex gap-2">
              <RefreshCw aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
              <span>{failure.message}</span>
            </Alert>
          )}

          <div className="space-y-3">
            <Surface icon={<Building2 className="h-4 w-4" />} title="Organization switches" count={conflicts.organization_switches.length}>
              {conflicts.organization_switches.map((item) => (
                <li key={`${item.key}-${item.id ?? 'flag'}`} className="break-words">
                  <span className="font-medium text-neutral-900">{item.label}</span>
                  {item.turned_on_at && <> · on since {formatGuamDateTime(item.turned_on_at, { second: undefined })}</>}
                  {typeof item.active_grants_count === 'number' && item.active_grants_count > 0 && (
                    <> · {item.active_grants_count} active staff {item.active_grants_count === 1 ? 'grant ends' : 'grants end'}</>
                  )}
                </li>
              ))}
            </Surface>
            <Surface icon={<ToggleRight className="h-4 w-4" />} title="Company modules" count={conflicts.company_switches.length}>
              {conflicts.company_switches.map((item) => (
                <li key={item.id} className="break-words">
                  <span className="font-medium text-neutral-900">{item.label}</span>
                  {' · '}{item.company_name}
                  <span className="text-neutral-600"> · needs {moduleLabel(item.owning_module)}</span>
                </li>
              ))}
            </Surface>
            <Surface icon={<Smartphone className="h-4 w-4" />} title="Employee App" count={conflicts.employee_app_activations.length}>
              {conflicts.employee_app_activations.map((item) => (
                <li key={item.id} className="break-words">
                  <span className="font-medium text-neutral-900">{EMPLOYEE_APP_PART_LABELS[item.part] ?? item.part}</span>
                  {' · '}{item.company_name} · on since {formatGuamDateTime(item.activated_at, { second: undefined })}
                </li>
              ))}
            </Surface>
            <Surface icon={<AppWindow className="h-4 w-4" />} title="Client and Employee Portal" count={conflicts.operating_profiles.length}>
              {conflicts.operating_profiles.map((item) => (
                <li key={item.id} className="break-words">
                  <span className="font-medium text-neutral-900">{profileParts(item) || 'Portal access'}</span>
                  {' · '}{item.company_name} · profile version {item.version}, {item.ends_on
                    ? `${formatDate(item.effective_on)} to ${formatDate(item.ends_on)}`
                    : `from ${formatDate(item.effective_on)}`}
                </li>
              ))}
            </Surface>
          </div>

          {conflicts.firm_ops_usage.length > 0 && (
            <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-700">
              <p className="font-medium text-neutral-900">Firm Operations work in progress (kept, not turned off)</p>
              <ul className="mt-1 list-disc space-y-1 pl-5">
                {conflicts.firm_ops_usage.map((item) => <li key={item.surface}>{item.message}</li>)}
              </ul>
            </div>
          )}

          <div className="rounded-xl border border-primary-200 bg-primary-50 p-3 text-sm leading-6 text-neutral-800">
            <p className="font-semibold text-neutral-950">Nothing is deleted.</p>
            <p>
              Saved records, history, documents and employee data stay exactly as they are. People just can’t use these
              features while they’re off. To use one again, add it back to the package, then turn it on from Modules
              (its readiness checks run again).
            </p>
          </div>

          <label htmlFor={acknowledgeId} className="flex min-h-11 cursor-pointer items-start gap-3 text-sm text-neutral-800">
            <input id={acknowledgeId} type="checkbox" className="mt-0.5 h-5 w-5 flex-none accent-primary-700"
              checked={acknowledged} disabled={busy} onChange={(event) => setAcknowledged(event.target.checked)} />
            <span>I understand these {total} {total === 1 ? 'item turns' : 'items turn'} off when I save.</span>
          </label>

          <div className="space-y-1.5">
            <label htmlFor={reasonId} className="text-sm font-semibold">Reason for this change</label>
            <Textarea id={reasonId} required maxLength={REASON_MAX_LENGTH} className="text-base" value={reason} disabled={busy}
              onChange={(event) => setReason(event.target.value)} />
          </div>

          {failure && failure.kind !== 'confirmation_stale' && (
            <Alert tone="error" role="alert">{failure.message}</Alert>
          )}

          <DialogFooter className="gap-2 sm:gap-0">
            <Button type="button" variant="outline" disabled={busy} onClick={onCancel}>Cancel</Button>
            {lockConflict
              ? <Button type="button" variant="danger" loading={busy} onClick={onRetry}>Try again</Button>
              : <Button type="submit" variant="danger" loading={busy} disabled={!canConfirm}>
                Turn off {total} and save
              </Button>}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
