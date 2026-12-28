import { useCallback, useEffect, useId, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { CircleCheck, CircleX, Power, TriangleAlert } from 'lucide-react';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { formatGuamDateTime } from '@/lib/utils';
import { websiteErrorCode, websiteErrorMessage } from '@/lib/website-admin';
import { moduleSwitchesApi } from '@/services/module-switches';
import { ORGANIZATION_SWITCH_REASON_MAX_LENGTH, organizationModuleSwitchesApi } from '@/services/organization-module-switches';
import type { WebsiteDomain, WebsiteScope } from '@/services/website-admin';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';

const ORG_KEY = 'org.website.publishing';
const COMPANY_KEY = 'company.website.publishing';

interface SwitchView {
  on: boolean;
  /** The ID each change must name, so two admins can't undo each other unseen. */
  expectedId: number | null;
  turnedOnAt: string | null;
  readiness: { key: string; label: string; status: 'passed' | 'failed'; detail?: string }[];
  blocker: string | null;
  history: { id: number; on: boolean; at: string | null; by: string | null; reason?: string | null }[];
}

async function loadSwitch(scope: WebsiteScope, signal: AbortSignal): Promise<SwitchView | null> {
  if (scope.kind === 'organization') {
    const status = await organizationModuleSwitchesApi.get(scope.organizationId, signal);
    const item = status.module_switches.find((entry) => entry.key === ORG_KEY);
    return item ? {
      on: item.on, expectedId: item.expected_id, turnedOnAt: item.turned_on_at, readiness: item.readiness_checks,
      // Failing checks are listed one by one; only a plan refusal needs its own line.
      blocker: item.permitted ? null : item.activation_blocker ?? 'Website isn’t part of this plan.', history: item.history,
    } : null;
  }
  const status = await moduleSwitchesApi.get(scope.companyId, signal);
  const item = status.modules.find((entry) => entry.key === COMPANY_KEY);
  // As for the firm switch: once company.website leaves the plan, turning on is refused, so say so instead of offering it.
  const notInPlan = item?.combined_status === 'not_in_plan';
  return item ? {
    on: item.on, expectedId: item.latest_id, turnedOnAt: item.on ? item.history.find((change) => change.on)?.at ?? null : null,
    readiness: [],
    blocker: notInPlan ? item.activation_blocker ?? 'Website isn’t part of this company’s plan.' : item.activation_blocker,
    history: item.history,
  } : null;
}

async function sendChange(scope: WebsiteScope, view: SwitchView, on: boolean, reason: string): Promise<void> {
  if (scope.kind === 'organization') {
    await organizationModuleSwitchesApi.update(scope.organizationId, ORG_KEY, on
      ? { on: true, expected_id: view.expectedId, checks: {} }
      : { on: false, expected_id: view.expectedId, reason });
  } else {
    await moduleSwitchesApi.update(scope.companyId, on
      ? { key: COMPANY_KEY, expected_id: view.expectedId, on: true, checks: {}, catch_up_from: null }
      : { key: COMPANY_KEY, expected_id: view.expectedId, on: false, reason });
  }
}

interface WebsitePublishingSwitchProps {
  scope: WebsiteScope;
  /** The publishing state the website overview reports (all that a company login without switch access sees). */
  publishingOn: boolean;
  /** Whether this login may turn publishing on and off. */
  canManage: boolean;
  domains: WebsiteDomain[];
  domainsHref: string;
  onChanged: (message: string) => void;
}

/**
 * Website publishing on or off for this firm or company. Turning it off takes
 * the site offline and disconnects its domains at once, so it asks why and
 * says which DNS records to delete afterwards.
 */
export function WebsitePublishingSwitch({ scope, publishingOn, canManage, domains, domainsHref, onChanged }: WebsitePublishingSwitchProps): ReactElement {
  const ids = useId();
  // Sign in as: the publishing switch isn't turned on or off as someone else (the server refuses it).
  const supportSession = useSupportSession();
  const [view, setView] = useState<SwitchView | null>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [turningOff, setTurningOff] = useState(false);
  const [reason, setReason] = useState('');
  const [failure, setFailure] = useState<string>();
  const [busy, runSingle] = useSingleFlight();
  const label = scope.kind === 'organization' ? 'Website publishing' : 'Company website publishing';
  const connected = domains.filter((domain) => domain.dns_status !== 'removed' && domain.dns_status !== 'expired');

  useEffect(() => {
    if (!canManage) return undefined;
    const controller = new AbortController();
    setLoadError(undefined);
    loadSwitch(scope, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setView(next); })
      .catch(() => { if (!controller.signal.aborted) setLoadError('The publishing switch couldn’t be loaded. Check your connection and try again.'); });
    return () => controller.abort();
  }, [scope, canManage, attempt]);

  const reload = useCallback(() => setAttempt((value) => value + 1), []);
  const on = view ? view.on : publishingOn;

  const change = (next: boolean, event?: FormEvent) => {
    event?.preventDefault();
    if (!view) return;
    const trimmed = reason.trim();
    if (!next && !trimmed) {
      setFailure('Enter why you’re turning publishing off. It’s kept in the switch history.');
      return;
    }
    void runSingle(async () => {
      setFailure(undefined);
      try {
        await sendChange(scope, view, next, trimmed);
        setTurningOff(false);
        setReason('');
        reload();
        onChanged(next ? `${label} is on. You can publish now.` : `${label} is off. The site is being taken offline.`);
      } catch (error) {
        const code = websiteErrorCode(error);
        if (code === 'switch_conflict' || (error instanceof Error && /changed since/i.test(error.message))) {
          setFailure('Publishing changed since this page loaded, so nothing was saved. The switch was reloaded; try again.');
          reload();
        } else {
          setFailure(websiteErrorMessage(error, next ? 'Publishing couldn’t be turned on.' : 'Publishing couldn’t be turned off.'));
        }
      }
    });
  };

  const readiness = view?.readiness ?? [];
  const canTurnOn = Boolean(view && !view.on && !view.blocker && readiness.every((check) => check.status === 'passed'));

  return (
    <section aria-labelledby={`${ids}-title`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <h3 id={`${ids}-title`} className="flex flex-wrap items-center gap-2 text-base font-bold text-neutral-950">
            Publishing{on ? <Badge variant="success">On</Badge> : <Badge>Off</Badge>}
          </h3>
          <p className="mt-1 text-sm leading-6 text-neutral-600">
            While publishing is on you can put the site online, roll back to an earlier version, and connect your own domain.
          </p>
          {view?.on && view.turnedOnAt && <p className="mt-1 text-xs text-neutral-600">Turned on {formatGuamDateTime(view.turnedOnAt, { second: undefined })} (Guam time).</p>}
        </div>
        {canManage && view && !supportSession && (view.on
          ? !turningOff && <Button type="button" variant="outline" onClick={() => { setFailure(undefined); setTurningOff(true); }}>Turn off</Button>
          : (
            <Button type="button" disabled={!canTurnOn} loading={busy} onClick={() => change(true)}>
              <Power aria-hidden="true" className="mr-2 h-4 w-4" />Turn on
            </Button>
          ))}
      </div>

      {canManage && view && supportSession && <SupportSessionNote />}
      {!canManage && (
        <p className="text-sm text-neutral-700">
          {scope.kind === 'company' ? 'Your payroll firm turns website publishing on and off.' : 'An organization administrator turns website publishing on and off.'}
        </p>
      )}
      {canManage && view === undefined && !loadError && <p role="status" className="text-sm text-neutral-600">Loading the publishing switch…</p>}
      {canManage && view === null && <Alert tone="info">Publishing isn’t available here yet. Ask a platform administrator.</Alert>}
      {loadError && (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={reload}>Try again</Button>
        </Alert>
      )}

      {view && !view.on && (readiness.length > 0 || view.blocker) && (
        <div>
          <h4 className="text-sm font-semibold text-neutral-900">Before it can be turned on</h4>
          <ul className="mt-2 space-y-2" aria-label="Readiness checks for publishing">
            {readiness.map((check) => (
              <li key={check.key} className="flex gap-2 text-sm">
                {check.status === 'passed'
                  ? <CircleCheck aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-success-700" />
                  : <CircleX aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0 text-danger-700" />}
                <span className="min-w-0">
                  <span className="font-semibold text-neutral-900">{check.label}</span>
                  <span className="sr-only">{check.status === 'passed' ? ' (passed)' : ' (not passed)'}</span>
                  {check.detail && check.detail.replace(/\.$/, '') !== check.label && <span className="block text-neutral-600">{check.detail}</span>}
                </span>
              </li>
            ))}
          </ul>
          {view.blocker && <p className="mt-2 text-sm text-neutral-700">{view.blocker}</p>}
        </div>
      )}

      {turningOff && view && (
        <form noValidate onSubmit={(event) => change(false, event)} className="space-y-3 rounded-xl border border-warning-200 bg-warning-50 p-3">
          <p className="flex gap-2 text-sm text-warning-950">
            <TriangleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
            <span>Turning publishing off takes the site offline within minutes. Your own domains stop showing it and the website forms stop accepting messages. Pages, leads and release history are kept.</span>
          </p>
          {connected.length > 0 && (
            <div className="text-sm text-warning-950" data-testid="website-teardown-domains">
              <p className="font-semibold">Then delete the DNS records for these domains at your DNS provider, so nobody else can point them at their own site:</p>
              <ul className="mt-1 list-disc pl-5">{connected.map((domain) => <li key={domain.id} className="break-all">{domain.hostname}</li>)}</ul>
              <Link to={domainsHref} className="mt-1 inline-flex min-h-11 items-center font-semibold text-primary-800 underline-offset-4 hover:underline">See which records to delete</Link>
            </div>
          )}
          <div className="space-y-1.5">
            <label htmlFor={`${ids}-reason`} className={FIELD_LABEL}>Reason for turning off</label>
            <Textarea id={`${ids}-reason`} rows={2} maxLength={ORGANIZATION_SWITCH_REASON_MAX_LENGTH} value={reason} onChange={(event) => setReason(event.target.value)} />
          </div>
          <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
            <Button type="button" variant="ghost" disabled={busy} onClick={() => { setTurningOff(false); setFailure(undefined); }}>Keep it on</Button>
            <Button type="submit" variant="danger" loading={busy}>Turn off publishing</Button>
          </div>
        </form>
      )}

      {failure && <Alert tone="error">{failure}</Alert>}

      {view && view.history.length > 0 && (
        <details className="text-sm">
          <summary className="min-h-11 cursor-pointer py-2.5 font-semibold text-neutral-800">Change history</summary>
          <ul className="space-y-1.5 pb-1">
            {view.history.map((item) => (
              <li key={`${item.id}-${item.on ? 'on' : 'off'}`} className="break-words text-neutral-700">
                {item.on ? 'Turned on' : 'Turned off'} {formatGuamDateTime(item.at, { second: undefined })}{item.by ? ` by ${item.by}` : ''}{item.reason ? ` · ${item.reason}` : ''}
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}
