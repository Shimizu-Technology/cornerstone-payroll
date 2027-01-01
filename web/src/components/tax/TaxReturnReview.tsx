import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Check, CornerUpLeft } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { Textarea } from '@/components/ui/textarea';
import { errorCode, FILED_STATUSES, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxReturnReview as Review } from '@/services/tax-practice';
import { TaxDialog } from './TaxFormParts';
import { ClientEmailNotice, type EmailPreviewState } from './TaxReturnOverview';
import { useSingleFlight } from './useSingleFlight';

interface Props {
  taxReturn: TaxReturnDetail;
  onSaved: (saved: TaxReturnDetail) => void;
  onReload: () => void;
}

function ReviewDialog({ taxReturn, review, action, onSaved, onReload, onClose }: Omit<Props, 'onSaved'> & {
  review: Review; action: 'approve' | 'send_back'; onClose: () => void; onSaved: (saved: TaxReturnDetail, message?: string | null) => void;
}): ReactElement {
  const [text, setText] = useState('');
  const [failure, setFailure] = useState<{ message: string; stale: boolean }>();
  const [emailClient, setEmailClient] = useState(true);
  const [preview, setPreview] = useState<EmailPreviewState>();
  const [busy, run] = useSingleFlight();
  const approve = action === 'approve';
  const needsText = !approve || review.requires_reason;
  const next = approve ? review.next_stage : null;
  const moving = next && !review.signature_needed_to_move ? next : null;
  const emailingStageId = moving?.notify_client ? moving.id : undefined;

  useEffect(() => {
    if (!emailingStageId) return;
    const controller = new AbortController();
    taxPracticeApi.previewClientEmail(taxReturn.id, emailingStageId, controller.signal)
      .then((result) => {
        if (!controller.signal.aborted) {
          setPreview(result ? { stageId: emailingStageId, preview: result } : { stageId: emailingStageId, failed: true });
        }
      })
      .catch(() => { if (!controller.signal.aborted) setPreview({ stageId: emailingStageId, failed: true }); });
    return () => controller.abort();
  }, [taxReturn.id, emailingStageId]);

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
          onSaved(saved.return, saved.message);
        } else {
          const saved = await taxPracticeApi.sendReturnBack(taxReturn.id, { expected_updated_at: review.expected_updated_at, send_back_note: text.trim() });
          onSaved(saved);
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
          : <Button type="submit" form="tax-review-action" loading={busy} disabled={Boolean(emailingStageId && !preview)}>{submitLabel}</Button>}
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

export function TaxReturnReview({ taxReturn, onSaved, onReload }: Props): ReactElement | null {
  const { review } = taxReturn;
  const beforeRule = review?.before_rule && taxReturn.return_type !== 'notice';
  const [dialog, setDialog] = useState<{ action: 'approve' | 'send_back'; review: Review }>();
  const [notice, setNotice] = useState<string>();
  if (!review || (!review.in_review && !review.approved_by && !review.can_send_back && !beforeRule)) {
    return <>
      {notice && <Alert tone="success">{notice}</Alert>}
      {review?.sent_back_note && <Alert tone="info" className="break-words">{review.sent_back_note}</Alert>}
    </>;
  }

  const waitingFor = taxReturn.reviewed_by?.name;
  const heading = review.approved_by ? `Approved by ${review.approved_by}`
    : review.can_approve ? 'Ready for your review'
    : review.is_own_work ? 'Ask another reviewer to approve'
    : beforeRule ? 'Before the review rule'
    : !review.in_review && taxReturn.return_type === 'notice' ? 'Return review'
    : waitingFor ? `Waiting for ${waitingFor} to review` : 'Waiting for a Tax admin to review';
  const preparedBy = taxReturn.assigned_to?.name;

  return (
    <section aria-label="Return review" className="space-y-3 rounded-2xl border border-primary-200 bg-primary-50/40 p-4 sm:p-5">
      <h2 className="break-words text-base font-bold text-neutral-950">{heading}</h2>
      {review.can_approve && preparedBy && <p className="break-words text-sm text-neutral-700">Prepared by {preparedBy}.</p>}
      {beforeRule && <p className="text-sm text-neutral-700">This return had already moved past review when the rule was added.</p>}
      {review.is_own_work && !review.can_approve && (
        <p className="text-sm text-neutral-700">You prepared this return or it had no preparer. Ask a Tax admin or another assigned reviewer.</p>
      )}
      {(review.can_approve || review.can_send_back) && (
        <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
          {review.can_approve && <Button type="button" onClick={() => setDialog({ action: 'approve', review })}>
            <Check aria-hidden="true" className="mr-2 h-4 w-4" />Approve
          </Button>}
          {review.can_send_back && <Button type="button" variant="outline" onClick={() => setDialog({ action: 'send_back', review })}>
            <CornerUpLeft aria-hidden="true" className="mr-2 h-4 w-4" />Send back
          </Button>}
        </div>
      )}
      {notice && <p role="status" className="text-sm font-medium text-neutral-800">{notice}</p>}
      {dialog && <ReviewDialog taxReturn={taxReturn} review={dialog.review} action={dialog.action}
        onClose={() => setDialog(undefined)} onReload={onReload} onSaved={(saved, message) => {
          setNotice(dialog.action === 'approve' ? (message ?? 'Return approved.') : `Sent back to ${saved.stage?.name ?? 'the preparer'}.`);
          setDialog(undefined);
          onSaved(saved);
        }} />}
    </section>
  );
}
