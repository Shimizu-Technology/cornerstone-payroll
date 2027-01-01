import { useState, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { asksForReviewer, returnTitle } from '@/lib/tax-practice';
import type { TaxPersonReference, TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';
import { ClientEmailNotice } from './ClientEmailNotice';
import { previewReady, useClientEmailPreview, willEmailClient } from './useClientEmailPreview';
import { TaxDialog } from './TaxFormParts';
import { PersonSelect } from './TaxPickers';

export interface RowMoveChoices {
  /** null when nobody was picked; undefined when it wasn't asked. */
  reviewerId?: number | null;
  skipEmail?: boolean;
  /** Said after the move, when the client hears about it. */
  emailInMinutes?: number;
}

/** Who reviews it, and whether the client is emailed: asked once, before the return moves. */
export function TaxRowMoveDialog({ item, stage, open, people, userId, busy, onCancel, onConfirm, onAfterClose }: {
  item: TaxReturnSummary; stage: TaxWorkflowStage; open: boolean; people: TaxPersonReference[]; userId: number; busy: boolean;
  onCancel: () => void; onConfirm: (choices: RowMoveChoices) => void; onAfterClose: () => void;
}): ReactElement {
  const [reviewer, setReviewer] = useState('');
  const [emailClient, setEmailClient] = useState(true);
  const asksReviewer = asksForReviewer(item, stage);
  const preview = useClientEmailPreview(item.id, stage.notify_client ? stage.id : undefined);
  const which = `${item.client_display_name ?? 'This return'} (${returnTitle(item)}) is moving to ${stage.name}.`;
  const emails = willEmailClient(preview);
  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onCancel(); }}
      busy={busy}
      onAfterClose={onAfterClose}
      title={asksReviewer ? 'Who should review this return?' : `Move to ${stage.name}?`}
      description={asksReviewer ? `${which} Choose a reviewer, or send it now and pick one later.` : which}
      footer={(
        <>
          <Button type="button" variant="ghost" disabled={busy} onClick={onCancel}>Cancel</Button>
          <Button
            type="button"
            loading={busy}
            disabled={stage.notify_client && !previewReady(preview)}
            onClick={() => onConfirm({
              ...(asksReviewer ? { reviewerId: reviewer ? Number(reviewer) : null } : {}),
              ...(emails && !emailClient ? { skipEmail: true } : {}),
              ...(emails && emailClient && preview?.preview ? { emailInMinutes: preview.preview.hold_minutes ?? 5 } : {}),
            })}
          >
            {asksReviewer ? 'Send' : 'Move'} to {stage.name}
          </Button>
        </>
      )}
    >
      {asksReviewer && (
        <PersonSelect label="Reviewer (optional)" value={reviewer} people={people} userId={userId} disabled={busy} onChange={setReviewer} />
      )}
      {stage.notify_client && <ClientEmailNotice state={preview} emailClient={emailClient} onChange={setEmailClient} disabled={busy} />}
    </TaxDialog>
  );
}
