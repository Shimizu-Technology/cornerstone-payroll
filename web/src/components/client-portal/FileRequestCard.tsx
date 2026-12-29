import { useEffect, useRef, useState, type ReactElement } from 'react';
import { CheckCircle2, FileQuestion, RotateCcw, Upload, XCircle } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { LabeledTextarea } from '@/components/payroll-submissions/LabeledTextarea';
import { formatDate, formatGuam } from '@/lib/payrollSubmissionFormat';
import { adminPortalFileRequestsApi, clientPortalFileRequestsApi, type PortalFileRequest } from '@/services/api';
import { MessageComposer } from './MessageComposer';
import { CATEGORY_LABELS, sentFileMarkedWrong, type PortalDocumentsApi } from './portalFiles';
import { ViewOnlyNotice } from './ViewOnlyNotice';
import { WhoToCall } from './WhoToCall';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { supportToken } from '@/support/grant';
import { useSupportSession } from '@/lib/support-session';
import { useFeedback } from '@/components/ui/action-feedback';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

function badgeVariant(status: PortalFileRequest['status']): 'warning' | 'info' | 'success' | 'default' {
  if (status === 'requested') return 'warning';
  if (status === 'responded') return 'info';
  if (status === 'accepted') return 'success';
  return 'default';
}

// What the client reads: only what the app knows. Staff downloads aren't
// recorded, so nothing says "opened"; a sent file says when it was sent.
const CLIENT_BADGE: Record<PortalFileRequest['status'], string> = {
  requested: 'Waiting for your file', responded: 'Sent', accepted: 'Accepted', withdrawn: 'No longer needed',
};

function clientBadge(request: PortalFileRequest): string {
  return sentFileMarkedWrong(request) ? 'Still needed' : CLIENT_BADGE[request.status];
}

// The client said the file they sent was wrong: each side's words for it.
function setAsideText(request: PortalFileRequest, audience: 'client' | 'staff', firm: string): string | null {
  if (!sentFileMarkedWrong(request) || !request.responded_at) return null;
  const sent = formatGuam(request.responded_at);
  // Names the file still owed (this request's title), so it can't be read as
  // the payday's other files, which the staff board lists separately.
  return audience === 'client'
    ? `You said the file sent ${sent} for “${request.title}” was the wrong one. ${sentenceStart(firm)} still needs the right file.`
    : `The client said the file sent ${sent} for “${request.title}” was the wrong one. The right one is coming.`;
}

function requestDetails(request: PortalFileRequest): string[] {
  return [
    CATEGORY_LABELS[request.category] ?? request.category,
    request.employee_name ? `For ${request.employee_name}` : null,
    request.payroll_submission_period_label ? `Pay period ${request.payroll_submission_period_label}` : null,
    request.due_on ? `Needed by ${formatDate(request.due_on)}` : null,
  ].filter((detail): detail is string => Boolean(detail));
}

// The request itself, with its current state for both sides. The client
// answers in FileRequestAnswer, outside the scrolling conversation; staff
// accept the exact file they reviewed, ask again with a note, or withdraw it.
export function FileRequestCard({ request, audience, onChanged }: {
  request: PortalFileRequest;
  audience: 'client' | 'staff';
  onChanged: () => void | Promise<void>;
}): ReactElement {
  const viewOnly = useClientViewOnly();
  const firm = useFirmName();
  const client = audience === 'client';
  const [askingAgain, setAskingAgain] = useState(false);
  const [note, setNote] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const { notify } = useFeedback();
  const keys = useRef(new Map<string, { identity: string; key: string }>());
  const outstanding = request.status === 'requested' || request.status === 'responded';

  const retryKey = (action: string, identity: string): string => {
    const saved = keys.current.get(action);
    if (saved?.identity === identity) return saved.key;
    const key = crypto.randomUUID();
    keys.current.set(action, { identity, key });
    return key;
  };

  // A saved step stays saved even if the conversation then fails to reload.
  const refresh = async (saved: string): Promise<void> => {
    try {
      await onChanged();
      notify({ tone: 'success', message: saved });
    } catch {
      notify({ tone: 'warning', message: `${saved} The conversation could not refresh. Reload to see the latest state.` });
    }
  };

  const staffStep = async (action: 'accept' | 'ask_again' | 'withdraw'): Promise<void> => {
    const body = note.trim();
    if (action === 'ask_again' && !body) { setError('Say what is still needed.'); return; }
    const responseId = request.last_response_message_id ?? 0;
    setBusy(true); setError(null);
    let saved = false;
    let stale = false;
    try {
      const idempotency_key = retryKey(action, JSON.stringify([request.id, responseId, body]));
      if (action === 'accept') await adminPortalFileRequestsApi.accept(request.id, { response_message_id: responseId, body: body || undefined, idempotency_key });
      else if (action === 'ask_again') await adminPortalFileRequestsApi.askAgain(request.id, { response_message_id: responseId, body, idempotency_key });
      else await adminPortalFileRequestsApi.withdraw(request.id, { body: body || undefined, idempotency_key });
      saved = true;
      keys.current.delete(action);
      setNote(''); setAskingAgain(false);
      window.dispatchEvent(new Event('portal-work-changed'));
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' });
      stale = Boolean(err && typeof err === 'object' && 'status' in err && err.status === 409);
    }
    try {
      if (saved) await refresh({ accept: 'File accepted. The request is closed.', ask_again: 'Asked the client again. They can see your note.', withdraw: 'Request withdrawn.' }[action]);
      // A newer file or someone else's decision: show the current state.
      else if (stale) await Promise.resolve(onChanged()).catch(() => undefined);
    } finally { setBusy(false); }
  };

  const details = requestDetails(request);
  const setAside = setAsideText(request, audience, firm);

  return (
    <section data-file-request={request.id} tabIndex={-1} aria-label={`File request: ${request.title}`} className="mt-4 rounded-lg border border-warning-200 bg-warning-50/60 p-4 text-sm focus:outline-none">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <p className="flex min-w-0 items-start gap-2 font-semibold text-neutral-950">
          <FileQuestion className="mt-0.5 h-4 w-4 shrink-0" aria-hidden />
          <span className="min-w-0 break-words [overflow-wrap:anywhere]">File requested: {request.title}</span>
        </p>
        <Badge variant={badgeVariant(request.status)} wrap>{client ? clientBadge(request) : request.status_label}</Badge>
      </div>
      {details.length > 0 && <p className="mt-2 break-words text-xs text-neutral-700">{details.join(' · ')}</p>}
      {setAside && <p className="mt-2 text-xs font-medium text-warning-800">{setAside}</p>}
      {request.responded_at && !setAside && (client
        ? <p className="mt-2 text-xs text-neutral-700">Sent {formatGuam(request.responded_at)}{request.responded_by_name ? ` by ${request.responded_by_name}` : ''}</p>
        : <p className="mt-2 text-xs text-neutral-700">Last file sent by {request.responded_by_name || 'the client'} on {formatGuam(request.responded_at)}</p>)}
      {request.resolved_at && <p className="mt-2 text-xs text-neutral-700">{request.status === 'accepted' ? 'Accepted' : 'Closed'} by {request.resolved_by_name || (client ? firm : 'Cornerstone')} on {formatGuam(request.resolved_at)}</p>}
      {error && <p role="alert" className="mt-2 text-sm text-danger-700">{error}</p>}

      {audience === 'client' && outstanding && viewOnly && <div className="mt-4 space-y-2">
        <ViewOnlyNotice does="sends requested files" />
        <WhoToCall question="Questions about this request?" />
      </div>}
      {client && request.status === 'requested' && !viewOnly && !supportToken && <p className="mt-2 text-xs text-neutral-700">You send the file below the messages.</p>}

      {audience === 'staff' && outstanding && (
        <div className="mt-4 space-y-2">
          {(askingAgain || request.status === 'responded') && (
            <LabeledTextarea label={askingAgain ? 'What is still needed?' : 'Note to the client (optional)'} rows={2} value={note} maxLength={5000} onChange={event => setNote(event.target.value)} />
          )}
          <div className="flex flex-wrap gap-2">
            {request.status === 'responded' && !askingAgain && (
              <>
                <Button type="button" size="sm" disabled={busy} onClick={() => void staffStep('accept')}><CheckCircle2 className="mr-2 h-4 w-4" aria-hidden />Accept file</Button>
                <Button type="button" size="sm" variant="outline" disabled={busy} onClick={() => setAskingAgain(true)}><RotateCcw className="mr-2 h-4 w-4" aria-hidden />Ask again</Button>
              </>
            )}
            {askingAgain && (
              <>
                <Button type="button" size="sm" disabled={busy} onClick={() => void staffStep('ask_again')}>Send request again</Button>
                <Button type="button" size="sm" variant="ghost" disabled={busy} onClick={() => { setAskingAgain(false); setNote(''); setError(null); }}>Cancel</Button>
              </>
            )}
            {!askingAgain && (
              <Button type="button" size="sm" variant="ghost" disabled={busy} onClick={() => { if (window.confirm(`Withdraw the request for “${request.title}”? The client will see it is no longer needed.`)) void staffStep('withdraw'); }}>
                <XCircle className="mr-2 h-4 w-4" aria-hidden />Withdraw
              </Button>
            )}
          </div>
        </div>
      )}
    </section>
  );
}

// The client's answer to one request, kept outside the scrolling conversation
// so its Send button is always in view. One upload button; after a file is
// sent: "Sent <date, time>", "Wrong file? Send a different one", and, for
// someone without the right file yet, "Wrong file, the right one is coming".
export function FileRequestAnswer({ request, active, sending, draftScope, documentsApi, onOpen, onClose, onSendingChange, onSent, onChanged }: {
  request: PortalFileRequest;
  /** The form for this request is open. */
  active: boolean;
  /** Its file is on the way, even if the form was closed since. */
  sending: boolean;
  draftScope: string;
  documentsApi: PortalDocumentsApi;
  onOpen: () => void;
  onClose: () => void;
  onSendingChange: (sending: boolean) => void;
  /** The file was sent and the conversation refreshed. */
  onSent: () => void;
  onChanged: () => void | Promise<void>;
}): ReactElement {
  const firm = useFirmName();
  const { notify } = useFeedback();
  const headingId = `file-request-answer-${request.id}`;
  const sent = request.status === 'responded' && request.responded_at ? formatGuam(request.responded_at) : null;
  const setAside = setAsideText(request, 'client', firm);
  const supportSession = useSupportSession();
  const [marking, setMarking] = useState(false);
  const markKey = useRef<{ responseId: number; key: string } | null>(null);

  // "That was the wrong file": the request waits for the right one again,
  // for both sides, without needing the new file in hand.
  const markWrong = async (): Promise<void> => {
    const responseId = request.last_response_message_id;
    if (!responseId) return;
    if (markKey.current?.responseId !== responseId) markKey.current = { responseId, key: crypto.randomUUID() };
    setMarking(true);
    try {
      await clientPortalFileRequestsApi.markWrongFile(request.id, { response_message_id: responseId, idempotency_key: markKey.current.key });
      markKey.current = null;
      window.dispatchEvent(new Event('portal-work-changed'));
      try {
        await onChanged();
        notify({ tone: 'success', message: `${sentenceStart(firm)} can see the file was wrong and the right one is coming.` });
      } catch {
        notify({ tone: 'warning', message: `Saved. The conversation could not refresh. Reload to see the latest state.` });
      }
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'That did not save. Try again.' });
      await Promise.resolve(onChanged()).catch(() => undefined);
    } finally { setMarking(false); }
  };
  // An opened form comes fully into view, so Send is on screen with the file.
  const form = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (active) form.current?.scrollIntoView?.({ block: 'nearest' });
  }, [active]);

  return (
    <section aria-labelledby={headingId} className="rounded-lg border border-warning-200 bg-warning-50/60 p-4 text-sm">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <h3 id={headingId} data-file-request-answer={request.id} tabIndex={-1} className="min-w-0 break-words font-semibold text-neutral-950 focus:outline-none [overflow-wrap:anywhere]">
          {sentenceStart(firm)} asked for: {request.title}
        </h3>
        <Badge variant={badgeVariant(request.status)} wrap>{clientBadge(request)}</Badge>
      </div>
      <p className="mt-1 break-words text-xs text-neutral-700">{[...requestDetails(request).filter(detail => !detail.startsWith('Needed by')), request.due_on ? `Needed by ${formatDate(request.due_on)}` : 'No due date'].join(' · ')}</p>
      {sent && <p className="mt-2 font-medium text-neutral-900">Sent {sent}.</p>}
      {setAside && <p className="mt-2 font-medium text-warning-800">{setAside}</p>}
      {active ? (
        <div ref={form} className="mt-3 scroll-mb-4 rounded-lg border border-neutral-200 bg-white p-3">
          {sent && <p className="mb-2 text-neutral-700">The file you send now replaces the one you sent {sent}.</p>}
          <MessageComposer draftKey={`${draftScope}:request:${request.id}`} documentsApi={documentsApi} label={`Note for ${firm} (optional)`}
            requireAttachment rows={2} uploadOnly uploadLabel="Choose the file" submitLabel={sending ? 'Sending…' : 'Send'} sentMessage=""
            // Still true after leaving and coming back while the file is on its way.
            disabled={sending}
            uploadFields={{ category: request.category, ...(request.employee_id ? { employee_id: String(request.employee_id) } : {}) }}
            onSendingChange={onSendingChange}
            onSend={async payload => {
              await clientPortalFileRequestsApi.respond(request.id, { body: payload.body || undefined, document_ids: payload.document_ids, idempotency_key: payload.idempotency_key });
              window.dispatchEvent(new Event('portal-work-changed'));
              try {
                await onChanged();
                notify({ tone: 'success', message: `Sent to ${firm}.` });
              } catch {
                notify({ tone: 'warning', message: `Sent to ${firm}. The conversation could not refresh. Reload to see the latest state.` });
              } finally {
                // Closing only now keeps "Sending…" up until the request reads Sent.
                onSent();
              }
            }}
            actions={<Button type="button" variant="ghost" disabled={sending} onClick={onClose}>Cancel</Button>} />
        </div>
      ) : (
        <div className="mt-3 flex flex-wrap gap-2">
          <Button type="button" size="sm" variant={sent ? 'outline' : 'primary'} disabled={sending || marking} onClick={onOpen}>
            <Upload className="mr-2 h-4 w-4" aria-hidden />{sending ? 'Sending…' : sent ? 'Wrong file? Send a different one' : 'Send the file'}
          </Button>
          {/* Only the client says their own file was wrong; the server refuses it in a support session too. */}
          {sent && !supportSession && (
            <Button type="button" size="sm" variant="outline" disabled={sending || marking} onClick={() => void markWrong()}>
              <RotateCcw className="mr-2 h-4 w-4" aria-hidden />{marking ? 'Saving…' : 'Wrong file, the right one is coming'}
            </Button>
          )}
        </div>
      )}
    </section>
  );
}
