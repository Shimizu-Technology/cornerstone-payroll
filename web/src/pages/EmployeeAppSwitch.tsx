import { SHIMIZU_SUPPORT_EMAIL } from '@/lib/payroll-support';
import { formatGuamDateTime } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { companyModulesPath } from '@/lib/routes';
import { useCallback, useEffect, useId, useState, type FormEvent } from 'react';
import { Link } from 'react-router';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { CheckCircle2, ChevronDown, CircleAlert, CircleMinus, Lock, Mail, ShieldAlert, XCircle } from 'lucide-react';
import { HelpContactNudge } from '@/components/employee-app/HelpContactNudge';
import { Header } from '@/components/layout/Header';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { buttonClassName } from '@/components/ui/button-styles';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import {
  employeeAppSwitchApi, switchRequest,
  type EmployeeAppSwitchState, type ReadinessCheck, type SwitchFailure, type SwitchRow,
} from '@/services/employee-app-switch-api';

const SELF_SERVICE_W4 = 'employee_portal.features.w4_requests';
const TAX_FORMS = 'employee_portal.features.tax_forms';
const DELIVERY_CONSENT = 'employee_portal.features.delivery_consent';
const MASTER = 'employee_portal_enabled';
const SUBDOMAIN = 'subdomain_enabled';

// Turning the web address on doesn't set it up: DNS, hosting and sign-in are done by hand,
// and invites wait until the address opens the employee app.
function subdomainSetupNote(host: string | null | undefined): string {
  return `Shimizu Technology also has to set up ${host ?? "the company's web address"} before employees can use it. `
    + "Let Shimizu Technology know when you turn this on. They'll confirm when it's live, usually within a business day. "
    + "Until then, invites and sign-up codes can't go out.";
}

function formatDateTime(value: string | null): string {
  if (!value) return 'Never';
  return formatGuamDateTime(value, { second: undefined });
}

type Mutation = { method: 'PATCH' | 'PUT' | 'DELETE' | 'POST'; suffix: string; body: unknown };
type FailureBody = SwitchFailure & { clerk_error?: { reason?: string } };

// Payroll commits a switch change before it builds the reply, so only a
// refusal that comes before the write (step-up, sign-in, permission, rate
// limit) can promise nothing changed. A server error, timeout or lost
// connection may arrive after the change was saved.
const UNCONFIRMED = "Payroll couldn't confirm whether the change was saved. Choose Check again (or refresh the page) to see the current state before trying again.";

function switchFailureMessage(status: number, body: FailureBody | null): SwitchFailure {
  if (body?.error) return body;
  const error = body?.clerk_error?.reason === 'reverification-error'
    ? "This change needs a fresh sign-in check, and it wasn't completed. Choose the change again and confirm it's you when asked. Nothing was changed."
    : status === 401 ? 'Your sign-in has ended. Sign in again, then make the change. Nothing was changed.'
      : status === 403 ? "Your login isn't allowed to make this change. Nothing was changed."
        : status === 429 ? 'Too many tries in a short time. Wait a minute, then try again. Nothing was changed.'
          : UNCONFIRMED;
  return { ...body, error };
}

export function EmployeeAppSwitch() {
  const { activeCompany } = useCompany();
  if (!activeCompany) return <WorkspaceLoader label="Loading client" />;
  return <CompanySwitch key={activeCompany.id} companyId={activeCompany.id} />;
}

function CompanySwitch({ companyId }: { companyId: number }) {
  const { isSuperAdmin } = useAuth();
  const [state, setState] = useState<EmployeeAppSwitchState | null>(null);
  const [loadError, setLoadError] = useState('');
  const [checking, setChecking] = useState(false);
  const [notice, setNotice] = useState('');
  const [change, setChange] = useState<{ row: SwitchRow; on: boolean } | null>(null);
  const [stopping, setStopping] = useState(false);

  const load = useCallback(async () => {
    setChecking(true);
    try {
      const { data } = await employeeAppSwitchApi.get(companyId);
      setState(data);
      setLoadError('');
    } catch {
      setLoadError('Could not load the employee app switch. Try again.');
    } finally {
      setChecking(false);
    }
  }, [companyId]);

  useEffect(() => { void load(); }, [load]);

  const send = useOptionalStepUpRequest((token: string, mutation: Mutation) =>
    switchRequest(companyId, mutation.method, mutation.suffix, mutation.body)(token));

  // Resolves to null on success, or the server's failure body.
  const mutate = useCallback(async (mutation: Mutation): Promise<SwitchFailure | null> => {
    try {
      const response = await send(mutation);
      const body = await response.json().catch(() => null) as FailureBody | null;
      if (body?.data) setState(body.data);
      if (response.ok) return null;
      return switchFailureMessage(response.status, body);
    } catch (failure) {
      if (isReverificationCancelledError(failure)) return { error: 'Sign-in check cancelled. Nothing was changed.' };
      return { error: UNCONFIRMED };
    }
  }, [send]);

  if (loadError && !state) {
    return (
      <>
        <Header title="Turn employee app on or off" />
        <div className="space-y-3 p-4 sm:p-6 lg:p-8">
          <Alert tone="error">{loadError}</Alert>
          <Button variant="outline" onClick={() => void load()}>Try again</Button>
        </div>
      </>
    );
  }
  if (!state) return <WorkspaceLoader label="Checking readiness" />;

  const checks = [...state.readiness.checks, state.readiness.counsel_checks.terms, state.readiness.counsel_checks.consent, ...(state.readiness.w4_checks ?? [])];
  const master = state.switches.find((item) => item.key === MASTER);
  const taxFormsOn = state.switches.some((item) => item.key === TAX_FORMS && item.on);
  const featureOf = (check: ReadinessCheck): string | null =>
    state.readiness.w4_checks?.includes(check) ? SELF_SERVICE_W4 : check.key === 'consent' ? DELIVERY_CONSENT : null;
  // A check only one optional feature needs isn't a problem while that feature is off.
  const offFeature = (check: ReadinessCheck): string | null => {
    const feature = featureOf(check);
    const row = feature ? state.switches.find((item) => item.key === feature) : undefined;
    return row && !row.on ? row.label : null;
  };
  const names = Object.fromEntries(checks.map((check) => [check.key, checkTitle(check, isNotNeeded(check, offFeature(check)))]));
  const featureByCheck = Object.fromEntries(checks.map((check) => [check.key, featureOf(check)]));
  const inUse = checks.filter((check) => !offFeature(check));
  const failing = inUse.filter((check) => check.status === 'failed').length;
  const passedCount = checks.filter((check) => check.status === 'passed').length;

  return (
    <>
      <Header title="Turn employee app on or off" description="Choose what this company's employees can use on their phones." />
      <div className="mx-auto max-w-5xl space-y-6 p-4 sm:p-6 lg:p-8">
        <p className="max-w-3xl text-sm leading-6 text-neutral-700">
          You can turn anything off at any time. Every change asks for a reason and is kept in the activity history.
        </p>
        {notice && <Alert tone="success">{notice}</Alert>}
        {state.company.demo && (
          <Alert tone="info">
            <strong>Demo company.</strong> If the company data protection check is pending, use the demo early-access option below. Live companies must pass every readiness check.
          </Alert>
        )}

        {master && (
          <ReadinessSummary master={master} checks={inUse} names={names} company={state.company}
            checking={checking} onCheckAgain={() => { setNotice(''); void load(); }} />
        )}

        <Card>
          <CardHeader>
            <CardTitle>Switches</CardTitle>
            <CardDescription>{master?.on ? 'Each part can be turned on or off by itself.' : 'Turn on the employee app first. Then choose the parts employees can use.'}</CardDescription>
          </CardHeader>
          <CardContent>
            <ul className="divide-y divide-neutral-100">
              {state.switches.map((row) => (
                <SwitchItem key={row.key} row={row} names={names} company={state.company}
                  onlyOwnChecks={row.blocked_by.every((key) => featureByCheck[key] === row.key)}
                  masterOn={master?.on ?? false} taxFormsOn={taxFormsOn}
                  onChange={(on) => { setNotice(''); setChange({ row, on }); }} />
              ))}
              {state.stays_off.map((row) => (
                <li key={row.key} className="flex flex-col gap-2 py-4 sm:flex-row sm:items-center sm:justify-between">
                  <div className="min-w-0 pl-4 sm:pl-6">
                    <p className="font-semibold text-neutral-900">{row.label}</p>
                    <p className="text-sm text-neutral-600">{row.description}</p>
                  </div>
                  <Badge variant="outline" className="self-start sm:self-auto"><Lock className="mr-1 h-3.5 w-3.5" aria-hidden="true" />Locked off</Badge>
                </li>
              ))}
            </ul>
          </CardContent>
        </Card>

        <Card>
          <details className="group" open={(master?.on ?? false) && failing > 0}>
            <summary className="cursor-pointer list-none px-4 py-4 sm:px-6 sm:py-5 [&::-webkit-details-marker]:hidden">
              <span className="flex items-center justify-between gap-3">
                <span>
                  <CardTitle>Everything Payroll checks</CardTitle>
                  <CardDescription className="mt-1">
                    {passedCount} of {checks.length} passed{failing > 0 ? `, ${failing} to fix` : ''}. Checked {formatDateTime(state.readiness.checked_at)}.
                  </CardDescription>
                </span>
                <ChevronDown className="h-5 w-5 shrink-0 text-neutral-500 transition-transform group-open:rotate-180" aria-hidden="true" />
              </span>
            </summary>
            <CardContent>
              <ul className="divide-y divide-neutral-100">
                {checks.map((check) => <CheckRow key={check.key} check={check} scope={state.readiness.w4_checks?.includes(check) ? 'Needed for self-service Form W-4' : scopeOf(check.key)}
                  offFeature={offFeature(check)} showDiagnostics={isSuperAdmin} company={state.company} />)}
              </ul>
            </CardContent>
          </details>
        </Card>

        {isSuperAdmin && <ObservedState state={state} />}

        {state.company.demo && <EarlyAccessCard state={state} mutate={mutate} onSaved={setNotice} />}
        {state.company.demo && (
          <Card className="border-danger-200">
            <CardHeader>
              <CardTitle>Stop all demo employee access</CardTitle>
              <CardDescription>
                For a problem with a demo. Turns every demo company's employee app off, ends early access, cancels pending demo invitations, ends demo sign-ins and support views, and stops demo employee emails. Demo data and the activity history stay.
              </CardDescription>
            </CardHeader>
            <CardContent>
              <Button variant="danger" onClick={() => { setNotice(''); setStopping(true); }}>Stop demo employee access</Button>
            </CardContent>
          </Card>
        )}
      </div>

      {change && (
        <ChangeDialog row={change.row} on={change.on} state={state} names={names} mutate={mutate} showDiagnostics={isSuperAdmin}
          onClose={() => setChange(null)}
          onSaved={(message) => { setChange(null); setNotice(message); }} />
      )}
      {stopping && (
        <ReasonDialog title="Stop demo employee access" confirmLabel="Stop demo access" danger
          description="Every demo company's employee app turns off right away. You can turn parts back on later, after the checks pass."
          onClose={() => setStopping(false)}
          onSubmit={async (reason) => {
            const failure = await mutate({ method: 'POST', suffix: '/demo_stop', body: { reason } });
            if (!failure) { setStopping(false); setNotice('Demo employee access stopped.'); }
            return failure?.error ?? null;
          }} />
      )}
    </>
  );
}

type Owner = 'firm' | 'platform';

// Plain names for the server's checks: `label` when it passes, `failLabel`
// when it doesn't. The server's own wording, with its setting names, stays
// under Technical details for whoever fixes it. 'firm' owns only what the firm
// can decide; the web address and the wording have no page a firm can set them on.
const CHECK_COPY: Record<string, { label: string; failLabel: string; owner: Owner; showDetail?: boolean; offLabel?: string; laterNote?: string; turnOnFirst?: string }> = {
  company: { label: 'This is an active client or a demo company', failLabel: "This isn't an active client or a demo company", owner: 'firm' },
  mfa: { label: 'Two-step sign-in is turned on', failLabel: 'Two-step sign-in is off', owner: 'platform' },
  rls_guard: { label: "The employee app reads only this company's records", failLabel: "The employee app's privacy protection isn't on yet", owner: 'platform' },
  rls_database: { label: "The database keeps each company's records apart", failLabel: "The database's privacy protection isn't on yet", owner: 'platform' },
  authorized_parties: { label: 'Sign-in works only from our own web addresses', failLabel: "Sign-in isn't limited to our own web addresses yet", owner: 'platform' },
  subdomain: { label: "The company's web address is set", failLabel: "The company's web address isn't set yet", owner: 'platform' },
  employee_service: { label: "The employee app's server is running", failLabel: "The employee app's server isn't ready", owner: 'platform' },
  terms: { label: 'The employee app terms and privacy notice are ready', failLabel: "The employee app terms and privacy notice aren't ready yet", owner: 'platform', showDetail: true },
  consent: { label: 'The electronic delivery consent wording is ready', failLabel: "The electronic delivery consent wording isn't ready yet", owner: 'platform', showDetail: true, offLabel: 'Electronic delivery consent wording',
    laterNote: 'To use it later, Shimizu Technology adds the approved consent wording first.' },
  // counsel_text has no laterNote: the server's detail also covers a year with no final W-4 edition.
  // offLabel, laterNote and turnOnFirst: the server's details are a mix of instructions and statements.
  w4_digital: { label: 'Digital W-4 is on', failLabel: 'Digital W-4 is off', owner: 'firm', offLabel: 'Digital W-4',
    laterNote: 'To use it later, turn on Digital W-4 for this company in Modules first.', turnOnFirst: "turn on Digital W-4 in Modules first. It's off now." },
  counsel_text: { label: 'Self-service signing text is ready', failLabel: "The self-service signing text isn't ready yet", owner: 'firm', offLabel: 'Self-service signing text' },
  // The position may be ours and not Guam DRT's, so the server's detail always shows which one it is.
  drt_answer: { label: 'Guam DRT answer or in-house position is recorded', failLabel: "The Guam DRT answer or in-house position isn't recorded yet", owner: 'firm', offLabel: 'Guam DRT answer or in-house position',
    laterNote: 'To use it later, your firm records the Guam DRT answer or the in-house position first.' },
  w4_mfa: { label: 'Self-service W-4 requires two-step sign-in', failLabel: 'Two-step sign-in for self-service W-4 is off', owner: 'platform', showDetail: true, offLabel: 'Two-step sign-in for self-service W-4',
    laterNote: 'To use it later, Shimizu Technology turns on two-step sign-in first.' },
};

// Unfinished, but only needed to turn on a feature that's off: not a problem today.
function isNotNeeded(check: ReadinessCheck, offFeature: string | null): boolean {
  return check.status === 'failed' && offFeature !== null;
}

// The checklist and the switches name a check the same way.
function checkTitle(check: ReadinessCheck, notNeeded: boolean): string {
  const copy = CHECK_COPY[check.key];
  if (!copy) return check.name;
  if (notNeeded && copy.offLabel) return copy.offLabel;
  return check.status === 'failed' ? copy.failLabel : copy.label;
}

function OwnerName({ owner }: { owner: Owner }) {
  const firm = useFirmName();
  return <>{owner === 'firm' ? sentenceStart(firm) : 'Shimizu Technology'}</>;
}

function supportLink(company: string, titles: string[]): string {
  const subject = `Employee app setup for ${company}`;
  const body = `Please finish the employee app setup for ${company}:\n\n${titles.map((title) => `- ${title}`).join('\n')}\n`;
  return `mailto:${SHIMIZU_SUPPORT_EMAIL}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(body)}`;
}

/** Opens an email to Shimizu Technology about the setup only they can finish. */
function AskShimizu({ company, titles, children }: { company: string; titles: string[]; children: string }) {
  return <a className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" href={supportLink(company, titles)}>{children}</a>;
}

/** What the firm does about its own item: a page when there is one. */
function FirmNextStep({ checkKey, companyId }: { checkKey: string; companyId: number }) {
  if (checkKey === 'w4_digital') {
    return <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={companyModulesPath(companyId)}>Turn on Digital W-4 in Modules</Link>;
  }
  if (checkKey === 'company') return <>Only an active client or a demo company can use the employee app.</>;
  return <>Email what your firm decided to <a className="inline-block max-w-full break-all underline" href={`mailto:${SHIMIZU_SUPPORT_EMAIL}`}>{SHIMIZU_SUPPORT_EMAIL}</a>.</>;
}

function ReadinessSummary({ master, checks, names, company, checking, onCheckAgain }: {
  master: SwitchRow; checks: ReadinessCheck[]; names: Record<string, string>; company: EmployeeAppSwitchState['company'];
  checking: boolean; onCheckAgain: () => void;
}) {
  const failingKeys = checks.filter((check) => check.status === 'failed').map((check) => check.key);
  const failing = failingKeys.length;
  const blocking = master.blocked_by;
  const ready = master.on || blocking.length === 0;
  // Once the app is on, nothing blocks it, but a failing check still stops the parts that need it.
  const toFinish = master.on ? failingKeys : blocking;
  const titleOf = (key: string) => checks.some((check) => check.key === key && check.status === 'failed')
    ? names[key] : CHECK_COPY[key]?.failLabel ?? names[key] ?? key;
  const ownerOf = (key: string): Owner => CHECK_COPY[key]?.owner ?? 'platform';
  const firmItems = toFinish.filter((key) => ownerOf(key) === 'firm');
  const platformItems = toFinish.filter((key) => ownerOf(key) === 'platform');
  const title = master.on ? 'The employee app is on'
    : ready ? 'Ready to turn on'
      : `Not ready yet: ${blocking.length} ${blocking.length === 1 ? 'thing' : 'things'} to fix`;
  // A waived check doesn't pass, so "every check passes" would overstate it.
  // Only a demo in an early-access window waives the database check; two-step
  // sign-in is waived for every company until it's turned on for everyone.
  const waived = checks.filter((check) => check.status === 'waived');
  const earlyAccess = waived.some((check) => check.key === 'rls_database') ? ' under demo early access (database check waived)' : '';
  const notes = waived.filter((check) => check.key !== 'rls_database')
    .map((check) => check.key === 'mfa' ? "Two-step sign-in isn't required yet." : `${names[check.key] ?? check.key} is waived.`).join(' ');
  const noteText = notes ? ` ${notes}` : '';
  const summary = master.on
    ? failing ? `${failing} ${failing === 1 ? 'check needs' : 'checks need'} attention. Parts that depend on ${failing === 1 ? 'it' : 'them'} can't turn on. See Everything Payroll checks below.`
      : earlyAccess ? `On${earlyAccess}.${noteText}` : notes ? `Every other check passes.${noteText}` : 'Every check passes.'
    // Scoped to the app's own checks: a feature's failing check (consent, say)
    // doesn't block the app and stays listed under Everything Payroll checks.
    : ready ? `${earlyAccess ? `Ready to turn on${earlyAccess}.` : notes ? 'Every other check the employee app needs passes.' : 'Every check the employee app needs passes.'}${noteText} Turn it on under Switches below.`
      : 'Finish these, then come back and turn on the employee app.';
  return (
    <section aria-labelledby="readiness-summary" className={`rounded-xl border p-4 ${ready ? 'border-success-200 bg-success-50' : 'border-warning-200 bg-warning-50'}`}>
      <div className="flex gap-3">
        {ready
          ? <CheckCircle2 className="mt-0.5 h-5 w-5 shrink-0 text-success-700" aria-hidden="true" />
          : <CircleAlert className="mt-0.5 h-5 w-5 shrink-0 text-warning-700" aria-hidden="true" />}
        <div className="min-w-0">
          <h2 id="readiness-summary" className="font-semibold text-neutral-950">{title}</h2>
          <p className="mt-1 text-sm text-neutral-700">{summary}</p>
          {firmItems.length > 0 && (
            <div className="mt-3">
              <h3 className="text-sm font-semibold text-neutral-950"><OwnerName owner="firm" /> does this</h3>
              <ul className="mt-1 space-y-1 text-sm text-neutral-800">
                {firmItems.map((key) => (
                  <li key={key} className="[overflow-wrap:anywhere]">{titleOf(key)}. <FirmNextStep checkKey={key} companyId={company.id} /></li>
                ))}
              </ul>
            </div>
          )}
          {platformItems.length > 0 && (
            <div className="mt-3">
              <h3 className="text-sm font-semibold text-neutral-950">Shimizu Technology does this</h3>
              <ul className="mt-1 list-disc space-y-1 pl-5 text-sm text-neutral-800">
                {platformItems.map((key) => <li key={key} className="[overflow-wrap:anywhere]">{titleOf(key)}</li>)}
              </ul>
            </div>
          )}
          <div className="mt-3 flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
            {platformItems.length > 0 && (
              <a className={buttonClassName({}, 'w-full sm:w-auto')} href={supportLink(company.name, platformItems.map(titleOf))}>
                <Mail className="mr-2 h-4 w-4" aria-hidden="true" />Ask Shimizu Technology to finish this
              </a>
            )}
            <Button variant="outline" className="w-full bg-white sm:w-auto" loading={checking} onClick={onCheckAgain}>Check again</Button>
          </div>
          {platformItems.length > 0 && <p className="mt-2 text-xs text-neutral-600 [overflow-wrap:anywhere]">This opens an email to {SHIMIZU_SUPPORT_EMAIL} with the list filled in.</p>}
        </div>
      </div>
    </section>
  );
}

function scopeOf(key: string): string | null {
  if (key === 'terms') return 'Needed for the employee app';
  if (key === 'consent') return 'Needed for electronic delivery consent';
  return null;
}

// Two-step sign-in is waived for every company while REQUIRE_MFA is off; the
// database check is waived only for a demo under early access.
function waivedLabel(key: string): string {
  return key === 'mfa' ? 'Not required yet' : 'Waived for demo';
}

function hasPlainCheckDetail(check: ReadinessCheck): boolean {
  const copy = CHECK_COPY[check.key];
  return copy?.owner === 'firm' || copy?.showDetail === true || check.status === 'waived';
}

function CheckRow({ check, scope, offFeature, showDiagnostics, company }: {
  check: ReadinessCheck; scope: string | null; offFeature: string | null; showDiagnostics: boolean; company: EmployeeAppSwitchState['company'];
}) {
  const owner = CHECK_COPY[check.key]?.owner ?? 'platform';
  const notNeeded = isNotNeeded(check, offFeature);
  // The firm's own checks and waivers explain themselves in plain words;
  // the platform checks name server settings, so they stay in the details.
  const plainDetail = hasPlainCheckDetail(check);
  const laterNote = notNeeded ? CHECK_COPY[check.key]?.laterNote : undefined;
  const icon = check.status === 'passed'
    ? <CheckCircle2 className="h-5 w-5 text-success-700" aria-hidden="true" />
    : notNeeded
      ? <CircleMinus className="h-5 w-5 text-neutral-500" aria-hidden="true" />
      : check.status === 'waived'
      ? <ShieldAlert className="h-5 w-5 text-warning-700" aria-hidden="true" />
      : <XCircle className="h-5 w-5 text-danger-700" aria-hidden="true" />;
  const label = check.status === 'passed' ? 'Passed' : notNeeded ? 'Not needed' : check.status === 'waived' ? waivedLabel(check.key) : 'Not ready';
  return (
    <li className="flex gap-3 py-3">
      <span className="mt-0.5 shrink-0">{icon}</span>
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-center gap-2">
          <p className="font-medium text-neutral-900 [overflow-wrap:anywhere]">{checkTitle(check, notNeeded)}</p>
          <Badge variant={check.status === 'passed' ? 'success' : notNeeded ? 'default' : check.status === 'waived' ? 'warning' : 'danger'}>{label}</Badge>
        </div>
        {scope && <p className="text-xs font-medium text-neutral-500">{scope}</p>}
        {notNeeded && <p className="mt-1 text-sm text-neutral-700">Not needed while {offFeature} is off.</p>}
        {check.status === 'failed' && !notNeeded && <p className="mt-1 text-xs text-neutral-600"><strong><OwnerName owner={owner} /> does this</strong>.{owner === 'firm' && <> <FirmNextStep checkKey={check.key} companyId={company.id} /></>}</p>}
        {laterNote && <p className="mt-1 text-sm text-neutral-700">{laterNote}</p>}
        {check.detail && plainDetail && !laterNote && <p className="mt-1 text-sm text-neutral-700 [overflow-wrap:anywhere]">{check.detail}</p>}
        {check.status === 'failed' && owner === 'platform' && (
          <p className="text-sm"><AskShimizu company={company.name} titles={[checkTitle(check, notNeeded)]}>Email Shimizu Technology about this</AskShimizu></p>
        )}
        {showDiagnostics && check.status !== 'passed' && check.detail && !plainDetail && (
          <details className="mt-1 text-sm">
            <summary className="cursor-pointer text-neutral-600 hover:text-neutral-900">Technical details</summary>
            <div className="mt-1 space-y-1 rounded-lg bg-neutral-50 p-2 text-neutral-700 [overflow-wrap:anywhere]">
              <p>{check.detail.replace(/REQUIRE_MFA=true/g, 'required two-step sign-in').replace(/RLS_GUARD_MODE=raise/g, 'enforced company data protection')}</p>
            </div>
          </details>
        )}
      </div>
    </li>
  );
}

function ObservedState({ state }: { state: EmployeeAppSwitchState }) {
  const { observed, database } = state.readiness;
  const guard = !observed.reported ? 'No signed answer'
    : observed.rls_guard_mode === 'raise' ? 'Raise (refuses reads without a company)'
      : observed.rls_guard_mode === 'log' ? 'Log only' : 'Off';
  const phase = database.phase === 'enforced' ? 'Enforced'
    : database.phase === 'shadow' ? 'Shadow (policies installed, not enforced)'
      : database.phase === 'partial' ? 'Partly enforced'
        : database.phase === 'bypassed' ? 'Bypassed by the kill switch'
          : database.phase === 'not_installed' ? 'Policies not installed' : 'Unknown';
  const killSwitch = database.kill_switch_bypass === false ? 'Off' : database.kill_switch_bypass ? 'Bypassing' : 'Unknown';
  return (
    <Card>
      <details className="group">
        <summary className="cursor-pointer list-none px-4 py-4 sm:px-6 sm:py-5 [&::-webkit-details-marker]:hidden">
          <span className="flex items-center justify-between gap-3">
            <span>
              <CardTitle>System diagnostics</CardTitle>
              <CardDescription className="mt-1">Check how the employee app and database each keep company data separate.</CardDescription>
            </span>
            <ChevronDown className="h-5 w-5 shrink-0 text-neutral-500 transition-transform group-open:rotate-180" aria-hidden="true" />
          </span>
        </summary>
        <CardContent className="grid gap-4 md:grid-cols-2">
          <section className="rounded-xl border border-neutral-200 p-4" aria-labelledby="observed-service">
            <h3 id="observed-service" className="font-semibold text-neutral-900">Employee service</h3>
            <dl className="mt-2 space-y-2 text-sm">
              <Fact term="Company data protection" value={guard} good={observed.rls_guard_mode === 'raise'} />
              <Fact term="Database role" value={observed.rls_runtime_role_verified ? 'Restricted role verified' : 'Not verified'} good={observed.rls_runtime_role_verified} />
              <Fact term="Health check" value={!observed.health_check_configured ? 'Not set up on Payroll' : observed.answered_health_check ? 'Answered' : 'No answer'} good={observed.answered_health_check} />
              <Fact term="Signed answer" value={observed.verified ? `Verified${observed.revision ? ` (revision ${observed.revision.slice(0, 12)})` : ''}` : 'Not verified'} good={observed.verified} />
            </dl>
          </section>
          <section className="rounded-xl border border-neutral-200 p-4" aria-labelledby="observed-database">
            <h3 id="observed-database" className="font-semibold text-neutral-900">Database</h3>
            <dl className="mt-2 space-y-2 text-sm">
              <Fact term="Row-level security" value={phase} good={database.enforced} />
              <Fact term="Protected tables enforced" value={`${database.enforced_tables} of ${database.protected_tables}`} good={database.enforced} />
              <Fact term="Database protection bypass" value={killSwitch} good={database.kill_switch_bypass === false} />
            </dl>
          </section>
        </CardContent>
      </details>
    </Card>
  );
}

function Fact({ term, value, good }: { term: string; value: string; good: boolean }) {
  return (
    <div className="flex flex-col gap-0.5 sm:flex-row sm:justify-between sm:gap-4">
      <dt className="text-neutral-600">{term}</dt>
      <dd className={`font-medium [overflow-wrap:anywhere] ${good ? 'text-success-800' : 'text-neutral-900'}`}>{value}</dd>
    </div>
  );
}

function SwitchItem({ row, names, company, onlyOwnChecks, masterOn, taxFormsOn, onChange }: {
  row: SwitchRow; names: Record<string, string>; company: EmployeeAppSwitchState['company'];
  onlyOwnChecks: boolean; masterOn: boolean; taxFormsOn: boolean; onChange: (on: boolean) => void;
}) {
  const subdomain = row.key === SUBDOMAIN;
  const notLiveYet = subdomain && row.on && company.subdomain_ready === false;
  const needsMaster = row.feature && !masterOn;
  const needsTaxForms = row.key === SELF_SERVICE_W4 && !taxFormsOn;
  const blocked = row.blocked_by.length > 0;
  // The checklist marks an optional feature's own checks "Not needed" while it's off,
  // so the switch says the same instead of reading like an error.
  const notWanted = !row.on && blocked && onlyOwnChecks;
  const checkCount = `${row.blocked_by.length} ${row.blocked_by.length === 1 ? 'check' : 'checks'}`;
  const onlyCheck = row.blocked_by.length === 1 ? ` (${names[row.blocked_by[0]] ?? row.blocked_by[0]})` : '';
  const turnOnFirst = row.blocked_by.length === 1 ? CHECK_COPY[row.blocked_by[0]]?.turnOnFirst : undefined;
  return (
    <li className="flex flex-col gap-3 py-4 sm:flex-row sm:items-center sm:justify-between">
      <div className={`min-w-0 ${row.feature ? 'pl-4 sm:pl-6' : ''}`}>
        <div className="flex flex-wrap items-center gap-2">
          <p className="font-semibold text-neutral-900">{row.label}</p>
          <Badge variant={row.on ? 'success' : 'default'}>{row.on ? 'On' : 'Off'}</Badge>
          {row.on && !row.open_today && <Badge variant="warning">Not open to employees yet</Badge>}
          {notLiveYet && <Badge variant="warning">Not live yet</Badge>}
        </div>
        <p className="text-sm text-neutral-600">{row.description}</p>
        {subdomain && !row.on && <p className="mt-1 text-sm text-neutral-700">{subdomainSetupNote(company.subdomain_host)}</p>}
        {/* Stays mounted so "Check again" announces the address going live. */}
        {subdomain && row.on && (
          <div role="status">
            {notLiveYet && (
              <p className="mt-1 text-sm text-neutral-700">
                {company.subdomain_host ?? "The company's web address"} doesn't open the employee app yet, so invites and sign-up codes can't go out.{' '}
                <AskShimizu company={company.name} titles={["The company's web address doesn't open the employee app yet"]}>Email Shimizu Technology about this</AskShimizu>
              </p>
            )}
            {company.subdomain_ready === true && company.subdomain_host && (
              <p className="mt-1 text-sm text-neutral-700">Live. Invites and sign-up codes use {company.subdomain_host}.</p>
            )}
          </div>
        )}
        {!row.on && !needsMaster && needsTaxForms && <p className="mt-1 text-sm text-neutral-700">Turn on Tax forms first.</p>}
        {!needsMaster && notWanted && (
          <p className="mt-1 text-sm text-neutral-700">
            Not needed for this client. To use it later, {turnOnFirst ?? `finish ${checkCount}${onlyCheck} under Everything Payroll checks below.`}
          </p>
        )}
        {!row.on && !needsMaster && blocked && !notWanted && (
          <p className="mt-1 flex gap-1.5 text-sm text-danger-800">
            <CircleAlert className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
            <span>Can't turn on yet: {checkCount} to finish{onlyCheck}.</span>
          </p>
        )}
      </div>
      {row.on
        ? <Button variant="outline" className="w-full sm:w-auto" onClick={() => onChange(false)}>Turn off</Button>
        : needsMaster ? null : <Button className="w-full sm:w-auto" disabled={needsTaxForms || blocked} onClick={() => onChange(true)}>Turn on</Button>}
    </li>
  );
}

function ChangeDialog({ row, on, state, names, mutate, showDiagnostics, onClose, onSaved }: {
  row: SwitchRow; on: boolean; state: EmployeeAppSwitchState; names: Record<string, string>;
  mutate: (mutation: Mutation) => Promise<SwitchFailure | null>;
  showDiagnostics: boolean;
  onClose: () => void; onSaved: (message: string) => void;
}) {
  const [failing, setFailing] = useState<ReadinessCheck[]>([]);
  const alsoOff = on ? [] : state.switches
    .filter((item) => item.on && ((row.key === MASTER && item.feature) || (row.key === TAX_FORMS && item.key === SELF_SERVICE_W4)))
    .map((item) => item.label);
  return (
    <ReasonDialog
      title={`${on ? 'Turn on' : 'Turn off'} ${row.label}`}
      description={on
        ? row.key === SUBDOMAIN ? `${row.description} ${subdomainSetupNote(state.company.subdomain_host)}` : `${row.description} This takes effect today for ${state.company.name}.`
        : `Employees lose this right away. ${alsoOff.length ? `This also turns off: ${alsoOff.join(', ')}.` : ''}`}
      confirmLabel={on ? 'Turn on' : 'Turn off'}
      danger={!on}
      extra={<>
        {on && row.key === MASTER && <HelpContactNudge companyName={state.company.name} />}
        {failing.length > 0 && (
          <div className="rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-950" role="alert">
            <p className="font-semibold">These checks are failing:</p>
            <ul className="mt-1 list-disc space-y-1 pl-5">
              {failing.map((check) => <li key={check.key}>{names[check.key] ?? check.name}{check.detail && (showDiagnostics || hasPlainCheckDetail(check)) ? ` ${check.detail}` : ''}</li>)}
            </ul>
          </div>
        )}
      </>}
      onClose={onClose}
      onSubmit={async (reason) => {
        const failure = await mutate({ method: 'PATCH', suffix: '', body: { changes: { [row.key]: on }, reason } });
        if (!failure) { onSaved(`${row.label} is ${on ? 'on' : 'off'}.`); return null; }
        setFailing(failure.failing_checks ?? []);
        return failure.error ?? 'Could not save the change.';
      }} />
  );
}

function ReasonDialog({ title, description, confirmLabel, danger = false, extra, onClose, onSubmit }: {
  title: string; description: string; confirmLabel: string; danger?: boolean; extra?: React.ReactNode;
  onClose: () => void; onSubmit: (reason: string) => Promise<string | null>;
}) {
  const reasonId = useId();
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState('');

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (reason.trim().length < 10 || busy) return;
    setBusy(true);
    setProblem('');
    const error = await onSubmit(reason.trim());
    setBusy(false);
    if (error) setProblem(error);
  }

  return (
    <Dialog open dismissOnEscape={!busy} onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent className="max-h-[90dvh] overflow-y-auto">
        <form className="space-y-4" onSubmit={(event) => void submit(event)}>
          <DialogHeader>
            <DialogTitle>{title}</DialogTitle>
            <DialogDescription>{description}</DialogDescription>
          </DialogHeader>
          <div className="space-y-1.5">
            <label htmlFor={reasonId} className="text-sm font-semibold">Reason</label>
            <Textarea id={reasonId} required minLength={10} maxLength={500} className="text-base" value={reason}
              onChange={(event) => setReason(event.target.value)} disabled={busy} />
          </div>
          {extra}
          {problem && <p role="alert" className="text-sm text-danger-700">{problem}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" disabled={busy} onClick={onClose}>Cancel</Button>
            <Button type="submit" variant={danger ? 'danger' : 'primary'} loading={busy} disabled={reason.trim().length < 10}>{confirmLabel}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function EarlyAccessCard({ state, mutate, onSaved }: {
  state: EmployeeAppSwitchState;
  mutate: (mutation: Mutation) => Promise<SwitchFailure | null>;
  onSaved: (message: string) => void;
}) {
  const info = state.early_access;
  const current = info.windows.find((window) => window.status === 'in_effect');
  const dateId = useId();
  const reasonId = useId();
  const [expiresOn, setExpiresOn] = useState('');
  const [selected, setSelected] = useState<number[]>([state.company.id]);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState('');
  const [ending, setEnding] = useState(false);

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (busy) return;
    setBusy(true);
    setProblem('');
    const failure = await mutate({ method: 'PUT', suffix: '/early_access', body: { expires_on: expiresOn, company_ids: selected, reason: reason.trim() } });
    setBusy(false);
    if (failure) { setProblem(failure.error ?? 'Could not set early access.'); return; }
    setReason('');
    onSaved('Demo early access is set.');
  }

  const toggle = (id: number) => setSelected((ids) => (ids.includes(id) ? ids.filter((value) => value !== id) : [...ids, id]));

  return (
    <Card>
      <CardHeader>
        <CardTitle>{info.name}</CardTitle>
        <CardDescription>
          With the owner's approval, selected demo companies can turn on before the database protection check passes if the employee app already blocks access across companies. Every other check still applies. Access expires on the selected date. This option closes permanently once database protection is active.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-5">
        {current ? (
          <div className="rounded-xl border border-warning-200 bg-warning-50 p-4 text-sm text-warning-950">
            <p className="font-semibold">In effect through {formatDate(current.expires_on)}</p>
            <p className="mt-1 [overflow-wrap:anywhere]">Covers {current.companies.map((company) => company.name ?? `Company ${company.id}`).join(' and ')}.</p>
            <p className="mt-1 [overflow-wrap:anywhere]">Approved by {current.approved_by ?? 'the owner'} on {formatDateTime(current.set_at)}: {current.reason}</p>
            <Button variant="outline" size="sm" className="mt-3" onClick={() => setEnding(true)}>End early access now</Button>
          </div>
        ) : (
          <p className="text-sm text-neutral-700">No early-access window is in effect.</p>
        )}

        {!info.can_set && (
          <p className="text-sm text-neutral-700">Only the owner (a super admin) can set or extend early access.</p>
        )}
        {info.can_set && (
        <form className="space-y-4 rounded-xl border border-neutral-200 p-4" onSubmit={(event) => void submit(event)}>
          <h3 className="font-semibold text-neutral-900">{current ? 'Extend or replace the window' : 'Set a window'}</h3>
          <fieldset disabled={busy} className="space-y-4">
            <div className="space-y-1.5">
              <label htmlFor={dateId} className="text-sm font-semibold">Owner-approved expiry date</label>
              <Input id={dateId} type="date" required className="text-base sm:max-w-xs" value={expiresOn} onChange={(event) => setExpiresOn(event.target.value)} />
              <p className="text-xs text-neutral-600">Up to {info.max_days} days from today.</p>
            </div>
            <fieldset className="space-y-1">
              <legend className="text-sm font-semibold">Demo companies (up to {info.max_companies})</legend>
              {info.demo_companies.map((company) => (
                <label key={company.id} className="flex min-h-11 items-center gap-2 text-sm">
                  <input type="checkbox" className="h-4 w-4 accent-primary-700" checked={selected.includes(company.id)} onChange={() => toggle(company.id)} />
                  <span className="[overflow-wrap:anywhere]">{company.name}</span>
                </label>
              ))}
            </fieldset>
            <div className="space-y-1.5">
              <label htmlFor={reasonId} className="text-sm font-semibold">Reason and owner approval</label>
              <Textarea id={reasonId} required minLength={10} maxLength={500} className="text-base" value={reason} onChange={(event) => setReason(event.target.value)} />
            </div>
          </fieldset>
          {problem && <p role="alert" className="text-sm text-danger-700">{problem}</p>}
          <Button type="submit" loading={busy} disabled={!expiresOn || reason.trim().length < 10 || selected.length === 0} className="w-full sm:w-auto">
            {current ? 'Replace early access' : 'Set early access'}
          </Button>
        </form>
        )}

        {info.windows.length > 0 && (
          <div>
            <h3 className="text-sm font-semibold text-neutral-900">Recent windows</h3>
            <ul className="mt-2 space-y-2 text-sm">
              {info.windows.map((window) => (
                <li key={window.id} className="rounded-lg bg-neutral-50 p-3 [overflow-wrap:anywhere]">
                  <span className="font-medium">{window.status === 'in_effect' ? 'In effect' : window.status === 'expired' ? 'Expired' : window.status === 'retired' ? 'Retired' : 'Ended'}</span>
                  {' '}· through {formatDate(window.expires_on)} · approved by {window.approved_by ?? 'the owner'} on {formatDateTime(window.set_at)}
                  {window.ended_at && <> · ended by {window.ended_by ?? 'an admin'}: {window.end_reason}</>}
                </li>
              ))}
            </ul>
          </div>
        )}
      </CardContent>
      {ending && (
        <ReasonDialog title="End early access" confirmLabel="End early access" danger
          description="The database exception ends right away. While database protection is pending, any demo employee app parts that are on turn off too."
          onClose={() => setEnding(false)}
          onSubmit={async (endReason) => {
            const failure = await mutate({ method: 'DELETE', suffix: '/early_access', body: { reason: endReason } });
            if (!failure) { setEnding(false); onSaved('Demo early access ended.'); }
            return failure?.error ?? null;
          }} />
      )}
    </Card>
  );
}
