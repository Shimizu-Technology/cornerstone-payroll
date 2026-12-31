import type { ReactElement } from 'react';
import { formatDate } from '@/lib/payrollSubmissionFormat';
import type { ChangeRow } from '@/services/payrollSubmissions';

/** What the firm decided about a raise, under the raise. */
export function RaiseAnswer({ answer }: { answer: NonNullable<ChangeRow['answer']> }): ReactElement {
  if (answer.status === 'approved') return <span className="block font-medium text-success-800">Approved{answer.starts_on ? `, starting ${formatDate(answer.starts_on)}` : ''}</span>;
  if (answer.status === 'set_up') return <span className="block font-medium text-success-800">Done. Their pay was changed on their page.</span>;
  return <span className="block whitespace-pre-wrap break-words font-medium text-danger-800">Declined{answer.reason ? `: ${answer.reason}` : ''}</span>;
}
