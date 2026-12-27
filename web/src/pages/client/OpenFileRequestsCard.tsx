import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { FileQuestion } from 'lucide-react';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { formatDate } from '@/lib/payrollSubmissionFormat';
import type { ClientOpenFileRequest } from '@/services/api';

/** Where a request is answered: its conversation in Messages, opened on that request. */
export function fileRequestPath(request: Pick<ClientOpenFileRequest, 'id' | 'thread_id'>): string {
  return `/messages?thread_id=${request.thread_id}&request=${request.id}`;
}

// Files the firm asked for and is still waiting on, with or without a pay
// period: what, by when, and a button to the request. Shown on the home page
// whether or not the firm's payroll dashboard is on.
export function OpenFileRequestsCard({ requests, readOnly }: { requests: ClientOpenFileRequest[]; readOnly: boolean }): ReactElement | null {
  const firm = useFirmName();
  if (!requests.length) return null;
  return (
    <Card role="region" aria-labelledby="open-file-requests-heading" className="border-warning-200 bg-warning-50/50">
      <CardHeader>
        <h2 id="open-file-requests-heading" className="flex items-center gap-2 font-display text-lg font-bold tracking-tight text-neutral-950">
          <FileQuestion className="h-5 w-5 shrink-0" aria-hidden />
          {requests.length === 1 ? `${sentenceStart(firm)} asked for a file` : `${sentenceStart(firm)} asked for ${requests.length} files`}
        </h2>
      </CardHeader>
      <CardContent className="text-sm">
        <ul className="divide-y divide-warning-100">
          {requests.map(request => (
            <li key={request.id} className="flex flex-col gap-2 py-3 first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
              <div className="min-w-0">
                <p className="break-words font-medium text-neutral-950 [overflow-wrap:anywhere]">{request.title}</p>
                <p className="text-neutral-700">
                  {[request.due_on ? `Needed by ${formatDate(request.due_on)}` : 'No due date',
                    request.employee_name ? `For ${request.employee_name}` : null,
                    request.payroll_submission_period_label ? `Pay period ${request.payroll_submission_period_label}` : null].filter(Boolean).join(' · ')}
                </p>
              </div>
              <Link to={fileRequestPath(request)} aria-label={`${readOnly ? 'View the request' : 'Send the file'}: ${request.title}`}
                className={readOnly
                  ? 'inline-flex min-h-11 shrink-0 items-center justify-center rounded-full border border-neutral-300 bg-white px-5 py-2 text-sm font-semibold text-neutral-900 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2'
                  : 'inline-flex min-h-11 shrink-0 items-center justify-center rounded-full bg-primary-700 px-5 py-2 text-sm font-semibold text-white hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2'}>
                {readOnly ? 'View the request' : 'Send the file'}
              </Link>
            </li>
          ))}
        </ul>
      </CardContent>
    </Card>
  );
}
