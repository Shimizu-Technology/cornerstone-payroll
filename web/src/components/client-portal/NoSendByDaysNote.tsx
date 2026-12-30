import { useId, type ReactElement } from 'react';
import { useCompany } from '@/contexts/CompanyContext';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { cn } from '@/lib/utils';
import { AskFirm } from './AskFirm';

/**
 * Said where a client looks for "what day do I send, what day do I approve?"
 * when the firm hasn't put those days in the app (its firm tools are off).
 * It never guesses a date: it says so, and offers a way to ask. It leaves out
 * a half the company already doesn't do (no files sent here, no approval), and
 * a view-only login, who can do neither, doesn't see it.
 */
export function NoSendByDaysNote({ className = '', filesDone = false }: { className?: string; filesDone?: boolean }): ReactElement | null {
  const firm = useFirmName();
  const Firm = sentenceStart(firm);
  const viewOnly = useClientViewOnly();
  const { activeCompany } = useCompany();
  const headingId = useId();
  const sends = !filesDone && activeCompany?.portal_payroll_files_enabled !== false;
  const approves = activeCompany?.client_payroll_approval_required !== false;
  // Until the company is loaded, nothing says which halves it does.
  if (!activeCompany || viewOnly || (!sends && !approves)) return null;
  const both = sends && approves;
  const title = both ? 'Send-by and approve-by days' : sends ? 'Send-by days' : 'Approve-by days';
  const days = both ? 'send-by or approve-by days' : sends ? 'send-by days' : 'approve-by days';
  const ask = both ? 'which day to send your files and which day to approve payroll'
    : sends ? 'which day to send your files' : 'which day to approve payroll';
  const question = both ? 'Which day do we send files and approve payroll?' : sends ? 'Which day do we send files?' : 'Which day do we approve payroll?';
  const body = both ? 'Which day should we send our payroll files, and which day do we need to approve payroll, for each payday?'
    : sends ? 'Which day should we send our payroll files for each payday?' : 'Which day do we need to approve payroll for each payday?';
  return (
    <section aria-labelledby={headingId} className={cn('space-y-2 rounded-xl border border-neutral-200 bg-white p-4 text-sm text-neutral-700', className)}>
      <h2 id={headingId} className="text-base font-semibold text-neutral-950">{title}</h2>
      <p>{Firm} hasn’t put {days} here. Ask {firm} {ask}.</p>
      <AskFirm question={question} subject={title} body={body} />
    </section>
  );
}
