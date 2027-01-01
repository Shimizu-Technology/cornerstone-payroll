import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { plainDay } from '@/lib/tax-portal';
import type { TaxPortalDocumentRequest, TaxPortalLink, TaxPortalReturn, TaxPortalUploadResult } from '@/services/tax-portal';
import { PortalUploadForm } from './PortalUploadForm';

const FILE_PROBLEM: Record<'infected' | 'error', string> = {
  infected: 'The file you sent has a virus in it, so we can’t open it. Please send a clean copy.',
  error: 'We couldn’t check the file you sent, so we can’t open it. Please send it again.',
};
const CARD = 'space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5';
/** The one button when we need papers but asked for none by name. */
const ANY = 'any';

/**
 * Each paper the office needs, with its own way to send it. Render it even
 * with nothing asked for: if staff take the last one off while the client is
 * sending it, this still says what became of the file.
 */
export function PortalDocumentRequests({ link, taxReturn, canSend, onUploaded }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  canSend: boolean;
  onUploaded: (result: TaxPortalUploadResult) => void;
}): ReactElement | null {
  const [said, setSaid] = useState<{ requestId?: number; answered: boolean; text: string }>();
  const [sending, setSending] = useState<TaxPortalDocumentRequest | typeof ANY>();
  const messageRef = useRef<HTMLDivElement>(null);
  const requests = taxReturn.document_requests;
  const needed = requests.filter((request) => request.status === 'needed');
  // A file on its way keeps its card until it settles, whatever staff do meanwhile, so its answer or problem is never lost.
  const shown = sending && sending !== ANY && !needed.some((request) => request.id === sending.id) ? [...needed, sending] : needed;
  const showAny = canSend && (sending === ANY || (taxReturn.papers_needed === ANY));
  // "Thanks" goes once the same thing is needed again (the virus check refused the file, say).
  const message = said && !(said.answered && needed.some((request) => request.id === said.requestId)) ? said : undefined;

  // The button that had the focus is gone with its card, so what happened takes it.
  useEffect(() => { if (said) messageRef.current?.focus(); }, [said]);

  const sentFor = (request?: TaxPortalDocumentRequest) => (result: TaxPortalUploadResult, { answered, text }: { answered: boolean; text: string }) => {
    setSaid({ requestId: request?.id ?? result.document_request?.request?.id, answered, text });
    onUploaded(result);
  };

  if (shown.length === 0 && !showAny && !message) return null;
  return (
    <section aria-label="Papers we need" className="flex flex-col gap-3">
      <div ref={messageRef} tabIndex={-1} aria-live="polite" className="rounded-xl empty:hidden focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        {message && <Alert tone={message.answered || !message.requestId ? 'success' : 'warning'} role="none" className="[overflow-wrap:anywhere]">{message.text}</Alert>}
      </div>
      {shown.length > 0 && (
        <ul aria-label="Papers we need" className="space-y-3">
          {shown.map((request) => (
            <li key={request.id} className={CARD}>
              <div className="space-y-1 text-base leading-7 text-neutral-700 [overflow-wrap:anywhere]">
                <h2 className="text-lg font-bold leading-snug text-neutral-950">{request.label}</h2>
                {request.file_problem && <p className="font-semibold text-danger-800">{FILE_PROBLEM[request.file_problem]}</p>}
                {request.ask_again_reason && <p className="text-neutral-950">We need this again: {request.ask_again_reason}</p>}
                {request.note && <p className="whitespace-pre-line">{request.note}</p>}
                {request.needed_by && <p className="font-semibold text-neutral-950">We need it by {plainDay(request.needed_by)}</p>}
              </div>
              {canSend && (
                <PortalUploadForm
                  link={link}
                  taxReturn={taxReturn}
                  request={request}
                  startLabel={`Send ${request.label}`}
                  locked={sending !== undefined && (sending === ANY || sending.id !== request.id)}
                  onUploaded={sentFor(request)}
                  onBusyChange={(busy) => setSending(busy ? request : undefined)}
                />
              )}
            </li>
          ))}
        </ul>
      )}
      {showAny && (
        <div className={CARD}>
          <PortalUploadForm link={link} taxReturn={taxReturn} startLabel="Send a paper" onUploaded={sentFor()} onBusyChange={(busy) => setSending(busy ? ANY : undefined)} />
        </div>
      )}
    </section>
  );
}
