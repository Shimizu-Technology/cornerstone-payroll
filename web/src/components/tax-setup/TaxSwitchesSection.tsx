import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { CircleCheck, CircleX, Power } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { formatGuamDateTime } from '@/lib/utils';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { ApiError } from '@/services/api';
import {
  TAX_SWITCH_REASON_MAX_LENGTH, taxPracticeAdminApi, type TaxPracticeSwitch, type TaxSwitchStatus, type TaxSwitchTransition,
} from '@/services/tax-practice-admin';
import { PortalAddressSection } from './PortalAddressSection';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import { readStepUpResponse, stepUpThrownMessage } from './stepUp';

const CLIENT_PORTAL_KEY = 'org.tax_practice.client_portal';

/** What each switch does, and what turning it off means. */
const SWITCH_COPY: Record<string, { what: string; off: string }> = {
  'org.tax_practice.workspace': {
    what: 'Opens the Tax Practice workspace for staff with Tax access: clients, returns, documents and consents.',
    off: 'Staff can no longer open Tax Practice. Every tax record is kept and nothing is deleted.',
  },
  'org.tax_practice.client_portal': {
    what: 'Lets your tax clients sign in to see their returns and documents, and sign consents.',
    off: 'Tax clients can no longer sign in. Their records and documents are kept.',
  },
  'org.tax_practice.public_intake': {
    what: 'Lets new clients send their tax information through your public intake form.',
    off: 'The public intake form stops accepting new submissions. Submissions already received are kept.',
  },
};

function statusBadge(item: TaxPracticeSwitch): ReactElement {
  if (item.on) return <Badge variant="success">On</Badge>;
  if (!item.permitted) return <Badge>Not in package</Badge>;
  if (!item.ready) return <Badge variant="warning">Off · checks pending</Badge>;
  return <Badge variant="info">Ready to turn on</Badge>;
}

function failureFor(status: number, code: string | undefined, message: string, label: string): { message: string; reload: boolean } {
  if (status === 409 || code === 'switch_conflict') {
    return { message: `${label} changed since this page loaded, so nothing was saved. The switches were reloaded; try again.`, reload: true };
  }
  if (code === 'organization_module_not_ready') return { message: `${message} Nothing was changed.`, reload: true };
  if (code === 'module_not_entitled') return { message: `${label} isn’t in this organization’s package. A platform administrator can add it.`, reload: true };
  return { message: /Nothing was/.test(message) ? message : `${message} Nothing was changed.`, reload: false };
}

function SwitchCard({ item, organizationId, onChanged, children }: { item: TaxPracticeSwitch; organizationId: number; onChanged: (status: TaxSwitchStatus | null, message: string) => void; children?: ReactNode }): ReactElement {
  const copy = SWITCH_COPY[item.key] ?? { what: '', off: '' };
  const reasonId = useId();
  // Sign in as: a firm switch isn't turned on or off as someone else (the server refuses it).
  const supportSession = useSupportSession();
  const [turningOff, setTurningOff] = useState(false);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<string>();
  const running = useRef(false);
  const sendOn = useOptionalStepUpRequest(useCallback((token: string, transition: TaxSwitchTransition) =>
    taxPracticeAdminApi.sendSwitchWithToken(token, organizationId, item.key, transition), [organizationId, item.key]), { notifyMfaRequired: false });

  async function guarded(task: () => Promise<void>): Promise<void> {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    setFailure(undefined);
    try {
      await task();
    } finally {
      running.current = false;
      setBusy(false);
    }
  }

  const turnOn = () => guarded(async () => {
    try {
      const response = await sendOn({ on: true, expected_id: item.expected_id, checks: {} });
      const result = await readStepUpResponse<TaxSwitchStatus>(response, `${item.label} couldn’t be turned on.`);
      if (result.ok) {
        onChanged(result.body, `${item.label} is on.`);
        return;
      }
      const outcome = failureFor(result.failure.status, result.failure.code, result.failure.message, item.label);
      setFailure(outcome.message);
      if (outcome.reload) onChanged(null, '');
    } catch (error) {
      setFailure(stepUpThrownMessage(error, `${item.label} couldn’t be turned on. Reload to see where it stands.`));
    }
  });

  const turnOff = (event: FormEvent) => {
    event.preventDefault();
    const trimmed = reason.trim();
    if (!trimmed) {
      setFailure('Enter why you’re turning it off. It’s kept in the switch history.');
      return;
    }
    void guarded(async () => {
      try {
        const status = await taxPracticeAdminApi.turnOff(organizationId, item.key, item.expected_id, trimmed);
        setTurningOff(false);
        setReason('');
        onChanged(status, `${item.label} is off.`);
      } catch (error) {
        const data = error instanceof ApiError && error.data && typeof error.data === 'object' ? error.data as { code?: string } : {};
        const outcome = failureFor(error instanceof ApiError ? error.status : 0, data.code, error instanceof Error ? error.message : 'It couldn’t be turned off.', item.label);
        setFailure(outcome.message);
        if (outcome.reload) onChanged(null, '');
      }
    });
  };

  const failing = item.readiness_checks.filter((check) => check.status === 'failed');

  return (
    <article aria-labelledby={`${reasonId}-title`} className="rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <h3 id={`${reasonId}-title`} className="flex flex-wrap items-center gap-2 text-base font-bold text-neutral-950">{item.label}{statusBadge(item)}</h3>
          <p className="mt-1 text-sm leading-6 text-neutral-600">{copy.what}</p>
          {item.on && item.turned_on_at && (
            <p className="mt-1 text-xs text-neutral-600">Turned on {formatGuamDateTime(item.turned_on_at, { second: undefined })}{item.turned_on_by ? ` by ${item.turned_on_by}` : ''}.</p>
          )}
        </div>
        {supportSession ? null : item.on ? (
          !turningOff && <Button type="button" variant="outline" onClick={() => { setFailure(undefined); setTurningOff(true); }}>Turn off</Button>
        ) : (
          <Button type="button" disabled={!item.permitted || !item.ready} loading={busy} onClick={() => { void turnOn(); }}>
            <Power aria-hidden="true" className="mr-2 h-4 w-4" />Turn on
          </Button>
        )}
      </div>

      {!item.on && item.permitted && (
        <ul className="mt-4 space-y-2" aria-label={`Readiness checks for ${item.label}`}>
          {item.readiness_checks.map((check) => (
            <li key={check.key} className="flex gap-2 text-sm">
              {check.status === 'passed'
                ? <CircleCheck aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-success-700" />
                : <CircleX aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-danger-700" />}
              <span>
                <span className="font-semibold text-neutral-900">{check.label}</span>
                {check.detail.replace(/\.$/, '') !== check.label && <span className="block text-neutral-600">{check.detail}</span>}
              </span>
            </li>
          ))}
        </ul>
      )}
      {!item.on && item.permitted && failing.length > 0 && (
        <p className="mt-3 text-sm text-neutral-700">It turns on once every check passes. Turning it on asks you to confirm it’s you.</p>
      )}
      {!item.permitted && item.activation_blocker && <p className="mt-3 text-sm text-neutral-700">{item.activation_blocker}</p>}

      {item.permitted && children}

      {turningOff && (
        <form noValidate onSubmit={turnOff} className="mt-4 space-y-3 rounded-xl border border-warning-200 bg-warning-50 p-3">
          <p className="text-sm text-warning-950">{copy.off}</p>
          <div className="space-y-1.5">
            <label htmlFor={reasonId} className={FIELD_LABEL}>Reason for turning off</label>
            <Textarea id={reasonId} rows={2} maxLength={TAX_SWITCH_REASON_MAX_LENGTH} value={reason} onChange={(event) => setReason(event.target.value)} />
          </div>
          <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
            <Button type="button" variant="ghost" disabled={busy} onClick={() => { setTurningOff(false); setFailure(undefined); }}>Keep it on</Button>
            <Button type="submit" variant="danger" loading={busy}>Turn off {item.label}</Button>
          </div>
        </form>
      )}

      {failure && <Alert tone="error" className="mt-3">{failure}</Alert>}

      {item.history.length > 0 && (
        <details className="mt-3 text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Change history</summary>
          <ul className="space-y-1.5 pb-1">
            {item.history.map((change) => (
              <li key={`${change.id}-${change.on ? 'on' : 'off'}`} className="text-neutral-700">
                {change.on ? 'Turned on' : 'Turned off'} {formatGuamDateTime(change.at, { second: undefined })}{change.by ? ` by ${change.by}` : ''}
                {change.reason ? ` · ${change.reason}` : ''}
              </li>
            ))}
          </ul>
        </details>
      )}
    </article>
  );
}

/** The three Tax Practice switches, shown only when the organization's package includes Tax Practice (or it's a demo). */
interface TaxSwitchesSectionProps {
  organizationId: number;
  /** Whether the organization has Tax switches at all (a demo, or Tax Practice in its package). */
  onLoaded?: (available: boolean) => void;
  /** After a switch changes, so the admin's own navigation can catch up. */
  onSwitched?: () => void;
}

export function TaxSwitchesSection({ organizationId, onLoaded, onSwitched }: TaxSwitchesSectionProps): ReactElement {
  const [status, setStatus] = useState<TaxSwitchStatus>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [saved, setSaved] = useState<string>();
  const supportSession = useSupportSession();

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    taxPracticeAdminApi.switches(organizationId, controller.signal)
      .then((next) => {
        setStatus(next);
        onLoaded?.(next.module_switches.length > 0);
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setLoadError(error instanceof ApiError && (error.status === 403 || error.status === 404)
          ? 'Tax Practice switches aren’t available to your login for this organization.'
          : 'The Tax Practice switches couldn’t be loaded. Check your connection and try again.');
      });
    return () => controller.abort();
    // The callbacks are notifications only; a new one never reloads the switches.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [organizationId, attempt]);

  const onChanged = (next: TaxSwitchStatus | null, message: string) => {
    if (next) {
      setStatus({ ...next, module_switches: next.module_switches.filter((item) => item.key.startsWith('org.tax_practice.')) });
      onSwitched?.();
    } else {
      setAttempt((value) => value + 1);
    }
    setSaved(message || undefined);
  };

  return (
    <section aria-labelledby="tax-switches-title" className="space-y-3">
      <div>
        <h2 id="tax-switches-title" className="text-lg font-bold text-neutral-950">Switches</h2>
        <p className="text-sm text-neutral-600">Each part of Tax Practice turns on separately, and only after its readiness checks pass.</p>
      </div>
      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !status ? <WorkspaceLoader label="Loading Tax Practice switches" minHeightClassName="min-h-40" /> : status.module_switches.length === 0 ? (
        <Alert tone="info">Tax Practice isn’t part of this organization’s package, so there’s nothing to turn on. A platform administrator can add it.</Alert>
      ) : (
        <div className="space-y-3">
          {supportSession && <SupportSessionNote />}
          {status.module_switches.map((item) => (
            <SwitchCard key={item.key} item={item} organizationId={organizationId} onChanged={onChanged}>
              {item.key === CLIENT_PORTAL_KEY && (
                <PortalAddressSection organizationId={organizationId} clientPortalActive={item.on} onSaved={(message) => onChanged(null, message)} />
              )}
            </SwitchCard>
          ))}
        </div>
      )}
    </section>
  );
}

