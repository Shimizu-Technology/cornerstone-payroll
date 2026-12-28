import { useCallback, useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { CheckCircle2, CircleAlert, Info, ShieldCheck } from 'lucide-react';
import { Link } from 'react-router';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { FIRM_WEBSITE_PATH } from '@/lib/routes';
import { formatGuamDateTime } from '@/lib/utils';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { STEP_UP_INCOMPLETE_MESSAGE } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import {
  ORGANIZATION_SWITCH_REASON_MAX_LENGTH, organizationModuleSwitchesApi,
  type OrganizationModuleSwitch, type OrganizationModuleSwitchStatus, type OrganizationSwitchTransition,
} from '@/services/organization-module-switches';
import { moduleLabel } from '@/services/platform-entitlements';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import type { OrganizationPanelProps } from './access';

/** What each switch does, and what turning it off means, in plain English. */
const SWITCH_COPY: Record<string, { what: string; off: string }> = {
  'org.firm_ops.enabled': {
    what: 'Turns on the firm’s operational workflows for every client, starting with the close-out checklist added to each pay run.',
    off: 'New pay runs stop getting the firm’s close-out checklist. Checklists already on pay runs, and every firm record, stay as they are.',
  },
  'org.tax_staff_shared_login': {
    what: 'Lets staff with a Tax access grant sign in to the tax practice with their payroll login.',
    off: 'Staff can no longer sign in to the tax practice with their payroll login. Their Tax access grants are kept, and nothing is deleted.',
  },
  'org.website.publishing': {
    what: 'Lets the firm publish its website and connect its own domain. Pages, publishing and domains are managed in Firm website.',
    off: 'The firm’s website goes offline, its own domains stop showing it, and its forms stop accepting messages. Pages and leads are kept. Delete the domain’s DNS records afterwards.',
  },
};
const PLAN_REVOKED = 'plan_revoked';

/** The cascade records "plan_revoked: <reason>"; show it as a sentence. */
function offReason(reason: string): string {
  if (!reason.startsWith(PLAN_REVOKED)) return reason;
  const detail = reason.slice(PLAN_REVOKED.length).replace(/^[:\s-]+/, '').trim();
  return detail ? `Turned off by a package change: ${detail}` : 'Turned off by a package change.';
}

const guamTime = (at: string | null) => formatGuamDateTime(at, { second: undefined });

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === 'object' ? value as Record<string, unknown> : {};
}

interface SwitchFailure { message: string; reload: boolean }

/** A refused switch change (status and JSON body) as what happened and what to do next. */
function switchFailure(status: number, body: unknown, label: string): SwitchFailure {
  const data = record(body);
  const code = typeof data.code === 'string' ? data.code : undefined;
  const server = typeof data.error === 'string' && data.error.trim() ? data.error : undefined;
  if (status === 409 || code === 'switch_conflict') {
    return { message: `${label} changed since this page loaded, so nothing was saved. Reload the switches and try again.`, reload: true };
  }
  if (status === 403) {
    if (record(data.clerk_error).reason === 'reverification-error') return { message: STEP_UP_INCOMPLETE_MESSAGE, reload: false };
    if (code === 'module_not_entitled') {
      return { message: `${label} isn’t in the organization’s package, so it can’t be turned on. A platform administrator can add it.`, reload: true };
    }
    if (code === 'contained_company_restricted') {
      return { message: 'A demo or practice company is selected, so organization changes are turned off. Switch to a live client, then try again.', reload: false };
    }
    if (code === 'view_as_forbidden') return { message: 'Support views can’t change organization switches. Nothing was changed.', reload: false };
    if (code === 'mfa_enrollment_required' || code === 'mfa_required') {
      return { message: `${server ?? `Set up two-step sign-in on your own account before turning on ${label}.`} Nothing was changed.`, reload: false };
    }
    return { message: server ?? 'Your login isn’t allowed to change organization switches. Nothing was changed.', reload: false };
  }
  if (status === 422 && code === 'organization_module_not_ready') {
    return { message: `${server ?? 'A readiness check failed.'} Nothing was changed.`, reload: true };
  }
  if (status === 401) return { message: 'Your sign-in has ended, so nothing was saved. Sign in again, then try again.', reload: false };
  if (status === 429) return { message: 'Too many tries in a short time, so nothing was saved. Wait a minute, then try again.', reload: false };
  if (status === 503) return { message: `${server ?? 'Payroll is briefly paused for maintenance.'} Nothing was saved. Try again in a few minutes.`, reload: false };
  if (status === 422 || status === 404) return { message: server ?? 'The switch could not be changed. Check the form and try again.', reload: false };
  return { message: 'Payroll couldn’t confirm whether the switch changed. Reload the switches to see where it stands before trying again.', reload: true };
}

/** A refused read in plain English, and whether trying again could help (as on the package tab). */
function switchesLoadFailure(problem: unknown): { message: string; retry: boolean } {
  if (problem instanceof ApiError) {
    if (problem.status === 401) return { message: 'Your sign-in has ended. Sign in again to see the organization switches.', retry: false };
    if (problem.status === 403 || problem.status === 404) {
      return { message: 'Organization switches aren’t available to your login. An organization admin or platform administrator can review them.', retry: false };
    }
    if (problem.status === 409 && problem.message) return { message: problem.message, retry: true };
    if (problem.status === 429) return { message: 'Too many tries in a short time. Wait a minute, then try again.', retry: true };
  }
  return { message: 'Organization switches could not be loaded. Check your connection and try again.', retry: true };
}

function StatusBadge({ item }: { item: OrganizationModuleSwitch }) {
  if (item.on) return <Badge variant="success">On</Badge>;
  if (!item.permitted) return <Badge variant="default">Not in package</Badge>;
  if (!item.ready) return <Badge variant="warning">Off · checks pending</Badge>;
  return <Badge variant="info">Ready to turn on</Badge>;
}

function roleExplanation(role: OrganizationPanelProps['access']['role']): string {
  return role === 'admin'
    ? 'Organization switches affect every client in the firm, so only organization admins and platform administrators can see and change them. Ask an organization admin if one needs to change.'
    : 'Only organization admins and platform administrators can see and change organization switches.';
}

export function OrganizationSwitchesPanel({ access }: OrganizationPanelProps) {
  const { organizationId } = access;
  // Sign in as: firm switches (shared Tax login and the rest) are read only here; the server refuses a change.
  const supportSession = useSupportSession();
  const canManage = access.canManageSwitches && !supportSession;
  const [status, setStatus] = useState<OrganizationModuleSwitchStatus>();
  const [loadError, setLoadError] = useState<{ message: string; retry: boolean }>();
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<string>();
  // Losing management (a demo or practice client selected) closes any open switch form.
  useEffect(() => { if (!canManage) setEditing(undefined); }, [canManage]);
  const [saving, setSaving] = useState(false);
  const [failure, setFailure] = useState<SwitchFailure>();
  const [saved, setSaved] = useState<{ key: string; message: string }>();
  const mounted = useRef(true);
  const sendWithStepUp = useOptionalStepUpRequest(useCallback((token: string, key: string, transition: OrganizationSwitchTransition) =>
    organizationModuleSwitchesApi.sendWithToken(token, organizationId, key, transition), [organizationId]), { notifyMfaRequired: false });

  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  useEffect(() => {
    if (!access.canReadSwitches) return;
    const controller = new AbortController();
    organizationModuleSwitchesApi.get(organizationId, controller.signal).then(
      (data) => { if (!controller.signal.aborted) setStatus(data); },
      (problem: unknown) => {
        if (!controller.signal.aborted) setLoadError(switchesLoadFailure(problem));
      },
    );
    return () => controller.abort();
  }, [access.canReadSwitches, organizationId, attempt]);

  function reload() {
    setStatus(undefined);
    setLoadError(undefined);
    setEditing(undefined);
    setFailure(undefined);
    setAttempt((value) => value + 1);
  }

  async function change(item: OrganizationModuleSwitch, reason: string) {
    if (saving) return;
    const transition: OrganizationSwitchTransition = item.on
      ? { on: false, expected_id: item.expected_id, reason }
      : { on: true, expected_id: item.expected_id, checks: {}, ...(reason ? { reason } : {}) };
    setSaving(true);
    setFailure(undefined);
    setSaved(undefined);
    try {
      let next: OrganizationModuleSwitchStatus;
      if (transition.on && item.second_factor_required) {
        const response = await sendWithStepUp(item.key, transition);
        const body: unknown = await response.json().catch(() => null);
        if (!response.ok) {
          if (mounted.current) setFailure(switchFailure(response.status, body, item.label));
          return;
        }
        next = body as OrganizationModuleSwitchStatus;
      } else {
        next = await organizationModuleSwitchesApi.update(organizationId, item.key, transition);
      }
      if (!mounted.current) return;
      setStatus(next);
      setEditing(undefined);
      setSaved({ key: item.key, message: `${item.label} turned ${item.on ? 'off' : 'on'}.` });
    } catch (problem) {
      if (!mounted.current) return;
      if (isReverificationCancelledError(problem)) setFailure({ message: 'Sign-in check cancelled. Nothing was changed.', reload: false });
      else if (problem instanceof ApiError) setFailure(switchFailure(problem.status, problem.data ?? { error: problem.message }, item.label));
      else setFailure(switchFailure(0, null, item.label));
    } finally {
      if (mounted.current) setSaving(false);
    }
  }

  if (!access.canReadSwitches) {
    return (
      <Alert tone="info" className="flex gap-3">
        <Info aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
        <span>{access.lock?.kind === 'view_as'
          ? 'Organization switches aren’t available in a support view. End the support view to review them.'
          : roleExplanation(access.role)}</span>
      </Alert>
    );
  }
  if (loadError) {
    return <div className="space-y-3">
      <Alert tone={loadError.retry ? 'error' : 'info'} role="alert">{loadError.message}</Alert>
      {loadError.retry && <Button variant="outline" onClick={reload}>Try again</Button>}
    </div>;
  }
  if (!status) return <WorkspaceLoader label="Loading organization switches" />;

  return (
    <div className="space-y-4">
      {access.canManageSwitches && supportSession && <SupportSessionNote />}
      <p className="text-sm leading-6 text-neutral-600">
        These switches apply to the whole organization{canManage ? ' and change right away' : ''}. The package decides
        what can be turned on; each switch’s checks must pass first. Times are Guam time (ChST).
      </p>
      {status.module_switches.map((item) => (
        <SwitchCard key={item.key} item={item} canManage={canManage} open={canManage && editing === item.key} saving={saving}
          failure={editing === item.key ? failure : undefined} saved={saved?.key === item.key ? saved.message : undefined}
          onToggle={() => { setEditing(editing === item.key ? undefined : item.key); setFailure(undefined); setSaved(undefined); }}
          onSubmit={(reason) => void change(item, reason)} onReload={reload} />
      ))}
    </div>
  );
}

function SwitchCard({ item, canManage, open, saving, failure, saved, onToggle, onSubmit, onReload }: {
  item: OrganizationModuleSwitch; canManage: boolean; open: boolean; saving: boolean; failure?: SwitchFailure; saved?: string;
  onToggle: () => void; onSubmit: (reason: string) => void; onReload: () => void;
}) {
  const [reason, setReason] = useState('');
  const headingId = useId();
  const reasonId = useId();
  const copy = SWITCH_COPY[item.key];
  const advisoryOutside = !item.entitled && item.permitted;
  // Turning off is a kill switch: always offered while on. Turning on needs the package and passing checks.
  const canTurnOn = item.permitted && item.ready;
  const offered = canManage && (item.on || canTurnOn);
  const latest = item.history[0];

  useEffect(() => { if (!open) setReason(''); }, [open]);

  function submit(event: FormEvent) {
    event.preventDefault();
    if (item.on && !reason.trim()) return;
    onSubmit(reason.trim());
  }

  return (
    <Card>
      <CardContent className="space-y-3 pt-4 sm:pt-5">
        <section aria-labelledby={headingId} className="space-y-3">
          <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
            <div className="min-w-0 space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <h3 id={headingId} className="font-semibold text-neutral-950">{item.label}</h3>
                <StatusBadge item={item} />
                {item.second_factor_required && <Badge variant="outline">Sign-in check to turn on</Badge>}
              </div>
              {copy && <p className="text-sm leading-6 text-neutral-700">{copy.what}</p>}
              {/* Only where the Firm website page would open: in the plan, for someone who manages these switches. */}
              {item.key === 'org.website.publishing' && item.entitled && canManage && (
                <Link to={FIRM_WEBSITE_PATH} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline-offset-4 hover:underline">Open Firm website</Link>
              )}
              {item.on && item.turned_on_at && (
                <p className="break-words text-sm text-neutral-600">On since {guamTime(item.turned_on_at)}{item.turned_on_by && ` · ${item.turned_on_by}`}</p>
              )}
              {!item.on && latest && !latest.on && (
                <p className="break-words text-sm text-neutral-600">Turned off {guamTime(latest.at)}{latest.by && ` · ${latest.by}`}</p>
              )}
              {!item.permitted && (
                <p className="text-sm text-neutral-700">
                  Not in the organization’s package, so it can’t be turned on. It needs {moduleLabel(item.owning_module)}; a platform administrator can add it under Organization package.
                </p>
              )}
              {advisoryOutside && (
                <p className="text-sm text-neutral-600">
                  Not in the organization’s package ({moduleLabel(item.owning_module)}). {item.on ? 'It stays on' : 'It can still be turned on'} because the package is advisory.
                </p>
              )}
            </div>
            {offered && (
              <Button type="button" variant="outline" className="w-full flex-none sm:w-32" aria-expanded={open}
                aria-label={open ? `Cancel turning ${item.on ? 'off' : 'on'} ${item.label}` : `Turn ${item.on ? 'off' : 'on'} ${item.label}`} disabled={saving} onClick={onToggle}>
                {open ? 'Cancel' : `Turn ${item.on ? 'off' : 'on'}`}
              </Button>
            )}
          </div>

          {/* In the card, under its button: confirming a change never moves the button just pressed (UI-07). */}
          {saved && <ActionFeedback tone="success" message={saved} />}

          <div>
            <h4 className="text-sm font-semibold text-neutral-900">Readiness checks</h4>
            <ul className="mt-2 space-y-2">
              {item.readiness_checks.map((check) => (
                <li key={check.key} className="flex gap-2 text-sm">
                  {check.status === 'passed'
                    ? <CheckCircle2 aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none text-success-700" />
                    : <CircleAlert aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none text-warning-700" />}
                  <span className="min-w-0">
                    <span className="font-medium text-neutral-900">{check.label}</span>
                    <span className="sr-only">{check.status === 'passed' ? ' (passed)' : ' (not passed)'}</span>
                    <span className="block break-words text-neutral-600">{check.detail}</span>
                  </span>
                </li>
              ))}
            </ul>
          </div>

          {open && (
            <form className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3" aria-label={`Turn ${item.on ? 'off' : 'on'} ${item.label}`} onSubmit={submit}>
              <fieldset disabled={saving} className="min-w-0 space-y-3">
                {item.on
                  ? <p className="text-sm leading-6 text-neutral-700">{copy?.off ?? 'Turning this off takes effect right away. Nothing is deleted.'}</p>
                  : <p className="text-sm leading-6 text-neutral-700">This turns on for the whole organization right away.</p>}
                <div className="space-y-1.5">
                  <label htmlFor={reasonId} className="text-sm font-semibold">{item.on ? 'Reason for turning off' : 'Note (optional)'}</label>
                  <Textarea id={reasonId} required={item.on} maxLength={ORGANIZATION_SWITCH_REASON_MAX_LENGTH} className="text-base" value={reason}
                    onChange={(event) => setReason(event.target.value)} />
                </div>
                {!item.on && item.second_factor_required && (
                  <p className="flex gap-2 text-sm text-neutral-700">
                    <ShieldCheck aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" />
                    You’ll confirm it’s you with your second sign-in step before this turns on.
                  </p>
                )}
                <div className="flex flex-col gap-2 sm:flex-row">
                  <Button type="submit" variant={item.on ? 'danger' : 'primary'} loading={saving} loadingLabel="Saving…"
                    disabled={item.on && !reason.trim()}>
                    {item.on ? `Turn off ${item.label}` : `Turn on ${item.label}`}
                  </Button>
                  {failure?.reload && <Button type="button" variant="outline" onClick={onReload}>Reload switches</Button>}
                </div>
                {/* Below the buttons, so a refusal never moves the button that was just pressed (UI-07). */}
                {failure && <Alert tone="error" role="alert">{failure.message}</Alert>}
              </fieldset>
            </form>
          )}

          {item.history.length > 0 && (
            <details className="text-sm text-neutral-700">
              <summary className="min-h-11 cursor-pointer py-2.5 font-medium sm:min-h-9 sm:py-2">Change history</summary>
              <ol className="space-y-2 pl-4">
                {item.history.map((entry) => (
                  <li key={`${entry.id}-${entry.on}`} className="break-words">
                    <strong>{entry.on ? 'On' : 'Off'}</strong> · {guamTime(entry.at)}{entry.by && ` · ${entry.by}`}
                    {entry.reason && <p>{offReason(entry.reason)}</p>}
                  </li>
                ))}
              </ol>
            </details>
          )}
        </section>
      </CardContent>
    </Card>
  );
}
