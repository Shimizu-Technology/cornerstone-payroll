import { useState, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { isInReviewStage, SIGNATURE_STATUS_LABELS, signatureComplete } from '@/lib/tax-practice';
import type { TaxPersonReference, TaxReturnDetail } from '@/services/tax-practice';
import { ClientEmailNotice } from './ClientEmailNotice';
import { previewReady, useClientEmailPreview, willEmailClient } from './useClientEmailPreview';
import { TaxDialog } from './TaxFormParts';
import { PersonSelect } from './TaxPickers';
import { useTaxPractice } from './TaxPracticeContext';
import type { ReturnMove } from './useReturnMove';

/** The one question a move may need: who reviews it, and whether the client is emailed. */
export function TaxReturnMoveDialog({ taxReturn, move, people }: {
  taxReturn: TaxReturnDetail; move: ReturnMove; people: TaxPersonReference[];
}): ReactElement | null {
  // Mounted per question, so a tick or a name never carries over to the next move.
  if (!move.asking) return null;
  return <MoveDialog key={move.asking.stage.id} taxReturn={taxReturn} move={move} people={people} asking={move.asking} />;
}

function MoveDialog({ taxReturn, move, people, asking }: {
  taxReturn: TaxReturnDetail; move: ReturnMove; people: TaxPersonReference[]; asking: NonNullable<ReturnMove['asking']>;
}): ReactElement {
  const context = useTaxPractice();
  const { stage } = asking;
  const [reviewer, setReviewer] = useState('');
  const [emailClient, setEmailClient] = useState(true);
  const preview = useClientEmailPreview(taxReturn.id, stage.notify_client ? stage.id : undefined);
  const isLetter = taxReturn.return_type === 'notice';
  const asksReviewer = asking.reviewerId === undefined && isInReviewStage(stage) && !isLetter && !taxReturn.reviewed_by?.id;
  const needsSignature = stage.requires_signature_before_entry && !isLetter && !signatureComplete(taxReturn.signature_status);

  return (
    <TaxDialog
      open
      busy={move.busy}
      onOpenChange={(open) => { if (!open) move.cancel(); }}
      title={asksReviewer ? 'Send for review' : `Move to ${stage.name}?`}
      description={asksReviewer ? `This moves the return to ${stage.name}.` : undefined}
      footer={<>
        <Button type="button" variant="ghost" disabled={move.busy} onClick={move.cancel}>Cancel</Button>
        <Button
          type="button"
          wrap
          loading={move.busy}
          disabled={stage.notify_client && !previewReady(preview)}
          onClick={() => move.confirm({
            ...(asksReviewer ? { reviewerId: reviewer ? Number(reviewer) : null } : {}),
            ...(stage.notify_client ? { emailClient: willEmailClient(preview) && emailClient } : {}),
          })}
        >
          {asksReviewer ? 'Send for review' : `Move to ${stage.name}`}
        </Button>
      </>}
    >
      {asksReviewer && (
        <PersonSelect label="Who should review it?" value={reviewer} people={people} userId={context.user_id} disabled={move.busy} onChange={setReviewer} />
      )}
      {needsSignature && (
        <p className="text-sm text-warning-900">
          {stage.name} needs the taxpayer’s signature marked Signed or Waived first. It’s {SIGNATURE_STATUS_LABELS[taxReturn.signature_status ?? 'not_needed'].toLowerCase()} now.
        </p>
      )}
      {stage.notify_client && <ClientEmailNotice state={preview} emailClient={emailClient} onChange={setEmailClient} disabled={move.busy} />}
    </TaxDialog>
  );
}
