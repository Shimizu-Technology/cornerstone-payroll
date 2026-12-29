import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';

interface ActionReasonFields {
  title: string;
  description: string;
  actionLabel: string;
  variant?: 'primary' | 'danger';
  initialReason?: string;
  optional?: boolean;
  minLength?: number;
  maxLength?: number;
  focusFallback?: () => HTMLElement | null;
}

export type ActionReason<Choice extends string = string> = ActionReasonFields & (
  | { choice?: undefined; submit: (reason: string) => Promise<void> }
  | {
    choice: {
      label: string;
      options: { value: Choice; label: string; description?: string }[];
      submit: (reason: string, choice: Choice) => Promise<void>;
    };
  }
);

export function ActionReasonDialog<Choice extends string>({ action, onClose }: { action: ActionReason<Choice>; onClose: () => void }) {
  const [returnFocusRef] = useState(() => {
    const opener = document.activeElement;
    return {
      get current() {
        return opener instanceof HTMLElement && opener.isConnected && opener !== document.body
          ? opener
          : action.focusFallback?.() ?? null;
      },
    };
  });
  const [reason, setReason] = useState(action.initialReason ?? '');
  const [choice, setChoice] = useState<Choice>();
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const submitting = useRef(false);
  const mounted = useRef(true);
  const reasonId = useId();
  const limitsId = useId();
  const errorId = useId();
  const descriptionId = useId();
  const choiceId = useId();
  const limits = action.maxLength == null
    ? undefined
    : `Enter ${action.minLength ?? 1} to ${action.maxLength.toLocaleString('en-US')} characters.`;

  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  const close = () => {
    if (!submitting.current) onClose();
  };

  const submit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (submitting.current) return;
    if (action.choice && choice === undefined) {
      setError('Choose what happens to deductions.');
      return;
    }
    const trimmed = reason.trim();
    const length = Array.from(trimmed).length;
    if (!action.optional && (length < (action.minLength ?? 1) || length > (action.maxLength ?? Infinity))) {
      setError(limits ?? 'Enter a reason.');
      return;
    }
    submitting.current = true;
    setBusy(true);
    setError('');
    try {
      if (action.choice && choice !== undefined) {
        await action.choice.submit(trimmed, choice);
      } else if (!action.choice) {
        await action.submit(trimmed);
      }
      // Already gone (the page moved on): don't close whatever is open now.
      if (mounted.current) onClose();
    } catch (err) {
      setError(err instanceof Error && err.message.trim() ? err.message : 'The action failed. Try again.');
    } finally {
      submitting.current = false;
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(open) => { if (!open) close(); }} dismissOnEscape={!busy} returnFocusRef={returnFocusRef}>
      <DialogContent aria-describedby={descriptionId} className="break-words">
        <DialogHeader>
          <DialogTitle>{action.title}</DialogTitle>
          <DialogDescription id={descriptionId}>{action.description}</DialogDescription>
        </DialogHeader>
        <form noValidate onSubmit={submit} className="mt-4 space-y-2">
          {action.choice && (
            <fieldset className="mb-4 space-y-2" disabled={busy}>
              <legend className="mb-2 text-sm font-medium">{action.choice.label}</legend>
              {action.choice.options.map((option) => (
                <label key={option.value} className="flex min-h-11 cursor-pointer items-start gap-3 rounded-lg border border-neutral-200 p-3 text-sm has-[:checked]:border-primary-500">
                  <input className="mt-0.5 size-4 shrink-0 accent-primary-600" type="radio" name={choiceId} value={option.value}
                    checked={choice === option.value} onChange={() => setChoice(option.value)} required />
                  <span>
                    <span className="block font-medium">{option.label}</span>
                    {option.description && <span className="mt-0.5 block text-neutral-600">{option.description}</span>}
                  </span>
                </label>
              ))}
            </fieldset>
          )}
          <label htmlFor={reasonId} className="block text-sm font-medium">
            {action.optional ? "Why? (kept in the loan's history, optional)" : 'Reason (required)'}
          </label>
          {limits && <p id={limitsId} className="text-sm text-neutral-600">{limits}</p>}
          <Textarea id={reasonId} rows={3} value={reason} readOnly={busy} required={!action.optional}
            aria-describedby={[limits && limitsId, error && errorId].filter(Boolean).join(' ') || undefined} onChange={(event) => setReason(event.target.value)} />
          {error && <p id={errorId} role="alert" className="text-sm text-red-700">{error}</p>}
          <DialogFooter className="gap-2 sm:space-x-0">
            <Button type="button" variant="outline" disabled={busy} onClick={close}>Cancel</Button>
            <Button type="submit" variant={action.variant ?? 'danger'} loading={busy} loadingLabel="Saving…">{action.actionLabel}</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
