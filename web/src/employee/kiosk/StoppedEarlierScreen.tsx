import { useEffect, useLayoutEffect, useRef, useState, type ReactElement } from 'react';
import type { KioskWorker } from '../kiosk-api';
import { formatClock, formatLongDate, formatWeekday, siteDateKey, t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, NoticePanel, QuestionFrame } from './parts';
import type { StoppedEarly, WorkerNotice } from './state';
import {
  clampTime,
  initialBreakEnd,
  needsMealQuestion,
  stepTime,
  stopEarlierBounds,
  toIso,
  type StopEarlierBounds,
} from './stopEarlier';
import { useTapGuardHandle } from './tapGuard';
import type { StoppedEarlierInput } from './useKioskController';
import { useHeadingFocus } from './view';

type Step = 'break' | 'meal' | 'stop' | 'confirm';

const STEPS: { key: 'hrDown' | 'hrUp' | 'tenDown' | 'tenUp' | 'minDown' | 'minUp'; minutes: number }[] = [
  { key: 'hrDown', minutes: -60 },
  { key: 'hrUp', minutes: 60 },
  { key: 'tenDown', minutes: -10 },
  { key: 'tenUp', minutes: 10 },
  { key: 'minDown', minutes: -1 },
  { key: 'minUp', minutes: 1 },
];

function TimeValue({ ms, timeZone, which }: { ms: number; timeZone: string; which: 'break' | 'stop' }): ReactElement {
  return (
    <div className="k-early-value" data-kiosk-early-value={which} aria-live="polite">
      <span className="k-clock">{formatClock(ms, timeZone)}</span>
      <span className="k-date">{formatLongDate(ms, timeZone)}</span>
    </div>
  );
}

function Steppers({
  value,
  min,
  max,
  disabled,
  onChange,
}: {
  value: number;
  min: number;
  max: number;
  disabled: boolean;
  onChange: (next: number) => void;
}): ReactElement {
  return (
    <div className="k-early-steps" role="group" aria-label={t('early.stepAria')} data-kiosk-early-steps="">
      {STEPS.map((step) => {
        const next = stepTime(value, step.minutes, min, max);
        return (
          <button
            key={step.key}
            type="button"
            className="k-btn k-btn-line k-early-step"
            data-kiosk-early-step={step.key}
            disabled={disabled || next === value}
            onClick={() => onChange(next)}
          >
            {t(`early.${step.key}`)}
          </button>
        );
      })}
    </div>
  );
}

/**
 * "I stopped earlier" (AP-2b): on a break, when the break ended (and the lunch question when it
 * applies); then when the worker stopped; then one confirm. Saving clocks the worker out at the
 * stated time and sends it to a manager. The picker only offers whole minutes between the
 * server's earliest time and now, so a tap can't pick a time the server refuses for range.
 */
export function StoppedEarlierScreen({
  worker,
  serverNow,
  timeZone,
  focusSeq,
  busy,
  notice,
  saved,
  onSave,
  onBack,
  onDone,
  onExit,
}: {
  worker: KioskWorker;
  serverNow: () => number | null;
  timeZone: string;
  focusSeq: number;
  busy: boolean;
  notice: WorkerNotice | null;
  saved: StoppedEarly | null;
  onSave: (input: StoppedEarlierInput) => void;
  onBack: () => void;
  onDone: () => void;
  onExit: () => void;
}): ReactElement {
  const [bounds] = useState<StopEarlierBounds | null>(() => stopEarlierBounds(worker, serverNow()));
  const onBreak = bounds !== null && bounds.breakMin !== null;
  const [step, setStep] = useState<Step>(onBreak ? 'break' : 'stop');
  const [breakEnd, setBreakEnd] = useState<number | null>(() => (bounds ? initialBreakEnd(worker, bounds) : null));
  const [stop, setStop] = useState<number | null>(() => (bounds ? bounds.max : null));
  const [relief, setRelief] = useState<boolean | undefined>(undefined);
  // The server asked the lunch question though this screen didn't (meal_relief_required).
  const [mealForced, setMealForced] = useState(false);
  // A notice the worker has since acted on (answered the lunch question, changed the break end).
  const [settledNotice, setSettledNotice] = useState<WorkerNotice | null>(null);
  const headingRef = useHeadingFocus(focusSeq + (step === 'break' ? 0 : step === 'meal' ? 1 : step === 'stop' ? 2 : 3) * 1000);

  // Each step replaces the buttons in place, so it locks and guards like a new screen (4.22):
  // a double tap on Next can't land on Save.
  const { rearm } = useTapGuardHandle();
  const firstStep = useRef(true);
  useLayoutEffect(() => {
    if (firstStep.current) {
      firstStep.current = false;
      return;
    }
    rearm();
  }, [step, rearm]);

  // The server asked the lunch question after all: ask it, then come back to confirm.
  useEffect(() => {
    if (notice?.titleKey === 'early.err.meal.t' && onBreak) {
      setMealForced(true);
      setStep('meal');
    }
  }, [notice, onBreak]);
  const asksMeal = (end: number | null): boolean => onBreak && (mealForced || needsMealQuestion(worker, end));
  // A new break end makes the old lunch answer and the server's question moot.
  const changeBreakEnd = (ms: number): void => {
    if (ms === breakEnd) return;
    setBreakEnd(ms);
    setRelief(undefined);
    setMealForced(false);
    if (notice) setSettledNotice(notice);
  };
  const answerMeal = (answer: boolean): void => {
    setRelief(answer);
    if (notice) setSettledNotice(notice);
    setStep('stop');
  };

  if (saved) {
    const at = Date.parse(saved.stoppedAt);
    const breakAt = saved.breakEndedAt ? Date.parse(saved.breakEndedAt) : Number.NaN;
    return (
      <QuestionFrame
        screen="stoppedEarlier"
        info={(
          <div data-kiosk-early-saved="">
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">
              <Icon name="check" /> {t('early.saved.t', { time: Number.isFinite(at) ? formatClock(at, timeZone) : '' })}
            </h1>
            {Number.isFinite(breakAt) ? <p className="k-q-body">{t('early.savedBreak', { time: formatClock(breakAt, timeZone) })}</p> : null}
            <p className="k-q-body">{t('early.saved.b')}</p>
          </div>
        )}
        answers={null}
        bottom={(
          <BottomRow
            full={(
              <button type="button" className="k-btn k-btn-in" data-kiosk-early-done="" onClick={onDone}>
                <Icon name="check" /> {t('common.done')}
              </button>
            )}
          />
        )}
      />
    );
  }

  const back = (): void => {
    if (busy) return;
    if (step === 'confirm') setStep('stop');
    else if (step === 'stop' && onBreak) setStep(asksMeal(breakEnd) ? 'meal' : 'break');
    else if (step === 'meal') setStep('break');
    else onBack();
  };
  const bottom = (
    <BottomRow
      left={(
        <button type="button" className="k-btn k-btn-exit" data-kiosk-back="" disabled={busy} onClick={back}>
          <Icon name="left" /> {t('common.back')}
        </button>
      )}
      right={<ExitButton onClick={onExit} />}
    />
  );
  const shownNotice = notice && notice !== settledNotice ? notice : null;
  const noticeBlock = shownNotice ? <div className="k-notice" data-kiosk-notice=""><NoticePanel notice={shownNotice} /></div> : null;

  if (!bounds || stop === null) {
    return (
      <QuestionFrame
        screen="stoppedEarlier"
        info={(
          <>
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('early.stopTitle')}</h1>
            <p className="k-q-help">{t('early.noRoom')}</p>
          </>
        )}
        answers={null}
        bottom={bottom}
      />
    );
  }

  if (step === 'meal') {
    return (
      <QuestionFrame
        screen="stoppedEarlier"
        info={(
          <div data-kiosk-early-step="meal">
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('meal.question')}</h1>
            <p className="k-pay-line">{t('meal.payLine')}</p>
            <p className="k-q-help">{t('meal.help')}</p>
          </div>
        )}
        answers={(
          <>
            <button
              type="button"
              className="k-btn k-answer"
              data-lock="fwd"
              data-kiosk-answer="no-work"
              onClick={() => answerMeal(true)}
            >
              {t('meal.offDuty')}
            </button>
            <button
              type="button"
              className="k-btn k-answer"
              data-lock="fwd"
              data-kiosk-answer="some-work"
              onClick={() => answerMeal(false)}
            >
              {t('meal.notOffDuty')}
            </button>
          </>
        )}
        bottom={bottom}
      />
    );
  }

  const stopMin = Math.max(bounds.stopMin, breakEnd ?? bounds.stopMin);
  const now = formatClock(bounds.max, timeZone);

  if (step === 'confirm') {
    const askedMeal = asksMeal(breakEnd) && relief !== undefined;
    return (
      <QuestionFrame
        screen="stoppedEarlier"
        info={(
          <div data-kiosk-early-step="confirm">
            <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('early.confirmTitle')}</h1>
            <ul className="k-early-summary">
              {onBreak && breakEnd !== null ? (
                <li data-kiosk-early-confirm="break">{t('early.confirmBreak', { time: formatClock(breakEnd, timeZone) })}</li>
              ) : null}
              {askedMeal ? (
                <li data-kiosk-early-confirm="meal">{t('early.confirmMeal', { answer: t(relief ? 'early.yes' : 'early.no') })}</li>
              ) : null}
              <li data-kiosk-early-confirm="stop"><b>{t('early.confirmStop', { time: formatClock(stop, timeZone) })}</b></li>
            </ul>
            <p className="k-q-help">{t('early.review')}</p>
            {noticeBlock}
            {busy ? <p className="k-q-help" role="status">{t('early.saving')}</p> : null}
          </div>
        )}
        answers={(
          <button
            type="button"
            className="k-btn k-btn-out"
            data-lock="fwd"
            data-kiosk-early-save=""
            disabled={busy}
            aria-busy={busy}
            onClick={() => onSave({
              stopAt: toIso(stop),
              breakEndAt: onBreak && breakEnd !== null ? toIso(breakEnd) : null,
              fullyRelieved: askedMeal ? relief : undefined,
            })}
          >
            <Icon name="check" /> {t('early.save')}
          </button>
        )}
        bottom={bottom}
      />
    );
  }

  // The break end or the stop time.
  const isBreak = step === 'break';
  const min = isBreak ? (bounds.breakMin ?? bounds.stopMin) : stopMin;
  const value = clampTime(isBreak ? breakEnd ?? min : stop, min, bounds.max);
  const roomy = min <= bounds.max;
  const clockedIn = worker.active_shift ? Date.parse(worker.active_shift.clocked_in_at) : Number.NaN;
  const breakStart = worker.active_break ? Date.parse(worker.active_break.started_at) : Number.NaN;
  let help = '';
  if (isBreak && Number.isFinite(breakStart)) {
    help = t('early.breakHelp', { type: t(`typeLower.${worker.active_break?.break_type ?? 'unpaid_meal'}`), time: formatClock(breakStart, timeZone) });
  } else if (!isBreak && Number.isFinite(clockedIn)) {
    help = siteDateKey(clockedIn, timeZone) !== siteDateKey(bounds.max, timeZone)
      ? t('early.stopHelpDay', { day: formatWeekday(clockedIn, timeZone), time: formatClock(clockedIn, timeZone) })
      : t('early.stopHelp', { time: formatClock(clockedIn, timeZone) });
  }
  const next = (): void => {
    if (isBreak) {
      const moved = value !== breakEnd;
      changeBreakEnd(value);
      setStop((current) => clampTime(current ?? bounds.max, Math.max(bounds.stopMin, value), bounds.max));
      setStep(onBreak && ((mealForced && !moved) || needsMealQuestion(worker, value)) ? 'meal' : 'stop');
    } else {
      setStop(value);
      setStep('confirm');
    }
  };
  return (
    <QuestionFrame
      screen="stoppedEarlier"
      info={(
        <div data-kiosk-early-step={step}>
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t(isBreak ? 'early.breakTitle' : 'early.stopTitle')}</h1>
          {help ? <p className="k-q-body">{help}</p> : null}
          {roomy ? <TimeValue ms={value} timeZone={timeZone} which={isBreak ? 'break' : 'stop'} /> : null}
          <p className="k-q-help">
            {roomy ? `${t('early.earliest', { time: formatClock(min, timeZone) })} · ${t('early.pickHelp', { now })}` : t('early.noRoom')}
          </p>
          {noticeBlock}
        </div>
      )}
      answers={roomy ? (
        <>
          <Steppers
            value={value}
            min={min}
            max={bounds.max}
            disabled={busy}
            onChange={(ms) => (isBreak ? changeBreakEnd(ms) : setStop(ms))}
          />
          <button type="button" className="k-btn k-btn-in" data-lock="fwd" data-kiosk-early-next="" disabled={busy} onClick={next}>
            {t('early.next')} <Icon name="right" />
          </button>
        </>
      ) : null}
      bottom={bottom}
    />
  );
}
