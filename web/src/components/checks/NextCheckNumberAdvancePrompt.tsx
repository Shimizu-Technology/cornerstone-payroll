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
 * forward. Shown in place, not as another dialog; focus moves to it so
 * keyboard and screen-reader users land on the question.
 */
export function NextCheckNumberAdvancePrompt({ advance, saving = false, onConfirm, onCancel }: NextCheckNumberAdvancePromptProps) {
  const headingId = useId();
  const headingRef = useRef<HTMLParagraphElement>(null);
  const { current, proposed } = advance;

  // New numbers (the server's, after someone else moved the counter) are asked about afresh.
  useEffect(() => {
    headingRef.current?.focus();
  }, [current, proposed]);

  return (
    <section aria-labelledby={headingId} className="rounded-xl border border-amber-400 bg-white px-3 py-4 text-sm leading-6 text-neutral-800 shadow-sm sm:px-4">
      <div className="flex items-start gap-3">
        <TriangleAlert aria-hidden="true" className="mt-1 hidden h-5 w-5 shrink-0 text-amber-700 sm:block" />
        <div className="min-w-0 space-y-2">
          <p id={headingId} ref={headingRef} tabIndex={-1} className="text-base font-semibold text-neutral-950 outline-none">
            Next check number will change from {current} to {proposed}.
          </p>
          <p>
            Saving these check numbers moves this client&apos;s automatic next check number forward. Future pay periods will start at check {proposed} instead of {current}.
          </p>
          <p>
            If this isn&apos;t what you meant, choose Cancel to review the numbers. Nothing is saved until you confirm. Someone with Check printing setup access can also set the next check number back down later, as long as no check uses those numbers.
          </p>
        </div>
      </div>
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:justify-end">
        <Button variant="outline" className="w-full sm:w-auto" onClick={onCancel} disabled={saving}>Cancel — review numbers</Button>
        <Button className="w-full sm:w-auto" loading={saving} loadingLabel="Saving…" onClick={onConfirm}>Confirm and save check numbers</Button>
      </div>
    </section>
  );
}
