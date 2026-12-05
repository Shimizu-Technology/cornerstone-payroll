import { useId, useState, type FormEvent } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { CheckCircle2, XCircle } from 'lucide-react';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { sendTwoStepReset, type IdentityCheckMethod, type TwoStepResetResult } from '@/services/two-step-reset';
import type { User } from '@/types';

interface ResetTwoStepDialogProps {
  user: User;
  onClose: () => void;
}

const FAILED = "The reset didn't go through. Nothing was changed. Try again in a few minutes.";

const METHODS: { value: IdentityCheckMethod; label: string }[] = [
  { value: 'phone_call_on_file', label: 'I called them at a phone number already on file' },
  { value: 'in_person', label: 'I met with them in person' },
];

function stepLines(result: TwoStepResetResult): { done: boolean; text: string }[] {
  const { second_factors: factors, passkeys, sessions } = result.steps;
  const lines: { done: boolean; text: string }[] = [];
  if (factors === 'removed') lines.push({ done: true, text: 'Text codes, authenticator app and backup codes removed' });
  if (factors === 'failed') lines.push({ done: false, text: "Text codes, authenticator app and backup codes weren't removed" });
  if (passkeys === 'removed') {
    lines.push({ done: true, text: `${result.passkeys_removed} ${result.passkeys_removed === 1 ? 'passkey' : 'passkeys'} removed` });
  }
  if (passkeys === 'failed') lines.push({ done: false, text: "Some passkeys weren't removed" });
  if (sessions === 'signed_out') lines.push({ done: true, text: 'Signed out on every device' });
  if (sessions === 'kept') lines.push({ done: true, text: 'Left signed in where they already were' });
  if (sessions === 'failed') lines.push({ done: false, text: "They couldn't be signed out everywhere" });
  return lines;
}

function StepList({ result }: { result: TwoStepResetResult }) {
  return (
    <ul className="space-y-2 text-sm">
      {stepLines(result).map(line => (
        <li key={line.text} className="flex items-start gap-2">
          {line.done
            ? <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600" aria-hidden="true" />
            : <XCircle className="mt-0.5 h-4 w-4 shrink-0 text-red-600" aria-hidden="true" />}
          <span>{line.done ? line.text : <><span className="sr-only">Not done: </span>{line.text}</>}</span>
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
  // The server shows its own message when the admin hasn't set up two-step
  // sign-in, so the app-wide setup prompt stays out of this dialog.
  const send = useOptionalStepUpRequest(sendTwoStepReset, { notifyMfaRequired: false });
  const name = user.name || user.email;
  const ready = Boolean(method) && confirmed && !busy;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!ready || !method) return;

    setBusy(true);
    setError(null);
    setResult(null);
    try {
      const response = await send(user.id, { identity_verified: true, identity_check_method: method, sign_out: signOut });
      const body: unknown = await response.json().catch(() => null);
      const data = body && typeof body === 'object' ? (body as { data?: TwoStepResetResult }).data : undefined;
      if (data?.outcome) setResult(data);
      if (!response.ok) setError(stepUpErrorMessage(body, FAILED));
    } catch (caught) {
      setError(isReverificationCancelledError(caught)
        ? 'Sign-in check cancelled. Nothing was changed.'
        : caught instanceof Error ? caught.message : FAILED);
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
          <fieldset className="min-w-0 space-y-1" disabled={busy}>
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
              disabled={busy}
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
              disabled={busy}
              onChange={event => setSignOut(event.target.checked)}
            />
            <span>
              Sign them out everywhere
              <span className="block text-xs text-neutral-600">Recommended. This ends any sign-in still open on a lost phone.</span>
            </span>
          </label>
          {error && <ActionFeedback tone="error" message={error} />}
          {result && <StepList result={result} />}
          <DialogFooter className="gap-2 sm:space-x-0">
            <Button type="button" variant="outline" className="min-h-11 sm:min-h-11" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" variant="danger" className="min-h-11 sm:min-h-11" disabled={!ready}>
              {busy ? 'Resetting…' : 'Reset two-step sign-in'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
