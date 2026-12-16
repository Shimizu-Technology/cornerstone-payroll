import type { ReactElement } from 'react';
import { t } from './i18n';
import { BottomRow, CheckEyebrow, ExitButton, QuestionFrame } from './parts';
import type { WorkerState } from './state';
import { checkFact, useHeadingFocus } from './view';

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
  onExit,
}: {
  state: WorkerState;
  serverNow: number | null;
  timeZone: string;
  focusSeq: number;
  onAnswer: (answer: CheckAnswer) => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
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

