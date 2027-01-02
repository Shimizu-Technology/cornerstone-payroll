import { isReverificationCancelledError } from '@clerk/react/errors';
import { ActionFeedback } from '@/components/ui/action-feedback';
import HrOffboardingOptions from '@/components/employees/HrOffboardingOptions';
import { TimekeepingPolicySettingsCard } from '@/components/timekeeping/TimekeepingPolicySettingsCard';
import { useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { Link, useInRouterContext } from 'react-router';
import { ArrowRight } from 'lucide-react';
import { formatISO, parseISO, subDays } from 'date-fns';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { useCompany } from '@/contexts/CompanyContext';
import { announceRemittanceQueueChange } from '@/hooks/useRemittanceQueueAvailability';
import { companyPackagePath, payRunPath } from '@/lib/routes';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus, type Transition, type W4ReadinessCheck } from '@/services/module-switches';
import { moduleLabel } from '@/services/platform-entitlements';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';

const guamTime = new Intl.DateTimeFormat('en-US', {
  timeZone: 'Pacific/Guam', dateStyle: 'medium', timeStyle: 'short',
});
const TERM_LABELS: Record<string, string> = {
  no_earlier_term: 'No earlier term',
  earlier_term_applies: 'Earlier term applies',
};
const catchUpKeys = ['hr.checklists', 'hr.i9_dates', 'hr.new_hire_report'];
const missedTaskLabels: Record<string, string> = {
  'hr.checklists': 'unseeded checklist sources',
  'hr.i9_dates': 'hires or rehires missing paper I-9 tasks',
  'hr.new_hire_report': 'hires or rehires missing Guam new-hire reporting tasks',
};
const displayTime = (at: string) => guamTime.format(new Date(at));
const UPDATE_FAILED = 'The module could not be updated.';
export const MODULES_ANCHOR = 'company-modules';

/** Plan (entitlement) and readiness together, as one state per switch. */
function ModuleStatusBadge({ item, practiceCopy }: { item: CompanyModule; practiceCopy: boolean }) {
  const status = practiceCopy ? undefined : item.combined_status;
  if (!status || status === 'active') return <Badge variant={item.on ? 'success' : 'outline'}>{item.on ? 'On' : 'Off'}</Badge>;
  if (status === 'entitled_ready') return <Badge variant="info">Ready to turn on</Badge>;
  if (status === 'entitled_off_readiness_pending') return item.not_available_yet
    ? <Badge variant="outline">Off · not available yet</Badge> : <Badge variant="warning">Off · checks pending</Badge>;
  return <Badge variant="default">Not in plan</Badge>;
}

/** A client-side link inside the app; a plain link where the card renders outside a router. */
function AppLink({ to, className, children }: { to: string; className: string; children: ReactNode }) {
  return useInRouterContext()
    ? <Link to={to} className={className}>{children}</Link>
    : <a href={to} className={className}>{children}</a>;
}

const PLAN_REVOKED = 'plan_revoked';
/** The cascade records "plan_revoked: <reason>"; show it as a sentence. */
function turnOffReason(reason: string): string {
  if (!reason.startsWith(PLAN_REVOKED)) return reason;
  const detail = reason.slice(PLAN_REVOKED.length).replace(/^[:\s-]+/, '').trim();
  return detail ? `Turned off by a package change: ${detail}` : 'Turned off by a package change.';
}

/** Whose plan decides this switch: the client's, or the organization's (Firm Operations). */
function planOwner(item: CompanyModule): string {
  return item.enforcement_scope === 'organization' ? 'the organization’s plan' : 'this client’s plan';
}

/** Which module(s) would put this switch in the plan, in plain English. */
function neededModules(item: CompanyModule): string {
  return [item.owning_module, ...(item.also_entitled_by ?? [])].filter((key): key is string => Boolean(key))
    .map((key) => moduleLabel(key)).join(' or ');
}

function modulesSummary(status: ModuleSwitchStatus): string {
  if (status.practice_copy) return 'Off in practice copies.';
  const on = status.modules.filter((item) => item.on).map((item) => item.label);
  if (!on.length) return 'None turned on.';
  const named = on.length > 4 ? [...on.slice(0, 3), `${on.length - 3} more`] : on;
  return `On: ${named.join(', ')}.`;
}

export function CompanyModules({ companyId, canManage, supportSessionNote = true, embedded = false, onSummary }: {
  companyId: number; canManage: boolean;
  /** False when the page around it already says why once. */
  supportSessionNote?: boolean;
  /** Inside a section that already has the title, the border and this card's address. */
  embedded?: boolean;
  /** Which modules are on, in one line. */
  onSummary?: (summary: string) => void;
}) {
  const { refreshCompanies } = useCompany();
  // Sign in as: a client's modules (client portal, team access, employee app, phone clock and the
  // rest) aren't turned on or off as someone else; the server refuses it.
  const supportSession = useSupportSession();
  const canSwitch = canManage && !supportSession;
  const [status, setStatus] = useState<ModuleSwitchStatus>();
  const [loadError, setLoadError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<string>();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<{ message: string; conflict: boolean }>();
  const [saved, setSaved] = useState('');
  const [catchUpFrom, setCatchUpFrom] = useState('');
  const [catchUp, setCatchUp] = useState<{ date: string; employees?: number; sources?: number }>();
  const cardRef = useRef<HTMLDivElement>(null);
  // The server shows its enrollment message in the form, so the app-wide
  // sign-in MFA flow stays out of it (two-step sign-in may not be available).
  const sendWithStepUp = useOptionalStepUpRequest((token: string, transition: Transition) =>
    moduleSwitchesApi.sendWithToken(token, companyId, transition), { notifyMfaRequired: false });

  async function turnOnWithStepUp(transition: Transition): Promise<ModuleSwitchStatus> {
    const response = await sendWithStepUp(transition);
    const body: unknown = await response.json().catch(() => null);
    if (!response.ok) throw new ApiError(stepUpErrorMessage(body, UPDATE_FAILED), response.status, undefined, body);
    return body as ModuleSwitchStatus;
  }

  useEffect(() => {
    if (!catchUpFrom || !editing || !catchUpKeys.includes(editing)) return;
    const controller = new AbortController();
    const preview = editing === 'hr.checklists'
      ? moduleSwitchesApi.previewCatchUp(companyId, catchUpFrom, controller.signal)
      : moduleSwitchesApi.previewCatchUp(companyId, catchUpFrom, controller.signal, editing);
    void preview
      .then(data => { if (!controller.signal.aborted) setCatchUp({ date: catchUpFrom, ...data }); })
      .catch(() => { if (!controller.signal.aborted) setCatchUp({ date: catchUpFrom }); });
    return () => controller.abort();
  }, [companyId, catchUpFrom, editing]);

  useEffect(() => {
    const controller = new AbortController();
    void moduleSwitchesApi.get(companyId, controller.signal)
      .then(data => { if (!controller.signal.aborted) setStatus(data); })
      .catch((problem: unknown) => {
        if (!controller.signal.aborted) setLoadError(problem instanceof Error ? problem.message : 'Modules could not be loaded.');
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  // Company package links here by anchor; the card loads after the page, so scroll once it has content.
  const loaded = Boolean(status);
  useEffect(() => {
    if (!embedded && loaded && window.location.hash === `#${MODULES_ANCHOR}`) cardRef.current?.scrollIntoView?.({ block: 'start' });
  }, [embedded, loaded]);

  const summary = status && modulesSummary(status);
  useEffect(() => { if (summary) onSummary?.(summary); }, [summary, onSummary]);

  function reload() {
    setStatus(undefined);
    setCatchUpFrom('');
    setCatchUp(undefined);
    setEditing(undefined);
    setError(undefined);
    setLoadError('');
    setAttempt(value => value + 1);
  }

  async function save(event: FormEvent<HTMLFormElement>, item: CompanyModule) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const options = { key: item.key, expected_id: item.latest_id };
    const readiness = item.remittance_readiness;
    const checks = readiness ? {
      pay_schedule: readiness.schedule_id,
      counting_rule: String(form.get('counting_rule') ?? '').trim(),
      earlier_terms: Object.fromEntries(readiness.recipients.map((recipient, index) => [recipient, String(form.get(`recipient-${index}`))])),
    } : Object.fromEntries(Object.keys(item.required_checks).map(key => [key, String(form.get(key) ?? '').trim()]));
    setSaving(true);
    setError(undefined);
    setSaved('');
    try {
      const transition: Transition = item.on
        ? { ...options, on: false, reason: String(form.get('reason') ?? '').trim() }
        : {
          ...options, on: true,
          checks,
          catch_up_from: String(form.get('catch_up_from') ?? '') || null,
        };
      const updated = transition.on && item.second_factor_required
        ? await turnOnWithStepUp(transition)
        : await moduleSwitchesApi.update(companyId, transition);
      setStatus(updated);
      setEditing(undefined);
      setSaved(`${item.label} turned ${item.on ? 'off' : 'on'}.`);
      // The layout's "Withheld money" answer depends on which clients have the queue.
      announceRemittanceQueueChange();
      // So do the companies list's menu hints, such as Time & shifts after the phone clock.
      void refreshCompanies();
    } catch (problem) {
      if (isReverificationCancelledError(problem)) {
        setError({ message: 'Sign-in check cancelled. Nothing was changed.', conflict: false });
        return;
      }
      setError({
        message: problem instanceof Error ? problem.message : UPDATE_FAILED,
        conflict: problem instanceof ApiError && problem.status === 409,
      });
    } finally {
      setSaving(false);
    }
  }

  const Frame = embedded ? 'div' : Card;
  const Body = embedded ? 'div' : CardContent;
  // The same note under 15 modules reads as 15 problems: say it once, and name the plan on each one it's about.
  const anyOutsidePlan = Boolean(status && !status.practice_copy && status.modules.some((item) => item.advisory === true && item.entitled === false));
  return (
    <Frame id={embedded ? undefined : MODULES_ANCHOR} ref={cardRef} className={embedded ? undefined : 'scroll-mt-24'}>
      <CardHeader className={embedded ? 'border-0 p-0! pb-2!' : 'flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between'}>
        {!embedded && <CardTitle>Modules</CardTitle>}
        <AppLink to={companyPackagePath(companyId)} className="inline-flex min-h-11 items-center gap-1 text-sm font-medium text-primary-700 underline-offset-4 hover:underline sm:min-h-0">
          Company package <ArrowRight aria-hidden="true" className="h-4 w-4" />
        </AppLink>
      </CardHeader>
      <Body className="space-y-3">
        {loadError && <div className="space-y-2">
          <Alert tone="error" role="alert">{loadError}</Alert>
          <Button type="button" variant="outline" onClick={reload}>Retry loading modules</Button>
        </div>}
        {!status && !loadError && <p role="status" className="text-sm text-neutral-600">Loading modules…</p>}
        {status && <>
          {status.practice_copy
            ? <p className="text-sm text-neutral-600">Modules are off in practice copies.</p>
            : <p className="text-sm text-neutral-600">{canSwitch && 'Changes take effect immediately. '}Times shown are Guam time.</p>}
          {anyOutsidePlan && <p className="text-sm text-neutral-700">Modules marked “Not in {status.modules.every((item) => item.enforcement_scope !== 'organization') ? 'this client’s plan' : 'the plan'}” still work, and can be turned on, because the plan isn’t enforced yet.</p>}
          {supportSessionNote && canManage && supportSession && !status.practice_copy && <SupportSessionNote />}
          {saved && <ActionFeedback tone="success" message={saved} />}
          {status.w4_readiness && <section aria-labelledby="w4-readiness-heading" className="rounded-md border border-neutral-200 p-4">
            <h3 id="w4-readiness-heading" className="font-medium">W-4 readiness</h3>
            <div className="mt-3 grid gap-4 lg:grid-cols-2">
              <W4ReadinessList title="Employee self-service" checks={status.w4_readiness.self_service} />
              <W4ReadinessList title="Assisted in-person signing" checks={status.w4_readiness.assisted_in_person} />
            </div>
          </section>}
          <ul className="divide-y divide-neutral-200">
            {status.modules.map(item => {
              const readiness = item.remittance_readiness;
              const latest = item.history[0];
              const open = canSwitch && editing === item.key;
              const needsCatchUpPreview = !item.on && catchUpKeys.includes(item.key) && Boolean(catchUpFrom);
              const blocker = item.activation_blocker || (!item.parent_on && `Turn on ${item.parent_label} first.`);
              // Plan assignment is separate from readiness: a module outside an enforced plan can't turn on whatever its checks say.
              const notInPlan = !status.practice_copy && item.combined_status === 'not_in_plan';
              // Advisory: allowed now, but say so, whether it's off or already on.
              const outsideAdvisoryPlan = !status.practice_copy && item.advisory === true && item.entitled === false;
              const children = status.modules.filter(child => child.on && child.parent_label === item.label);
              return <li key={item.key} className="min-w-0 space-y-2 py-3">
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0 space-y-1">
                    <div className="flex items-start gap-2">
                      <h3 className="min-w-0 font-medium">{item.label}</h3>
                      <ModuleStatusBadge item={item} practiceCopy={status.practice_copy} />
                    </div>
                    {latest && <p className="break-words text-sm text-neutral-600">
                      Turned {latest.on ? 'on' : 'off'} {displayTime(latest.at)}{latest.by && ` by ${latest.by}`}
                    </p>}
                    {item.parent_label && <p className="text-sm text-neutral-600">Requires {item.parent_label}</p>}
                    {item.note && <p className="text-sm text-neutral-600">{item.note}</p>}
                    {item.missed_notifications > 0 && <p className="text-sm text-neutral-600">
                      Missed while on · {item.missed_notifications} skipped {item.missed_notifications === 1 ? 'notification' : 'notifications'}
                    </p>}
                    {!!item.missed_task_sources && <p className="text-sm text-neutral-600">
                      Missed while on · {item.missed_task_sources} {missedTaskLabels[item.key]}
                    </p>}
                    {notInPlan && <p className="text-sm text-neutral-700">
                      Not in {planOwner(item)}, so it can’t be turned on. It needs {neededModules(item)}.{' '}
                      <AppLink to={companyPackagePath(companyId)} className="inline-flex min-h-11 items-center font-medium text-primary-700 underline sm:min-h-0">See company package</AppLink>
                    </p>}
                    {outsideAdvisoryPlan && <p className="text-sm text-neutral-600">
                      Not in {planOwner(item)} ({neededModules(item)}).
                    </p>}
                    {!status.practice_copy && !item.on && blocker && <p className="text-sm text-neutral-600">{blocker}</p>}
                    {!status.practice_copy && !item.on && item.activation_blocker && (item.activation_blocker_runs ?? []).length > 0 && (
                      <ul className="space-y-1 text-sm" aria-label="Pay runs to review">
                        {item.activation_blocker_runs!.map(run => <li key={run.id} className="min-w-0">
                          <AppLink to={payRunPath(companyId, run.id)} className="inline-flex min-h-11 items-center break-words font-medium text-primary-700 underline sm:min-h-0">
                            Review {run.label}
                          </AppLink>
                        </li>)}
                      </ul>
                    )}
                    {!canManage && !status.practice_copy && !item.on && !blocker && !notInPlan && <p className="text-sm text-neutral-600">
                      An admin can turn this on here. Ask one of them.
                    </p>}
                    {!status.practice_copy && item.key === 'hr.policies' && (
                      <p className="text-sm">
                        <AppLink to={`/companies/${companyId}/policies`} className="inline-flex min-h-11 items-center font-medium text-primary-700 underline sm:min-h-0">
                          {item.on || item.history.length > 0 ? 'Open policies & compliance report' : 'Set up policies (not active yet)'}
                        </AppLink>
                      </p>
                    )}
                    {!status.practice_copy && item.key === 'hr.credentials' && (
                      <p className="text-sm">
                        <AppLink to={`/companies/${companyId}/credentials`} className="inline-flex min-h-11 items-center font-medium text-primary-700 underline sm:min-h-0">
                          {item.on || item.history.length > 0 ? 'Open credential types & overview' : 'Set up credential types (not active yet)'}
                        </AppLink>
                      </p>
                    )}
                  </div>
                  {canSwitch && !status.practice_copy && (item.on || (!blocker && !notInPlan)) && <Button type="button" variant="outline"
                    aria-label={`Turn ${item.on ? 'off' : 'on'} ${item.label}`} aria-expanded={open} disabled={saving}
                    onClick={() => { setEditing(open ? undefined : item.key); setError(undefined); setSaved(''); setCatchUpFrom(''); setCatchUp(undefined); }}>
                    Turn {item.on ? 'off' : 'on'}
                  </Button>}
                </div>
                {open && <form className="max-w-xl space-y-3 rounded-lg border border-neutral-200 p-3"
                  aria-label={`Turn ${item.on ? 'off' : 'on'} ${item.label}`} onSubmit={event => void save(event, item)}>
                  <fieldset disabled={saving} className="space-y-3">
                    {item.on ? <>
                      <p className="text-sm text-neutral-700">
                        {item.key === 'hr.w4_summary'
                          ? 'Turning this off hides the W-4 summary. Saved W-4 elections stay unchanged. Nothing is deleted.'
                          : item.key === 'hr.w4_digital'
                            ? 'Saved W-4 elections stay unchanged. Nothing is deleted.'
                            : item.key === 'hr.w4_assisted_signing'
                              ? 'Turning this off stops new assisted in-person W-4 sessions. Saved W-4 signatures and elections stay unchanged. Nothing is deleted.'
                              : item.key === 'hr.w9_digital'
                              ? 'Turning this off hides digital W-9 invites, paper W-9 uploads, and the W-9 review queue. Saved W-9 submissions and contractor tax fields stay unchanged. Nothing is deleted.'
                              : item.key === 'hr.signed_form_uploads'
                                ? 'Turning this off hides signed paper form uploads. Saved uploads stay retained and unchanged. Nothing is deleted.'
                                : item.key === 'timekeeping.phone_clock'
                                  ? 'Turning this off hides the phone clock for employees. Saved punches and shift history stay retained and unchanged. Nothing is deleted.'
                                  : 'Turning this off stops new messages at once. A message that was already being sent (at most one per person) may still arrive.'}
                      </p>
                      {children.length > 0 && <p className="text-sm text-neutral-700">
                        Also turns off {children.map(child => child.label).join(', ')}.
                      </p>}
                      <Input name="reason" label="Reason for turning off" required maxLength={500} />
                    </> : <>
                      {(item.activation_warnings ?? []).map(warning => <Alert key={warning} tone="warning">{warning}</Alert>)}
                      {readiness ? <>
                        <p className="text-sm text-neutral-700">
                          Confirmed {readiness.schedule_frequency} schedule · {readiness.pay_date_rule === 'days_after_period_end'
                            ? (readiness.pay_date_offset_days === 0
                              ? 'paid on period end'
                              : `payday ${readiness.pay_date_offset_days} ${readiness.pay_date_offset_days === 1 ? 'day' : 'days'} after period end`)
                            : '15th and month-end paydays'}
                        </p>
                        {readiness.statutory_cap_warning && <Alert tone="warning">
                          This schedule pays more than seven days after some periods end. Estimates use the earlier wage-due date under §3201.
                        </Alert>}
                        <Input name="counting_rule" label="Calendar-day counting approval" required maxLength={500}
                          helperText="Reference Dafne’s approval and counsel’s guidance." />
                        {readiness.generic_order_recipients.length > 0 && <Alert tone="warning">
                          {readiness.generic_order_recipients.join(', ')} will always need review. Check the deadline on each order.
                        </Alert>}
                        {readiness.recipients.length > 0 && <div className="space-y-2">
                          <p className="text-sm font-medium">Earlier terms for recipients in the last 90 days</p>
                          {readiness.recipients.map((recipient, index) => <label key={recipient} className="block break-words text-sm">
                            {recipient}
                            <select name={`recipient-${index}`} required defaultValue="" className="mt-1 block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-2">
                              <option value="" disabled>Select review result</option>
                              {Object.entries(TERM_LABELS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
                            </select>
                          </label>)}
                        </div>}
                      </> : Object.entries(item.required_checks).map(([key, label]) =>
                        item.key === 'hr.new_hire_report' && key === 'submitter' ?
                          <label className="block text-sm font-medium" key={key}>{label}
                            <select name={key} defaultValue="" required
                              className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
                              <option value="">Choose who submits</option>
                              <option value="Client">Client</option>
                              <option value="Cornerstone">Cornerstone</option>
                            </select>
                          </label> : <Input key={key} name={key} label={label} required maxLength={500} />)}
                      {item.second_factor_required && (
                        <p className="text-sm text-neutral-700">
                          You’ll confirm it’s you with your second sign-in step, such as a text-message code or passkey, before this turns on.
                        </p>
                      )}
                      {item.key === 'hr.credentials' && (
                        <p className="text-sm text-neutral-700">
                          Turning Credentials on activates employee credential tracking and expiry reminders using the configured active credential types.
                        </p>
                      )}
                      {catchUpKeys.includes(item.key) && <Input type="date" name="catch_up_from" label="Catch-up from (optional)"
                        min={formatISO(subDays(parseISO(status.guam_today), 60), { representation: 'date' })}
                        max={status.guam_today} value={catchUpFrom} onChange={event => { setCatchUp(undefined); setCatchUpFrom(event.target.value); }} helperText="Choose a date within the last 60 Guam days." />}
                    </>}
                    {needsCatchUpPreview && <p role="status" className="text-sm text-neutral-700">
                      {!catchUp || catchUp.date !== catchUpFrom ? 'Checking how many checklists to add…'
                        : catchUp.sources === undefined ? 'The preview could not be loaded. Re-enter the date to retry.'
                          : `Adds checklists for ${catchUp.employees} employees across ${catchUp.sources} hires or status changes, including eligible events while the switch was off.`}
                    </p>}
                    {error && <Alert tone="error" role="alert">{error.message}</Alert>}
                    {error?.conflict
                      ? <Button type="button" variant="outline" onClick={reload}>Reload modules</Button>
                      : <Button type="submit" disabled={needsCatchUpPreview && (catchUp?.date !== catchUpFrom || catchUp.sources === undefined)}>{saving ? 'Saving…' : `Confirm turn ${item.on ? 'off' : 'on'}`}</Button>}
                  </fieldset>
                </form>}
                {item.history.length > 0 && <details className="text-sm text-neutral-700">
                  <summary className="min-h-11 cursor-pointer py-2.5 font-medium sm:min-h-9 sm:py-2">Change history</summary>
                  <ol className="space-y-2 pl-4">
                    {item.history.map(change => <li key={`${change.id}-${change.on}`} className="break-words">
                      <strong>{change.on ? 'On' : 'Off'}</strong> · {displayTime(change.at)}{change.by && ` · ${change.by}`}
                      {change.reason && <p>{turnOffReason(change.reason)}</p>}
                      {change.catch_up_from && <p>Catch-up from {formatDate(change.catch_up_from)}</p>}
                      {change.checks?.map(check => <div key={check.key}>
                        <p>{check.label} · {check.result}</p>
                        {Object.entries(check.recipients ?? {}).map(([name, term]) => <p key={name} className="pl-3">
                          {name} · {TERM_LABELS[term]}
                        </p>)}
                      </div>)}
                    </li>)}
                  </ol>
                </details>}
              </li>;
            })}
          </ul>
          {status.modules.some(item => item.key === 'hr.checklists' && item.on) &&
            <HrOffboardingOptions key={companyId} companyId={companyId} />}
          {canManage && !status.practice_copy && status.modules.some(item => item.key === 'timekeeping.phone_clock') &&
            <TimekeepingPolicySettingsCard
              key={`timekeeping-policy-${companyId}`}
              companyId={companyId}
              // Recording or withdrawing the approval changes whether Phone clock can be turned on.
              onWordingApprovalChange={() => setAttempt(value => value + 1)}
            />}
        </>}
      </Body>
    </Frame>
  );
}

function W4ReadinessList({ title, checks }: { title: string; checks: W4ReadinessCheck[] }) {
  return <div>
    <h4 className="text-sm font-semibold">{title}</h4>
    <ul className="mt-2 space-y-2">
      {checks.map(check => <li key={check.key} className="text-sm">
        <div className="flex flex-wrap items-center gap-2">
          <Badge variant={check.status === 'passed' ? 'success' : 'outline'}>
            {check.status === 'passed' ? 'Passed' : 'Blocked'}
          </Badge>
          <span className="font-medium">{check.name}</span>
        </div>
        <p className="mt-1 break-words text-neutral-600">{check.detail}</p>
      </li>)}
    </ul>
  </div>;
}
