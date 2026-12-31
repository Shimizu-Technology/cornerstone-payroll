import { useEffect, useRef, useState, type ReactElement } from 'react';
import { CircleAlert, CircleCheck, FileUp } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { sentMessage } from '@/lib/tax-portal';
import { cn, formatDate, formatGuamDate } from '@/lib/utils';
import {
  isViewOnlyLink, type TaxPortalActionItem, type TaxPortalDocumentRequest, type TaxPortalLink, type TaxPortalReturn, type TaxPortalUploadResult,
} from '@/services/tax-portal';
import { PortalUploadForm } from './PortalUploadForm';

const FILE_PROBLEM: Record<'infected' | 'error', string> = {
  infected: 'The file you sent has a virus in it, so we can’t open it. Please send a clean copy.',
  error: 'We couldn’t check the file you sent, so we can’t open it. Please send it again.',
};

function RequestRow({ request, canSend, open, locked, link, taxReturn, onOpen, onClose, onUploaded, onBusyChange }: {
  request: TaxPortalDocumentRequest;
  canSend: boolean;
  open: boolean;
  /** A file is being sent for another one; its form stays open until that has finished. */
  locked: boolean;
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  onOpen: () => void;
  onClose: () => void;
  onUploaded: (result: TaxPortalUploadResult) => void;
  onBusyChange: (busy: boolean) => void;
}): ReactElement {
  const needed = request.status === 'needed';
  const Icon = needed ? CircleAlert : CircleCheck;
  return (
    <li id={`portal-request-${request.id}`} tabIndex={-1} className="space-y-4 rounded-xl border border-neutral-200 bg-white p-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="flex min-w-0 gap-3">
          <Icon aria-hidden="true" className={cn('mt-0.5 h-5 w-5 shrink-0', needed ? 'text-warning-700' : 'text-success-700')} />
          <div className="min-w-0 space-y-0.5 text-sm leading-6 text-neutral-700">
            <p className="break-words text-base font-semibold text-neutral-950 [overflow-wrap:anywhere]">{request.label}</p>
            {needed ? (
              <>
                {request.needed_by && <p className="font-medium text-neutral-900">Needed by {formatDate(request.needed_by)}</p>}
                {request.file_problem && <p className="font-medium text-danger-800">{FILE_PROBLEM[request.file_problem]}</p>}
                {request.ask_again_reason && <p className="break-words [overflow-wrap:anywhere]">We need this again: {request.ask_again_reason}</p>}
                {request.note && <p className="break-words [overflow-wrap:anywhere]">{request.note}</p>}
              </>
            ) : (
              <p>{request.on_paper ? 'Thanks, we got it on paper' : 'Thanks, we got it'}{request.received_at ? ` · ${formatGuamDate(request.received_at)}` : ''}</p>
            )}
          </div>
        </div>
        {needed && canSend && !open && (
          <Button type="button" className="w-full shrink-0 sm:w-auto" disabled={locked} aria-label={`Send this: ${request.label}`} onClick={onOpen}>
            <FileUp aria-hidden="true" className="mr-2 h-4 w-4" />Send this
          </Button>
        )}
      </div>
      {needed && canSend && open && <PortalUploadForm link={link} taxReturn={taxReturn} request={request} onUploaded={onUploaded} onCancel={onClose} onBusyChange={onBusyChange} />}
    </li>
  );
}

/**
 * Exactly what the tax preparer asked for on a return, each with its own way
 * to send it. Render it even with nothing asked for: if staff take the last
 * one off while the client is sending it, this still says what became of the file.
 */
export function PortalDocumentRequests({ link, taxReturn, requests, status, onUploaded }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  requests: TaxPortalDocumentRequest[];
  /** The server's one line for the whole list: how many are waiting, or that everything is in. */
  status?: TaxPortalActionItem;
  onUploaded: (result: TaxPortalUploadResult) => void;
}): ReactElement | null {
  const [openId, setOpenId] = useState<number | null>(null);
  const [said, setSaid] = useState<{ requestId: number; answered: boolean; text: string }>();
  const [sending, setSending] = useState(false);
  const [focusId, setFocusId] = useState<number | 'message'>();
  const sectionRef = useRef<HTMLElement>(null);
  const viewOnly = isViewOnlyLink(link);
  const canSend = !viewOnly && taxReturn.documents_enabled;
  const waiting = requests.some((request) => request.status === 'needed');
  // "Thanks" goes once the same thing is needed again (the virus check refused the file, say).
  const message = said && !(said.answered && requests.some((request) => request.id === said.requestId && request.status === 'needed')) ? said : undefined;
  const done = status?.kind === 'all_documents_received';

  // The form or button that had the focus is gone, so the row it was in takes it, or the explanation when there is one.
  useEffect(() => {
    if (focusId === undefined) return;
    sectionRef.current?.querySelector<HTMLElement>(focusId === 'message' ? '#portal-request-message' : `#portal-request-${focusId}`)?.focus({ preventScroll: true });
    setFocusId(undefined);
  }, [focusId]);

  const listed = requests.length > 0;
  if (!listed && !message) return null;
  return (
    <section ref={sectionRef} aria-labelledby={listed ? 'portal-requests-title' : undefined} aria-label={listed ? undefined : 'Your file'} className="space-y-3">
      {listed && <h2 id="portal-requests-title" className="text-lg font-bold text-neutral-950">{waiting ? 'What we need from you' : 'What we asked for'}</h2>}
      {listed && status && (
        <p role="status" className={cn('flex gap-3 rounded-xl border p-4 text-sm font-medium leading-6', done ? 'border-success-200 bg-success-50 text-success-950' : 'border-warning-200 bg-warning-50 text-warning-950')}>
          {done ? <CircleCheck aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0" /> : <CircleAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0" />}
          <span>{status.message}</span>
        </p>
      )}
      {listed && <ul aria-label="Documents we asked for" className="space-y-2">
        {requests.map((request) => (
          <RequestRow
            key={request.id}
            request={request}
            canSend={canSend}
            open={openId === request.id}
            locked={sending && openId !== request.id}
            link={link}
            taxReturn={taxReturn}
            onOpen={() => { setSaid(undefined); setOpenId(request.id); }}
            onClose={() => { setOpenId(null); setFocusId(request.id); }}
            onUploaded={(result) => {
              const { answered, text } = sentMessage(result, request.label);
              setOpenId(null);
              setFocusId(answered ? request.id : 'message');
              setSaid({ requestId: request.id, answered, text });
              onUploaded(result);
            }}
            onBusyChange={setSending}
          />
        ))}
      </ul>}
      {/* The row itself says "Thanks, we got it", so that is only read out; a file that crossed with a change is explained. */}
      <div id="portal-request-message" tabIndex={-1} aria-live="polite" className={message?.answered ? 'sr-only' : 'rounded-xl focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300'}>
        {message && (message.answered ? message.text : <Alert tone="warning" role="none">{message.text}</Alert>)}
      </div>
      {waiting && !viewOnly && !taxReturn.documents_enabled && <Alert tone="info">You can’t send files here for this return right now. Contact your tax preparer to send these another way.</Alert>}
    </section>
  );
}
