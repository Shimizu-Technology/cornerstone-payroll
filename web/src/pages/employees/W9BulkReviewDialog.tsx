import { useEffect, useRef, useState, type ReactElement } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import { newRequestKey } from '@/services/employee-app-rollout-api';
import {
  sendStartFormsBatch,
  type FormsAudience,
  type FormsBatchPreview,
  type StartFormsBatchBody,
  onboardingFormsApi,
} from '@/services/onboarding-forms-api';

// Review and send W-9 invites from the forms tracker: the bulk version of the
// employee page's Send W-9 link. Each contractor gets the same one-time Form
// W-9 link at the email on file. The sender confirms, once, that they checked
// each address shown outside the app; the server ties that confirmation to
// exactly these people and addresses (the preview's confirmation key).
export function W9BulkReviewDialog({ ids, api, companyId, audience, onClose, onStarted }: {
  ids: number[]; api: ReturnType<typeof onboardingFormsApi>; companyId: number; audience: FormsAudience;
  onClose: () => void; onStarted: (text: string) => void;
}): ReactElement {
  const [preview, setPreview] = useState<FormsBatchPreview | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const [confirmed, setConfirmed] = useState(false);
  // The people chosen when the dialog opened: a tracker refresh behind it
  // doesn't change what is being reviewed.
  const [snapshot] = useState(() => [...ids]);
  // Bumped to fetch a fresh review (a refused send's list may be stale).
  const [reload, setReload] = useState(0);
  // A refused send waits for its fresh review before anything can be ticked or sent.
  const [reloading, setReloading] = useState(false);
  const requestKey = useRef(newRequestKey());
  const sendWithStepUp = useOptionalStepUpRequest(
    (token: string, body: StartFormsBatchBody) => sendStartFormsBatch(token, companyId, audience, body),
    { notifyMfaRequired: false },
  );

  useEffect(() => {
    let current = true;
    api.previewW9(snapshot).then(({ data }) => {
      if (!current) return;
      // A new list needs a new check of its addresses.
      setConfirmed(false);
      setPreview(data);
      setReloading(false);
    }, (caught: unknown) => {
      if (!current) return;
      setError(caught instanceof Error ? caught.message : 'Could not prepare the review.');
      setReloading(false);
    });
    return () => { current = false; };
  }, [api, snapshot, reload]);

  const count = preview?.recipients.length ?? 0;
  const noun = count === 1 ? 'invite' : 'invites';

  async function send() {
    if (!preview || !confirmed || reloading) return;
    setSending(true);
    setError(null);
    try {
      const response = await sendWithStepUp({
        employee_ids: preview.recipients.map((row) => row.employee_id),
        request_key: requestKey.current,
        form_kind: 'w9',
        email_binding_confirmed: true,
        confirmation_key: preview.confirmation_key,
      });
      const body: unknown = await response.json().catch(() => null);
      if (!response.ok) {
        setError(stepUpErrorMessage(body, 'Could not start the W-9 invites.'));
        if (response.status === 422) {
          setConfirmed(false);
          setReloading(true);
          setReload((value) => value + 1);
        }
        setSending(false);
        return;
      }
      onStarted(`Sending ${count} W-9 ${noun}. This page updates as they go out.`);
    } catch (caught) {
      setError(isReverificationCancelledError(caught) ? 'Sign-in check cancelled. Nothing was sent.'
        : caught instanceof ApiError || caught instanceof Error ? caught.message : 'Could not start the W-9 invites.');
      setSending(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !sending) onClose(); }}>
      <DialogContent className="max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Review W-9 invites</DialogTitle>
          <DialogDescription>
            Each contractor gets a one-time link to sign Form W-9, sent to the email on file. You'll confirm it's you
            before they go out.
          </DialogDescription>
        </DialogHeader>
        {!preview && !error && <p className="text-sm text-neutral-600" role="status">Checking who can get a W-9 invite…</p>}
        {preview && (
          <div className="space-y-4 text-sm">
            <section>
              <h3 className="font-semibold text-neutral-900">Will be sent ({count})</h3>
              {count === 0 ? <p className="text-neutral-600">Nobody in this selection can get a W-9 invite now.</p> : (
                <ul className="mt-1 divide-y divide-neutral-100" aria-label="W-9 invite recipients">
                  {preview.recipients.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 break-all text-neutral-600">{row.masked_email}</span>
                    </li>
                  ))}
                </ul>
              )}
            </section>
            {preview.excluded.length > 0 && (
              <section>
                <h3 className="font-semibold text-neutral-900">Left out ({preview.excluded.length})</h3>
                <ul className="mt-1 divide-y divide-neutral-100" aria-label="Left out of the W-9 invites">
                  {preview.excluded.map((row) => (
                    <li key={row.employee_id} className="flex flex-wrap justify-between gap-x-2 gap-y-0.5 py-1.5">
                      <span className="min-w-0 break-words font-medium">{row.name}</span>
                      <span className="min-w-0 text-neutral-600">{row.reason}</span>
                    </li>
                  ))}
                </ul>
              </section>
            )}
            {count > 0 && (
              <label className="flex items-start gap-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <input type="checkbox" className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300" checked={confirmed}
                  disabled={sending || reloading} onChange={(event) => setConfirmed(event.target.checked)} />
                <span className="text-neutral-800">
                  I checked with each contractor listed, outside this app (in person, by phone, or from their signed
                  agreement), that the email shown is theirs.
                </span>
              </label>
            )}
            <p className="text-neutral-600">
              {preview.daily_remaining} bulk W-9 sends left today. Single W-9s from a contractor's page don't wait on
              this. To see a full address or fix one, open the contractor's page. Approving the W-9s that come back
              stays with the reviewers.
            </p>
          </div>
        )}
        {error && <Alert tone="error">{error}</Alert>}
        {reloading && <p className="text-sm text-neutral-600" role="status">Checking the list and addresses again…</p>}
        <DialogFooter>
          <Button variant="ghost" disabled={sending} onClick={onClose}>Cancel</Button>
          <Button disabled={!preview || count === 0 || !confirmed || sending || reloading} onClick={() => { void send(); }}>
            {sending ? 'Starting…' : `Send ${count || ''} W-9 ${noun}`}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
