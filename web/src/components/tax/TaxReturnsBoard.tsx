import { useCallback, useEffect, useRef, useState, type ReactElement, type Ref, type RefObject } from 'react';
import { Link } from 'react-router';
import { ChevronLeft, ChevronRight } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { laneKey } from '@/hooks/useReturnsBoard';
import { shortReturnTitle, stageColor, taxReturnPath } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import type { TaxBoardCard, TaxBoardLane, TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';
import { FilterChip, FilterChipRow } from './FilterChipRow';
import { StatusPicker } from './TaxReturnRows';

const laneName = (lane: TaxBoardLane): string => {
  if (lane.stage_id === null) return 'No status yet';
  return lane.is_active ? lane.name ?? 'Stage' : `${lane.name} (turned off)`;
};

function timeHere(days: number | null): string {
  if (days === null) return '';
  return days === 0 ? 'Here since today' : `${days} ${days === 1 ? 'day' : 'days'} here`;
}

interface CardProps {
  card: TaxBoardCard;
  lane: string;
  stages: TaxWorkflowStage[];
  busy: boolean;
  onStage: (item: TaxReturnSummary, stageId: string) => void;
  onOpen: (item: TaxReturnSummary) => void;
}

function Card({ card, lane, stages, busy, onStage, onOpen }: CardProps): ReactElement {
  const name = card.client_display_name ?? 'Tax client';
  const person = card.assigned_to?.name;
  return (
    <li
      data-return-row={card.id}
      data-board-card={`${lane}:${card.id}`}
      className="relative rounded-xl border border-neutral-200 bg-white px-2.5 pb-2 pt-1.5 hover:border-primary-300 has-[a:focus-visible]:ring-2 has-[a:focus-visible]:ring-primary-500"
    >
      {/* The link covers the whole card; the status picker sits above it. */}
      <Link
        to={taxReturnPath(card.id)}
        data-board-link
        title={name}
        onClick={() => onOpen(card)}
        className="flex min-h-7 items-center justify-between gap-2 after:absolute after:inset-0 after:rounded-xl focus-visible:outline-none"
      >
        <span className="min-w-0 truncate text-[0.9375rem] font-semibold text-neutral-950">{name}</span>
        <span className="sr-only">, {shortReturnTitle(card)},</span>
        <span
          title={person ?? 'Nobody has it yet'}
          className={cn('relative z-10 inline-flex h-[1.375rem] w-[1.375rem] shrink-0 items-center justify-center rounded-full text-[0.6875rem] font-bold', person ? 'bg-primary-100 text-primary-900' : 'border border-dashed border-neutral-400 text-neutral-700')}
        >
          <span aria-hidden="true">{person ? Array.from(person.trim())[0]?.toUpperCase() : '?'}</span>
          <span className="sr-only">{person ? `assigned to ${person}` : 'nobody has it yet'}</span>
        </span>
      </Link>
      <p className="line-clamp-2 text-sm leading-5 text-neutral-800 wrap-anywhere" title={card.next_step?.text}>
        {card.new_paper && <><Badge variant="info" className="px-2 py-0.5 align-[1px]">New paper</Badge>{' '}</>}
        {card.next_step?.text}
      </p>
      <p className="mt-0.5 flex items-baseline justify-between gap-2 text-[0.8125rem] leading-5 text-neutral-600">
        <span aria-hidden="true" className="min-w-0 truncate">{shortReturnTitle(card)}</span>
        {card.late ? <span className="shrink-0 font-semibold text-danger-700">Late</span> : <span className="shrink-0">{timeHere(card.days_in_stage)}</span>}
      </p>
      <div className="relative z-10 mt-1.5">
        <StatusPicker item={card} stages={stages} busy={busy} onStage={onStage} />
      </div>
    </li>
  );
}

export interface TaxReturnsBoardProps {
  lanes: TaxBoardLane[];
  perLane: number;
  maxPerLane: number;
  /** One lane at a time, picked above it. */
  phone: boolean;
  /** The lane on screen on a phone; on a computer, the one to bring into view. */
  shownLane?: TaxBoardLane;
  onPickLane: (lane: TaxBoardLane) => void;
  stages: TaxWorkflowStage[];
  busy: boolean;
  /** Everything on the Board, its chips and arrows too: what counts as using it. */
  areaRef: RefObject<HTMLDivElement | null>;
  /** Just the lanes. */
  listRef: RefObject<HTMLDivElement | null>;
  scrollRef: RefObject<HTMLDivElement | null>;
  loadingLane?: string;
  failedLane?: string;
  /** The whole Board is being read again, so no lane can load more yet. */
  reading: boolean;
  onShowMore: (lane: TaxBoardLane) => void;
  onSeeInList: (lane: TaxBoardLane) => void;
  onStage: (item: TaxReturnSummary, stageId: string) => void;
  onOpen: (item: TaxReturnSummary) => void;
}

/** The firm's open stages as lanes: side by side with room for them, one at a time on a phone. */
export function TaxReturnsBoard(props: TaxReturnsBoardProps): ReactElement {
  const { lanes, phone, shownLane, onPickLane, areaRef, listRef, scrollRef } = props;
  // One element for both layouts, so turning a tablet never loses track of who is using it.
  if (phone) {
    return (
      <div ref={areaRef} tabIndex={-1} className="space-y-2 outline-none">
        <FilterChipRow ariaLabel="Stages" onPage className="-mr-3 sm:mr-0">
          {lanes.map((lane) => (
            <FilterChip
              key={laneKey(lane)}
              plainCount
              dot={stageColor(lane.color)}
              label={laneName(lane)}
              count={lane.total}
              active={lane === shownLane}
              onClick={() => onPickLane(lane)}
            />
          ))}
        </FilterChipRow>
        <div ref={listRef}>{shownLane && <Lane key={laneKey(shownLane)} {...props} lane={shownLane} />}</div>
      </div>
    );
  }
  return (
    <div ref={areaRef} tabIndex={-1} className="outline-none">
      <SideBySide scrollRef={scrollRef} lanes={lanes.length}>
        <div ref={listRef} className="flex w-max min-w-full items-start gap-2.5">
          {lanes.map((lane) => <Lane key={laneKey(lane)} {...props} lane={lane} />)}
        </div>
      </SideBySide>
    </div>
  );
}

/** Scrolls its lanes inside itself, and says so: a fade and a button on each side that has more. */
function SideBySide({ scrollRef, lanes, children }: { scrollRef: Ref<HTMLDivElement> & RefObject<HTMLDivElement | null>; lanes: number; children: ReactElement }): ReactElement {
  const [more, setMore] = useState({ left: false, right: false });
  const look = useCallback(() => {
    const area = scrollRef.current;
    if (!area) return;
    const left = area.scrollLeft > 4;
    const right = area.scrollLeft + area.clientWidth < area.scrollWidth - 4;
    setMore((current) => (current.left === left && current.right === right ? current : { left, right }));
  }, [scrollRef]);
  useEffect(() => {
    look();
    window.addEventListener('resize', look);
    return () => window.removeEventListener('resize', look);
  }, [look, lanes]);

  function go(direction: 1 | -1): void {
    const area = scrollRef.current;
    if (!area) return;
    const calm = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    area.scrollBy({ left: direction * Math.max(240, area.clientWidth - 240), behavior: calm ? 'auto' : 'smooth' });
  }

  // Halfway down and partly outside, so neither covers a lane's name or count.
  const button = 'absolute top-1/2 z-30 inline-flex h-10 w-10 -translate-y-1/2 items-center justify-center rounded-full border border-neutral-300 bg-white text-neutral-900 shadow-md hover:border-primary-400 hover:bg-primary-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 pointer-coarse:h-11 pointer-coarse:w-11';
  return (
    <div className="relative">
      <div
        ref={scrollRef}
        data-board-scroll
        role="region"
        aria-label="Board: one lane for each stage. Scroll sideways for more."
        tabIndex={0}
        onScroll={look}
        className="relative max-h-[max(24rem,calc(100dvh-10.5rem))] overflow-auto overscroll-x-contain scroll-px-3 scroll-pb-3 scroll-pt-12 rounded-2xl pb-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500"
      >
        {children}
      </div>
      {more.left && (
        <>
          <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 left-0 z-20 w-12 rounded-l-2xl bg-gradient-to-r from-neutral-50 to-transparent" />
          <button type="button" aria-label="Show the stages to the left" onClick={() => go(-1)} className={cn(button, '-left-4')}><ChevronLeft aria-hidden="true" className="h-5 w-5" /></button>
        </>
      )}
      {more.right && (
        <>
          <span aria-hidden="true" className="pointer-events-none absolute inset-y-0 right-0 z-20 w-12 rounded-r-2xl bg-gradient-to-l from-neutral-50 to-transparent" />
          <button type="button" aria-label="Show more stages to the right" onClick={() => go(1)} className={cn(button, '-right-4')}><ChevronRight aria-hidden="true" className="h-5 w-5" /></button>
        </>
      )}
    </div>
  );
}

function Lane({ lane, perLane, maxPerLane, phone, stages, busy, loadingLane, failedLane, reading, onShowMore, onSeeInList, onStage, onOpen }: TaxReturnsBoardProps & { lane: TaxBoardLane }): ReactElement {
  const key = laneKey(lane);
  const name = laneName(lane);
  const shown = lane.returns.length;
  const left = lane.total - shown;
  const loading = loadingLane === key;
  // One lane loads more at a time.
  const wait = loadingLane !== undefined || reading;
  const listRef = useRef<HTMLUListElement>(null);
  // After Show more, go on from the first card that wasn't there before.
  const goOnFrom = useRef<number | null>(null);
  useEffect(() => {
    const from = goOnFrom.current;
    if (from === null || loading) return;
    goOnFrom.current = null;
    // Unless they've gone on to something else while it loaded, another lane's Show more included.
    const active = document.activeElement;
    const pressed = active?.matches('[data-board-more]') && active.closest('[data-lane]')?.getAttribute('data-lane') === key;
    if (active?.matches('a, button, input, select, textarea') && !pressed) return;
    if (shown > from) listRef.current?.querySelectorAll<HTMLElement>('[data-board-link]')[from]?.focus({ preventScroll: true });
  }, [loading, shown, key]);

  return (
    <section
      data-lane={key}
      aria-labelledby={`lane-${key}`}
      className={cn('rounded-2xl bg-neutral-100', !phone && 'w-[14.125rem] max-w-[20rem] flex-[1_0_14.125rem]')}
    >
      <h2
        id={`lane-${key}`}
        tabIndex={-1}
        data-return-picker={`lane-${key}`}
        className={cn(
          'sticky z-20 flex min-h-10 items-center gap-2 rounded-t-2xl bg-neutral-100 px-3.5 text-[0.9375rem] font-semibold tracking-normal text-neutral-950 [font-family:inherit]! focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-500',
          phone ? 'top-(--app-sticky-top,0px)' : 'top-0',
        )}
      >
        <span aria-hidden="true" className="h-2.5 w-2.5 shrink-0 rounded-full" style={{ backgroundColor: stageColor(lane.color) }} />
        <span className="min-w-0 flex-1 truncate" title={name}>{name}</span>
        <span className="shrink-0 text-sm font-medium tabular-nums text-neutral-600">{lane.total}<span className="sr-only"> {lane.total === 1 ? 'return' : 'returns'}</span></span>
      </h2>
      <div className="px-1.5 pb-1.5">
        {shown > 0 && (
          <ul ref={listRef} aria-labelledby={`lane-${key}`} className="space-y-1.5">
            {lane.returns.map((card) => <Card key={card.id} card={card} lane={key} stages={stages} busy={busy} onStage={onStage} onOpen={onOpen} />)}
          </ul>
        )}
        {lane.total === 0 && <p className="px-2 py-3 text-sm text-neutral-600">Nothing here</p>}
        {failedLane === key && <p role="alert" className="px-2 pt-2 text-sm text-danger-700">The rest couldn’t be loaded. Try again.</p>}
        {left > 0 && (shown < maxPerLane ? (
          <button
            type="button"
            data-board-more
            aria-disabled={wait || undefined}
            onClick={() => { if (!wait) { goOnFrom.current = shown; onShowMore(lane); } }}
            className="mt-1.5 flex min-h-11 w-full items-center justify-center rounded-xl text-sm font-semibold text-primary-800 hover:bg-white focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 aria-disabled:cursor-default aria-disabled:opacity-60"
          >
            {loading ? 'Loading…' : `Show ${Math.min(perLane, left)} more`}<span className="sr-only"> in {name}</span>{!loading && <span className="ml-1.5 font-medium text-neutral-600">of {left}</span>}
          </button>
        ) : lane.stage_id === null ? (
          // The List can't be narrowed to returns without a status.
          <p className="px-2 py-3 text-center text-sm text-neutral-700">Showing {shown} of {lane.total}</p>
        ) : (
          <button type="button" onClick={() => onSeeInList(lane)} className="mt-1.5 flex min-h-11 w-full items-center justify-center rounded-xl text-sm font-semibold text-primary-800 hover:bg-white focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500">
            See all {lane.total} in List<span className="sr-only">: {name}</span>
          </button>
        ))}
        <span aria-live="polite" className="sr-only">{shown > perLane && !loading ? `${shown} of ${lane.total} shown in ${name}` : ''}</span>
      </div>
    </section>
  );
}
