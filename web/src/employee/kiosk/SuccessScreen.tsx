import type { ReactElement } from 'react';
import { secondsWords, t } from './i18n';
import { Icon } from './icons';
import { BottomRow } from './parts';
import { SUCCESS_MS } from './state';
import { useHeadingFocus, type SuccessContent } from './view';

/**
 * Success (4.12): the confirmation in the information zone, the closing bar in the action
 * zone, and Done in band B over idle's disabled Continue. Clock in for a new shift takes the
 * left half, which is empty on the worker screen it opens. Both are locked for the first second.
 */
export function SuccessScreen({
  content,
  clearsAt,
  bumpUntil,
  newShift,
  now,
  focusSeq,
  onDone,
  onNewShift,
}: {
  content: SuccessContent;
  clearsAt: number;
  bumpUntil: number | null;
  newShift: boolean;
  now: number;
  focusSeq: number;
  onDone: () => void;
  onNewShift: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const leftMs = Math.max(0, clearsAt - now);
  const bump = bumpUntil !== null && now < bumpUntil;
  const done = (
    <button type="button" className="k-btn k-btn-ink" data-lock="fwd" data-kiosk-done="" onClick={onDone}>
      <Icon name="check" /> {t('success.done')}
    </button>
  );
  return (
    <main className="k-body k-wk k-res" data-kiosk-screen="success">
      <section className="k-info k-res-info" data-kiosk-zone="info">
        <div className={`k-ok-ring k-bg-${content.tone}`} aria-hidden="true"><Icon name="check" /></div>
        <div role="status"><h1 ref={headingRef} tabIndex={-1} className="k-s-title">{content.title}</h1></div>
        {/* Visible, not screen-reader only: "was it saved?" is the question the worker came with (CU3-N1). */}
        <p className={`k-s-saved k-c-${content.tone}`}><Icon name="check" /> {t('success.saved')}</p>
        <p className="k-s-time" data-kiosk-time="">{content.time}</p>
        {content.sub ? <p className="k-s-sub">{content.sub}</p> : null}
        <p className="k-s-detail">{content.detail}</p>
      </section>
      <section className="k-act" data-kiosk-zone="action">
        <div className={`k-bar${bump ? ' k-bump' : ''}`} aria-hidden="true">
          <i style={{ width: `${Math.min(100, (leftMs / SUCCESS_MS) * 100)}%` }} />
        </div>
        <p className="k-bar-label" data-kiosk-clears="">
          {bump ? t('success.moreTime') : t('success.clears', { time: secondsWords(leftMs / 1000) })}
        </p>
        <p className="k-fix-later">{t('success.fixLater')}</p>
        {newShift ? (
          <BottomRow
            left={(
              <button type="button" className="k-btn k-btn-in" data-lock="fwd" data-kiosk-new-shift="" onClick={onNewShift}>
                <Icon name="right" /> {t('success.newShiftBtn')}
              </button>
            )}
            right={done}
          />
        ) : <BottomRow full={done} />}
      </section>
    </main>
  );
}
