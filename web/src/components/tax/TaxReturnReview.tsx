import { useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { errorCode, FILED_STATUSES, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnReview as Review } from '@/services/tax-practice';
import { TaxDialog } from './TaxFormParts';
import { ClientEmailNotice } from './ClientEmailNotice';
import { previewReady, useClientEmailPreview } from './useClientEmailPreview';
import { useSingleFlight } from './useSingleFlight';

/** Approve a return or send it back with a note. It answers for the version of the return that was open when it was pressed. */
export function ReviewDialog({ taxReturn, review, action, onSaved, onReload, onClose }: {
  taxReturn: TaxReturnDetail;
  review: Review;
  action: 'approve' | 'send_back';
  onSaved: (saved: TaxReturnDetail, message: string) => void;
  onReload: () => void;
  onClose: () => void;
}): ReactElement {
  const [text, setText] = useState('');
  const [failure, setFailure] = useState<{ message: string; stale: boolean }>();
  const [emailClient, setEmailClient] = useState(true);
  const [busy, run] = useSingleFlight();
  const approve = action === 'approve';
  const needsText = !approve || review.requires_reason;
  const next = approve ? review.next_stage : null;
  const moving = next && !review.signature_needed_to_move ? next : null;
  const emailingStageId = moving?.notify_client ? moving.id : undefined;

  const preview = useClientEmailPreview(taxReturn.id, emailingStageId);

  const filed = Boolean(taxReturn.filed_at || (taxReturn.filing_status && FILED_STATUSES.includes(taxReturn.filing_status)));
  const title = approve ? 'Approve return' : 'Send back to the preparer';
  const submitLabel = approve && moving ? `Approve and move to ${moving.name}` : approve ? 'Approve return' : 'Send back';
  const textLabel = approve ? 'Why are you approving your own work?' : 'What needs fixing?';

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (needsText && text.trim().length < (approve ? 3 : 1)) {
      setFailure({ message: approve ? 'Enter a reason of at least 3 characters.' : 'Write what needs fixing.', stale: false });
      return;
    }
    void run(async () => {
      setFailure(undefined);
      try {
        if (approve) {
          const saved = await taxPracticeApi.approveReturn(taxReturn.id, {
            expected_updated_at: review.expected_updated_at,
            expected_next_stage_id: next?.id ?? null,
            review_reason: needsText ? text.trim() : undefined,
            // When an email can't go out, the server records the real reason (on hold, no address), not that staff chose to skip it.
            skip_client_email: !emailingStageId || !emailClient,
          });
          onSaved(saved.return, saved.message ?? 'Return approved.');
        } else {
          const saved = await taxPracticeApi.sendReturnBack(taxReturn.id, { expected_updated_at: review.expected_updated_at, send_back_note: text.trim() });
          onSaved(saved, `Sent back to ${saved.stage?.name ?? 'the preparer'}.`);
        }
      } catch (error) {
        setFailure({ message: validationMessage(error, 'The review couldn’t be saved.'),
          stale: ['tax_review_stale', 'tax_review_already_approved', 'tax_review_self_approval_denied'].includes(errorCode(error) ?? '') });
      }
    });
  }

  return (
    <TaxDialog open title={title} busy={busy} onOpenChange={(open) => { if (!open) onClose(); }}
      description={approve
        ? (moving ? `This moves the return to ${moving.name}.` : review.signature_needed_to_move
          ? 'The return will stay here until it’s signed or the signature is waived.' : 'The return will stay in its current stage.')
        : (filed ? 'This moves the return back for preparation and clears its filed status. Only staff can see your note.'
          : 'This moves the return back for preparation. Only staff can see your note.')}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        {failure?.stale ? <Button type="button" onClick={() => { onClose(); onReload(); }}>Reload return</Button>
          : <Button type="submit" form="tax-review-action" loading={busy} disabled={Boolean(emailingStageId && !previewReady(preview))}>{submitLabel}</Button>}
      </>}
    >
      <form id="tax-review-action" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure.message}</Alert>}
        {needsText && (
          <div className="space-y-1.5">
            <label htmlFor="tax-review-note" className={FIELD_LABEL}>{textLabel}</label>
            <Textarea id="tax-review-note" rows={3} maxLength={approve ? 300 : 480} required value={text}
              onChange={(event) => setText(event.target.value)} disabled={busy} />
          </div>
        )}
        {emailingStageId && <ClientEmailNotice state={preview} emailClient={emailClient} onChange={setEmailClient} disabled={busy} />}
      </form>
    </TaxDialog>
  );
}
