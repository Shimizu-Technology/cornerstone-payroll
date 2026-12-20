import { useEffect, useState, type ReactElement } from 'react';
import { EmployeeApiError, type PhoneCutoffState } from './api';
import { cutoffNoticeTitle, waitingForApprovalDetail, waitingForApprovalText } from './cutoffNoticeText';
import { useReadySession } from './contexts';
import { EmpButton } from './ui';

/**
 * The employer's cutoff notice on the phone clock (#879) and how many of the worker's own shifts
 * still wait for approval (W-D), below the clock buttons so it never moves them. Acknowledging is optional and separate from clocking; the same acknowledgment
 * counts on the site kiosk. The row keeps its height after the tap (UI-07).
 */
export function PhoneCutoffNoticeBlock({ available = false, refreshKey }: {
  available?: boolean;
  /** The clock status: clocking out adds a shift that waits, so a change recounts in place. */
  refreshKey?: string;
}): ReactElement | null {
  const { api, state: session, isViewOnly } = useReadySession();
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock) && available;
  const [cutoff, setCutoff] = useState<PhoneCutoffState | null>(null);
  const [saving, setSaving] = useState(false);

  // One fetch per link. Switching links or turning the phone clock off drops the old notice at
  // once, and a late answer for the old link is ignored.
  useEffect(() => { setCutoff(null); }, [api, linkId, enabled]);
  useEffect(() => {
    if (!enabled) return undefined;
    const controller = new AbortController();
    api.cutoffNotice(linkId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setCutoff(next); })
      .catch(() => { if (!controller.signal.aborted) setCutoff(null); });
    return () => controller.abort();
  }, [api, linkId, enabled, refreshKey]);

  if (!enabled || !cutoff) return null;
  const { notice, waitingForApproval: waiting } = cutoff;
  const showWaiting = waiting !== null && waiting.count > 0;

  if (!notice) {
    if (!showWaiting) return null;
    return (
      <section className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3" aria-label="Waiting for approval">
        <p className="text-sm font-semibold text-neutral-900">{waitingForApprovalText(waiting)}</p>
        <p className="mt-1 text-sm text-neutral-700">{waitingForApprovalDetail(waiting)}</p>
      </section>
    );
  }

  const acknowledge = () => {
    setSaving(true);
    api.acknowledgeCutoffNotice(linkId, notice)
      .then((next) => setCutoff({ notice: next ?? { ...notice, acknowledged: true }, waitingForApproval: waiting }))
      .catch((error: unknown) => {
        // 409: the cutoff moved or the stage advanced since this notice loaded. Show the current one.
        if (error instanceof EmployeeApiError && error.status === 409) {
          return api.cutoffNotice(linkId).then(setCutoff).catch(() => setCutoff(null));
        }
        return undefined;
      })
      .finally(() => setSaving(false));
  };

  return (
    <section className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3" aria-label="Time cutoff" data-cutoff-notice={notice.stage}>
      <p className="text-sm font-semibold text-neutral-900">{cutoffNoticeTitle(notice)}</p>
      {showWaiting && <p className="mt-1 text-sm font-medium text-neutral-900">{waitingForApprovalText(waiting)}</p>}
      <p className="mt-1 text-sm text-neutral-700">
        {notice.stage === 'locked'
          ? 'You can still clock in and out. Tell your manager about any missed punch.'
          : 'Tell your manager now about any missed punch.'}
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
