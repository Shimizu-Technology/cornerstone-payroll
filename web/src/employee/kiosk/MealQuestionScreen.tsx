import type { ReactElement } from 'react';
import { t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, QuestionFrame } from './parts';
import type { WorkerState } from './state';
import { breakName, mealLength, useHeadingFocus } from './view';

/**
 * The meal question (4.9), for an unpaid meal of 29:00 or more after Back to work or Go home.
 * Never for a rest break, an on-duty meal, a break over its long-break limit or a forgotten
 * clock-out: the controller decides that before this screen opens (4.19, 4.20).
 *
 * The not-ended line is first, from the first moment. The question is the headline and the
 * pay rule a plain line under it. The answers are neutral (no icon, no pay result) and sit in
 * band Q, never where Back to work or Go home was (4.22). A retry that crossed 30:00 swaps the
 * eyebrow for the amber "just passed 30 minutes" line.
 */
export function MealQuestionScreen({
  state,
  serverNow,
  focusSeq,
  onAnswer,
  onBack,
  onExit,
}: {
  state: WorkerState;
  serverNow: number | null;
  focusSeq: number;
  /** true for "Yes, completely off duty" (fully relieved), false for "No, or I’m unsure". */
  onAnswer: (fullyRelieved: boolean) => void;
  onBack: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const activeBreak = state.session.data.worker.active_break;
  return (
    <QuestionFrame
      screen="mealQuestion"
      info={(
        <>
          <p className="k-not-ended" role="status" data-kiosk-not-ended="">{t('meal.notEnded')}</p>
          {state.over30
            ? <p className="k-eyebrow k-eyebrow-alert" role="alert" data-kiosk-eyebrow="over30">{t('meal.over30')}</p>
            : <p className="k-eyebrow" data-kiosk-eyebrow="length">{t('meal.eyebrow', { name: activeBreak ? breakName(activeBreak) : t('break.meal'), dur: mealLength(state, serverNow) })}</p>}
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('meal.question')}</h1>
          <p className="k-pay-line">{t('meal.payLine')}</p>
          <p className="k-q-help">{t('meal.help')}</p>
        </>
      )}
      answers={(
        <>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer="no-work" onClick={() => onAnswer(true)}>
            {t('meal.offDuty')}
          </button>
          <button type="button" className="k-btn k-answer" data-lock="fwd" data-kiosk-answer="some-work" onClick={() => onAnswer(false)}>
            {t('meal.notOffDuty')}
          </button>
        </>
      )}
      bottom={(
        <BottomRow
          left={(
            // Back returns to the actions without ending the break; never locked (4.9, 4.22 §4).
            <button type="button" className="k-btn k-btn-exit" data-kiosk-back="" onClick={onBack}>
              <Icon name="left" /> {t('common.back')}
            </button>
          )}
          right={<ExitButton onClick={onExit} />}
        />
      )}
    />
  );
}
