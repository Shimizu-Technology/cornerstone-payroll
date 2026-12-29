import type { ReactElement } from 'react';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { cn } from '@/lib/utils';
import { AskFirm } from './AskFirm';

/**
 * Said where a client looks for "what day do I send, what day do I approve?"
 * when the firm hasn't put those days in the app (its firm tools are off).
 * It never guesses a date: it says so, and offers a way to ask.
 */
export function NoSendByDaysNote({ className = '' }: { className?: string }): ReactElement {
  const firm = useFirmName();
  return (
    <section aria-labelledby="no-send-by-days" className={cn('space-y-2 rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700', className)}>
      <h2 id="no-send-by-days" className="text-base font-semibold text-neutral-950">Send-by and approve-by days</h2>
      <p>{sentenceStart(firm)} hasn’t put send-by or approve-by days here. Ask {firm} which day to send your files and which day to approve payroll.</p>
      <AskFirm question="Which day do you send files and approve payroll?" subject="Send-by and approve-by days"
        body="Which day should we send our payroll files, and which day do we need to approve payroll, for each payday?" />
    </section>
  );
}
