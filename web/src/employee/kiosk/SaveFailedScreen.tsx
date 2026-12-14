import type { ReactElement } from 'react';
import { secondsWords, t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton } from './parts';
import type { PendingAction } from './state';
import { actionTime, useHeadingFocus } from './view';


/**
 * The first try failed and the outcome is unknown (4.15): the card says so, gives the time,
 * and keeps trying on its own. Try now resends the same key; Exit leaves the retries running.
 * The words sit in the information zone, Try now in band A, Exit in band B.
 */
export function SaveFailedScreen({
  pending,
  inFlight,
  nextAt,
  now,
  timeZone,
  focusSeq,
  onRetry,
  onExit,
}: {
  pending: PendingAction;
  inFlight: boolean;
  nextAt: number | null;
  now: number;
  timeZone: string;
  focusSeq: number;
  onRetry: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const live = inFlight || nextAt === null
    ? t('failed.trying')
    : t('failed.next', { secs: secondsWords(Math.max(0, nextAt - now) / 1000) });
  return (
    <main className="k-body k-wk k-res k-res-failed" data-kiosk-screen="saveFailed">
      <section className="k-info k-res-card" data-kiosk-zone="info">
        <div className="k-card k-err">
          <h1 ref={headingRef} tabIndex={-1} className="k-title">
            <span className="k-big-icon k-tone-err"><Icon name="wifiOff" /></span>
            <span>{t(`unconf.${pending.kind}`)}</span>
          </h1>
          <p className="k-card-p">{t('failed.b', { noun: t(`noun.${pending.kind}`) })}</p>
          <p className="k-worker-do">{t('failed.at', { action: t(`act.${pending.kind}`), time: actionTime(pending, timeZone) })}</p>
          <p className="k-reason">{t('failed.ifLeave')}</p>
          <p className="k-muted" data-kiosk-retry="">{live}</p>
        </div>
      </section>
      <section className="k-act" aria-label={t('region.actions')} data-kiosk-zone="action">
        <div className="k-band-a" data-band="A">
          <button type="button" className="k-btn k-btn-ink" data-lock="fwd" data-kiosk-action="retry" onClick={onRetry}>
            <Icon name="refresh" /> {t('failed.tryNow')}
          </button>
        </div>
        <BottomRow full={<ExitButton onClick={onExit} sub={t('failed.exitSub')} />} />
      </section>
    </main>
  );
}
