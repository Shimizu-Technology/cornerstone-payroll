import type { ReactElement } from 'react';
import { useMediaQuery } from '../useMediaQuery';
import { Icon } from './icons';
import { t } from './i18n';
import { BottomRow, CheckEyebrow, ExitButton, QuestionFrame } from './parts';
import type { WorkerState } from './state';
import { checkFact, useHeadingFocus } from './view';

const SHORT_PHONE = '(max-width: 599px) and (max-height: 740px)';

export type CheckAnswer = 'still_working' | 'forgot_clock_out' | 'still_on_break' | 'forgot_break_end';



/**
 * The stale-shift check (4.20) and the long-break check (4.19): the time as a fact, then a true
 * yes/no question, answered by buttons that start with Yes and No. Nothing here says "clock out
 * now". The answers sit in band Q; Exit in band B.
 */
export function CheckScreen({
  state,
  serverNow,
  timeZone,
  focusSeq,
  onAnswer,
  onStoppedEarlier,
  onExit,
}: {
  state: WorkerState;
  serverNow: number | null;
  timeZone: string;
  focusSeq: number;
  onAnswer: (answer: CheckAnswer) => void;
  /** "No, I stopped earlier" (AP-2b): the stale-shift check only. */
  onStoppedEarlier?: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const shortPhone = useMediaQuery(SHORT_PHONE);
  const isBreak = state.view === 'breakCheck';
  const [yes, no]: [CheckAnswer, CheckAnswer] = isBreak ? ['still_on_break', 'forgot_break_end'] : ['still_working', 'forgot_clock_out'];
  return (
    <QuestionFrame
      screen={isBreak ? 'breakCheck' : 'shiftCheck'}
      chained={isBreak && state.chained}
      info={(
        <>
          <CheckEyebrow />
          <p className="k-check-fact" data-kiosk-fact="">{checkFact(state, serverNow, timeZone)}</p>
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t(isBreak ? 'check.breakQ' : 'check.shiftQ')}</h1>
          <p className="k-q-help">{t(isBreak ? 'check.breakHelp' : 'check.shiftHelp')}</p>
          {/* In the information column, so the two answers in band Q never move for it, and
              clear of band B's left half, where Continue lands from the idle screen (4.22). A short
              phone has no slack above the answers, so there it's offered from the worker screen. */}
          {!isBreak && onStoppedEarlier && !shortPhone ? (
            <button type="button" className="k-btn k-btn-line k-btn-small k-early-open" data-lock="fwd" data-kiosk-answer="stopped-earlier" onClick={onStoppedEarlier}>
              <Icon name="clock" /> {t('check.stoppedEarlier')}
            </button>
          ) : null}
        </>
      )}
      answers={(
        <>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer={yes} onClick={() => onAnswer(yes)}>
            {t(isBreak ? 'check.stillBreak' : 'check.stillWorking')}
          </button>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer={no} onClick={() => onAnswer(no)}>
            {t(isBreak ? 'check.forgotBreak' : 'check.forgotOut')}
          </button>
        </>
      )}
      bottom={<BottomRow right={<ExitButton onClick={onExit} />} />}
    />
  );
}

