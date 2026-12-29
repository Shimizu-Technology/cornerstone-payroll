import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';

export interface ActionReason {
  title: string;
  description: string;
  actionLabel: string;
  variant?: 'primary' | 'danger';
  initialReason?: string;
  optional?: boolean;
  minLength?: number;
  maxLength?: number;
  submit: (reason: string) => Promise<void>;
  focusFallback?: () => HTMLElement | null;
}

export function ActionReasonDialog({ action, onClose }: { action: ActionReason; onClose: () => void }) {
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
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const submitting = useRef(false);
  const mounted = useRef(true);
  const reasonId = useId();
  const limitsId = useId();
  const errorId = useId();
  const descriptionId = useId();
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
      await action.submit(trimmed);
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
