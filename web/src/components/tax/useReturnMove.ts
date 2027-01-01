import { useEffect, useRef, useState } from 'react';
import { errorCode, isInReviewStage, signatureComplete, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail, type TaxWorkflowStage } from '@/services/tax-practice';
import type { EmailPreviewState } from './useClientEmailPreview';
import { useSingleFlight } from './useSingleFlight';

export const SIGNATURE_REFUSAL = 'signature_required_before_filing';
export const REVIEW_REFUSAL = 'tax_review_required';

/** What the page says about the last thing done to the return, under the next step. */
export interface ReturnMessage { tone: 'success' | 'error' | 'warning'; text: string }

/** A move the server refused for something that can be put right here. */
export interface BlockedMove { reason: 'signature' | 'review'; text: string; stage: TaxWorkflowStage }

export interface MoveChoices {
  /** Who should review it; undefined leaves the reviewer as it is. */
  reviewerId?: number | null;
  skipEmail?: boolean;
  preview?: EmailPreviewState;
}

export interface ReturnMove {
  busy: boolean;
  message?: ReturnMessage;
  say: (message?: ReturnMessage) => void;
  blocked?: BlockedMove;
  /** The move waiting for an answer: who reviews it, or whether the client is emailed. */
  asking?: { stage: TaxWorkflowStage; reviewerId?: number | null };
  /** Moves the return now, or asks first when the move needs an answer. */
  start: (stage: TaxWorkflowStage, choices?: { reviewerId?: number | null }) => void;
  confirm: (choices: MoveChoices) => void;
  cancel: () => void;
  /** Records the signature, from the refusal it caused. */
  markSignature: (status: 'signed' | 'waived') => void;
}

/**
 * Moving a return between the firm's stages, from the header's picker or the
 * next step: one set of rules, questions and answers for both.
 */
export function useReturnMove({ taxReturn, onSaved }: { taxReturn?: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void }): ReturnMove {
  const [busy, run] = useSingleFlight();
  const [message, setMessage] = useState<ReturnMessage>();
  const [blocked, setBlocked] = useState<BlockedMove>();
  const [asking, setAsking] = useState<ReturnMove['asking']>();
  const returnId = taxReturn?.id;
  const openId = useRef(returnId);

  // What was said about the last return never shows on the next one.
  useEffect(() => {
    openId.current = returnId;
    setMessage(undefined);
    setBlocked(undefined);
    setAsking(undefined);
  }, [returnId]);

  function say(next?: ReturnMessage): void {
    setBlocked(undefined);
    setMessage(next);
  }

  function start(stage: TaxWorkflowStage, { reviewerId }: { reviewerId?: number | null } = {}): void {
    if (!taxReturn || busy || stage.id === taxReturn.stage?.id) return;
    say(undefined);
    const needsReviewer = reviewerId === undefined && isInReviewStage(stage) && taxReturn.return_type !== 'notice' && !taxReturn.reviewed_by?.id;
    if (needsReviewer || stage.notify_client) setAsking({ stage, reviewerId });
    else void move(stage, { reviewerId });
  }

  function move(stage: TaxWorkflowStage, { reviewerId, skipEmail = false, preview }: MoveChoices): Promise<void> {
    return run(async () => {
      if (!taxReturn) return;
      const { id } = taxReturn;
      // An answer that lands after the reader has gone to another return says nothing there.
      const tell = (next: () => void) => { if (openId.current === id) next(); };
      const isLetter = taxReturn.return_type === 'notice';
      const notes: string[] = [];
      let saved: TaxReturnDetail;
      try {
        // A letter never needs the client's signature, so nobody is asked about one.
        if (isLetter && stage.requires_signature_before_entry && !signatureComplete(taxReturn.signature_status)) {
          onSaved(await taxPracticeApi.updateReturn(id, { signature_status: 'waived' }));
          notes.push('It’s marked as not needing a signature.');
        }
        saved = skipEmail
          ? await taxPracticeApi.transitionReturn(id, stage.id, { skipClientEmail: true })
          : await taxPracticeApi.transitionReturn(id, stage.id);
        onSaved(saved);
      } catch (error) {
        const code = errorCode(error);
        const text = `${validationMessage(error, 'The return couldn’t be moved.').replace(/([^.!?])$/, '$1.')} It stayed where it was.`;
        tell(() => {
          setAsking(undefined);
          if (code === SIGNATURE_REFUSAL) setBlocked({ reason: 'signature', text, stage });
          else if (code === REVIEW_REFUSAL) setBlocked({ reason: 'review', text, stage });
          else setMessage({ tone: 'error', text });
        });
        return;
      }
      if (saved.signature_status === 'requested' && taxReturn.signature_status !== 'requested') notes.push('A signature request was recorded.');
      if (skipEmail) notes.push('The client wasn’t emailed.');
      else if (preview?.preview?.will_email) notes.push(`The client will be emailed in ${preview.preview.hold_minutes ?? 5} minutes.`);

      if (reviewerId !== undefined && reviewerId !== (saved.reviewed_by?.id ?? null)) {
        try {
          saved = await taxPracticeApi.updateReturn(id, { reviewed_by_id: reviewerId });
          onSaved(saved);
        } catch (error) {
          tell(() => {
            setAsking(undefined);
            setMessage({ tone: 'error', text: `Moved to ${stage.name}, but the reviewer couldn’t be assigned (${validationMessage(error, 'try again').replace(/\.$/, '')}). Pick the reviewer under Details.` });
          });
          return;
        }
      }
      const who = isInReviewStage(stage) && !isLetter ? saved.reviewed_by?.name : undefined;
      tell(() => {
        setAsking(undefined);
        setMessage({ tone: 'success', text: [who ? `Sent to ${stage.name} for ${who}.` : `Moved to ${stage.name}.`, ...notes].join(' ') });
      });
    });
  }

  function markSignature(status: 'signed' | 'waived'): void {
    if (!taxReturn) return;
    const { id } = taxReturn;
    void run(async () => {
      try {
        onSaved(await taxPracticeApi.updateReturn(id, { signature_status: status }));
      } catch (error) {
        if (openId.current === id) say({ tone: 'error', text: `${validationMessage(error, 'The signature couldn’t be updated.')} Nothing was changed.` });
      }
    });
  }

  return {
    busy, message, say, blocked, asking, start, markSignature,
    confirm: (choices) => { if (asking) void move(asking.stage, { reviewerId: asking.reviewerId, ...choices }); },
    cancel: () => setAsking(undefined),
  };
}
