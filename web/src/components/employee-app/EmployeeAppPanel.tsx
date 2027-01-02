import { useCallback, useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Link, useLocation } from 'react-router';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useSupportSession } from '@/lib/support-session';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { employeeAppRolloutPath, employeeAppStatusPath, employeeEditPath } from '@/lib/routes';
import { ApiError } from '@/services/api';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import {
  employeeAppOff, employeeAppRolloutApi, formatEmployeeAppDate, inviteEmailMessages, sendReplacePhoneLogin,
  type EmployeeAppAccess, type EmployeeAppOperation, type EmployeeAppStatus, type InviteDelivery, type PrintedInvite,
} from '@/services/employee-app-rollout-api';
import { accountTone } from '@/services/employee-app-status-api';
import { AgreementFacts } from './AppStatusFacts';
import { InviteDeliveryField } from './InviteDeliveryField';
import { PrintedInvites } from './PrintedInvites';
import { ViewOnlyNotice } from '@/components/client-portal/ViewOnlyNotice';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { useFirmName } from '@/hooks/useFirmName';

const labels: Record<EmployeeAppStatus, string> = {
  not_invited: 'Not invited', invited: 'Invited', active: 'Active',
  locked: 'Locked', former: 'Former', revoked: 'Revoked',
};
const operations: Record<EmployeeAppOperation, { label: string; description: string }> = {
  invite: { label: 'Invite', description: 'Give this employee a one-time invitation to set up the app.' },
  resend: { label: 'Resend invite', description: 'Issue a new invitation. The previous email or printed code will stop working.' },
  unlock: { label: 'Unlock sign-up', description: 'Let the employee try signing up again with their current invitation.' },
  revoke: {
    label: 'Turn off app access',
    description: 'They lose the employee app right away, including their pay stubs and tax forms there, and any invite still open stops working. Their pay isn’t affected.',
  },
  reset_sign_up: { label: 'Reset sign-up', description: 'Clear the unfinished sign-up and issue a new invitation. The employee will need to start again.' },
  replace_phone_login: {
    label: 'Replace phone login',
    description: 'For an employee with a new phone number. Ends their current phone login and creates a printed code so they can sign up again with the new number. Check who they are in person first: a call or text to the old number proves nothing.',
  },
};

export function EmployeeAppPanel({ companyId, companyName, employeeId, audience, canEditContact = true, onEditContact }: {
  companyId: number;
  companyName: string;
  employeeId: number;
  audience: 'admin' | 'client';
  /** False hides "Edit contact details": a read-only workspace or closed practice copy. */
  canEditContact?: boolean;
  /** Opens the page's Contact card editor; without it the link opens the employee form. */
  onEditContact?: () => void;
}) {
  const firm = useFirmName();
  const [access, setAccess] = useState<EmployeeAppAccess | null>(null);
  const [accessReadFailed, setAccessReadFailed] = useState(false);
  const [loadAttempt, setLoadAttempt] = useState(0);
  const [operation, setOperation] = useState<EmployeeAppOperation | null>(null);
  const [feedback, setFeedback] = useState('');
  const [printed, setPrinted] = useState<PrintedInvite[]>([]);
  const accessReadGeneration = useRef(0);
  const location = useLocation();
  const role = useOptionalAuth()?.user?.role;
  const supportSession = useSupportSession();
  const showSignInHelp = audience === 'admin' && !supportSession && (role === 'org_admin' || role === 'super_admin');
  const viewOnly = useClientViewOnly() && audience === 'client';
  const getAccess = useCallback(() => employeeAppRolloutApi(companyId, audience).employee(employeeId), [companyId, audience, employeeId]);
  // Replacing a phone login asks for the staff member's own second factor first (the API's step-up).
  const sendReplace = useOptionalStepUpRequest(sendReplacePhoneLogin, { notifyMfaRequired: false });
  const replacePhoneLogin = useCallback(async (payload: Parameters<Change>[2]): Promise<ChangeResponse> => {
    const response = await sendReplace(companyId, employeeId, {
      access_id: payload.access_id, reason: payload.reason ?? '', identity_check_method: 'in_person',
    });
    const body: unknown = await response.json().catch(() => null);
    if (!response.ok) throw new ApiError(stepUpErrorMessage(body, 'Could not replace the phone login. Try again.'), response.status, undefined, body);
    return body as ChangeResponse;
  }, [companyId, employeeId, sendReplace]);

  useEffect(() => {
    const generation = ++accessReadGeneration.current;
    void getAccess().then(({ data }) => {
      if (generation !== accessReadGeneration.current) return;
      setAccess(data);
      setAccessReadFailed(false);
    }).catch(() => {
      if (generation === accessReadGeneration.current) setAccessReadFailed(true);
    });
    return () => { accessReadGeneration.current += 1; };
  }, [getAccess, loadAttempt]);

  const open = access?.status === 'invited' || access?.status === 'locked';
  const canInvite = access?.enabled && access.can_manage_invites;
  const actions: EmployeeAppOperation[] = [];
  if (canInvite && access.can_invite) actions.push('invite');
  if (canInvite && open && !access.reset_pending) actions.push('resend');
  const canUnlock = !viewOnly && (access?.can_unlock ?? access?.staff_actions) === true;
  const canRevoke = !viewOnly && (access?.can_revoke ?? access?.staff_actions) === true;
  if (canUnlock && access?.status === 'locked' && !access.reset_pending) actions.push('unlock');
  if (canInvite && access.staff_actions && open) actions.push('reset_sign_up');
  if (audience === 'admin' && !viewOnly && canInvite && access.can_replace_phone_login === true && access.status === 'active'
    && access.sign_in_method === 'phone') {
    actions.push('replace_phone_login');
  }
  if (canRevoke && (open || access?.status === 'active' || access?.status === 'former')) actions.push('revoke');
  // Resetting a sign-up and printed codes stay with Cornerstone.
  const askCornerstone = access && audience === 'client' && access.enabled && !viewOnly && access.can_manage_invites && !access.staff_actions;

  return (
    <Card>
      <CardHeader className="flex flex-wrap items-center justify-between gap-2 space-y-0">
        <CardTitle>Employee app</CardTitle>
        <div className="flex flex-wrap gap-x-4">
          <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline" to={employeeAppStatusPath(companyId)}>Who has signed up</Link>
          <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline" to={employeeAppRolloutPath(companyId)}>All invites</Link>
        </div>
      </CardHeader>
      <CardContent className="space-y-3">
        {accessReadFailed && (
          <div className="flex flex-wrap items-center gap-2">
            <p role="alert" className="text-sm text-danger-700">
              {access ? 'Could not refresh employee app status. Showing the last loaded status.' : 'Could not load employee app status.'}
            </p>
            <Button type="button" variant="outline" onClick={() => setLoadAttempt((attempt) => attempt + 1)}>
              {access ? 'Refresh status' : 'Try again'}
            </Button>
          </div>
        )}
        {!access && !accessReadFailed && <p role="status" className="text-sm text-neutral-600">Loading app status…</p>}
        {access && (
          <>
            {/* The shared display rule (EmployeeAppRollout#display_status); actions below still follow access.status. */}
            {access.agreements
              ? <Badge variant={accountTone(access.agreements.account.status)}>{access.agreements.account.label}</Badge>
              : <Badge variant={access.status === 'active' ? 'success' : access.status === 'locked' ? 'warning' : 'default'}>{labels[access.status]}</Badge>}
            {access.status === 'active' && (access.activated_at || (access.staff_actions && access.invite_delivery === 'code' && access.invited_by_name)) && (
              <p className="text-sm text-neutral-700">
                {access.activated_at ? `Activated ${formatEmployeeAppDate(access.activated_at)}` : 'Activated'}
                {access.staff_actions && access.invite_delivery === 'code' && access.invited_by_name
                  ? ` · Printed code issued by ${access.invited_by_name}`
                  : null}
              </p>
            )}
            {access.status === 'active' && access.sign_in_method === 'phone' && (
              <p className="text-sm text-neutral-700">
                Signs in with phone{access.sign_in_phone_last4 ? ` ending ${access.sign_in_phone_last4}` : ''}
              </p>
            )}
            {!access.enabled && <p className="text-sm text-neutral-700">{employeeAppOff}</p>}
            {access.status === 'former' && access.former_access_until && <p className="text-sm">Former employee access through {formatEmployeeAppDate(access.former_access_until)}.</p>}
            {open && access.invite_expires_at && !access.reset_pending && (
              <p className="text-sm">Invitation {new Date(access.invite_expires_at).getTime() <= Date.now() ? 'expired' : 'expires'} {formatEmployeeAppDate(access.invite_expires_at)}.</p>
            )}
            {access.status === 'locked' && access.locked_until && <p className="text-sm">Sign-up locked until {formatEmployeeAppDate(access.locked_until, true)} (Guam time). {!canUnlock && !access.reset_pending && audience === 'client' && 'A manager on your team can unlock it.'}</p>}
            {access.reset_pending && <p className="text-sm font-medium text-amber-800">
              Sign-up reset is waiting to finish. {actions.includes('reset_sign_up') ? 'Choose Reset sign-up to finish it.' : access.enabled && !access.staff_actions ? `Ask ${firm} to finish the reset.` : null}
            </p>}
            {askCornerstone && open && !access.reset_pending && (
              <p className="text-sm text-neutral-700">If they need to start their sign-up over, ask {firm} to reset this sign-up.</p>
            )}
            {askCornerstone && access.can_invite && !access.email && (
              <p className="text-sm text-neutral-700">No personal email? Ask {firm} for a printed code.</p>
            )}
            {access.agreements && <AgreementFacts agreements={access.agreements} />}
            <div className="flex flex-wrap items-center gap-3 text-sm">
              <span className="[overflow-wrap:anywhere]">{access.email || 'No email on file'}</span>
              {showSignInHelp && access.enabled && <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to="/settings/users#sign-in-help">Sign-in help</Link>}
              {!viewOnly && canEditContact && (onEditContact
                ? <button type="button" className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" onClick={onEditContact}>Edit contact details</button>
                : <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline" to={employeeEditPath(companyId, employeeId, { returnTo: location.pathname + location.search })}>Edit contact details</Link>)}
            </div>
            {feedback && <p role="status" className="rounded-lg bg-neutral-50 p-3 text-sm font-medium text-neutral-900">{feedback}</p>}
            {viewOnly && access.enabled && <ViewOnlyNotice />}
            {actions.length > 0 && (
              <div className="flex flex-wrap gap-2">
                {actions.map((action) => (
                  <Button key={action} type="button" variant={action === 'invite' || action === 'resend' ? 'primary' : 'outline'} onClick={() => { setFeedback(''); setOperation(action); }}>
                    {operations[action].label}
                  </Button>
                ))}
              </div>
            )}
            {operation && <EmployeeAppAction
              access={access}
              operation={operation}
              onClose={() => setOperation(null)}
              submit={(payload) => operation === 'replace_phone_login'
                ? replacePhoneLogin(payload)
                : employeeAppRolloutApi(companyId, audience).change(employeeId, operation, payload)}
              refresh={() => setLoadAttempt((attempt) => attempt + 1)}
              onSuccess={(result) => {
                accessReadGeneration.current += 1;
                setAccess(result.data);
                setAccessReadFailed(false);
                setOperation(null);
                if (result.print) setPrinted([result.print]);
                else if (result.email_status) setFeedback(inviteEmailMessages[result.email_status]);
                else setFeedback(operation === 'unlock' ? 'Sign-up unlocked.' : 'App access turned off.');
              }}
            />}
          </>
        )}
        <PrintedInvites invites={printed} companyName={companyName} onClose={() => setPrinted([])} />
      </CardContent>
    </Card>
  );
}

type Change = ReturnType<typeof employeeAppRolloutApi>['change'];
type ChangeResponse = Awaited<ReturnType<Change>>;

function EmployeeAppAction({ access, operation, submit, onClose, onSuccess, refresh }: {
  access: EmployeeAppAccess;
  operation: EmployeeAppOperation;
  submit: (payload: Parameters<Change>[2]) => ReturnType<Change>;
  onClose: () => void;
  onSuccess: (response: ChangeResponse) => void;
  refresh: () => void;
}) {
  const reasonId = useId();
  const firm = useFirmName();
  // Only the firm's staff print sign-up codes; everyone else invites by email.
  const canPrintCodes = access.can_print_codes === true;
  const [delivery, setDelivery] = useState<InviteDelivery>(
    !canPrintCodes ? 'email' : operation === 'invite' ? (access.email ? 'email' : 'code') : (access.invite_delivery || 'code'),
  );
  const [reason, setReason] = useState('');
  const [confirmEmail, setConfirmEmail] = useState(false);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState('');
  const [alreadyRegistered, setAlreadyRegistered] = useState(false);
  const [checkedInPerson, setCheckedInPerson] = useState(false);
  const replacesPhone = operation === 'replace_phone_login';
  const sendsInvite = operation === 'invite' || operation === 'resend' || operation === 'reset_sign_up';
  const needsReason = operation === 'revoke' || operation === 'reset_sign_up' || replacesPhone;
  const { label } = operations[operation];
  const description = operation !== 'revoke' ? operations[operation].description : `${operations.revoke.description} ${
    access.status === 'former'
      ? 'This also ends the access they kept as a former employee. It can’t be turned back on unless they’re rehired.'
      : access.reinvite_needs_staff ? `To give it back later, ask ${firm} to invite them again.` : 'You can invite them again later.'}`;

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy || alreadyRegistered) return;
    setBusy(true);
    setProblem('');
    try {
      onSuccess(await submit({
        access_id: access.access_id, delivery: sendsInvite ? delivery : undefined,
        reason: needsReason ? reason.trim() : undefined,
        confirm_same_person_email: sendsInvite && delivery === 'email' && confirmEmail,
        identity_check_method: replacesPhone && checkedInPerson ? 'in_person' : undefined,
      }));
    } catch (caught) {
      // Closing the "confirm it's you" prompt changes nothing.
      if (isReverificationCancelledError(caught)) {
        setProblem('Sign-in check cancelled. Nothing was changed.');
        return;
      }
      setProblem(caught instanceof Error ? caught.message : 'Could not complete this action. Try again.');
      setAlreadyRegistered(caught instanceof ApiError && (caught.data as { code?: string } | undefined)?.code === 'sign_up_accepted');
      refresh();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog open dismissOnEscape={!busy} onOpenChange={(open) => { if (!open && !busy) onClose(); }}>
      <DialogContent className="max-h-[90dvh] overflow-y-auto">
        <form className="space-y-4" onSubmit={(event) => void save(event)}>
          <DialogHeader>
            <DialogTitle>{label}</DialogTitle>
            <DialogDescription>{description}</DialogDescription>
          </DialogHeader>
          <p className="text-sm font-semibold [overflow-wrap:anywhere]">{access.name}</p>
          {sendsInvite && !alreadyRegistered && <>
            {canPrintCodes && <InviteDeliveryField value={delivery} onChange={setDelivery} disabled={busy} />}
            {delivery === 'email' && (
              access.email
                ? <div className="space-y-2 text-sm">
                  <p className="[overflow-wrap:anywhere]">Send to <strong>{access.email}</strong></p>
                  <label className="flex min-h-11 items-center gap-2">
                    <input type="checkbox" className="accent-primary-700" checked={confirmEmail} disabled={busy} onChange={(event) => setConfirmEmail(event.target.checked)} />
                    {access.staff_actions ? 'I confirm any existing payroll account with this email belongs to this employee.' : 'If this is my payroll sign-in email, I confirm this is my own employee record.'}
                  </label>
                </div>
                : <p className="text-sm text-neutral-700">{canPrintCodes
                  ? 'Add a personal email in contact details, or choose Printed code.'
                  : 'Add the employee’s personal email in contact details first. The invite goes only to the email on file.'}</p>
            )}
          </>}
          {needsReason && (
            <div className="space-y-1.5">
              <label htmlFor={reasonId} className="text-sm font-semibold">Reason (required)</label>
              {operation === 'revoke' && <p className="text-sm text-neutral-600">Saved in the activity log with your name.</p>}
              <Textarea id={reasonId} required maxLength={500} className="text-base" value={reason} onChange={(event) => setReason(event.target.value)} disabled={busy} />
            </div>
          )}
          {replacesPhone && (
            <label className="flex min-h-11 items-center gap-2 text-sm">
              <input type="checkbox" className="accent-primary-700" checked={checkedInPerson} disabled={busy} onChange={(event) => setCheckedInPerson(event.target.checked)} />
              I checked who this employee is in person.
            </label>
          )}
          {problem && <p role={alreadyRegistered ? 'status' : 'alert'} className={alreadyRegistered ? 'rounded-lg bg-blue-50 p-3 text-sm text-blue-950' : 'text-sm text-danger-700'}>{problem}</p>}
          <DialogFooter>
            <Button type="button" variant="outline" disabled={busy} onClick={onClose}>{alreadyRegistered ? 'Done' : 'Cancel'}</Button>
            {!alreadyRegistered && (
              <Button type="submit" variant={operation === 'revoke' ? 'danger' : 'primary'} loading={busy}
                disabled={(needsReason && !reason.trim()) || (sendsInvite && delivery === 'email' && !access.email) || (replacesPhone && !checkedInPerson)}>
                {replacesPhone ? 'Replace and create code' : sendsInvite && delivery === 'code' ? (operation === 'reset_sign_up' ? 'Reset and create code' : 'Create code') : label}
              </Button>
            )}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
