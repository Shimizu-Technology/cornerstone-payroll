import { useEffect, useMemo, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { errorCode, validationMessage } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import {
  portalInvitesApi, type PortalInviteBatch, type PortalInviteFilter, type PortalInvitePreview, type PortalInviteReadiness,
  type PortalInviteSelection,
} from '@/services/tax-portal-invites';
import { TaxDialog } from '../TaxFormParts';

type Scope = 'selected' | 'matching';

/** A key for one start request, so a retried send can't start two groups. */
function newRequestKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `key-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 12)}`;
}

function plural(count: number, one: string, many = `${one}s`): string {
  return `${count.toLocaleString()} ${count === 1 ? one : many}`;
}

function startProblem(error: unknown): string {
  switch (errorCode(error)) {
    case 'already_running': return 'Invites are already going out. Wait for them to finish, then try again.';
    case 'nothing_to_send': return 'No clients to invite.';
    default: return `${validationMessage(error, 'The invites couldn’t be started.')} Nothing was sent.`;
  }
}

/** What a batch will do, in one or two short lines. */
function PreviewSummary({ preview }: { preview: PortalInvitePreview }): ReactElement {
  const skipped = [
    preview.no_email && plural(preview.no_email, 'has no email', 'have no email'),
    preview.has_access && `${preview.has_access.toLocaleString()} already joined`,
    preview.invite_pending && plural(preview.invite_pending, 'has an invite waiting', 'have an invite waiting'),
    preview.archived && `${preview.archived.toLocaleString()} archived`,
    preview.internal && 'your firm’s own client',
    preview.not_found && `${preview.not_found.toLocaleString()} not found`,
  ].filter(Boolean);
  return (
    <div role="status" className="rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm leading-6 text-neutral-800">
      <p className="font-semibold text-neutral-950">
        {preview.ready > 0 ? `${plural(preview.ready, 'invite')} will go out.` : 'No invites will go out.'}
      </p>
      {skipped.length > 0 && <p>Skipped: {skipped.join(' · ')}.</p>}
    </div>
  );
}

export function PortalInviteDialog({ open, selectedIds, filter, onClose, onStarted }: {
  open: boolean;
  /** Clients ticked on the list. */
  selectedIds: number[];
  /** The list's current filters, for "everyone matching". */
  filter: PortalInviteFilter;
  onClose: () => void;
  onStarted: (batch: PortalInviteBatch) => void;
}): ReactElement {
  const [scope, setScope] = useState<Scope>('selected');
  const [resend, setResend] = useState(false);
  const [preview, setPreview] = useState<PortalInvitePreview>();
  const [readiness, setReadiness] = useState<PortalInviteReadiness>();
  const [previewFailed, setPreviewFailed] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [busy, setBusy] = useState(false);
  const [requestKey, setRequestKey] = useState('');

  useEffect(() => {
    if (!open) return;
    setScope(selectedIds.length > 0 ? 'selected' : 'matching');
    setResend(false);
    setProblem(undefined);
    // Only when the dialog opens: the selection can't change while it's open.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  // The selection by value: a parent re-render that passes equal ids or
  // filters must not count as a new selection.
  const selectionKey = JSON.stringify(
    scope === 'selected' ? { tax_client_ids: selectedIds, resend_pending: resend } : { filter, resend_pending: resend },
  );
  const selection = useMemo<PortalInviteSelection>(() => JSON.parse(selectionKey) as PortalInviteSelection, [selectionKey]);

  // One key per selection: a retry of the same send (after a network error
  // or a server error) reuses it, so it can't start a second group.
  useEffect(() => { if (open) setRequestKey(newRequestKey()); }, [open, selectionKey]);

  useEffect(() => {
    if (!open) return undefined;
    if (scope === 'selected' && selectedIds.length === 0) return undefined;
    const controller = new AbortController();
    setPreview(undefined);
    setPreviewFailed(false);
    portalInvitesApi.preview(selection, controller.signal)
      .then((result) => {
        if (controller.signal.aborted) return;
        setPreview(result.preview);
        setReadiness(result.readiness);
      })
      .catch(() => { if (!controller.signal.aborted) setPreviewFailed(true); });
    return () => controller.abort();
  }, [open, selection, scope, selectedIds.length]);

  const notReady = readiness && !readiness.ready;
  const canSend = !busy && !notReady && !!preview && preview.ready > 0;

  const send = async () => {
    if (!canSend) return;
    setBusy(true);
    setProblem(undefined);
    try {
      onStarted(await portalInvitesApi.start(selection, requestKey));
    } catch (error) {
      setProblem(startProblem(error));
      // A refusal (4xx) settled this key: trying again starts a new group.
      // A network or server error keeps it, so the retry is the same request.
      if (error instanceof ApiError && error.status >= 400 && error.status < 500) setRequestKey(newRequestKey());
    } finally {
      setBusy(false);
    }
  };

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Invite to the client portal"
      description="Each client gets an email with a single-use link to set up their portal sign-in. Emails go out in the background, about one a second."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="button" onClick={() => { void send(); }} loading={busy} disabled={!canSend}>
          {preview && preview.ready > 0 ? `Send ${plural(preview.ready, 'invite')}` : 'Send invites'}
        </Button>
      </>}
    >
      <div className="space-y-4">
        <fieldset className="space-y-2">
          <legend className="text-sm font-semibold text-neutral-950">Who gets an invite?</legend>
          <label className="flex min-h-11 items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm has-[:checked]:border-primary-400 has-[:checked]:bg-primary-50/50">
            <input type="radio" name="portal-invite-scope" className="mt-1 h-4 w-4" checked={scope === 'selected'} disabled={selectedIds.length === 0}
              onChange={() => setScope('selected')} />
            <span>
              <span className="block font-semibold text-neutral-950">
                {selectedIds.length > 0 ? `The ${plural(selectedIds.length, 'client')} you picked` : 'Clients you pick'}
              </span>
              {selectedIds.length === 0 && <span className="text-neutral-600">Tick clients in the list first.</span>}
            </span>
          </label>
          <label className="flex min-h-11 items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm has-[:checked]:border-primary-400 has-[:checked]:bg-primary-50/50">
            <input type="radio" name="portal-invite-scope" className="mt-1 h-4 w-4" checked={scope === 'matching'} onChange={() => setScope('matching')} />
            <span>
              <span className="block font-semibold text-neutral-950">Everyone in this list who isn’t on the portal yet</span>
              <span className="text-neutral-600">Active clients matching your search and filters, with an email on file.</span>
            </span>
          </label>
        </fieldset>

        <label className="flex min-h-11 items-start gap-3 text-sm text-neutral-800">
          <input type="checkbox" className="mt-1 h-4 w-4" checked={resend} onChange={(event) => setResend(event.target.checked)} />
          <span>Also resend invites that are still waiting. Their old link stops working.</span>
        </label>

        {notReady && <Alert tone="warning">{readiness?.message} Nothing can be sent until that’s fixed.</Alert>}
        {previewFailed ? (
          <Alert tone="error">Couldn’t check who will get an invite. Close this and try again.</Alert>
        ) : preview ? (
          <PreviewSummary preview={preview} />
        ) : (scope === 'matching' || selectedIds.length > 0) ? (
          <p role="status" className="text-sm text-neutral-600">Checking who will get an invite…</p>
        ) : null}
        <p className="text-sm text-neutral-600">Links expire after 14 days. Clients who joined their old portal get a note that it has moved.</p>
        {problem && <Alert tone="error">{problem}</Alert>}
      </div>
    </TaxDialog>
  );
}
