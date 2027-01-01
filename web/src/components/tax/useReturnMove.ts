import { useEffect, useRef, useState } from 'react';
import { clientEmailOutcome, emailChoice, stageEmailChanged } from '@/lib/tax-client-email';
import { errorCode, isInReviewStage, signatureComplete, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxClientEmail, type TaxReturnDetail, type TaxReturnMoveFacts, type TaxWorkflowStage } from '@/services/tax-practice';
import { REVIEW_REFUSAL, refusalFrom, seenOn, SIGNATURE_REFUSAL } from './useJoinedMove';
import { useSingleFlight } from './useSingleFlight';

/** What the page says about the last thing done to the return, under the next step. */
export interface ReturnMessage { tone: 'success' | 'error' | 'warning'; text: string }

/** A move the server refused for something that can be put right here. */
export interface BlockedMove {
  reason: 'signature' | 'review';
  text: string;
  stage: TaxWorkflowStage;
  /** What was answered before it was refused, so nobody is asked twice. */
  choices: MoveChoices;
}

export interface MoveChoices {
  /** Who should review it; undefined leaves the reviewer as it is. */
  reviewerId?: number | null;
  /** Set when staff saw whether the client is emailed: true only when it said so and was left on. */
  emailClient?: boolean;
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
  /** Records the signature and makes the move that was refused without it, in one save. */
  markSigned: () => void;
}

/**
 * Moving a return between the firm's stages, from the header's picker or the
 * next step: one set of rules, questions and answers for both.
 */
export function useReturnMove({ taxReturn, onSaved, onStagesOld }: {
  taxReturn?: TaxReturnDetail; onSaved: (saved: TaxReturnDetail) => void;
  /** The stages read earlier are out of date. */
  onStagesOld?: () => void;
}): ReturnMove {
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

  /** In place of whatever was said before, a move that was refused included. */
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

  function move(stage: TaxWorkflowStage, choices: MoveChoices, signature?: 'signed'): Promise<void> {
    const { reviewerId, emailClient } = choices;
    return run(async () => {
      if (!taxReturn) return;
      const { id } = taxReturn;
      // An answer that lands after the reader has gone to another return says nothing there.
      const tell = (next: () => void) => { if (openId.current === id) next(); };
      const isLetter = taxReturn.return_type === 'notice';
      const notes: string[] = [];
      let saved: TaxReturnDetail;
      let clientEmail: TaxClientEmail | null | undefined;
      // A letter never needs the client's signature, so nobody is asked about one: it goes with the move.
      const waived = isLetter && stage.requires_signature_before_entry && !signatureComplete(taxReturn.signature_status);
      const facts: TaxReturnMoveFacts | undefined = waived ? { signature_status: 'waived' } : signature && { signature_status: signature };
      try {
        ({ return: saved, client_email: clientEmail } = await taxPracticeApi.moveReturn(id, stage.id, {
          ...emailChoice(emailClient), ...(facts ? { facts, expected: seenOn(taxReturn) } : {}),
        }));
        if (stageEmailChanged(stage, clientEmail)) onStagesOld?.();
        onSaved(saved);
        if (facts) notes.push(waived ? 'It’s marked as not needing a signature.' : 'It’s marked signed.');
      } catch (error) {
        const code = errorCode(error);
        const refused = facts && refusalFrom(error, onSaved);
        const text = refused ? [refused.text, ...(refused.refused ? ['Nothing was saved.'] : [])].join(' ') : `${validationMessage(error, 'The return couldn’t be moved.').replace(/([^.!?])$/, '$1.')} It stayed where it was.`;
        tell(() => {
          setAsking(undefined);
          // Nobody answered: the same button is the way to try again, and never saves it twice.
          if (signature && refused && !refused.reason && !refused.refused) return setBlocked({ reason: 'signature', text, stage, choices });
          if (code === SIGNATURE_REFUSAL) setBlocked({ reason: 'signature', text, stage, choices });
          else if (code === REVIEW_REFUSAL) setBlocked({ reason: 'review', text, stage, choices });
          else say({ tone: 'error', text });
          return undefined;
        });
        return;
      }
      if (saved.signature_status === 'requested' && taxReturn.signature_status !== 'requested') notes.push('A signature request was recorded.');
      const emailed = clientEmailOutcome(clientEmail, emailClient !== undefined);
      if (emailed) notes.push(emailed);

      if (reviewerId !== undefined && reviewerId !== (saved.reviewed_by?.id ?? null)) {
        try {
          saved = await taxPracticeApi.updateReturn(id, { reviewed_by_id: reviewerId });
          onSaved(saved);
        } catch (error) {
          tell(() => {
            setAsking(undefined);
            say({ tone: 'error', text: `Moved to ${stage.name}, but the reviewer couldn’t be assigned (${validationMessage(error, 'try again').replace(/\.$/, '')}). Pick the reviewer under Details.${emailed ? ` ${emailed}` : ''}` });
          });
          return;
        }
      }
      const who = isInReviewStage(stage) && !isLetter ? saved.reviewed_by?.name : undefined;
      tell(() => {
        setAsking(undefined);
        say({ tone: 'success', text: [who ? `Sent to ${stage.name} for ${who}.` : `Moved to ${stage.name}.`, ...notes].join(' ') });
      });
    });
  }

  function markSigned(): void {
    if (blocked) void move(blocked.stage, blocked.choices, 'signed');
  }

  return {
    busy, message, say, blocked, asking, start, markSigned,
    confirm: (choices) => { if (asking) void move(asking.stage, { reviewerId: asking.reviewerId, ...choices }); },
    cancel: () => setAsking(undefined),
  };
}
