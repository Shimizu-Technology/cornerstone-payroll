import { useCallback, useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { CheckCircle2, CircleHelp, XCircle } from 'lucide-react';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import {
  fetchTwoStepSetup,
  sendSignOutEverywhere,
  sendTwoStepReset,
  type IdentityCheckMethod,
  type SessionResult,
  type TwoStepActionResult,
  type TwoStepFactor,
  type TwoStepSetup,
} from '@/services/two-step-reset';
import type { User } from '@/types';

interface ResetTwoStepDialogProps {
  user: User;
  onClose: () => void;
}

const FAILED = "That didn't go through. Nothing was changed. Try again in a few minutes.";

const unknownOutcome = (name: string) =>
  `Payroll didn't get an answer for ${name}, so it may have partly run. ` +
  'Choose Check again to see their setup now before doing anything else.';

const METHODS: { value: IdentityCheckMethod; label: string }[] = [
  { value: 'phone_call_on_file', label: 'I called them at a phone number already on file' },
  { value: 'in_person', label: 'I met with them in person' },
];

const FACTORS: { key: TwoStepFactor; label: string }[] = [
  { key: 'text_codes', label: 'Text codes' },
  { key: 'phone_numbers', label: 'Phone number on account' },
  { key: 'authenticator_app', label: 'Authenticator app' },
  { key: 'backup_codes', label: 'Backup codes' },
  { key: 'passkeys', label: 'Passkeys' },
];

type Line = { state: 'done' | 'not_done' | 'unknown'; text: string };

function formatTime(value: string | null): string | null {
  if (!value) return null;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date.toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' });
}

function sessionLabel(session: { status: string | null; last_active_at: string | null }, index: number): string {
  const kind = session.status === 'pending' ? 'Sign-in waiting on a setup step' : 'Signed-in device';
  const seen = formatTime(session.last_active_at);
  return `${kind} ${index + 1}${seen ? `, last active ${seen}` : ''}`;
}

const SESSION_RESULT: Record<SessionResult['result'], { state: Line['state']; text: string }> = {
  ended: { state: 'done', text: 'signed out' },
  still_live: { state: 'not_done', text: 'still signed in' },
  unknown: { state: 'unknown', text: "couldn't confirm" },
};

function resultLines(result: TwoStepActionResult): Line[] {
  const lines: Line[] = [];
  for (const { key, label } of FACTORS) {
    const status = result.factors?.[key];
    if (status === 'removed') {
      if (key === 'phone_numbers') {
        const count = result.phone_numbers_removed ?? 1;
        lines.push({
          state: 'done',
          text: count > 1
            ? `${count} phone numbers removed (free to use on another login)`
            : 'Phone number removed (free to use on another login)',
        });
      } else {
        const count = result.passkeys_removed;
        lines.push({ state: 'done', text: key === 'passkeys' && count > 0 ? `${count} ${count === 1 ? 'passkey' : 'passkeys'} removed` : `${label} removed` });
      }
    }
    if (status === 'still_present') {
      lines.push({
        state: 'not_done',
        text: key === 'phone_numbers' ? 'Phone number still on account (still blocks reuse on another login)' : `${label} still set up`,
      });
    }
    if (status === 'unknown') lines.push({ state: 'unknown', text: `${label}: couldn't confirm whether it's gone` });
  }
  const { status, sessions } = result.sign_out;
  if (status === 'signed_out') lines.push({ state: 'done', text: sessions.length ? 'Signed out of every sign-in we found' : 'No open sign-ins found' });
  if (status === 'kept') lines.push({ state: 'done', text: 'Left signed in where they already were' });
  if (status === 'failed') lines.push({ state: 'not_done', text: "Couldn't reach the sign-in service to sign them out. No sign-in was ended" });
  if (status === 'unknown') lines.push({ state: 'unknown', text: "Couldn't confirm that every sign-in ended" });
  if (status === 'incomplete' || status === 'unknown') {
    sessions.forEach((session, index) => {
      const { state, text } = SESSION_RESULT[session.result];
      lines.push({ state, text: `${sessionLabel(session, index)}: ${text}` });
    });
  }
  return lines;
}

function LineList({ lines }: { lines: Line[] }) {
  return (
    <ul className="space-y-2 text-sm">
      {lines.map(line => (
        <li key={line.text} className="flex items-start gap-2">
          {line.state === 'done' && <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600" aria-hidden="true" />}
          {line.state === 'not_done' && <XCircle className="mt-0.5 h-4 w-4 shrink-0 text-red-600" aria-hidden="true" />}
          {line.state === 'unknown' && <CircleHelp className="mt-0.5 h-4 w-4 shrink-0 text-amber-600" aria-hidden="true" />}
          <span className="min-w-0 break-words">
            {line.state === 'not_done' && <span className="sr-only">Not done: </span>}
            {line.state === 'unknown' && <span className="sr-only">Unknown: </span>}
            {line.text}
          </span>
        </li>
      ))}
    </ul>
  );
}

const FACTOR_STATE = { set_up: 'Set up', not_set_up: 'Not set up', unknown: "Couldn't read" } as const;

function SetupPanel({ setup, loading, busy, error, onCheckAgain }: {
  setup: TwoStepSetup | null; loading: boolean; busy: boolean; error: string | null; onCheckAgain: () => void;
}) {
  const sessions = setup?.sessions;
  const checkedAt = formatTime(setup?.read_at ?? null);
  return (
    <section aria-label="Their current setup" className="rounded-lg border border-neutral-200 p-3 text-sm">
      <div className="flex items-center justify-between gap-2">
        <h3 className="font-semibold text-neutral-900">Their setup right now</h3>
        <Button type="button" variant="outline" size="sm" className="min-h-11 sm:min-h-11" onClick={onCheckAgain} disabled={loading || busy}>
          {loading ? 'Checking…' : 'Check again'}
        </Button>
      </div>
      {error && <p className="mt-2 text-red-700">{error}</p>}
      {!setup && loading && <p className="mt-2 text-neutral-600">Checking with the sign-in service…</p>}
      {!setup && !loading && !error && <p className="mt-2 text-neutral-600">Choose Check again to read their setup now.</p>}
      {setup && (
        <>
          <dl className="mt-2 grid grid-cols-[1fr_auto] gap-x-3 gap-y-1">
            {FACTORS.map(({ key, label }) => {
              const factor = setup.factors[key];
              const count = factor.state === 'set_up' && factor.count && factor.count > 1 ? ` (${factor.count})` : '';
              return (
                <div key={key} className="contents">
                  <dt className="text-neutral-700">{label}</dt>
                  <dd className={factor.state === 'unknown' ? 'font-medium text-amber-800' : 'text-neutral-900'}>
                    {FACTOR_STATE[factor.state]}{count}
                  </dd>
                </div>
              );
            })}
            <dt className="text-neutral-700">Open sign-ins</dt>
            <dd className={sessions?.state === 'unknown' ? 'font-medium text-amber-800' : 'text-neutral-900'}>
              {sessions?.state === 'unknown' ? "Couldn't read" : `${sessions?.items.length ?? 0}${sessions?.state === 'partial' ? '+' : ''}`}
            </dd>
          </dl>
          {sessions && sessions.items.length > 0 && (
            <ul className="mt-2 space-y-1 text-xs text-neutral-600">
              {sessions.items.map((session, index) => <li key={session.id}>{sessionLabel(session, index)}</li>)}
            </ul>
          )}
          {checkedAt && <p className="mt-2 text-xs text-neutral-500">Checked {checkedAt}</p>}
        </>
      )}
    </section>
  );
}

export function ResetTwoStepDialog({ user, onClose }: ResetTwoStepDialogProps) {
  const confirmId = useId();
  const signOutId = useId();
  const resetReasonId = useId();
  const [method, setMethod] = useState<IdentityCheckMethod | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [signOut, setSignOut] = useState(true);
  const [setup, setSetup] = useState<TwoStepSetup | null>(null);
  const [loadingSetup, setLoadingSetup] = useState(true);
  const [setupError, setSetupError] = useState<string | null>(null);
  const [busy, setBusy] = useState<'reset' | 'sign_out' | null>(null);
  const [error, setError] = useState<string | null>(null);
  // The last action's result. With unknown, Payroll didn't learn what happened.
  const [result, setResult] = useState<TwoStepActionResult | null>(null);
  const [unknown, setUnknown] = useState(false);
  // The server shows its own message when the admin hasn't set up two-step
  // sign-in, so the app-wide setup prompt stays out of this dialog.
  const sendReset = useOptionalStepUpRequest(sendTwoStepReset, { notifyMfaRequired: false });
  const sendSignOut = useOptionalStepUpRequest(sendSignOutEverywhere, { notifyMfaRequired: false });
  const name = user.name || user.email;
  const afterAction = Boolean(result) || unknown;
  const ready = Boolean(method) && confirmed && !busy && !loadingSetup && Boolean(setup?.setup_token);
  const resetReason = busy ? 'Wait for the current sign-in action to finish.'
    : loadingSetup ? 'Payroll is checking their sign-in setup.'
      : !setup?.setup_token ? 'Reset is unavailable until Payroll can check their sign-in setup. Choose Check again.'
        : !method || !confirmed ? 'Choose how you verified their identity and tick the box to confirm.'
          : null;

  // Bumped by each read and each action, so a read that an action or a newer read overtook is dropped.
  const setupRead = useRef(0);

  const loadSetup = useCallback(async () => {
    const read = ++setupRead.current;
    setLoadingSetup(true);
    setSetupError(null);
    try {
      const { data } = await fetchTwoStepSetup(user.id);
      if (read === setupRead.current) setSetup(data);
    } catch (caught) {
      if (read !== setupRead.current) return;
      setSetup(null);
      setSetupError(caught instanceof Error && caught.message ? caught.message : "Couldn't read their setup. Try again in a few minutes.");
    } finally {
      if (read === setupRead.current) setLoadingSetup(false);
    }
  }, [user.id]);

  useEffect(() => { void loadSetup(); }, [loadSetup]);

  // Every action is new: a fresh operation id, and a reset only against the setup just shown.
  async function run(kind: 'reset' | 'sign_out') {
    // A read already in flight may predate what this action changes.
    setupRead.current += 1;
    setLoadingSetup(false);
    setBusy(kind);
    setError(null);
    try {
      const operationId = crypto.randomUUID();
      const response = kind === 'reset'
        ? await sendReset(user.id, {
          identity_verified: true, identity_check_method: method as IdentityCheckMethod, sign_out: signOut,
          setup_token: setup?.setup_token ?? '', operation_id: operationId,
        })
        : await sendSignOut(user.id, { operation_id: operationId });
      const body: unknown = await response.json().catch(() => null);
      const fields = body && typeof body === 'object'
        ? body as { data?: TwoStepActionResult; nothing_changed?: unknown; setup?: TwoStepSetup }
        : {};
      if (fields.data?.outcome) {
        // What was read before may no longer be true.
        setSetup(null);
        setResult(fields.data);
        setUnknown(false);
        if (!response.ok) setError(stepUpErrorMessage(body, FAILED));
      } else if (!response.ok && (response.status < 500 || fields.nothing_changed === true)) {
        setError(stepUpErrorMessage(body, FAILED));
        if (fields.setup) setSetup(fields.setup);
      } else {
        setSetup(null);
        setResult(null);
        setUnknown(true);
        setError(response.ok ? unknownOutcome(name) : stepUpErrorMessage(body, unknownOutcome(name)));
      }
    } catch (caught) {
      if (isReverificationCancelledError(caught)) {
        setError('Sign-in check cancelled. Nothing was changed.');
      } else {
        setSetup(null);
        setResult(null);
        setUnknown(true);
        setError(unknownOutcome(name));
      }
    } finally {
      // Nothing read while the action ran may describe what it left behind.
      setupRead.current += 1;
      setLoadingSetup(false);
      setBusy(null);
    }
  }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (ready) void run('reset');
  }

  // Back to the form, with their setup read again, for an explicitly confirmed new reset.
  function resetAgain() {
    setSetup(null);
    setResult(null);
    setUnknown(false);
    setError(null);
    setConfirmed(false);
    void loadSetup();
  }

  const finished = result?.outcome === 'completed' && !unknown;
  const signOutButton = (
    <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" disabled={Boolean(busy)} onClick={() => void run('sign_out')}>
      {busy === 'sign_out' ? 'Signing out…' : 'Sign them out everywhere'}
    </Button>
  );

  if (afterAction) {
    const title = finished
      ? (result?.action === 'reset' ? `Two-step sign-in reset for ${name}` : `Signed ${name} out of every sign-in we found`)
      : `Not everything finished for ${name}`;
    return (
      <Dialog open onOpenChange={open => { if (!open && !busy) onClose(); }}>
        <DialogContent className="max-w-md">
          <DialogHeader>
            <DialogTitle>{title}</DialogTitle>
            <DialogDescription className="break-words">
              {finished ? 'Here’s what changed.' : 'Here’s what Payroll could confirm.'}
            </DialogDescription>
          </DialogHeader>
          <div className="mt-4 space-y-4">
            {error && <ActionFeedback tone="error" message={error} />}
            {result && <LineList lines={resultLines(result)} />}
            {finished && result?.action === 'reset' && (
              <div className="rounded-lg border border-primary-200 bg-primary-50 p-3 text-sm text-primary-950">
                <p className="font-semibold">What to tell {name}</p>
                <p className="mt-1">Ask them to sign in again. If two-step sign-in is required, Payroll will walk them through setting up text codes or an authenticator app.</p>
              </div>
            )}
            {!finished && (
              <SetupPanel setup={setup} loading={loadingSetup} busy={Boolean(busy)} error={setupError} onCheckAgain={() => void loadSetup()} />
            )}
          </div>
          <DialogFooter className="mt-4 gap-2 sm:space-x-0">
            {finished ? (
              <Button className="min-h-11 sm:min-h-11" onClick={onClose}>Done</Button>
            ) : (
              <>
                <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" onClick={onClose} disabled={Boolean(busy)}>Close</Button>
                {signOutButton}
                <Button type="button" variant="danger" className="min-h-11 sm:min-h-11" onClick={resetAgain} disabled={Boolean(busy)}>
                  Reset again
                </Button>
              </>
            )}
          </DialogFooter>
        </DialogContent>
      </Dialog>
    );
  }

  return (
    <Dialog open onOpenChange={open => { if (!open && !busy) onClose(); }}>
      <DialogContent className="max-w-md">
        <DialogHeader>
          <DialogTitle>Reset two-step sign-in for {name}</DialogTitle>
          <DialogDescription className="break-words">
            Use this when they’ve lost their phone or their backup codes.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={submit} className="mt-4 space-y-4">
          <SetupPanel setup={setup} loading={loadingSetup} busy={Boolean(busy)} error={setupError} onCheckAgain={() => void loadSetup()} />
          <p className="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">
            Resetting removes what’s listed above: text codes, the authenticator app, backup codes and passkeys. Also removes
            their phone number so it can be used on another login. If two-step sign-in is required, they’ll set it up again
            the next time they sign in.
          </p>
          <fieldset className="min-w-0 space-y-1" disabled={Boolean(busy)}>
            <legend className="text-sm font-semibold text-neutral-900">How did you check it’s really them?</legend>
            {METHODS.map(option => (
              <label key={option.value} className="flex min-h-11 cursor-pointer items-center gap-3 text-sm text-neutral-800">
                <input
                  type="radio"
                  name="identity-check-method"
                  className="h-5 w-5 shrink-0"
                  checked={method === option.value}
                  onChange={() => setMethod(option.value)}
                />
                {option.label}
              </label>
            ))}
          </fieldset>
          <label htmlFor={confirmId} className="flex min-h-11 cursor-pointer items-start gap-3 text-sm text-neutral-800">
            <input
              id={confirmId}
              type="checkbox"
              className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300"
              checked={confirmed}
              disabled={Boolean(busy)}
              onChange={event => setConfirmed(event.target.checked)}
            />
            <span>I confirmed this is really {name}, and not only by email or text message.</span>
          </label>
          <label htmlFor={signOutId} className="flex min-h-11 cursor-pointer items-start gap-3 text-sm text-neutral-800">
            <input
              id={signOutId}
              type="checkbox"
              className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300"
              checked={signOut}
              disabled={Boolean(busy)}
              onChange={event => setSignOut(event.target.checked)}
            />
            <span>
              Also sign them out everywhere
              <span className="block text-xs text-neutral-600">Recommended. This ends any sign-in still open on a lost phone.</span>
            </span>
          </label>
          {error && <ActionFeedback tone="error" message={error} />}
          {resetReason && <p id={resetReasonId} role="status" className="text-sm text-neutral-700">{resetReason}</p>}
          <DialogFooter className="gap-2 sm:space-x-0">
            <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" onClick={onClose} disabled={Boolean(busy)}>
              Cancel
            </Button>
            {signOutButton}
            <Button type="submit" variant="danger" className="min-h-11 sm:min-h-11" disabled={!ready} aria-describedby={resetReason ? resetReasonId : undefined}>
              {busy === 'reset' ? 'Resetting…' : 'Reset two-step sign-in'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
