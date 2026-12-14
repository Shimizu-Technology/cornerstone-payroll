import { useEffect, useState } from 'react';
import { formatDate } from '@/lib/display-date';
import { paydayNeedsConfirmation } from '@/lib/payday-rule';
import { payScheduleSettingsApi, type PaydayCountFlag, type PaydayDecision } from '@/services/api';

// Shows what the company's weekend and holiday payday rule did for this
// period: the scheduled payday, the rule's date and why, any 27th-check
// (or 25th) year, and the year-change confirmation.
export function PaydayRuleNotice({ startDate, endDate, payDate, regular, confirmed, onConfirmedChange, onDecision, onUseDate }: {
  startDate: string;
  endDate: string;
  payDate: string;
  regular: boolean;
  confirmed: boolean;
  onConfirmedChange: (confirmed: boolean) => void;
  onDecision?: (decision: PaydayDecision | null) => void;
  onUseDate?: (date: string) => void;
}) {
  const [decision, setDecision] = useState<PaydayDecision | null>(null);
  const [flags, setFlags] = useState<PaydayCountFlag[]>([]);
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    let current = true;
    // A confirmation belongs to the period it was given for: a new period
    // clears it and the stale decision until the new one arrives.
    setDecision(null);
    setFlags([]);
    setFailed(false);
    onDecision?.(null);
    onConfirmedChange(false);
    if (!regular || !startDate || !endDate || endDate < startDate) return;
    payScheduleSettingsApi.paydayProposal(startDate, endDate)
      .then((response) => {
        if (!current) return;
        setDecision(response.payday_decision);
        setFlags(response.pay_count?.flags ?? []);
        onDecision?.(response.payday_decision);
      })
      .catch(() => {
        if (!current) return;
        setFailed(true);
      });
    return () => { current = false; };
    // onDecision and onConfirmedChange are setter callbacks; refetch only when the period changes.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [startDate, endDate, regular, attempt]);

  // Without the rule's decision staff can't see or confirm a year change, so
  // offer a retry instead of silently showing nothing.
  if (failed) {
    return (
      <div role="status" aria-label="Payday rule" className="rounded-lg border border-warning-200 bg-warning-50 px-3 py-2 text-sm text-warning-900">
        The weekend and holiday payday rule could not be checked.{' '}
        <button type="button" className="font-medium underline underline-offset-2" onClick={() => setAttempt((count) => count + 1)}>Try again</button>
      </div>
    );
  }
  if (!decision) return null;

  const needsConfirmation = paydayNeedsConfirmation(decision, payDate);
  const showReason = decision.status !== 'on_schedule' && decision.reason;
  const ruleDateDiffers = payDate && payDate !== decision.pay_on && decision.pay_on !== decision.scheduled_on;
  const yearFlags = flags.filter((flag) => String(flag.year) === payDate.slice(0, 4));
  if (!showReason && !needsConfirmation && yearFlags.length === 0) return null;

  const tone = needsConfirmation || decision.status === 'needs_decision' || decision.status === 'calendar_unavailable'
    ? 'border-warning-200 bg-warning-50 text-warning-900'
    : 'border-primary-100 bg-primary-50 text-primary-900';

  return (
    <div role="status" aria-label="Payday rule" className={`space-y-2 rounded-lg border px-3 py-2 text-sm ${tone}`}>
      {showReason && (
        <p>
          <span className="font-medium">Payday rule ({decision.rule_label}):</span> {decision.reason}
        </p>
      )}
      {ruleDateDiffers && onUseDate && (
        <button type="button" className="text-sm font-medium underline underline-offset-2" onClick={() => onUseDate(decision.pay_on)}>
          Use {formatDate(decision.pay_on, { includeWeekday: true })}
        </button>
      )}
      {yearFlags.map((flag) => (
        <p key={flag.code}>
          {flag.message}{flag.salary_choice ? ` ${flag.salary_choice}` : ''}
        </p>
      ))}
      {needsConfirmation && (
        <label className="flex items-start gap-2 font-medium">
          <input type="checkbox" className="mt-1" checked={confirmed} onChange={(event) => onConfirmedChange(event.target.checked)} />
          <span>
            {payDate.slice(0, 4) !== decision.scheduled_on.slice(0, 4)
              ? `I confirm paying on ${formatDate(payDate, { includeWeekday: true })} instead of the scheduled ${formatDate(decision.scheduled_on, { includeWeekday: true })}. These wages count in ${payDate.slice(0, 4)} for tax and reporting.`
              : `I confirm paying on ${formatDate(payDate, { includeWeekday: true })}.`}
          </span>
        </label>
      )}
    </div>
  );
}
