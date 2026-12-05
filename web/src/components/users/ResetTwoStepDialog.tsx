import { useId, useState, type FormEvent } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { CheckCircle2, Info, XCircle } from 'lucide-react';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import {
  sendTwoStepReset,
  type IdentityCheckMethod,
  type TwoStepFactor,
  type TwoStepResetResult,
} from '@/services/two-step-reset';
import type { User } from '@/types';

interface ResetTwoStepDialogProps {
  user: User;
  onClose: () => void;
}

const FAILED = "The reset didn't go through. Nothing was changed. Try again in a few minutes.";

const unknownOutcome = (name: string) =>
  `Payroll didn't get an answer about the reset for ${name}, so it may have partly run. ` +
  'Choose Check again to finish it. That won’t clear anything they set up since.';

const METHODS: { value: IdentityCheckMethod; label: string }[] = [
  { value: 'phone_call_on_file', label: 'I called them at a phone number already on file' },
  { value: 'in_person', label: 'I met with them in person' },
];

const FACTORS: { key: TwoStepFactor; label: string }[] = [
  { key: 'text_codes', label: 'Text codes' },
  { key: 'authenticator_app', label: 'Authenticator app' },
  { key: 'backup_codes', label: 'Backup codes' },
  { key: 'passkeys', label: 'Passkeys' },
];

type Line = { state: 'done' | 'not_done' | 'note'; text: string };

function stepLines(result: TwoStepResetResult): Line[] {
  const lines: Line[] = [];
  for (const { key, label } of FACTORS) {
    const status = result.factors[key];
    if (status === 'removed') {
      const count = result.passkeys_removed;
      lines.push({ state: 'done', text: key === 'passkeys' && count > 0 ? `${count} ${count === 1 ? 'passkey' : 'passkeys'} removed` : `${label} removed` });
    }
    if (status === 'still_present') lines.push({ state: 'not_done', text: `${label} still set up` });
    if (status === 'unverified') lines.push({ state: 'not_done', text: `${label}: couldn't confirm they're gone` });
    if (status === 'set_up_again') lines.push({ state: 'note', text: `${label} set up again since the reset started, so left in place` });
  }
  if (result.sessions === 'signed_out') lines.push({ state: 'done', text: 'Signed out on every device' });
  if (result.sessions === 'kept') lines.push({ state: 'done', text: 'Left signed in where they already were' });
  if (result.sessions === 'failed') lines.push({ state: 'not_done', text: "They couldn't be signed out everywhere" });
  return lines;
}

function StepList({ result }: { result: TwoStepResetResult }) {
  return (
    <ul className="space-y-2 text-sm">
      {stepLines(result).map(line => (
        <li key={line.text} className="flex items-start gap-2">
          {line.state === 'done' && <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600" aria-hidden="true" />}
          {line.state === 'not_done' && <XCircle className="mt-0.5 h-4 w-4 shrink-0 text-red-600" aria-hidden="true" />}
          {line.state === 'note' && <Info className="mt-0.5 h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />}
          <span>{line.state === 'not_done' ? <><span className="sr-only">Not done: </span>{line.text}</> : line.text}</span>
        </li>
      ))}
    </ul>
  );
}

export function ResetTwoStepDialog({ user, onClose }: ResetTwoStepDialogProps) {
  const confirmId = useId();
  const signOutId = useId();
  const [method, setMethod] = useState<IdentityCheckMethod | null>(null);
  const [confirmed, setConfirmed] = useState(false);
  const [signOut, setSignOut] = useState(true);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<TwoStepResetResult | null>(null);
  // One reset is one operation. Sending the same ID again finishes it (and
  // can't clear anything set up since), so a lost answer is safe to retry.
  const [operationId, setOperationId] = useState(() => crypto.randomUUID());
  // Payroll may have changed something for this operation and the form is
  // locked to it: the answer was lost, or a retry can finish it.
  const [unknown, setUnknown] = useState(false);
  // The server shows its own message when the admin hasn't set up two-step
  // sign-in, so the app-wide setup prompt stays out of this dialog.
  const send = useOptionalStepUpRequest(sendTwoStepReset, { notifyMfaRequired: false });
  const name = user.name || user.email;
  const retrying = unknown || result?.next_step === 'retry';
  const locked = busy || retrying || result?.next_step === 'new_reset';
  const ready = Boolean(method) && confirmed && !busy && result?.next_step !== 'new_reset';

  function startNewReset() {
    setOperationId(crypto.randomUUID());
    setResult(null);
    setUnknown(false);
    setError(null);
    setMethod(null);
    setConfirmed(false);
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!ready || !method) return;

    setBusy(true);
    setError(null);
    try {
      const response = await send(user.id,
        { identity_verified: true, identity_check_method: method, sign_out: signOut, operation_id: operationId });
      const body: unknown = await response.json().catch(() => null);
      const fields = body && typeof body === 'object' ? body as { data?: TwoStepResetResult; nothing_changed?: unknown } : {};
      if (fields.data?.outcome) {
        setResult(fields.data);
        setUnknown(false);
        if (!response.ok) setError(stepUpErrorMessage(body, FAILED));
      } else if (!response.ok && (response.status < 500 || fields.nothing_changed === true)) {
        // Refused before anything changed: a fresh operation keeps the form's choices.
        setError(stepUpErrorMessage(body, FAILED));
        const code = (body as { code?: unknown } | null)?.code;
        if (!retrying || code === 'operation_expired' || code === 'operation_mismatch') {
          setOperationId(crypto.randomUUID());
          setUnknown(false);
          setResult(null);
        }
      } else {
        setUnknown(true);
        setError(response.ok ? unknownOutcome(name) : stepUpErrorMessage(body, unknownOutcome(name)));
      }
    } catch (caught) {
      if (isReverificationCancelledError(caught)) {
        setError('Sign-in check cancelled. Nothing was changed.');
      } else {
        setUnknown(true);
        setError(unknownOutcome(name));
      }
    } finally {
      setBusy(false);
    }
  }

  if (result?.outcome === 'completed') {
    return (
      <Dialog open onOpenChange={open => { if (!open) onClose(); }}>
        <DialogContent className="max-w-md">
          <DialogHeader>
            <DialogTitle>Two-step sign-in reset for {name}</DialogTitle>
            <DialogDescription className="break-words">Here’s what changed.</DialogDescription>
          </DialogHeader>
          <div className="mt-4 space-y-4">
            <StepList result={result} />
            <div className="rounded-lg border border-primary-200 bg-primary-50 p-3 text-sm text-primary-950">
              <p className="font-semibold">What to tell {name}</p>
              <p className="mt-1">Ask them to sign in again. Payroll will walk them through setting up text codes.</p>
            </div>
          </div>
          <DialogFooter className="mt-4">
            <Button className="min-h-11 sm:min-h-11" onClick={onClose}>Done</Button>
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
          <p className="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-950">
            This removes their text-code setup, passkeys and backup codes. They’ll set up two-step sign-in again the
            next time they sign in.
          </p>
          <fieldset className="min-w-0 space-y-1" disabled={locked}>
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
              disabled={locked}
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
              disabled={locked}
              onChange={event => setSignOut(event.target.checked)}
            />
            <span>
              Sign them out everywhere
              <span className="block text-xs text-neutral-600">Recommended. This ends any sign-in still open on a lost phone.</span>
            </span>
          </label>
          {error && <ActionFeedback tone="error" message={error} />}
          {result && <StepList result={result} />}
          {result?.next_step === 'new_reset' && (
            <p className="text-sm text-neutral-700">
              Payroll can’t tell which of these they set up after the first try, so it left them alone. Check with {name},
              then start a new reset to clear everything.
            </p>
          )}
          <DialogFooter className="gap-2 sm:space-x-0">
            <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" onClick={onClose} disabled={busy}>
              {result || unknown ? 'Close' : 'Cancel'}
            </Button>
            {result?.next_step === 'new_reset' ? (
              <Button type="button" variant="danger" className="min-h-11 sm:min-h-11" onClick={startNewReset}>Start a new reset</Button>
            ) : (
              <Button type="submit" variant="danger" className="min-h-11 sm:min-h-11" disabled={!ready}>
                {busy ? (retrying ? 'Checking…' : 'Resetting…') : unknown ? 'Check again' : retrying ? 'Finish the reset' : 'Reset two-step sign-in'}
              </Button>
            )}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
