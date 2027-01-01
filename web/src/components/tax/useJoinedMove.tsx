import { useState, type ReactNode } from 'react';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type TaxClientEmail, type TaxMoveEmailChoice, type TaxReturnDetail, type TaxReturnMoveFacts, type TaxReturnSeen, type TaxWorkflowStage,
} from '@/services/tax-practice';
import { clientEmailOutcome, emailChoice, stageEmailChanged } from '@/lib/tax-client-email';
import { errorCode, RETURN_FILING_STATUS_LABELS, SIGNATURE_STATUS_LABELS, validationMessage } from '@/lib/tax-practice';
import { ClientEmailNotice } from './ClientEmailNotice';
import { needsReviewFor } from './returnStages';
import { previewReady, useClientEmailPreview, willEmailClient } from './useClientEmailPreview';

export const SIGNATURE_REFUSAL = 'signature_required_before_filing';
export const REVIEW_REFUSAL = 'tax_review_required';
export const RETURN_CHANGED = 'return_changed';

/** What the page shows now, sent along so a save never undoes what somebody else did since. */
export const seenOn = (taxReturn: TaxReturnDetail): TaxReturnSeen => ({
  stage_id: taxReturn.stage?.id ?? null,
  signature_status: taxReturn.signature_status, signed_at: taxReturn.signed_at,
  filing_status: taxReturn.filing_status, filed_at: taxReturn.filed_at,
  drt_confirmation: taxReturn.drt_confirmation, irs_confirmation: taxReturn.irs_confirmation,
});

/** Where a return somebody else changed is now, in one sentence. */
function nowSays(taxReturn: TaxReturnDetail): string {
  const facts = [
    taxReturn.stage ? `in ${taxReturn.stage.name}` : 'in no stage yet',
    `its signature is “${SIGNATURE_STATUS_LABELS[taxReturn.signature_status ?? 'not_needed']}”`,
    `its filing is “${RETURN_FILING_STATUS_LABELS[taxReturn.filing_status ?? 'not_filed']}”`,
  ];
  return `It’s ${facts.join(', ').replace(/, ([^,]*)$/, ' and $1')} now.`;
}

/** Whether the server never said what happened: no answer at all, or one from something in between. */
export const noAnswer = (error: unknown): boolean => !(error instanceof ApiError) || error.status === 0 || error.status === 408 || (error.status >= 500 && !errorCode(error));

const sentence = (text: string) => text.replace(/([^.!?])$/, '$1.');

export interface JoinedRefusal {
  reason?: 'signature' | 'review' | 'changed';
  text: string;
  /** The server said no, so nothing was saved. Left out when it never answered, or the words already say so. */
  refused?: boolean;
}

/** Why a save of facts didn't go through, in the server's words, with the return as somebody else left it taken in. */
export function refusalFrom(error: unknown, onLatest: (latest: TaxReturnDetail) => void): JoinedRefusal {
  const code = errorCode(error);
  if (code === RETURN_CHANGED) {
    const latest = ((error as ApiError).data as { return?: TaxReturnDetail } | undefined)?.return;
    if (latest) onLatest(latest);
    return { reason: 'changed', text: `Someone else changed this return while you had this open, so your change to the return wasn’t saved. ${latest ? `${nowSays(latest)} ` : ''}Look it over, then save again if this is still right.` };
  }
  if (noAnswer(error)) return { text: 'We couldn’t tell whether it was saved. Try again: it’s saved only once.' };
  return {
    reason: code === SIGNATURE_REFUSAL ? 'signature' : code === REVIEW_REFUSAL ? 'review' : undefined,
    refused: true,
    text: sentence(validationMessage(error, 'It couldn’t be saved.')),
  };
}

/** The email a move sends, said before it happens, with the box that skips it. */
export function useMoveEmail(returnId: number, stage: TaxWorkflowStage | undefined, disabled: boolean): {
  /** False while it isn't known yet whether the client hears about it. */
  ready: boolean;
  /** Goes with the save. */
  choice: TaxMoveEmailChoice;
  notice: ReactNode;
  /** For after the move, from what the server did with the email. */
  said: (email?: TaxClientEmail | null) => string[];
  /** The stage emails clients now and didn't when it was read, or the other way round. */
  changed: (email?: TaxClientEmail | null) => boolean;
} {
  const asks = stage?.notify_client === true;
  const [emailClient, setEmailClient] = useState(true);
  const preview = useClientEmailPreview(returnId, asks ? stage.id : undefined);
  return {
    ready: !asks || previewReady(preview),
    choice: emailChoice(asks && willEmailClient(preview) && emailClient),
    notice: asks ? <ClientEmailNotice state={preview} emailClient={emailClient} onChange={setEmailClient} disabled={disabled} /> : null,
    said: (email) => [clientEmailOutcome(email, asks) ?? []].flat(),
    changed: (email) => stageEmailChanged(stage, email),
  };
}

interface Options {
  taxReturn: TaxReturnDetail;
  /** Where the return goes with these facts, when there is somewhere. */
  stage?: TaxWorkflowStage;
  busy: boolean;
  /** Takes in the return as somebody else left it. */
  onLatest: (latest: TaxReturnDetail) => void;
  /** The stages read earlier are out of date. */
  onStagesOld?: () => void;
}

/**
 * Saving what was just done on a return together with the move that follows
 * from it: the signature, or the filing. Both are saved or neither is, the
 * same request can be sent again after a lost answer, and a change somebody
 * else made meanwhile is never undone.
 */
export function useJoinedMove({ taxReturn, stage: wanted, busy, onLatest, onStagesOld }: Options): {
  /** Left out when the return can't move now. */
  stage?: TaxWorkflowStage;
  /** It would move, but nobody has reviewed it. */
  unreviewed: boolean;
  email: ReturnType<typeof useMoveEmail>;
  save: (facts: TaxReturnMoveFacts, move?: boolean) => Promise<{ saved: TaxReturnDetail; notes: string[] } | JoinedRefusal>;
} {
  // The server says so when the page didn't know: an approval is taken back by a change to the return.
  const [refused, setRefused] = useState(false);
  const unreviewed = wanted !== undefined && (refused || needsReviewFor(taxReturn, wanted));
  const stage = unreviewed ? undefined : wanted;
  const email = useMoveEmail(taxReturn.id, stage, busy);

  async function save(facts: TaxReturnMoveFacts, move = true): Promise<{ saved: TaxReturnDetail; notes: string[] } | JoinedRefusal> {
    const expected = seenOn(taxReturn);
    const to = move ? stage : undefined;
    try {
      if (!to) return { saved: await taxPracticeApi.updateReturn(taxReturn.id, facts, { expected }), notes: [] };
      const { return: saved, client_email: clientEmail } = await taxPracticeApi.moveReturn(taxReturn.id, to.id, { facts, expected, ...email.choice });
      if (email.changed(clientEmail)) onStagesOld?.();
      return { saved, notes: [`Moved to ${to.name}.`, ...email.said(clientEmail)] };
    } catch (error) {
      const refusal = refusalFrom(error, onLatest);
      if (refusal.reason === 'review' && to) setRefused(true);
      return refusal;
    }
  }

  return { stage, unreviewed, email, save };
}

export const wasRefused = (result: { saved: TaxReturnDetail } | JoinedRefusal): result is JoinedRefusal => !('saved' in result);
