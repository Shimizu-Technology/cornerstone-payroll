import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { FileQuestion } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';
import { RequestFileDialog } from '@/components/client-portal/RequestFileDialog';
import { sentFileMarkedWrong } from '@/components/client-portal/portalFiles';
import { formatDate } from '@/lib/display-date';
import { guamToday } from '@/lib/tax-practice';
import { formatGuamDate } from '@/lib/utils';
import { adminPortalFileRequestsApi, type PortalFileRequest } from '@/services/api';

// The files the firm asked this client for and hasn't accepted yet. Answering,
// accepting and asking again stay in the request's conversation in Messages.
export function FilesStillNeeded({ companyId }: { companyId: number }): ReactElement {
  const [requests, setRequests] = useState<PortalFileRequest[] | null>(null);
  const [total, setTotal] = useState(0);
  const [failed, setFailed] = useState(false);
  const [asking, setAsking] = useState(false);
  const version = useRef(0);

  const load = useCallback(async (): Promise<void> => {
    const request = ++version.current;
    setFailed(false);
    try {
      const response = await adminPortalFileRequestsApi.list({ per_page: 50 });
      if (request !== version.current) return;
      setRequests(response.data);
      setTotal(response.meta?.total_count ?? response.data.length);
    } catch {
      if (request === version.current) setFailed(true);
    }
  }, []);

  useEffect(() => {
    const reload = (): void => { void load(); };
    reload();
    window.addEventListener('portal-work-changed', reload);
    return () => { version.current += 1; window.removeEventListener('portal-work-changed', reload); };
  }, [load]);

  const today = guamToday();
  return (
    <Card role="region" aria-labelledby="files-still-needed">
      <CardContent className="space-y-3 pt-5 sm:pt-6">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <h2 id="files-still-needed" className="text-lg font-semibold text-neutral-950">What we still need{requests && total > 0 ? ` (${total})` : ''}</h2>
          <Button type="button" variant="outline" className="min-h-11" onClick={() => setAsking(true)}><FileQuestion className="mr-2 h-4 w-4" aria-hidden />Ask for a file</Button>
        </div>
        {failed ? (
          <div role="alert" className="flex flex-wrap items-center gap-3 text-sm text-neutral-700">
            <span>Couldn’t check what the client still owes you.</span>
            <Button type="button" variant="outline" className="min-h-11" onClick={() => void load()}>Try again</Button>
          </div>
        ) : !requests ? <p className="text-sm text-neutral-600">Checking…</p>
          : requests.length === 0 ? <p className="text-sm text-neutral-600">Nothing. There is no open request for a file.</p> : (
            <ul className="divide-y divide-neutral-100">
              {requests.map(request => (
                <li key={request.id} className="flex flex-col gap-2 py-3 first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
                  <div className="min-w-0">
                    <p className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{request.title}</p>
                    <p className="text-sm text-neutral-600 [overflow-wrap:anywhere]">
                      {[`Asked ${formatGuamDate(request.created_at)}${request.requested_by_name ? ` by ${request.requested_by_name}` : ''}`,
                        request.due_on ? `Needed by ${formatDate(request.due_on)}` : null,
                        request.employee_name ? `For ${request.employee_name}` : null,
                        request.payroll_submission_period_label ? `Pay period ${request.payroll_submission_period_label}` : null].filter(Boolean).join(' · ')}
                    </p>
                    {sentFileMarkedWrong(request) && <p className="text-sm text-neutral-700">The client says the file they sent was the wrong one.</p>}
                  </div>
                  <div className="flex shrink-0 flex-wrap items-center gap-3">
                    {request.status === 'responded' ? <Badge variant="info">They sent it</Badge>
                      : request.due_on && request.due_on < today ? <Badge variant="warning">Late</Badge>
                        : <Badge variant="default">Waiting for the client</Badge>}
                    <Link to={`/companies/${companyId}/client-messages?thread_id=${request.thread_id}&request=${request.id}`}
                      aria-label={`${request.status === 'responded' ? 'Check the file' : 'Open the request'}: ${request.title}`}
                      className="inline-flex min-h-11 items-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-900 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                      {request.status === 'responded' ? 'Check the file' : 'Open the request'}
                    </Link>
                  </div>
                </li>
              ))}
            </ul>
          )}
        {requests && total > requests.length && <p className="text-sm text-neutral-600">Showing the newest {requests.length} of {total}. The rest are in Messages.</p>}
        {asking && <RequestFileDialog open onOpenChange={setAsking} threadId={null} onCreated={() => void load()} />}
      </CardContent>
    </Card>
  );
}
