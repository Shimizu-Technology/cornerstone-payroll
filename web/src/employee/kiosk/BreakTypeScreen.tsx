import { useState, type ReactElement } from 'react';
import type { KioskBreakLengths, KioskBreakOption, KioskBreakType } from '../kiosk-api';
import { useMediaQuery } from '../useMediaQuery';
import { t } from './i18n';
import { Icon } from './icons';
import { BottomRow, ExitButton, QuestionFrame } from './parts';
import { breakOptionSub, breakOptionTitle, breakTilesPerPage, builtInBreakOptions, useHeadingFocus } from './view';

const PHONE = '(max-width: 599px)';
const COMPACT_LANDSCAPE = '(min-width: 600px) and (orientation: landscape) and (max-height: 600px)';

/**
 * Which break (4.8), shown only when more than one break is offered; with one, the break starts
 * straight away. Each tile says what the break pays, so "paid" isn't first read on the
 * countdown after the choice. A company's own types (W-B1) show the name it gave them, and more
 * than a page of them pages in the information column, clear of band Q. The tiles sit in band Q,
 * never where Start break was (4.22); Back and Exit share band B.
 */
export function BreakTypeScreen({
  types,
  options,
  lengths,
  focusSeq,
  onChoose,
  onBack,
  onExit,
}: {
  types: KioskBreakType[];
  /** The company's break options (W-B1); without them, the built-ins for types. */
  options?: KioskBreakOption[];
  lengths: KioskBreakLengths & { meal_relief_question?: boolean };
  focusSeq: number;
  /** A built-in is passed by kind (unchanged); a company type as its option. */
  onChoose: (choice: KioskBreakType | KioskBreakOption) => void;
  onBack: () => void;
  onExit: () => void;
}): ReactElement {
  const headingRef = useHeadingFocus(focusSeq);
  const phone = useMediaQuery(PHONE);
  const compact = useMediaQuery(COMPACT_LANDSCAPE);
  const [page, setPage] = useState(0);
  const all = options ?? builtInBreakOptions(types, lengths);
  const size = breakTilesPerPage(phone, compact);
  const pages = Math.max(1, Math.ceil(all.length / size));
  const current = Math.min(page, pages - 1);
  const shown = all.slice(current * size, current * size + size);
  const pager = pages > 1 ? (
    <div className="k-pager-wrap" data-kiosk-break-pager="">
      <div className="k-pager">
        <button
          type="button"
          className="k-btn k-btn-line k-btn-small"
          data-kiosk-page="prev"
          disabled={current === 0}
          onClick={() => setPage(Math.max(0, current - 1))}
        >
          <Icon name="up" /> {t('break.prev')}
        </button>
        <button
          type="button"
          className="k-btn k-btn-line k-btn-small"
          data-kiosk-page="next"
          disabled={current >= pages - 1}
          onClick={() => setPage(Math.min(pages - 1, current + 1))}
        >
          <Icon name="down" /> {t('break.next')}
        </button>
      </div>
      <p className="k-pg">{t('break.page', { n: current + 1, of: pages })}</p>
    </div>
  ) : null;
  return (
    <QuestionFrame
      screen="breakType"
      tiles
      info={(
        <>
          <h1 ref={headingRef} tabIndex={-1} className="k-q-title">{t('break.whichTitle')}</h1>
          {pager}
        </>
      )}
      answers={shown.map((option) => (
        <button
          key={option.id}
          type="button"
          className="k-tile k-tile-line"
          data-lock="fwd"
          data-kiosk-answer={option.company_break_type_id ? `type-${option.company_break_type_id}` : option.kind}
          onClick={() => onChoose(option.company_break_type_id ? option : option.kind)}
        >
          <Icon name={option.kind === 'paid_rest' ? 'cup' : 'meal'} />
          <span>
            {breakOptionTitle(option)}
            <span className="k-sr">,</span>{' '}
            <span className="k-t-sub">{breakOptionSub(option, lengths)}</span>
          </span>
        </button>
      ))}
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
