import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Link } from 'react-router';
import { Button } from '@/components/ui/button';
import { MessageAttachments } from '@/components/client-portal/MessageAttachments';
import { stepLabel, wrongFileNote } from '@/components/client-portal/portalFiles';
import { LabeledTextarea } from '@/components/payroll-submissions/LabeledTextarea';
import { useDisplayedMessages } from '@/components/client-portal/useDisplayedMessages';
import type { ClientPortalThread } from '@/services/api';
import type { PayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { formatGuam } from '@/lib/payrollSubmissionFormat';
import { ViewOnlyNotice } from '@/components/client-portal/ViewOnlyNotice';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useReportUnsaved } from '@/hooks/useReportUnsaved';

// Questions and answers about this period. Reuses the portal conversation,
// so per-person read state and Activity History work as in Messages.
export function PeriodConversation({ api, periodRef, threadId, onThreadCreated, onUnsavedChange }: {
  api: PayrollSubmissionsApi; periodRef: string; threadId: number | null; onThreadCreated: () => void;
  onUnsavedChange?: (unsaved: boolean) => void;
}): ReactElement {
  const viewOnly = useClientViewOnly();
  const [thread, setThread] = useState<ClientPortalThread | null>(null);
  const [body, setBody] = useState('');
  // A message being written is not sent yet; a sent one clears the box.
  useReportUnsaved(body.trim() !== '', onUnsavedChange);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const { notify } = useFeedback();
  const retry = useRef<{ body: string; key: string } | null>(null);
  const load = useCallback(async (): Promise<void> => {
    if (!threadId) { setThread(null); return; }
    try { setThread((await api.threads.get(threadId)).data); } catch (err) { setError(err instanceof Error ? err.message : 'Could not load the conversation'); }
  }, [api, threadId]);
  useEffect(() => { void load(); }, [load]);
  useEffect(() => {
    const refresh = () => { if (document.visibilityState === 'visible') void load(); };
    window.addEventListener('focus', refresh);
    window.addEventListener('portal-work-changed', refresh);
    return () => { window.removeEventListener('focus', refresh); window.removeEventListener('portal-work-changed', refresh); };
  }, [load]);
  const container = useDisplayedMessages(thread, true, api.threads.markRead);
  // File requests are answered and reviewed in Messages, with uploads.
  const staff = 'acknowledge' in api;
  const messagesPath = `${staff ? '/settings/client-messages' : '/messages'}?thread_id=${threadId}`;
  const requestStatuses = (thread?.messages ?? []).flatMap(message => (message.kind === 'file_request' && message.file_request ? [message.file_request.status] : []));
  const outstanding = requestStatuses.filter(status => status === 'requested' || status === 'responded').length;
  // For the client, a file already sent is waiting on the firm, not on them.
  const firm = sentenceStart(useFirmName());
  const awaitingClient = requestStatuses.filter(status => status === 'requested').length;
  const awaitingReview = requestStatuses.filter(status => status === 'responded').length;

  const send = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const text = body.trim();
    if (!text) return;
    if (retry.current?.body !== text) retry.current = { body: text, key: crypto.randomUUID() };
    setBusy(true); setError(null);
    try {
      await api.message(periodRef, { body: text, idempotency_key: retry.current.key });
      retry.current = null;
      // Keep anything typed while the message was sending.
      setBody(currentBody => (currentBody.trim() === text ? '' : currentBody));
      // Both sides use this conversation, so the confirmation names no audience.
      notify({ tone: 'success', message: 'Message sent.' });
      if (!threadId) onThreadCreated(); else await load();
    } catch (err) { notify({ tone: 'error', message: err instanceof Error ? err.message : 'Your message was not sent. Try again.' }); } finally { setBusy(false); }
  };

  return (
    <section aria-labelledby="period-conversation" className="rounded-xl border border-neutral-200 bg-white p-4">
      <h2 id="period-conversation" className="text-base font-semibold text-neutral-950">Messages</h2>
      <p className="text-sm text-neutral-600">Messages here stay with this pay period.</p>
      {staff && outstanding > 0 && (
        <p role="status" className="mt-2 rounded-lg border border-warning-200 bg-warning-50 p-4 text-sm text-warning-950">
          {`${outstanding === 1 ? '1 requested file is' : `${outstanding} requested files are`} still outstanding. The period cannot be marked paid until each is accepted or withdrawn. `}
          <Link className="font-semibold underline" to={messagesPath}>Review in Messages</Link>
        </p>
      )}
      {!staff && !viewOnly && awaitingClient > 0 && (
        <p role="status" className="mt-2 rounded-lg border border-warning-200 bg-warning-50 p-4 text-sm text-warning-950">
          {`${firm} asked for ${awaitingClient === 1 ? 'a file' : `${awaitingClient} files`}. `}
          <Link className="font-semibold underline" to={messagesPath}>Send it in Messages</Link>
        </p>
      )}
      {!staff && awaitingReview > 0 && (
        <p role="status" className="mt-2 rounded-lg border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-800">
          {`You sent ${awaitingReview === 1 ? 'the requested file' : `${awaitingReview} requested files`}. ${firm} is reviewing it; you will see here if anything else is needed. `}
          <Link className="font-semibold underline" to={messagesPath}>View in Messages</Link>
        </p>
      )}
      <div ref={container} className="mt-3 space-y-3">
        {!thread?.messages?.length && <p className="text-sm text-neutral-600">No messages yet.</p>}
        {thread?.messages?.map(message => (
          <article key={message.id} data-message-id={message.id} className="rounded-lg bg-neutral-50 p-3">
            <p className="text-xs font-semibold text-neutral-700">{message.author_name || 'Former portal user'} · <time dateTime={message.created_at}>{formatGuam(message.created_at)}</time></p>
            {stepLabel(message) && <p className="mt-2 text-xs font-semibold text-neutral-700">{stepLabel(message)}</p>}
            {message.kind === 'file_request' && message.file_request && (
              <p className="mt-2 break-words text-sm font-semibold text-neutral-900">
                File requested: {message.file_request.title} · {message.file_request.status_label}{' '}
                <Link className="font-normal text-primary-800 underline" to={messagesPath}>Open in Messages</Link>
              </p>
            )}
            {message.body && <p className="mt-2 whitespace-pre-wrap break-words text-sm text-neutral-900">{message.body}</p>}
            <MessageAttachments documents={message.documents ?? (message.document ? [message.document] : [])} api={api.documents} note={wrongFileNote(message, staff ? 'staff' : 'client')} />
          </article>
        ))}
      </div>
      {/* Outside the form, so a viewer still sees a failed load. */}
      {error && <p role="alert" className="mt-3 text-sm text-danger-700">{error}</p>}
      {viewOnly ? <ViewOnlyNotice className="mt-3" /> : (
        <form onSubmit={send} className="mt-3 space-y-2">
          <LabeledTextarea label="Message" value={body} onChange={e => setBody(e.target.value)} rows={3} />
          <Button type="submit" disabled={busy || !body.trim()}>{busy ? 'Sending…' : 'Send message'}</Button>
        </form>
      )}
    </section>
  );
}
