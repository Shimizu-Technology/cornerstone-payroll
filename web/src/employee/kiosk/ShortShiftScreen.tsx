import type { ReactElement } from 'react';
import { t } from './i18n';
import { Icon } from './icons';
import { BottomRow, CheckEyebrow, ExitButton, QuestionFrame } from './parts';
import type { WorkerState } from './state';
import { shortShiftLength, useHeadingFocus, useStopEarlierOffered } from './view';

/**
 * A clock-out under 1 hour asks first, outside the 5-second count (4.21). Nothing here is
 * timed, so a slow reader has as long as they need; Still here still applies.
 */
export function ShortShiftScreen({
  state,
  serverNow,
  focusSeq,
  onAnyway,
  onStoppedEarlier,
  onBack,
  onExit,
}: {
  state: WorkerState;
  serverNow: number | null;
  focusSeq: number;
  onAnyway: () => void;
  /** "I stopped earlier" (AP-2b): record the real stop time instead. */
  onStoppedEarlier?: () => void;
  onBack: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const earlyOffered = useStopEarlierOffered(state.session.data.worker, serverNow);
  return (
    <QuestionFrame
      screen="shortCheck"
      info={(
        <>
          <CheckEyebrow />
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('short.title', { dur: shortShiftLength(state, serverNow) })}</h1>
          <p className="k-pay-line">{t('short.q')}</p>
        </>
      )}
      answers={(
        <>
          <button type="button" className="k-btn k-btn-out" data-lock="fwd" data-kiosk-answer="anyway" onClick={onAnyway}>
            <Icon name="out" /> {t('short.anyway')}
          </button>
          {/* Go back undoes the step, so it's never locked (4.22 §4). */}
          <button type="button" className="k-btn k-btn-line k-tall" data-kiosk-answer="back" onClick={onBack}>
            <Icon name="left" /> {t('short.back')}
          </button>
        </>
      )}
      bottom={(
        <BottomRow
          // Band B's empty left half, so the answers above never move for it (4.22).
          left={onStoppedEarlier && earlyOffered ? (
            <button type="button" className="k-btn k-btn-exit" data-lock="fwd" data-kiosk-answer="stopped-earlier" onClick={onStoppedEarlier}>
              <Icon name="clock" /> {t('short.stoppedEarlier')}
            </button>
          ) : undefined}
          right={<ExitButton onClick={onExit} />}
        />
      )}
    />
  );
}
