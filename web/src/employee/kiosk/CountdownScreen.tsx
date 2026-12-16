import type { ReactElement } from 'react';
import { useMediaQuery } from '../useMediaQuery';
import { t } from './i18n';
import { Icon } from './icons';
import { Panel } from './Panel';
import { GRACE_MS, type PendingAction, type Session } from './state';
import { actionTone, pendingDetail, pendingNote, useHeadingFocus } from './view';

const RING_R = 52;
const RING_C = 2 * Math.PI * RING_R;




/**
 * The 5-second countdown before every save (4.10). Cancel and "now" sit in the safe zone,
 * where no punch trigger ever is; the ring takes the action zone, under the finger. Cancel
 * works from the first moment; "now" is locked for the first second. No Exit and no
 * This isn't me here: Cancel is the way out.
 */
export function CountdownScreen({
  pending,
  session,
  commitAt,
  now,
  serverNow,
  siteName,
  timeZone,
  focusSeq,
  onCancel,
  onNow,
}: {
  pending: PendingAction;
  session: Session;
  commitAt: number;
  /** Monotonic now. */
  now: number;
  serverNow: number | null;
  siteName: string;
  timeZone: string;
  focusSeq: number;
  onCancel: () => void;
  onNow: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const reduced = useMediaQuery('(prefers-reduced-motion: reduce)');
  const tone = actionTone(pending.kind);
  const leftMs = Math.max(0, commitAt - now);
  const seconds = Math.ceil(leftMs / 1000);
  // Under reduced motion the ring steps once per second (5, "Motion").
  const fraction = (reduced ? seconds * 1000 : leftMs) / GRACE_MS;
  const detail = pendingDetail(pending, session, serverNow, siteName, timeZone);
  const note = pendingNote(pending, session);
  const title = t(`cd.${pending.kind}`);
  const nowLabel = t(`cd.now.${pending.kind}`);

  return (
    <main className={`k-body k-cd-body k-tint-${tone}`} data-kiosk-screen="countdown" data-kind={pending.kind}>
      <div className="k-cd">
        <div className="k-cd-safe" data-kiosk-zone="safe">
          <h1 ref={headingRef} tabIndex={-1} className="k-s-title">{title}</h1>
          <p className="k-s-detail k-cd-detail-top">{detail}</p>
          <div className="k-cd-btns">
            {/* Cancel is never locked and never guarded (4.22 §4). */}
            <button type="button" className="k-btn k-btn-line k-tall" data-guard="off" data-kiosk-cancel="" onClick={onCancel}>
              <Icon name="x" />
              <span className="k-btn-col">
                {t('common.cancel')}
                <span className="k-sr">,</span>{' '}
                <span className="k-sub">{t(`cd.cancelSub.${pending.kind}`)}</span>
              </span>
            </button>
            <button type="button" className={`k-btn k-btn-${tone}`} data-lock="fwd" data-kiosk-now="" onClick={onNow}>
              <Icon name="check" /> <span>{nowLabel}</span>
            </button>
          </div>
        </div>
        <div className="k-cd-zone" data-kiosk-zone="action">
          <div className={`k-cd-ring k-ring-${tone}`} aria-hidden="true">
            <svg viewBox="0 0 120 120">
              <circle className="k-trk" cx="60" cy="60" r={RING_R} />
              <circle className="k-prog" cx="60" cy="60" r={RING_R} strokeDasharray={RING_C} strokeDashoffset={RING_C * (1 - fraction)} />
            </svg>
            <span className="k-cd-num" data-kiosk-count="">{seconds}</span>
          </div>
          {/* Announced once; the ring itself is hidden from screen readers (10). */}
          <p className="k-sr" role="status">{t('cd.live', { title, n: GRACE_MS / 1000, now: nowLabel })}</p>
          <p className="k-cd-hint">{t('cd.hint')}</p>
          <p className="k-s-detail k-cd-detail-zone">{detail}</p>
          <p className="k-cd-walk">{t('cd.walk')}</p>
          <p className="k-cd-walkfail">{t('cd.walkFail')}</p>
          {note ? <div className="k-cd-note"><Panel tone="info" role="status" title={note} /></div> : null}
        </div>
      </div>
    </main>
  );
}
