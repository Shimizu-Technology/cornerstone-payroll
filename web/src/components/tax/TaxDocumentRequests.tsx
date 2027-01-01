import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Mail, Plus, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import {
  askCategory, DOCUMENT_ASK_SUGGESTIONS, DOCUMENT_CATEGORY_LABELS, errorCode, guamDueLabel, guamToday, validationMessage,
} from '@/lib/tax-practice';
import { cn, formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type TaxClientEmailPreview, type TaxDocument, type TaxDocumentRequest, type TaxDocumentRequestState, type TaxReturnDetail,
} from '@/services/tax-practice';
import { ShowToClient } from './ShowToClient';
import { ConfirmDialog, TaxDialog } from './TaxFormParts';
import { useSingleFlight } from './useSingleFlight';

/** How often the list looks for what the client has sent, while something is still waiting. */
const REFRESH_MS = 60_000;
const MAX_PER_ASK = 20;

const STATUS: Record<TaxDocumentRequest['status'], { label: string; variant: 'warning' | 'success' | 'outline' }> = {
  needed: { label: 'Waiting', variant: 'warning' },
  received: { label: 'Received', variant: 'success' },
  cancelled: { label: 'No longer needed', variant: 'outline' },
};

/** A response this page can use, or nothing (an older API, a test double). */
function usable(raw: unknown): TaxDocumentRequestState | undefined {
  const value = raw as Partial<TaxDocumentRequestState> | null | undefined;
  return value && Array.isArray(value.document_requests) && value.portal && value.email ? value as TaxDocumentRequestState : undefined;
}

/** A refused or failed change, in plain words; nothing was saved unless the connection dropped. */
function changeProblem(error: unknown): string {
  if (error instanceof ApiError && error.status > 0 && error.status < 500) return `${validationMessage(error, 'That couldn’t be saved').replace(/\.$/, '')}.`;
  return 'We couldn’t tell whether that was saved. Check the list, then try again if it isn’t there.';
}

function plural(count: number): string {
  return count === 1 ? '1 paper' : `${count} papers`;
}

/** Whether the client hears about it, before and after asking. */
function emailSentence(email: TaxClientEmailPreview): string {
  if (!email.will_email) return `The client won’t be emailed: ${lowerFirst(email.skip_label ?? 'email is off for this client')}. Tell them yourself.`;
  const minutes = email.hold_minutes ?? 5;
  return `The client will be emailed in about ${minutes === 1 ? '1 minute' : `${minutes} minutes`}, in one email for everything you ask for by then.`;
}

/** Whether the client can open the list at all. */
function clientSeesList(portal: TaxDocumentRequestState['portal']): boolean {
  return portal.portal_on && portal.client_has_login && portal.return_shown;
}

/** What asking does on the client's side, as things stand now. */
function askSentence(portal: TaxDocumentRequestState['portal']): string {
  if (!clientSeesList(portal)) return 'It goes on this return’s list. The client can’t see that list in their portal yet.';
  if (!portal.uploads_on) return 'The client sees each one in their portal, but can’t send files there, because sending files is off for this return.';
  return 'The client sees each one in their portal, with a button to send it.';
}

function lowerFirst(text: string): string {
  return `${text.charAt(0).toLowerCase()}${text.slice(1)}`.replace(/\.$/, '');
}

function EmailLine({ email }: { email: TaxClientEmailPreview }): ReactElement {
  return (
    <p data-testid="ask-email-line" className={cn('rounded-xl border px-3.5 py-3 text-sm leading-6', email.will_email ? 'border-primary-200 bg-primary-50/50 text-neutral-800' : 'border-neutral-200 bg-neutral-50 text-neutral-700')}>
      <Mail aria-hidden="true" className="mr-1.5 inline h-4 w-4 align-[-3px] text-neutral-500" />
      {emailSentence(email)}
      {email.will_email && ' It names the return, never the documents.'}
    </p>
  );
}

interface AskRow { key: number; label: string; note: string; neededBy: string }

/** Ask for one or several documents at once. */
function AskDialog({ open, returnId, email, portal, onClose, onAsked }: {
  open: boolean;
  returnId: number;
  email: TaxClientEmailPreview;
  portal: TaxDocumentRequestState['portal'];
  onClose: () => void;
  onAsked: (state: TaxDocumentRequestState, count: number) => void;
}): ReactElement {
  const seed = useRef(1);
  const [rows, setRows] = useState<AskRow[]>([{ key: 0, label: '', note: '', neededBy: '' }]);
  const [problem, setProblem] = useState<string>();
  const [focusKey, setFocusKey] = useState<number>();
  const [busy, run] = useSingleFlight();
  const formId = `tax-ask-${returnId}`;

  // A new row's name box gets the cursor, so the keyboard carries straight on.
  useEffect(() => {
    if (focusKey === undefined) return;
    globalThis.document.getElementById(`${formId}-label-${focusKey}`)?.focus();
    setFocusKey(undefined);
  }, [focusKey, formId]);

  const patch = (key: number, changes: Partial<AskRow>) => {
    setProblem(undefined);
    setRows((current) => current.map((row) => (row.key === key ? { ...row, ...changes } : row)));
  };
  const listed = new Set(rows.map((row) => row.label.trim().toLowerCase()));

  function add(label: string): void {
    setProblem(undefined);
    const empty = rows.find((row) => !row.label.trim());
    if (label && empty) {
      patch(empty.key, { label });
      return;
    }
    if (rows.length >= MAX_PER_ASK) {
      setProblem(`You can ask for up to ${MAX_PER_ASK} at a time. Send these first, then ask for the rest.`);
      return;
    }
    const key = seed.current++;
    // The same date usually goes for all of them.
    setRows((current) => [...current, { key, label, note: '', neededBy: current[current.length - 1]?.neededBy ?? '' }]);
    if (!label) setFocusKey(key);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    const filled = rows.filter((row) => row.label.trim());
    if (filled.length === 0) return setProblem('Say what you need, or tap one of the common ones.');
    if (rows.some((row) => !row.label.trim() && row.note.trim())) return setProblem('One of these has a note but no name. Say what you need.');
    void run(async () => {
      setProblem(undefined);
      try {
        const state = await taxPracticeApi.askForDocuments(returnId, filled.map((row) => ({
          label: row.label.trim(), category: askCategory(row.label), note: row.note.trim() || undefined, needed_by: row.neededBy || undefined,
        })));
        onAsked(state, filled.length);
      } catch (error) {
        setProblem(changeProblem(error));
      }
    });
    return undefined;
  }

  const count = rows.filter((row) => row.label.trim()).length;
  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Ask for papers"
      description={askSentence(portal)}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form={formId} loading={busy} loadingLabel="Asking…">{count > 1 ? `Ask for ${count} papers` : 'Ask the client'}</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={submit} className="space-y-4">
        <EmailLine email={email} />
        <div className="min-w-0">
          <p id={`${formId}-common`} className="mb-1.5 text-xs font-semibold text-neutral-600">Common ones</p>
          <div role="group" aria-labelledby={`${formId}-common`} data-scroll-row className="-m-1 flex gap-1.5 overflow-x-auto p-1 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
            {DOCUMENT_ASK_SUGGESTIONS.map((item) => (
              <button
                key={item.label}
                type="button"
                disabled={busy || listed.has(item.label.toLowerCase())}
                onClick={() => add(item.label)}
                className="inline-flex min-h-11 shrink-0 items-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 transition-colors hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:border-neutral-200 disabled:bg-neutral-100 disabled:text-neutral-500"
              >
                {item.label}
              </button>
            ))}
          </div>
        </div>
        <ul className="space-y-3">
          {rows.map((row, index) => (
            <li key={row.key} className="space-y-3 rounded-xl border border-neutral-200 p-3">
              <div className="flex items-end gap-2">
                <div className="min-w-0 flex-1">
                  <Input
                    id={`${formId}-label-${row.key}`}
                    label={rows.length > 1 ? `What do you need? (${index + 1})` : 'What do you need?'}
                    value={row.label}
                    maxLength={120}
                    disabled={busy}
                    placeholder="For example, bank statement for June"
                    onChange={(event) => patch(row.key, { label: event.target.value })}
                  />
                </div>
                {rows.length > 1 && (
                  <button
                    type="button"
                    disabled={busy}
                    aria-label={`Take ${row.label.trim() || `item ${index + 1}`} off this list`}
                    onClick={() => { setProblem(undefined); setRows((current) => current.filter((item) => item.key !== row.key)); }}
                    className="inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
                  >
                    <X aria-hidden="true" className="h-4 w-4" />
                  </button>
                )}
              </div>
              <div className="grid gap-3 sm:grid-cols-[1fr_11rem]">
                <Input label="Note to the client (optional)" value={row.note} maxLength={500} disabled={busy} onChange={(event) => patch(row.key, { note: event.target.value })} />
                <Input type="date" label="Needed by (optional)" value={row.neededBy} disabled={busy} onChange={(event) => patch(row.key, { neededBy: event.target.value })} />
              </div>
            </li>
          ))}
        </ul>
        <Button type="button" variant="outline" disabled={busy} onClick={() => add('')}>
          <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add another
        </Button>
        <div aria-live="polite">{problem && <Alert tone="error">{problem}</Alert>}</div>
      </form>
    </TaxDialog>
  );
}

/** Every file on the return, however many pages that takes. */
async function allFiles(returnId: number, signal: AbortSignal): Promise<TaxDocument[]> {
  const files: TaxDocument[] = [];
  let after: number | null = null;
  do {
    const page = await taxPracticeApi.listDocuments(returnId, after ? { per_page: 100, after_id: after } : { per_page: 100 }, signal);
    files.push(...page.documents);
    after = page.nextAfterId;
  } while (after && !signal.aborted);
  return files;
}

/** Mark one received: with a file already on the return, or on paper. */
function ReceiveDialog({ returnId, request, choices, onPick, onAddFile, onClose, onDone, onStale }: {
  returnId: number;
  request: TaxDocumentRequest;
  /** Everything still waiting, when the page asked what came in rather than a row. */
  choices?: TaxDocumentRequest[];
  onPick: (request: TaxDocumentRequest) => void;
  /** Staff have the file, but it isn't on the return yet. */
  onAddFile?: () => void;
  onClose: () => void;
  onDone: (state: TaxDocumentRequestState) => void;
  onStale: (error: unknown) => boolean;
}): ReactElement {
  const [files, setFiles] = useState<TaxDocument[]>();
  const [failed, setFailed] = useState(false);
  const [how, setHow] = useState<'file' | 'paper'>();
  const [fileId, setFileId] = useState('');
  const [problem, setProblem] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    allFiles(returnId, controller.signal)
      .then((all) => {
        if (controller.signal.aborted) return;
        const choices = all.filter((file) => file.scan_status !== 'infected' && file.scan_status !== 'error').sort((a, b) => b.id - a.id);
        setFiles(choices);
        // Most likely the newest file of the right kind.
        const match = choices.find((file) => file.category === request.category && request.category !== 'other');
        setHow((current) => current ?? (choices.length > 0 ? 'file' : 'paper'));
        if (match) setFileId((current) => current || String(match.id));
      })
      .catch(() => { if (!controller.signal.aborted) { setFailed(true); setHow((current) => current ?? 'paper'); } });
    return () => controller.abort();
  }, [returnId, request.category]);

  function save(): void {
    if (!how) return;
    if (how === 'file' && !fileId) return setProblem('Choose the file that came in.');
    void run(async () => {
      setProblem(undefined);
      try {
        onDone(await taxPracticeApi.receiveDocumentRequest(returnId, request, how === 'paper' ? { on_paper: true } : { document_id: Number(fileId) }));
      } catch (error) {
        if (!onStale(error)) setProblem(changeProblem(error));
      }
    });
    return undefined;
  }

  const choice = 'flex min-h-11 cursor-pointer items-center gap-3 rounded-xl border border-neutral-200 px-3 py-2.5 text-sm font-medium text-neutral-900 has-[:checked]:border-primary-300 has-[:checked]:bg-primary-50/60 has-[:disabled]:cursor-default has-[:disabled]:text-neutral-500';
  return (
    <TaxDialog
      open
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title={`Mark “${request.label}” received`}
      description="It comes off the client’s list. The client isn’t emailed."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="button" loading={busy} disabled={!how} onClick={save}>Mark received</Button>
      </>}
    >
      <div className="space-y-3">
        {choices && choices.length > 1 && (
          <Select label="What came in?" value={request.id} disabled={busy} onChange={(event) => {
            const picked = choices.find((item) => String(item.id) === event.target.value);
            if (picked) onPick(picked);
          }}>
            {choices.map((item) => <option key={item.id} value={item.id}>{item.label}</option>)}
          </Select>
        )}
        <fieldset className="space-y-2" disabled={busy}>
          <legend className={cn(FIELD_LABEL, 'mb-1.5')}>How did it come in?</legend>
          <label className={choice}>
            <input type="radio" name="tax-request-how" className="h-5 w-5 shrink-0" checked={how === 'file'} disabled={!files?.length} onChange={() => setHow('file')} />
            A file on this return{files && files.length === 0 ? ' (there are none yet)' : ''}
          </label>
          <label className={choice}>
            <input type="radio" name="tax-request-how" className="h-5 w-5 shrink-0" checked={how === 'paper'} onChange={() => setHow('paper')} />
            It came in on paper
          </label>
        </fieldset>
        {how === 'file' && files && files.length > 0 && (
          <Select label="Which file?" value={fileId} disabled={busy} onChange={(event) => { setProblem(undefined); setFileId(event.target.value); }}>
            <option value="" disabled>Choose the file</option>
            {files.map((file) => (
              <option key={file.id} value={file.id}>
                {file.filename} · {DOCUMENT_CATEGORY_LABELS[file.category] ?? 'Document'} · {formatGuamDate(file.created_at)}
              </option>
            ))}
          </Select>
        )}
        {onAddFile && (files || failed) && (
          <Button type="button" variant="ghost" size="sm" className="-ml-3" disabled={busy} onClick={onAddFile}>Not on the return yet? Add the file first</Button>
        )}
        {!files && !failed && <p role="status" className="text-sm text-neutral-600">Loading this return’s files…</p>}
        {failed && <Alert tone="warning">This return’s files couldn’t be loaded, so you can only mark it as paper for now.</Alert>}
        {problem && <Alert tone="error">{problem}</Alert>}
      </div>
    </TaxDialog>
  );
}

/** What asking again does on the client's side, as things stand now. */
function askAgainSentence(needed: boolean, portal: TaxDocumentRequestState['portal']): string {
  if (!clientSeesList(portal)) return needed ? 'It’s still on this return’s list. The client can’t see that list in their portal yet.' : askSentence(portal);
  return needed ? 'It’s still on the client’s list. This reminds them.' : 'It goes back on the client’s list as needed.';
}

/** Ask again: a reminder, or (once something came in) why it's needed again. */
function AskAgainDialog({ returnId, request, email, portal, onClose, onDone, onStale }: {
  returnId: number;
  request: TaxDocumentRequest;
  email: TaxClientEmailPreview;
  portal: TaxDocumentRequestState['portal'];
  onClose: () => void;
  onDone: (state: TaxDocumentRequestState) => void;
  onStale: (error: unknown) => boolean;
}): ReactElement {
  const received = request.status === 'received';
  const [reason, setReason] = useState('');
  // A date that has passed would read as already late, so it starts empty.
  const [neededBy, setNeededBy] = useState(request.needed_by && request.needed_by >= guamToday() ? request.needed_by : '');
  const [problem, setProblem] = useState<string>();
  const [busy, run] = useSingleFlight();
  const formId = `tax-ask-again-${request.id}`;

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (received && !reason.trim()) return setProblem('Tell the client why you need it again.');
    void run(async () => {
      setProblem(undefined);
      try {
        onDone(await taxPracticeApi.askAgainForDocument(returnId, request, { reason: reason.trim() || undefined, needed_by: neededBy || null }));
      } catch (error) {
        if (!onStale(error)) setProblem(changeProblem(error));
      }
    });
    return undefined;
  }

  return (
    <TaxDialog
      open
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title={`Ask again for “${request.label}”`}
      description={askAgainSentence(request.status === 'needed', portal)}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form={formId} loading={busy} loadingLabel="Asking…">Ask again</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={submit} className="space-y-4">
        <Input
          label={received ? 'Why do you need it again?' : 'Reason (optional)'}
          helperText={clientSeesList(portal) ? 'The client sees this.' : 'The client can’t see this in their portal yet.'}
          placeholder="For example, the picture was blurry"
          value={reason}
          maxLength={300}
          disabled={busy}
          onChange={(event) => { setProblem(undefined); setReason(event.target.value); }}
        />
        <div className="sm:w-48"><Input type="date" label="Needed by (optional)" value={neededBy} disabled={busy} onChange={(event) => setNeededBy(event.target.value)} /></div>
        <EmailLine email={email} />
        {problem && <Alert tone="error">{problem}</Alert>}
      </form>
    </TaxDialog>
  );
}

function receivedLine(request: TaxDocumentRequest): string {
  const on = formatGuamDate(request.received_at);
  const by = request.received_by ? `, marked by ${request.received_by.name}` : '';
  if (request.received_via === 'paper') return `Came in on paper ${on}${by}`;
  const file = request.document ? `${request.document.filename}` : 'a file';
  return request.received_via === 'portal' ? `The client sent ${file} on ${on}` : `Received ${on}: ${file}${by}`;
}

const FILE_PROBLEM: Record<'infected' | 'error', string> = {
  infected: 'The client sent a file with a virus in it, so this is needed again. Their portal asks for a clean copy.',
  error: 'The client’s file couldn’t be checked for viruses, so this is needed again. Their portal asks them to send it again.',
};

/** Closed by the virus check, not by staff: the same name was already being asked for again. */
const CLOSED: Record<'infected' | 'error', string> = {
  infected: 'The file that came in had a virus in it.',
  error: 'The file that came in couldn’t be checked for viruses.',
};

type Action = 'receive' | 'again' | 'cancel';

function RequestRow({ request, today, onAction }: { request: TaxDocumentRequest; today: string; onAction: (action: Action, request: TaxDocumentRequest) => void }): ReactElement {
  const needed = request.status === 'needed';
  const closed = request.status === 'cancelled' && request.file_problem ? CLOSED[request.file_problem] : undefined;
  const late = needed && request.needed_by !== null && request.needed_by < today;
  return (
    <li id={`tax-request-${request.id}`} tabIndex={-1} className="flex flex-col gap-2 py-2.5 focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 @min-[32rem]:flex-row @min-[32rem]:items-start @min-[32rem]:justify-between">
      <div className="min-w-0 space-y-0.5 text-sm text-neutral-700">
        <p className="flex flex-wrap items-center gap-2">
          <span className={cn('break-words font-semibold [overflow-wrap:anywhere]', request.status === 'cancelled' ? 'text-neutral-600' : 'text-neutral-950')}>{request.label}</span>
          <Badge variant={STATUS[request.status].variant}>{closed ? 'Closed' : STATUS[request.status].label}</Badge>
          {late && <Badge variant="danger">Late</Badge>}
        </p>
        <p>
          Asked {formatGuamDate(request.asked_at)}{request.asked_by ? ` by ${request.asked_by.name}` : ''}
          {request.needed_by && request.status !== 'cancelled' ? ` · needed by ${guamDueLabel(request.needed_by)}` : ''}
        </p>
        {request.note && <p className="break-words [overflow-wrap:anywhere]">Note: {request.note}</p>}
        {needed && request.ask_again_reason && <p className="break-words [overflow-wrap:anywhere]">Asked again: {request.ask_again_reason}</p>}
        {needed && request.file_problem && <p className="font-medium text-danger-800">{FILE_PROBLEM[request.file_problem]}</p>}
        {request.status === 'received' && <p className="break-words [overflow-wrap:anywhere]">{receivedLine(request)}</p>}
        {closed && <p className="break-words [overflow-wrap:anywhere]">{closed} You had already asked for “{request.label}” again, so that one is still waiting.</p>}
        {!closed && request.status === 'cancelled' && request.cancelled_at && (
          <p>Taken off the list {formatGuamDate(request.cancelled_at)}{request.cancelled_by ? ` by ${request.cancelled_by.name}` : ''}</p>
        )}
      </div>
      <div className="flex shrink-0 flex-wrap gap-1 @min-[32rem]:justify-end">
        {needed && <Button type="button" size="sm" variant="outline" aria-label={`It’s here: ${request.label}`} onClick={() => onAction('receive', request)}>It’s here</Button>}
        <Button type="button" size="sm" variant="ghost" aria-label={`Ask again: ${request.label}`} onClick={() => onAction('again', request)}>Ask again</Button>
        {needed && <Button type="button" size="sm" variant="ghost" aria-label={`Not needed: ${request.label}`} onClick={() => onAction('cancel', request)}>Not needed</Button>}
      </div>
    </li>
  );
}

/** Why the client can't see or answer the list online, and the switch for it when there is one. */
function PortalNotice({ portal, busy, onTurnOn }: {
  portal: TaxDocumentRequestState['portal']; busy: boolean; onTurnOn: (field: 'portal_visible' | 'documents_enabled') => void;
}): ReactElement | null {
  const box = 'flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between';
  if (!portal.portal_on) return <Alert tone="info">Your client portal isn’t open yet, so clients can’t see this list. Tell them what you need, and mark each one received when it comes in.</Alert>;
  if (!portal.client_has_login) return <Alert tone="info">This client has no portal login yet, so they can’t see this list. A Tax admin can invite them from Portal access on the client’s page. Until then, tell them what you need, and mark each one received when it comes in.</Alert>;
  if (!portal.return_shown) {
    return (
      <ShowToClient thing="return" showsBill={portal.shows_bill === true} busy={busy} onShow={() => onTurnOn('portal_visible')} />
    );
  }
  if (!portal.uploads_on) {
    return (
      <Alert tone="warning" className={box}>
        <span>The client can see this list but can’t send files, because sending files is off for this return.</span>
        <Button type="button" variant="outline" loading={busy} onClick={() => onTurnOn('documents_enabled')}>Let them send files</Button>
      </Alert>
    );
  }
  return null;
}

/**
 * What staff asked this client for on a return: ask, see what came in, mark
 * one received, take one off the list, or ask again. onClientFile runs when
 * the client has sent something since the last look, so the vault below can
 * show the file. receiveId opens "mark received" for that request (staff
 * deleted a duplicate below and kept another copy).
 */
export function TaxDocumentRequests({ returnId, asking, onAskingChange, onClientFile, onRequests, receiveId, receiveAny = false, onReceiveOpened, onReturnSaved, onChanged, onAddFile, refreshKey = 0 }: {
  returnId: number;
  asking: boolean;
  onAskingChange: (asking: boolean) => void;
  onClientFile?: () => void;
  /** The list, each time it is loaded or changed, and whether the client can see it. */
  onRequests?: (requests: TaxDocumentRequest[], clientSees: boolean) => void;
  receiveId?: number;
  /** receiveId is only the likeliest: let staff choose what came in from everything still waiting. */
  receiveAny?: boolean;
  onReceiveOpened?: () => void;
  /** After something asked for changed here, so what comes next is worked out again. */
  onChanged?: () => void;
  onAddFile?: () => void;
  /** The return after it was shown to the client or files were let in, so the rest of the page agrees. */
  onReturnSaved?: (saved: TaxReturnDetail) => void;
  /** A new value loads the list again (a file below was deleted, which puts what it answered back). */
  refreshKey?: number;
}): ReactElement {
  const [state, setState] = useState<TaxDocumentRequestState>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [open, setOpen] = useState<{ action: Action; request: TaxDocumentRequest; any?: boolean }>();
  const [notice, setNotice] = useState<{ tone: 'success' | 'error' | 'warning'; text: string }>();
  const [cancelProblem, setCancelProblem] = useState<string>();
  const [focusId, setFocusId] = useState<number>();
  const [busy, run] = useSingleFlight();
  const seenFiles = useRef<Set<number>>(undefined);
  const section = useRef<HTMLElement>(null);
  // Counts changes made here, so a refresh that started before one never puts the old list back.
  const changes = useRef(0);

  const show = useCallback((raw: unknown) => {
    const next = usable(raw);
    if (!next) return false;
    setState(next);
    onRequests?.(next.document_requests, clientSeesList(next.portal));
    const files = next.document_requests.flatMap((item) => (item.received_via === 'portal' && item.document ? [item.document.id] : []));
    const before = seenFiles.current;
    seenFiles.current = new Set(files);
    if (before && files.some((id) => !before.has(id))) onClientFile?.();
    return true;
  }, [onClientFile, onRequests]);

  useEffect(() => {
    const controller = new AbortController();
    const started = changes.current;
    setFailed(false);
    Promise.resolve(taxPracticeApi.listDocumentRequests(returnId, controller.signal))
      .then((next) => {
        if (controller.signal.aborted || changes.current !== started) return;
        if (!show(next)) setFailed(true);
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [returnId, attempt, refreshKey, show]);

  // Asked from the vault below, whose delete may have just changed this list, so it is read again first.
  useEffect(() => {
    if (receiveId === undefined) return undefined;
    const controller = new AbortController();
    // At once: a smooth scroll stops where it is when the dialog opens, and the result shows up here.
    if (!receiveAny) section.current?.scrollIntoView?.({ behavior: 'instant', block: 'start' });
    taxPracticeApi.listDocumentRequests(returnId, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        changes.current += 1;
        const request = show(next) ? next.document_requests.find((item) => item.id === receiveId) : undefined;
        if (request?.status === 'needed') {
          setNotice(undefined);
          setOpen({ action: 'receive', request, any: receiveAny });
        } else setNotice({ tone: 'warning', text: request ? `“${request.label}” is no longer waiting, so there’s nothing to choose. The list below is up to date.` : 'That is no longer on this list.' });
        onReceiveOpened?.();
      })
      .catch(() => {
        if (controller.signal.aborted) return;
        setNotice({ tone: 'error', text: 'We couldn’t open that just now. Choose It’s here on the list below to try again.' });
        onReceiveOpened?.();
      });
    return () => controller.abort();
  }, [returnId, receiveId, receiveAny, onReceiveOpened, show]);

  const waiting = state?.document_requests.filter((item) => item.status === 'needed').length ?? 0;
  // A file that fails its virus check puts its request back, so the list isn't finished until the checks are.
  const checking = state?.document_requests.some((item) => item.status === 'received' && (item.document?.scan_status === 'pending' || item.document?.scan_status === 'not_scanned')) ?? false;
  useLiveRefresh({
    intervalMs: REFRESH_MS,
    enabled: waiting > 0 || checking,
    paused: asking || open !== undefined || busy,
    resetKey: returnId,
    onRefresh: async (signal) => {
      const started = changes.current;
      const next = await taxPracticeApi.listDocumentRequests(returnId, signal);
      if (!signal.aborted && changes.current === started) show(next);
    },
  });

  // The button that opened a dialog may be gone once its request has changed, so the row takes the focus.
  useEffect(() => {
    if (focusId === undefined) return;
    globalThis.document.getElementById(`tax-request-${focusId}`)?.focus({ preventScroll: true });
    setFocusId(undefined);
  }, [focusId]);

  function changed(next: TaxDocumentRequestState, text: string): void {
    changes.current += 1;
    show(next);
    setFocusId(open?.request.id);
    setOpen(undefined);
    setNotice({ tone: 'success', text });
    onChanged?.();
  }

  /** Someone (or the client) got there first: show what's true now and close the dialog. */
  function stale(error: unknown): boolean {
    if (errorCode(error) !== 'document_request_changed') return false;
    changes.current += 1;
    if (!show((error as ApiError).data)) setAttempt((value) => value + 1);
    setFocusId(open?.request.id);
    setOpen(undefined);
    onChanged?.();
    setNotice({ tone: 'warning', text: validationMessage(error, 'That changed since you opened this page. Nothing was changed.') });
    return true;
  }

  function cancelRequest(request: TaxDocumentRequest): void {
    void run(async () => {
      setCancelProblem(undefined);
      try {
        changed(await taxPracticeApi.cancelDocumentRequest(returnId, request), `“${request.label}” is off the client’s list.`);
      } catch (error) {
        if (!stale(error)) setCancelProblem(changeProblem(error));
      }
    });
  }

  function turnOn(field: 'portal_visible' | 'documents_enabled'): void {
    void run(async () => {
      setNotice(undefined);
      try {
        const saved = await taxPracticeApi.updateReturn(returnId, field === 'portal_visible' ? { portal_visible: true } : { documents_enabled: true });
        onReturnSaved?.(saved);
        setNotice({ tone: 'success', text: field === 'portal_visible' ? 'The client can now see this return in their portal.' : 'The client can now send files on this return.' });
        setAttempt((value) => value + 1);
      } catch (error) {
        setNotice({ tone: 'error', text: `${validationMessage(error, 'That couldn’t be changed.')} Nothing was changed.` });
      }
    });
  }

  // Asked to ask while the list couldn't load: the way to try again is where they end up, not nothing at all.
  const askedButFailed = asking && failed && !state;
  useEffect(() => {
    if (askedButFailed) section.current?.querySelector('button')?.focus();
  }, [askedButFailed]);

  const requests = state?.document_requests ?? [];
  const live = requests.filter((item) => item.status !== 'cancelled').length;
  const today = guamToday();
  return (
    <section ref={section} aria-label="Asked of the client" className="space-y-2">
      {live > 0 && (
        <p className="text-sm text-neutral-700">
          {waiting === 0 ? 'Everything you asked for is in.' : `Waiting for ${waiting} of ${plural(live)}.`}
        </p>
      )}
      <div aria-live="polite">{notice && <Alert tone={notice.tone}>{notice.text}</Alert>}</div>
      {failed && !state ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>What you asked the client for couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !state ? (
        <WorkspaceLoader label="Loading what you asked for" minHeightClassName="min-h-12" />
      ) : (
        <>
          {waiting > 0 && <PortalNotice portal={state.portal} busy={busy} onTurnOn={turnOn} />}
          {requests.length > 0 && (
            <ul aria-label="Papers asked for" className="divide-y divide-neutral-200">
              {requests.map((request) => (
                <RequestRow key={request.id} request={request} today={today} onAction={(action, item) => { setNotice(undefined); setCancelProblem(undefined); setOpen({ action, request: item }); }} />
              ))}
            </ul>
          )}
        </>
      )}

      {state && asking && (
        <AskDialog
          open
          returnId={returnId}
          email={state.email}
          portal={state.portal}
          onClose={() => { onAskingChange(false); setAttempt((value) => value + 1); }}
          onAsked={(next, count) => {
            onAskingChange(false);
            changed(next, `You asked for ${plural(count)}. ${emailSentence(next.email)}`);
          }}
        />
      )}
      {open?.action === 'receive' && (
        <ReceiveDialog
          key={open.request.id}
          returnId={returnId}
          request={open.request}
          choices={open.any ? requests.filter((item) => item.status === 'needed') : undefined}
          onPick={(request) => setOpen({ action: 'receive', request, any: true })}
          onAddFile={onAddFile && (() => { setOpen(undefined); onAddFile(); })}
          onClose={() => setOpen(undefined)}
          onDone={(next) => changed(next, `“${open.request.label}” is marked received.`)}
          onStale={stale}
        />
      )}
      {open?.action === 'again' && state && (
        <AskAgainDialog
          returnId={returnId}
          request={open.request}
          email={state.email}
          portal={state.portal}
          onClose={() => setOpen(undefined)}
          onDone={(next) => changed(next, `You asked again for “${open.request.label}”. ${emailSentence(next.email)}`)}
          onStale={stale}
        />
      )}
      {open?.action === 'cancel' && (
        <ConfirmDialog
          open
          title={`No longer need “${open.request.label}”?`}
          description="It comes off the client’s list. You can ask for it again later."
          confirmLabel="Take it off the list"
          busy={busy}
          error={cancelProblem}
          onCancel={() => setOpen(undefined)}
          onConfirm={() => cancelRequest(open.request)}
        />
      )}
    </section>
  );
}
