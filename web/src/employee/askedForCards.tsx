// "What you asked for" on My info, and its one line on Home (askedFor.ts has the list itself).
import { useEffect, useRef, useState, type ReactElement } from 'react';
import { MessageCircleQuestion } from 'lucide-react';
import { Link, useLocation } from 'react-router';
import { ANSWERS_KEPT_DAYS, ASKED_FOR_ANCHOR, askedItems, homeAskedLine, type AskedItem, type AskedSources, type AskedStatus } from './askedFor';
import { today } from './config';
import { usePayrollFirmName, useBrand, useIsContractor, useReadySession } from './contexts';
import type { EmployeeProfile } from './contracts';
import type { EntryChangesState } from './entry-changes-contracts';
import { focusHeadingOnNextScreen } from './focus';
import { MaskedText } from './HideAmounts';
import { Card, Chip, EmpButton } from './ui';
import { useEmployeeData, type DataState } from './useEmployeeData';
import { useProfile } from './useProfile';
import type { W4History } from './w4-contracts';

const CHIPS: Record<AskedStatus, { label: string; tone: 'good' | 'warn' | 'bad' | 'neutral' }> = {
  waiting: { label: 'Waiting', tone: 'warn' },
  approved: { label: 'Approved', tone: 'good' },
  refused: { label: 'Not approved', tone: 'bad' },
  replaced: { label: 'Replaced', tone: 'neutral' },
};

/** The list starts this long; the rest open with a button. */
const SHOWN_AT_FIRST = 3;

/** Time changes go with the phone clock. Closed in a support view, and nothing to read for a former job. */
function useOwnTimeChanges({ recheck }: { recheck: boolean }): { state: DataState<EntryChangesState>; enabled: boolean } {
  const { state: session, isFormer, isViewOnly } = useReadySession();
  const enabled = session.info.features.phoneClock === true && !isFormer && !isViewOnly;
  const { state } = useEmployeeData<EntryChangesState>(
    enabled ? 'entry-changes' : null,
    (api, linkId, signal) => api.entryChanges(linkId, signal),
    { refreshOnEntry: recheck, keepCachedWhileRefreshing: recheck },
  );
  return { state, enabled };
}

function ready<T>(state: DataState<T>): T | null {
  return state.status === 'ready' ? state.data : null;
}

function useAskedItems(sources: AskedSources): AskedItem[] {
  const words = { brand: useBrand(), contractor: useIsContractor(), firm: usePayrollFirmName(), today: today() };
  return askedItems(sources, words);
}

function AskedRow({ item }: { item: AskedItem }): ReactElement {
  const chip = CHIPS[item.status];
  return (
    <li className="space-y-1 [overflow-wrap:anywhere]">
      <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
        <h3 className="emp-h3">{item.title}</h3>
        <Chip tone={chip.tone}>{chip.label}</Chip>
      </div>
      {item.answer && <p className="whitespace-pre-wrap text-neutral-900"><MaskedText text={item.answer} /></p>}
      {item.detail && <p className="text-neutral-700">{item.detail}</p>}
      <p className="emp-hint">{item.when}</p>
      <Link
        to={item.link.to}
        className="emp-link"
        // A link to a part of this page moves focus there itself.
        onClick={item.link.to.includes('#') ? undefined : focusHeadingOnNextScreen}
        aria-label={`${item.link.label}: ${item.title}`}
      >
        {item.link.label}
      </Link>
    </li>
  );
}

/**
 * On My info. Shown only once every part has been checked, so it doesn't grow
 * while someone reads it, and only when something was asked for. `profile` is
 * the copy My info already loaded.
 */
export function AskedForCard({ profile }: { profile: DataState<EmployeeProfile> }): ReactElement | null {
  const { state: session } = useReadySession();
  const contractor = useIsContractor();
  const times = useOwnTimeChanges({ recheck: true });
  const w4On = session.info.features.withholding === true && !contractor;
  // Its own key: the W-4 page's copy also carries the paper scans, which this list doesn't read.
  const { state: w4 } = useEmployeeData<W4History>(
    w4On ? 'w4-asked' : null,
    (api, linkId, signal) => api.w4History(linkId, signal),
    { refreshOnEntry: true, keepCachedWhileRefreshing: true },
  );
  const items = useAskedItems({ entryChanges: ready(times.state), profile: ready(profile), w4Signatures: ready(w4)?.signatures ?? null });
  const [showAll, setShowAll] = useState(false);
  const card = useRef<HTMLElement>(null);
  const list = useRef<HTMLUListElement>(null);
  const { hash, key: visit } = useLocation();

  const parts = [
    { on: times.enabled, status: times.state.status },
    { on: session.info.features.profileRequests, status: profile.status },
    { on: w4On, status: w4.status },
  ].filter((part) => part.on);
  const shown = parts.every((part) => part.status !== 'loading') && items.length > 0;
  const incomplete = parts.some((part) => part.status === 'error');

  useEffect(() => {
    if (!shown || hash !== `#${ASKED_FOR_ANCHOR}`) return;
    // First on the page, so this usually leaves the page's own heading in view.
    card.current?.scrollIntoView?.({ block: 'nearest' });
    card.current?.focus({ preventScroll: true });
  }, [shown, hash, visit]);

  if (!shown) return null;
  const visible = showAll ? items : items.slice(0, SHOWN_AT_FIRST);
  return (
    <Card ref={card} id={ASKED_FOR_ANCHOR} tabIndex={-1} title="What you asked for" className="emp-span-all scroll-my-4">
      <div className="space-y-4">
        <ul ref={list} className="emp-details-list">
          {visible.map((item) => <AskedRow key={item.key} item={item} />)}
        </ul>
        {visible.length < items.length && (
          <EmpButton
            variant="secondary"
            className="emp-btn-small"
            onClick={() => {
              setShowAll(true);
              // The button goes away: keep keyboard users at the first one it opened.
              window.requestAnimationFrame(() => list.current?.querySelectorAll<HTMLElement>('a')[SHOWN_AT_FIRST]?.focus());
            }}
          >
            Show all {items.length}
          </EmpButton>
        )}
        {incomplete && <p className="emp-hint">Some answers couldn't load. Open My info again in a minute.</p>}
        {items.some((item) => item.status !== 'waiting') && <p className="emp-hint">Answers stay here for {ANSWERS_KEPT_DAYS} days.</p>}
      </div>
    </Card>
  );
}

/**
 * One line on Home, only while a time change or a new address is waiting or was
 * answered this week. Reads each once per visit to the app, not on every Home,
 * and says nothing when that fails. A W-4 isn't here: one the employer asked
 * for already has its own card on Home.
 */
export function AskedForHomeLine(): ReactElement | null {
  const { state: session } = useReadySession();
  const times = useOwnTimeChanges({ recheck: false });
  const { state: profile } = useProfile({ enabled: session.info.features.profileRequests });
  const line = homeAskedLine(useAskedItems({ entryChanges: ready(times.state), profile: ready(profile), w4Signatures: null }), today());
  if (!line) return null;
  return (
    <section className="emp-notice-inline flex items-start gap-3" aria-label="What you asked for">
      <MessageCircleQuestion aria-hidden="true" className="mt-0.5 size-6 shrink-0 text-[var(--action)]" />
      <div className="min-w-0 flex-1">
        <p className="text-balance font-semibold text-neutral-900">{line}</p>
        {/* My info brings focus to the list instead of its heading. */}
        <Link to={`/my-info#${ASKED_FOR_ANCHOR}`} className="emp-link">See what you asked for</Link>
      </div>
    </section>
  );
}
