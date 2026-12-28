import { useEffect, useState, type ReactElement } from 'react';
import { EmployeeApiError, type PhoneCutoffState } from './api';
import { cutoffNoticeTitle, waitingForApprovalDetail, waitingForApprovalText } from './cutoffNoticeText';
import { useReadySession } from './contexts';
import { contractorWording } from './contractor-wording';
import { EmpButton } from './ui';

/**
 * The employer's cutoff notice on the phone clock (#879) and how many of the worker's own shifts
 * still wait for approval (W-D), below the clock buttons so it never moves them. Acknowledging is optional and separate from clocking; the same acknowledgment
 * counts on the site kiosk. The row keeps its height after the tap (UI-07).
 */
export function PhoneCutoffNoticeBlock({ available = false, refreshKey }: {
  available?: boolean;
  /** Changes when the clock's shifts or breaks change (a saved punch, logged work, a withdrawal or a manager's fix), and recounts in place. */
  refreshKey?: unknown;
}): ReactElement | null {
  const { api, state: session, isViewOnly } = useReadySession();
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock) && available;
  const words = session.info.workerType === '1099' ? contractorWording : (text: string) => text;
  const [cutoff, setCutoff] = useState<PhoneCutoffState | null>(null);
  const [saving, setSaving] = useState(false);
  const [recount, setRecount] = useState(0);

  // One fetch per link. Switching links or turning the phone clock off drops the old notice at
  // once, and a late answer for the old link is ignored.
  useEffect(() => { setCutoff(null); }, [api, linkId, enabled]);
  useEffect(() => {
    if (!enabled) return undefined;
    const controller = new AbortController();
    api.cutoffNotice(linkId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setCutoff(next); })
      // A failed recount keeps the notice already shown; switching links clears it above.
      .catch(() => undefined);
    return () => controller.abort();
  }, [api, linkId, enabled, refreshKey, recount]);

  if (!enabled || !cutoff) return null;
  const { notice, waitingForApproval: waiting } = cutoff;
  const showWaiting = waiting !== null && waiting.count > 0;

  if (!notice) {
    if (!showWaiting) return null;
    return (
      <section className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3" aria-label="Waiting for approval">
        <p className="text-sm font-semibold text-neutral-900">{words(waitingForApprovalText(waiting))}</p>
        <p className="mt-1 text-sm text-neutral-700">{words(waitingForApprovalDetail(waiting))}</p>
      </section>
    );
  }

  const acknowledge = () => {
    setSaving(true);
    api.acknowledgeCutoffNotice(linkId, notice)
      // The count or the notice may have been read again meanwhile: mark only the same notice, and keep the newer count.
      .then((next) => setCutoff((current) => (
        current?.notice?.noticeId === notice.noticeId && current.notice.stage === notice.stage
          ? { ...current, notice: next ?? { ...notice, acknowledged: true } }
          : current
      )))
      .catch((error: unknown) => {
        // 409: the cutoff moved or the stage advanced since this notice loaded. Show the current one.
        if (error instanceof EmployeeApiError && error.status === 409) setRecount((value) => value + 1);
      })
      .finally(() => setSaving(false));
  };

  return (
    <section className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3" aria-label="Time cutoff" data-cutoff-notice={notice.stage}>
      <p className="text-sm font-semibold text-neutral-900">{words(cutoffNoticeTitle(notice))}</p>
      {showWaiting && <p className="mt-1 text-sm font-medium text-neutral-900">{words(waitingForApprovalText(waiting))}</p>}
      {/* The waiting shifts can be in an earlier pay period than the notice: say which. */}
      {showWaiting && (waiting.period.startDate !== notice.period.startDate || waiting.period.endDate !== notice.period.endDate) && (
        <p className="mt-1 text-sm text-neutral-700">{words(waitingForApprovalDetail(waiting))}</p>
      )}
      <p className="mt-1 text-sm text-neutral-700">
        {words(notice.stage === 'locked'
          ? 'You can still clock in and out. Tell your manager about any missed punch.'
          : 'Tell your manager now about any missed punch.')}
      </p>
      <div className="mt-2 flex min-h-11 items-center">
        {notice.acknowledged ? (
          <p className="text-sm text-neutral-700" role="status">Marked as read.</p>
        ) : (
          <EmpButton variant="secondary" className="emp-btn-small" disabled={saving || isViewOnly} onClick={acknowledge}>
            Got it
          </EmpButton>
        )}
      </div>
    </section>
  );
}
