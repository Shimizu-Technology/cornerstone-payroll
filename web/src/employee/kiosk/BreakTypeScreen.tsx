import type { ReactElement } from 'react';
import type { KioskBreakType } from '../kiosk-api';
import { t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, QuestionFrame } from './parts';
import { breakTiles, useHeadingFocus } from './view';

const TILE = {
  paid_rest: { icon: 'cup', title: 'break.rest', sub: 'break.restSub' },
  unpaid_meal: { icon: 'meal', title: 'break.meal', sub: 'break.mealSub' },
} as const;

/**
 * Which break (4.8), shown only when two types are allowed; with one, Start break goes straight
 * to the countdown. Each tile says what the break pays, so "paid" isn't first read on the
 * countdown after the choice. The tiles sit in band Q, never where Start break was (4.22);
 * Back and Exit share band B.
 */
export function BreakTypeScreen({
  types,
  focusSeq,
  onChoose,
  onBack,
  onExit,
}: {
  types: KioskBreakType[];
  focusSeq: number;
  onChoose: (type: KioskBreakType) => void;
  onBack: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  return (
    <QuestionFrame
      screen="breakType"
      tiles
      info={<h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('break.whichTitle')}</h1>}
      answers={breakTiles(types).map((type) => {
        const tile = TILE[type as keyof typeof TILE];
        return (
          <button key={type} type="button" className="k-tile k-tile-line" data-lock="fwd" data-kiosk-answer={type} onClick={() => onChoose(type)}>
            <Icon name={tile.icon} />
            <span>
              {t(tile.title)}
              <span className="k-sr">,</span>{' '}
              <span className="k-t-sub">{t(tile.sub)}</span>
            </span>
          </button>
        );
      })}
      bottom={(
        <BottomRow
          left={(
            // Back undoes the step, so it's never locked (4.22 §4). Its spot is empty on the actions view.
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
