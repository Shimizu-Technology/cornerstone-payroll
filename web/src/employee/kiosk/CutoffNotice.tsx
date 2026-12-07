import { useState, type ReactElement } from 'react';
import { cutoffPeriodLabel, cutoffWhen } from '../cutoffNoticeText';
import { kioskApi, type KioskCutoffNotice } from '../kiosk-api';
import { t } from './i18n';
import { Panel } from './Panel';

/**
 * The cutoff notice on the worker screen (#879). It sits in the information column and never
 * stands between the worker and a punch: acknowledging is optional, runs on its own request,
 * and a failure only leaves the button. The row keeps its height after the tap (UI-07).
 */
export function KioskCutoffNotice({
  notice,
  deviceToken,
  sessionToken,
}: {
  notice: KioskCutoffNotice;
  deviceToken: string;
  sessionToken: string;
}): ReactElement {
  const [acknowledged, setAcknowledged] = useState(notice.acknowledged);
  const [saving, setSaving] = useState(false);
  const params = { period: cutoffPeriodLabel(notice.period.start_date, notice.period.end_date), when: cutoffWhen(notice.cutoff_at, notice.time_zone) };
  const locked = notice.stage === 'locked';
  const title = locked ? t('cutoff.tLocked', params) : notice.stage === '4h' ? t('cutoff.t4', params) : t('cutoff.t24', params);

  const acknowledge = () => {
    if (saving) return;
    setSaving(true);
    kioskApi.acknowledgeCutoffNotice(deviceToken, sessionToken, notice)
      .then(() => setAcknowledged(true))
      .catch(() => undefined)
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
