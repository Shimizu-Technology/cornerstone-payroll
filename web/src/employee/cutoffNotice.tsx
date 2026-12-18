import { useEffect, useState, type ReactElement } from 'react';
import { EmployeeApiError, type PhoneCutoffNotice } from './api';
import { cutoffNoticeTitle } from './cutoffNoticeText';
import { useReadySession } from './contexts';
import { EmpButton } from './ui';

/**
 * The employer's cutoff notice on the phone clock (#879), below the clock buttons so it never
 * moves them. Acknowledging is optional and separate from clocking; the same acknowledgment
 * counts on the site kiosk. The row keeps its height after the tap (UI-07).
 */
export function PhoneCutoffNoticeBlock({ available = false }: { available?: boolean }): ReactElement | null {
  const { api, state: session, isViewOnly } = useReadySession();
  const linkId = session.link.id;
  const enabled = Boolean(session.info.features.phoneClock) && available;
  const [notice, setNotice] = useState<PhoneCutoffNotice | null>(null);
  const [saving, setSaving] = useState(false);

  // One fetch per link. Switching links or turning the phone clock off drops the old notice at
  // once, and a late answer for the old link is ignored.
  useEffect(() => {
    setNotice(null);
    if (!enabled) return undefined;
    const controller = new AbortController();
    api.cutoffNotice(linkId, controller.signal)
      .then((next) => { if (!controller.signal.aborted) setNotice(next); })
      .catch(() => { if (!controller.signal.aborted) setNotice(null); });
    return () => controller.abort();
  }, [api, linkId, enabled]);

  if (!enabled || !notice) return null;

  const acknowledge = () => {
    setSaving(true);
    api.acknowledgeCutoffNotice(linkId, notice)
      .then((next) => setNotice(next ?? { ...notice, acknowledged: true }))
      .catch((error: unknown) => {
        // 409: the cutoff moved or the stage advanced since this notice loaded. Show the current one.
        if (error instanceof EmployeeApiError && error.status === 409) {
          return api.cutoffNotice(linkId).then(setNotice).catch(() => setNotice(null));
        }
        return undefined;
      })
      .finally(() => setSaving(false));
  };

  return (
    <section className="mt-4 rounded-xl border border-neutral-200 bg-neutral-50 p-3" aria-label="Time cutoff" data-cutoff-notice={notice.stage}>
      <p className="text-sm font-semibold text-neutral-900">{cutoffNoticeTitle(notice)}</p>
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
