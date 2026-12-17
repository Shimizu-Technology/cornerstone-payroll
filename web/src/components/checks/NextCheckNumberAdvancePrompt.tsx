import { useEffect, useId, useRef } from 'react';
import { TriangleAlert } from 'lucide-react';
import { Button } from '@/components/ui/button';
import type { NextCheckNumberAdvance } from './nextCheckNumberAdvance';

interface NextCheckNumberAdvancePromptProps {
  advance: NextCheckNumberAdvance;
  saving?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}

/**
 * Asks before a check-number save moves the client's next check number
 * forward. Shown in place, not as another dialog. Focus moves to Cancel,
 * which reads out the question, so Tab goes straight on to Confirm (a
 * dialog's Tab order skips anything that isn't a control).
 */
export function NextCheckNumberAdvancePrompt({ advance, saving = false, onConfirm, onCancel }: NextCheckNumberAdvancePromptProps) {
  const headingId = useId();
  const explanationId = useId();
  const cancelRef = useRef<HTMLButtonElement>(null);
  const { current, proposed } = advance;

  // New numbers (the server's, after someone else moved the counter) are asked about afresh.
  useEffect(() => {
    cancelRef.current?.focus();
  }, [current, proposed]);

  return (
    <section role="group" aria-labelledby={headingId} aria-describedby={explanationId} className="rounded-xl border border-amber-400 bg-white px-3 py-4 text-sm leading-6 text-neutral-800 shadow-sm sm:px-4">
      <div className="flex items-start gap-3">
        <TriangleAlert aria-hidden="true" className="mt-1 hidden h-5 w-5 shrink-0 text-amber-700 sm:block" />
        <div className="min-w-0 space-y-2">
          <p id={headingId} className="text-base font-semibold text-neutral-950">
            Next check number will change from {current} to {proposed}.
          </p>
          <p id={explanationId}>
            Saving these check numbers moves this client&apos;s automatic next check number forward. Future pay periods will start at check {proposed} instead of {current}.
          </p>
          <p>
            If this isn&apos;t what you meant, choose Cancel to review the numbers. Nothing is saved until you confirm. Someone with Check printing setup access can also set the next check number back down later, as long as no check uses those numbers.
          </p>
        </div>
      </div>
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:justify-end">
        <Button ref={cancelRef} variant="outline" className="w-full sm:w-auto" aria-describedby={`${headingId} ${explanationId}`} onClick={onCancel} disabled={saving}>Cancel — review numbers</Button>
        <Button className="w-full sm:w-auto" loading={saving} loadingLabel="Saving…" onClick={onConfirm}>Confirm and save check numbers</Button>
      </div>
    </section>
  );
}
