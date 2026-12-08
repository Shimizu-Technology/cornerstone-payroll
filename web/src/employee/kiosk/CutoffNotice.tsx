import { useState, type ReactElement } from 'react';
import { cutoffPeriodLabel, cutoffWhen } from '../cutoffNoticeText';
import { KioskApiError, kioskApi, type KioskCutoffNotice } from '../kiosk-api';
import { cutoffNoticeKey, type CutoffNoticeOutcome } from './cutoffNoticeMemory';
import { t } from './i18n';
import { Panel } from './Panel';

/**
 * The cutoff notice on the worker screen (#879). It never stands between the worker and a punch:
 * acknowledging is optional, runs on its own request, and a failure only leaves the button. The
 * outcome lives above this component, so leaving for the break or meal screens and coming back
 * never brings the button back (UI-07). A 409 means the cutoff moved or the stage advanced since
 * sign-in: the notice is stale, so it is hidden rather than left asking for the wrong thing.
 */
export function KioskCutoffNotice({
  notice,
  deviceToken,
  sessionToken,
  outcome,
  onOutcome,
}: {
  notice: KioskCutoffNotice;
  deviceToken: string;
  sessionToken: string;
  outcome?: CutoffNoticeOutcome;
  onOutcome: (key: string, outcome: CutoffNoticeOutcome) => void;
}): ReactElement | null {
  const [saving, setSaving] = useState(false);
  if (outcome === 'stale') return null;

  const acknowledged = notice.acknowledged || outcome === 'acknowledged';
  const params = { period: cutoffPeriodLabel(notice.period.start_date, notice.period.end_date), when: cutoffWhen(notice.cutoff_at, notice.time_zone) };
  const locked = notice.stage === 'locked';
  const title = locked ? t('cutoff.tLocked', params) : notice.stage === '4h' ? t('cutoff.t4', params) : t('cutoff.t24', params);

  const acknowledge = () => {
    if (saving) return;
    const key = cutoffNoticeKey(sessionToken, notice);
    setSaving(true);
    kioskApi.acknowledgeCutoffNotice(deviceToken, sessionToken, notice)
      .then(() => onOutcome(key, 'acknowledged'))
      .catch((error: unknown) => {
        if (error instanceof KioskApiError && error.status === 409) onOutcome(key, 'stale');
      })
      .finally(() => setSaving(false));
  };

  return (
    <div className="k-notice" data-kiosk-cutoff={notice.stage}>
      <Panel tone="info" role="status" title={title} body={locked ? t('cutoff.bLocked') : t('cutoff.b')} />
      <div style={{ minHeight: 'var(--k-min-h)', display: 'flex', alignItems: 'center', marginTop: 8 }}>
        {acknowledged ? (
          <p className="k-detail" role="status" data-kiosk-cutoff-ack="done">{t('cutoff.done')}</p>
        ) : (
          <button type="button" className="k-btn k-btn-line k-btn-small" data-kiosk-cutoff-ack="" disabled={saving} onClick={acknowledge}>
            {t('cutoff.ok')}
          </button>
        )}
      </div>
    </div>
  );
}
