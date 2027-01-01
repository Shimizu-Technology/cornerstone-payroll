import { useMemo, useState, type ReactElement } from 'react';
import { plainDay, type SentNews } from '@/lib/tax-portal';
import type { TaxPortalDocumentRequest, TaxPortalLink, TaxPortalReturn, TaxPortalUploadResult } from '@/services/tax-portal';
import { PortalNews } from './PortalNews';
import { PortalUploadForm, type UploadProblem } from './PortalUploadForm';

const FILE_PROBLEM: Record<'infected' | 'error', { what: string; next: string }> = {
  infected: { what: 'The file sent for this has a virus in it, so we can’t open it.', next: 'Please send a clean copy.' },
  error: { what: 'We couldn’t check the file sent for this, so we can’t open it.', next: 'Please send it again.' },
};
const CARD = 'space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5';
/** The one button when we need papers but asked for none by name. */
const ANY = 'any';

/**
 * Each paper the office needs, with its own way to send it. Render it even
 * with nothing asked for: if staff take the last one off while the client is
 * sending it, this still says what became of the file.
 */
export function PortalDocumentRequests({ link, taxReturn, canSend, news, onPick, onUploaded }: {
  link: TaxPortalLink;
  taxReturn: TaxPortalReturn;
  canSend: boolean;
  /** What became of the last file sent from here. */
  news?: SentNews;
  onPick: () => void;
  onUploaded: (result: TaxPortalUploadResult, news: SentNews) => void;
}): ReactElement | null {
  const [sending, setSending] = useState<TaxPortalDocumentRequest | typeof ANY>();
  const [holdingAny, setHoldingAny] = useState(false);
  const [failed, setFailed] = useState<{ request: TaxPortalDocumentRequest; problem: UploadProblem }>();
  const requests = taxReturn.document_requests;
  const needed = requests.filter((request) => request.status === 'needed');
  // A file on its way keeps its card until it settles, whatever staff do meanwhile, so its answer or problem is never lost.
  const sendingFor = sending === ANY ? undefined : sending;
  const shown = sendingFor && !needed.some((request) => request.id === sendingFor.id) ? [...needed, sendingFor] : needed;
  const showAny = (canSend && taxReturn.papers_needed === ANY) || holdingAny;

  // A file that couldn't be sent says so on its own card. Once that is gone it says so here, without advice to try again.
  const onItsCard = canSend && shown.some((request) => request.id === failed?.request.id);
  const inNow = requests.some((request) => request.id === failed?.request.id && request.status === 'received');
  const lost = useMemo(() => {
    if (!failed || onItsCard) return undefined;
    const now = !canSend ? failed.problem.next : `We ${inNow ? 'already have' : 'don’t need'} “${failed.request.label}”${inNow ? '' : ' any more'}.`;
    return { tone: 'error' as const, text: [failed.problem.what, now].filter(Boolean).join(' ') };
  }, [failed, onItsCard, canSend, inNow]);

  const pick = () => {
    setFailed(undefined);
    onPick();
  };

  const message = news ?? lost;
  if (shown.length === 0 && !showAny && !message) return null;
  return (
    <section aria-label="Papers we need" className="flex flex-col gap-3">
      <PortalNews news={message} />
      {shown.length > 0 && (
        <ul aria-label="Papers we need" className="space-y-3">
          {shown.map((request) => (
            <li key={request.id} className={CARD}>
              <div className="space-y-1 text-base leading-7 text-neutral-700 [overflow-wrap:anywhere]">
                <h2 className="text-lg font-bold leading-snug text-neutral-950">{request.label}</h2>
                {request.file_problem && (
                  <p className="font-semibold text-danger-800">{FILE_PROBLEM[request.file_problem].what}{canSend && ` ${FILE_PROBLEM[request.file_problem].next}`}</p>
                )}
                {request.ask_again_reason && <p className="text-neutral-950">We need this again: {request.ask_again_reason}</p>}
                {request.note && <p className="whitespace-pre-line">{request.note}</p>}
                {request.needed_by && <p className="font-semibold text-neutral-950">We need it by {plainDay(request.needed_by)}</p>}
              </div>
              {(canSend || sendingFor?.id === request.id) && (
                <PortalUploadForm
                  link={link}
                  taxReturn={taxReturn}
                  request={request}
                  startLabel={`Send ${request.label}`}
                  locked={sending !== undefined && sendingFor?.id !== request.id}
                  onPick={pick}
                  onUploaded={onUploaded}
                  onFailed={(problem) => setFailed({ request, problem })}
                  onBusyChange={(busy) => setSending(busy ? request : undefined)}
                />
              )}
            </li>
          ))}
        </ul>
      )}
      {showAny && (
        <div className={CARD}>
          <PortalUploadForm
            link={link}
            taxReturn={taxReturn}
            requests={needed}
            startLabel="Send a paper"
            locked={sendingFor !== undefined}
            onPick={pick}
            onUploaded={onUploaded}
            onBusyChange={(busy) => setSending(busy ? ANY : undefined)}
            onHoldChange={setHoldingAny}
          />
        </div>
      )}
    </section>
  );
}
