import { useRef, useState, type ReactElement } from 'react';
import { generateKioskActionKey, KioskApiError, kioskApi } from '../kiosk-api';
import { t } from './i18n';
import { Icon } from './icons';

/** Refusals whose server sentence the worker can act on ("Ask your manager to mark the lunch paid."). */
const PLAIN_REFUSALS = new Set([
  'lunch_already_paid', 'break_not_reportable', 'break_not_reportable_here', 'break_not_found', 'period_locked',
  'period_ownership_fence_blocked', 'entry_in_saved_export', 'payroll_applied',
]);

/**
 * "Worked during lunch? Tell your manager" (W-B v2, v2.1): optional and low-key, never a step
 * before a punch. It files the append-only report on one unpaid lunch; the manager then marks it
 * paid. One action key per lunch, so a retry replays the first report rather than filing twice.
 * Whether it was sent lives above this component, so leaving the screen never brings it back.
 */
export function WorkedLunchButton({
  deviceToken,
  sessionToken,
  breakId,
  sub,
  sent,
  onSent,
  disabled = false,
}: {
  deviceToken: string;
  sessionToken: string;
  breakId: string;
  /** Which lunch, for the next PIN entry ("Your 12:02 PM lunch"); none right after ending it. */
  sub?: string | null;
  sent: boolean;
  onSent: (breakId: string) => void;
  /** An Undo is being sent: wait for it. */
  disabled?: boolean;
}): ReactElement {
  const [sending, setSending] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const keyRef = useRef<{ breakId: string; key: string } | null>(null);

  const send = () => {
    if (sending || sent || disabled) return;
    if (keyRef.current?.breakId !== breakId) keyRef.current = { breakId, key: generateKioskActionKey('kiosk-worked-lunch') };
    setSending(true);
    setProblem(null);
    kioskApi.reportWorkedLunch(deviceToken, sessionToken, { actionKey: keyRef.current.key, breakId })
      .then(() => onSent(breakId))
      .catch((error: unknown) => {
        const plain = error instanceof KioskApiError && error.code && PLAIN_REFUSALS.has(error.code) && error.message
          ? error.message
          : t('lunchReport.failed');
        setProblem(plain);
      })
      .finally(() => setSending(false));
  };

  if (sent) {
    return (
      <p className="k-detail k-lunch-report-done" role="status" data-kiosk-worked-lunch="sent">
        <Icon name="check" /> {t('lunchReport.sent')}
      </p>
    );
  }
  return (
    <div className="k-lunch-report" data-kiosk-worked-lunch-zone="">
      <button
        type="button"
        className="k-btn k-btn-line k-btn-small"
        data-kiosk-action="workedLunch"
        disabled={sending || disabled}
        aria-busy={sending}
        onClick={send}
      >
        <Icon name="info" />
        <span className="k-btn-col">
          {sending ? t('lunchReport.sending') : t('actions.workedLunch')}
          {sub && !sending ? <><span className="k-sr">,</span>{' '}<span className="k-sub">{sub}</span></> : null}
        </span>
      </button>
      {problem ? <p className="k-undo-error" role="alert" data-kiosk-worked-lunch-error="">{problem}</p> : null}
    </div>
  );
}
