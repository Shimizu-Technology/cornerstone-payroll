import { useId, useState } from 'react';
import { Button } from '@/components/ui/button';

/**
 * A client manager gives a reason before opening a full (unmasked) form copy.
 * The API keeps the reason in the audit log and also asks for the manager's
 * own fresh second sign-in step.
 *
 * Not a <form>: it can sit inside another form (the employee form, through
 * ContractorW9Section), where a nested form's submit would also save the
 * employee. Its buttons are type="button" and the textarea isn't `required`,
 * so it never submits or blocks the form around it.
 */
export function FullCopyReasonForm({ busy, onCancel, onSubmit }: {
  busy: boolean;
  onCancel: () => void;
  onSubmit: (reason: string) => void;
}) {
  const [reason, setReason] = useState('');
  const id = useId();
  const ready = !busy && Boolean(reason.trim());
  return (
    <div role="group" aria-label="Full copy reason" className="max-w-lg space-y-3 rounded-xl border border-neutral-200 p-4">
      <label className="block text-sm font-medium text-neutral-800" htmlFor={id}>Why do you need the full copy?</label>
      <p className="text-sm text-neutral-600">The full copy shows the whole taxpayer ID. Your reason is saved with the download record. Don&apos;t type a taxpayer ID here.</p>
      <textarea
        id={id}
        className="w-full rounded-lg border border-neutral-300 p-2 text-base sm:text-sm"
        rows={2}
        maxLength={500}
        aria-required="true"
        value={reason}
        onChange={(event) => setReason(event.target.value)}
      />
      <div className="flex flex-wrap gap-2">
        <Button type="button" disabled={!ready} onClick={() => { if (ready) onSubmit(reason.trim()); }}>
          {busy ? 'Opening…' : 'Download full copy'}
        </Button>
        <Button type="button" variant="outline" disabled={busy} onClick={onCancel}>Cancel</Button>
      </div>
    </div>
  );
}
