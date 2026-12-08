import type { ReactElement } from 'react';
import { secondsWords, t } from './i18n';
import { Icon } from './icons';
import { BottomRow } from './parts';
import { UNCONFIRMED_MS, type PendingAction } from './state';
import { actionTime, useHeadingFocus } from './view';

/**
 * The rare final card (4.15): retries ran out while the worker was still here. The session
 * already ended; the card closes itself after 60 s so the next person never meets it.
 */
export function UnconfirmedScreen({
  pending,
  clearsAt,
  now,
  timeZone,
  focusSeq,
  onExit,
}: {
  pending: PendingAction;
  clearsAt: number;
  now: number;
  timeZone: string;
  focusSeq: number;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const leftMs = Math.max(0, clearsAt - now);
  return (
    <main className="k-body k-wk k-res" data-kiosk-screen="unconfirmed">
      <section className="k-info k-res-card" data-kiosk-zone="info">
        <div className="k-card k-err">
          <h1 ref={headingRef} tabIndex={-1} className="k-title">
            <span className="k-big-icon k-tone-err"><Icon name="alert" /></span>
            <span>{t(`unconf.${pending.kind}`)}</span>
          </h1>
          <p className="k-s-time">{actionTime(pending, timeZone)}</p>
          <p className="k-worker-do">{t('unconfirmed.b')}</p>
          <p className="k-reason">{t('unconfirmed.later')}</p>
        </div>
      </section>
      <section className="k-act" data-kiosk-zone="action">
        <div className="k-bar" aria-hidden="true"><i style={{ width: `${Math.min(100, (leftMs / UNCONFIRMED_MS) * 100)}%` }} /></div>
        <p className="k-bar-label">{t('unconfirmed.clears', { time: secondsWords(leftMs / 1000) })}</p>
        <BottomRow full={(
          <button type="button" className="k-btn k-btn-ink" data-kiosk-exit="" onClick={onExit}>
            <Icon name="door" /> {t('actions.exit')}
          </button>
        )}
        />
      </section>
    </main>
  );
}
