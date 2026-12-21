import { useEffect, useId, useRef, useState } from 'react';
import { Link } from 'react-router';
import { TriangleAlert } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Textarea } from '@/components/ui/textarea';
import { NextCheckNumberAdvancePrompt } from './NextCheckNumberAdvancePrompt';
import type { PaymentSaveQuestion } from './paymentSaveQuestions';

interface PaymentSaveQuestionPanelProps {
  question: PaymentSaveQuestion;
  saving?: boolean;
  /** Create anyway with this reason (duplicate), or confirm the counter move (advance). */
  onAnswer: (reason?: string) => void;
  onCancel: () => void;
  /** Closes the form or dialog before following a link to another record. */
  onOpenLink?: () => void;
  /** "edit" when the answer saves changes to an existing payment rather than creating one. */
  action?: 'create' | 'edit';
}

const linkClass = 'inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2';

/**
 * What the server asked instead of saving a payment, shown in place in the
 * form: the record that already uses a check number, a stale suggestion,
 * a possible duplicate (Open it / Create anyway with a reason), or the
 * question before the next check number moves.
 */
export function PaymentSaveQuestionPanel({ question, saving = false, onAnswer, onCancel, onOpenLink, action = 'create' }: PaymentSaveQuestionPanelProps) {
  const reasonId = useId();
  const headingId = useId();
  const [reason, setReason] = useState('');
  const headingRef = useRef<HTMLParagraphElement>(null);

  // A new question starts with an empty reason. Reset it while rendering,
  // not in an effect: an effect can run after the person has already typed
  // into the new question and wipe what they typed.
  const [reasonQuestion, setReasonQuestion] = useState(question);
  if (reasonQuestion !== question) {
    setReasonQuestion(question);
    setReason('');
  }

  useEffect(() => {
    if (question.kind !== 'advance') headingRef.current?.focus();
  }, [question]);

  if (question.kind === 'advance') {
    return <NextCheckNumberAdvancePrompt advance={question.advance} saving={saving} onConfirm={() => onAnswer()} onCancel={onCancel} />;
  }

  if (question.kind === 'conflict') {
    const { conflict } = question;
    return (
      <Alert tone="error">
        <p ref={headingRef} tabIndex={-1} className="font-semibold outline-none">{conflict.message}</p>
        {conflict.link && (
          <Link to={conflict.link.path} className={linkClass} onClick={onOpenLink}>{conflict.link.label}</Link>
        )}
      </Alert>
    );
  }

  if (question.kind === 'suggestion_changed') {
    return (
      <Alert tone="warning">
        <p ref={headingRef} tabIndex={-1} className="font-semibold outline-none">{question.message}</p>
        <p>The check number field now shows #{question.suggested}.</p>
      </Alert>
    );
  }

  const { existing, matches } = question;
  const others = matches.filter(match => match.id !== existing.id);
  const editing = action === 'edit';
  return (
    <section role="group" aria-labelledby={headingId} className="rounded-xl border border-amber-400 bg-white px-3 py-4 text-sm leading-6 text-neutral-800 shadow-sm sm:px-4">
      <div className="flex items-start gap-3">
        <TriangleAlert aria-hidden="true" className="mt-1 hidden h-5 w-5 shrink-0 text-amber-700 sm:block" />
        <div className="min-w-0 flex-1 space-y-2">
          <p id={headingId} ref={headingRef} tabIndex={-1} className="text-base font-semibold text-neutral-950 outline-none">{question.message}</p>
          <p>{editing
            ? 'Nothing was saved. Open the existing payment to check it, or save these changes anyway and say why.'
            : 'Nothing was saved. Open the existing payment to check it, or create this one anyway and say why.'}</p>
          <Link to={existing.link.path} className={linkClass} onClick={onOpenLink}>{existing.link.label}</Link>
          {others.length > 0 && (
            <ul className="space-y-1">
              {others.map(match => (
                <li key={match.id}>
                  <Link to={match.link.path} className={linkClass} onClick={onOpenLink}>
                    Open {match.description}{match.check_number ? ` (#${match.check_number})` : ''}
                  </Link>
                </li>
              ))}
            </ul>
          )}
          <label htmlFor={reasonId} className="block font-medium text-neutral-900">{editing ? 'Why save it anyway?' : 'Why create another one?'}</label>
          <Textarea id={reasonId} rows={2} value={reason} onChange={(event) => setReason(event.target.value)}
            placeholder="e.g., DRT asked for a separate check for an amended return" />
        </div>
      </div>
      <div className="mt-4 flex flex-col gap-2 sm:flex-row sm:justify-end">
        <Button variant="outline" className="w-full sm:w-auto" onClick={onCancel} disabled={saving}>Cancel</Button>
        <Button className="w-full sm:w-auto" loading={saving} loadingLabel={editing ? 'Saving…' : 'Creating…'} disabled={!reason.trim()} onClick={() => onAnswer(reason)}>
          {editing ? 'Save anyway' : 'Create anyway'}
        </Button>
      </div>
    </section>
  );
}
