import type { ReactElement } from 'react';
import { plainDay } from '@/lib/tax-portal';
import type { TaxPortalDocumentRequest } from '@/services/tax-portal';
import { PortalUploadForm, type PortalUploads } from './PortalUploadForm';

const FILE_PROBLEM: Record<'infected' | 'error', { what: string; next: string }> = {
  infected: { what: 'The file sent for this has a virus in it, so we can’t open it.', next: 'Please send a clean copy.' },
  error: { what: 'We couldn’t check the file sent for this, so we can’t open it.', next: 'Please send it again.' },
};

/** Each paper the office asked for by name and still needs, with its own way to send it. */
export function PortalDocumentRequests({ requests, canSend, sending, uploads }: {
  requests: TaxPortalDocumentRequest[];
  canSend: boolean;
  /** The one a file is on its way for. It keeps its card until that settles, whatever staff do meanwhile. */
  sending?: TaxPortalDocumentRequest;
  uploads: (request: TaxPortalDocumentRequest) => PortalUploads;
}): ReactElement | null {
  const needed = requests.filter((request) => request.status === 'needed');
  const shown = sending && !needed.some((request) => request.id === sending.id) ? [...needed, sending] : needed;
  if (shown.length === 0) return null;
  return (
    <ul aria-label="Papers we need" className="space-y-3">
      {shown.map((request) => (
        <li key={request.id} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
          <div className="space-y-1 text-base leading-7 text-neutral-700 [overflow-wrap:anywhere]">
            <h2 className="text-lg font-bold leading-snug text-neutral-950">{request.label}</h2>
            {request.file_problem && (
              <p className="font-semibold text-danger-800">{FILE_PROBLEM[request.file_problem].what}{canSend && ` ${FILE_PROBLEM[request.file_problem].next}`}</p>
            )}
            {request.ask_again_reason && <p className="text-neutral-950">We need this again: {request.ask_again_reason}</p>}
            {request.note && <p className="whitespace-pre-line">{request.note}</p>}
            {request.needed_by && <p className="font-semibold text-neutral-950">We need it by {plainDay(request.needed_by)}</p>}
          </div>
          {(canSend || sending?.id === request.id) && <PortalUploadForm {...uploads(request)} request={request} startLabel={`Send ${request.label}`} />}
        </li>
      ))}
    </ul>
  );
}
