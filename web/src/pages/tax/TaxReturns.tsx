import { startTransition, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, Navigate, useLocation, useNavigate, useSearchParams } from 'react-router';
import { ChevronLeft, ChevronRight, ClipboardList, Columns3, Plus, Search, Settings2, SlidersHorizontal, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxNewReturnDialog, type NewReturnClient } from '@/components/tax/TaxNewReturnDialog';
import { TaxDialog } from '@/components/tax/TaxFormParts';
import { FilterChip, FilterChipDivider, FilterChipRow } from '@/components/tax/FilterChipRow';
import { SearchNote } from '@/components/tax/SearchNote';
import { TaxReturnRows } from '@/components/tax/TaxReturnRows';
import { TaxReturnsBoard } from '@/components/tax/TaxReturnsBoard';
import { TaxRowMoveDialog, type RowMoveChoices } from '@/components/tax/TaxRowMoveDialog';
import { useMediaQuery } from '@/employee/useMediaQuery';
import { appScroller } from '@/lib/app-scroll';
import { useAddressParams } from '@/hooks/useAddressParams';
import { useListSearch } from '@/hooks/useListSearch';
import { LIST_SHAPE, useLiveReturns } from '@/hooks/useLiveReturns';
import { BOARD_SHAPE, laneKey, startingLane, useReturnsBoard } from '@/hooks/useReturnsBoard';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import { TaxReturnsBulkBar } from '@/components/tax/TaxReturnsBulkBar';
import {
  asksBeforeMove, boardPlaceKey, errorCode, guamToday, isInReviewStage, isReadyForPickupStage, JURISDICTION_LABELS, keptListSearch, PAYMENT_STATUS_LABELS,
  readReturnsView, readTaxSession, RETURN_TYPE_LABELS, type ReturnsView, rememberReturnOrigin, returnListReturnKey, returnTitle, stageColor, TAX_LETTERS_PATH, TAX_RETURNS_PATH, TAX_STAGES_PATH, taxClientPath,
  taxReturnPath, validationMessage, writeReturnsView, writeTaxSession,
} from '@/lib/tax-practice';
import { clientEmailOutcome, emailChoice, stageEmailChanged } from '@/lib/tax-client-email';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  taxPracticeApi, type TaxBulkAction, type TaxBulkRun, type TaxBulkSelection, type TaxPaymentStatus,
  type TaxReturnChipCounts, type TaxReturnFilters, type TaxReturnPage, type TaxReturnSummary, type TaxWorkflowStage,
} from '@/services/tax-practice';

const PER_PAGE = 50;

function positiveId(value: string | null): number | undefined {
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : undefined;
}

function oneOf<T extends string>(value: string | null, allowed: readonly T[]): T | undefined {
  return allowed.includes(value as T) ? value as T : undefined;
}

const RETURN_TYPES = Object.keys(RETURN_TYPE_LABELS).filter((type) => type !== 'notice');
const JURISDICTIONS = Object.keys(JURISDICTION_LABELS);
const PAYMENT_STATUSES = Object.keys(PAYMENT_STATUS_LABELS) as TaxPaymentStatus[];
const DUE_FILTERS = ['late', 'week', 'three_weeks', 'month'] as const;
const STATE_FILTERS = ['open', 'finished', 'all'] as const;
type StateFilter = typeof STATE_FILTERS[number];
const VIEWS = ['list', 'board'] as const;
// Below this width the Board shows one lane at a time.
const SIDE_BY_SIDE = '(min-width: 48rem)';
const QUICK_FILTERS = ['in_review', 'ready_for_pickup'] as const;

const SIGNATURE_REFUSAL = 'signature_required_before_filing';
const REVIEW_REFUSAL = 'tax_review_required';

// The chips that pick which work to show. Each one replaces the others, and
// its count is the number of returns the list then holds.
type WorkKey = 'due' | 'assigned' | 'review' | 'balance';
interface WorkChip {
  label: string;
  param: WorkKey;
  value: string;
  count: Exclude<keyof TaxReturnChipCounts, 'by_stage'>;
  /** Money owed is shown for every return, finished ones too, as on Tax Home. */
  state?: 'all';
  danger?: boolean;
  empty: string;
}
const WORK_CHIPS: WorkChip[] = [
  { label: 'Late', param: 'due', value: 'late', count: 'late', danger: true, empty: 'Nothing is late' },
  { label: 'Due in 30 days', param: 'due', value: 'month', count: 'due_thirty_days', empty: 'Nothing is due in the next 30 days' },
  { label: 'Mine', param: 'assigned', value: 'me', count: 'mine', empty: 'Nothing is assigned to you' },
  { label: 'To review', param: 'review', value: 'me', count: 'to_review', empty: 'Nothing is waiting for your review' },
  { label: 'Nobody has it', param: 'assigned', value: 'none', count: 'nobody', empty: 'Every open return has someone working on it' },
  { label: 'Owes us', param: 'balance', value: 'unpaid', count: 'unpaid', state: 'all', empty: 'Nobody owes you for a return' },
];
// What picking a chip starts from: every chip's filter cleared.
const NO_CHIPS: Record<string, string | null> = {
  due: null, assigned: null, review: null, balance: null, quick: null, stage: null, state: null, page: null,
};

interface BulkReport {
  tone: 'success' | 'error' | 'info';
  message: string;
  failures: { id: number; name: string; message: string }[];
  /** Returns that didn't change, so they can be selected and tried again. */
  retryIds?: number[];
  /** A queued change whose result couldn't be read: check it again with this. */
  pendingToken?: string;
  label?: string;
}

// Following a queued change: start quick, ease off to every 10 seconds, and
// stop after 10 minutes (about 70 checks), leaving Check again. Each check
// is one audited read, so a long run can't keep writing audit rows.
const POLL_FIRST_MS = 1500;
const POLL_MAX_MS = 10_000;
const POLL_FOR_MS = 10 * 60_000;

class StillRunning extends Error {}

function sleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    const timer = globalThis.setTimeout(resolve, ms);
    signal.addEventListener('abort', () => { globalThis.clearTimeout(timer); reject(new DOMException('Aborted', 'AbortError')); }, { once: true });
  });
}

function RemovableChip({ label, onRemove }: { label: string; onRemove: () => void }): ReactElement {
  return (
    <button
      type="button"
      onClick={onRemove}
      aria-label={`Remove filter: ${label}`}
      className="inline-flex min-h-11 shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border border-primary-300 bg-primary-50 px-3.5 text-sm font-semibold text-primary-800 hover:bg-primary-100/70 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 sm:min-h-10 sm:pointer-coarse:min-h-11"
    >
      {label}<X aria-hidden="true" className="h-3.5 w-3.5" />
    </button>
  );
}

/** Where the Board was when a return was opened from it. */
interface BoardPlace { search: string; sizes: Record<string, number>; page: number; down: number; across: number; id: number }

function readBoardPlace(key: string, search: string): BoardPlace | undefined {
  try {
    const place = JSON.parse(readTaxSession(key) ?? 'null') as BoardPlace | null;
    return place && place.search === search ? place : undefined;
  } catch {
    return undefined;
  }
}

/** Brings the picked chip into view when a link or the back button picked one off screen. */
function showPickedChip(row?: HTMLElement | null): void {
  const picked = Array.from(row?.querySelectorAll<HTMLElement>('[aria-pressed="true"]') ?? []).pop();
  if (!row || !picked) return;
  const left = picked.offsetLeft - row.offsetLeft;
  if (left < row.scrollLeft || left + picked.offsetWidth > row.scrollLeft + row.clientWidth - 32) row.scrollLeft = Math.max(0, left - 48);
}

function ViewSwitch({ view, disabled, onPick }: { view: ReturnsView; disabled: boolean; onPick: (view: ReturnsView) => void }): ReactElement {
  return (
    <div role="group" aria-label="Show returns as" className="inline-flex shrink-0 gap-0.5 rounded-xl bg-neutral-200 p-0.5">
      {VIEWS.map((key) => {
        const Icon = key === 'list' ? ClipboardList : Columns3;
        return (
          <button
            key={key}
            type="button"
            aria-pressed={view === key}
            disabled={disabled}
            onClick={() => onPick(key)}
            className={cn(
              'inline-flex min-h-11 items-center gap-1.5 rounded-[0.625rem] px-3 text-sm font-bold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 disabled:opacity-60 sm:min-h-9 sm:pointer-coarse:min-h-11',
              view === key ? 'bg-white text-primary-800 shadow-sm' : 'text-neutral-700 hover:text-neutral-950',
            )}
          >
            <Icon aria-hidden="true" className="hidden h-4 w-4 sm:block" />{key === 'list' ? 'List' : 'Board'}
          </button>
        );
      })}
    </div>
  );
}

export function TaxReturns(): ReactElement {
  const [params] = useSearchParams();
  if (params.get('type') === 'notice' || params.get('new') === 'notice') {
    const next = new URLSearchParams();
    const client = params.get('client');
    if (client) next.set('client', client);
    if (params.get('new') === 'notice') next.set('new', '1');
    return <Navigate to={{ pathname: TAX_LETTERS_PATH, search: next.toString() }} replace />;
  }
  return <TaxReturnsList />;
}

function TaxReturnsList(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const location = useLocation();
  const [params, changeAddress] = useAddressParams();
  const year = positiveId(params.get('year'));
  const stageId = positiveId(params.get('stage'));
  const returnType = oneOf(params.get('type'), RETURN_TYPES);
  const jurisdiction = oneOf(params.get('agency'), JURISDICTIONS);
  const payment = oneOf(params.get('payment'), PAYMENT_STATUSES);
  const assigned = oneOf(params.get('assigned'), ['me', 'none'] as const);
  const reviewMine = params.get('review') === 'me';
  const dueFilter = oneOf(params.get('due'), DUE_FILTERS);
  const rawState = oneOf(params.get('state'), STATE_FILTERS);
  const reviewerParam = params.get('reviewer') ?? '';
  const unpaidOnly = params.get('balance') === 'unpaid';
  const quickStage = oneOf(params.get('quick'), QUICK_FILTERS);
  const clientId = positiveId(params.get('client'));
  const page = positiveId(params.get('page')) ?? 1;
  const [result, setResult] = useState<TaxReturnPage>();
  const [moreOpen, setMoreOpen] = useState(false);
  const chipsRef = useRef<HTMLFieldSetElement>(null);
  const [selectedIds, setSelectedIds] = useState<Set<number>>(() => new Set());
  const [allMatching, setAllMatching] = useState(false);
  const [bulkBusy, setBulkBusy] = useState(false);
  const [bulkProgress, setBulkProgress] = useState<{ processed: number; total: number }>();
  const [bulkConfirm, setBulkConfirm] = useState<{ action: TaxBulkAction; value: string | number | null; label: string; open: boolean }>();
  const [bulkReport, setBulkReport] = useState<BulkReport>();
  const [selectionHint, setSelectionHint] = useState<string>();
  // The last change we started but couldn't see finish. No new change starts
  // until a check shows it ended: the server allows one at a time per person.
  const [unfinishedRun, setUnfinishedRun] = useState<{ token: string; label: string }>();
  // Stops polling a queued change when the page closes.
  const pollRef = useRef<AbortController | null>(null);
  useEffect(() => () => pollRef.current?.abort(), []);
  const [loadError, setLoadError] = useState<string>();
  const [loading, setLoading] = useState(true);
  const [attempt, setAttempt] = useState(0);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [stagesAttempt, setStagesAttempt] = useState(0);
  const [clientName, setClientName] = useState<NewReturnClient>();
  const [savingRowId, setSavingRowId] = useState<number | null>(null);
  // Set before any await, so a double tap can't start a second save before the re-render.
  const savingRef = useRef(false);
  const [inlineError, setInlineError] = useState<{ message: string; returnId?: number }>();
  const [inlineNotice, setInlineNotice] = useState<string>();
  const [movePrompt, setMovePrompt] = useState<{ item: TaxReturnSummary; stage: TaxWorkflowStage; open: boolean; turn: number }>();
  // Everyone starts on the List; after that, each person gets the view they last chose. The address wins over both.
  const askedView = oneOf(params.get('view'), VIEWS);
  const [chosenView, setChosenView] = useState(() => readReturnsView(context));
  const lane = params.get('lane') ?? undefined;
  const sideBySide = useMediaQuery(SIDE_BY_SIDE);
  const [boardPlace] = useState(() => readBoardPlace(boardPlaceKey(context), location.search));

  // A message that something worked has done its job after a few seconds.
  useEffect(() => {
    if (!inlineNotice) return;
    const timer = globalThis.setTimeout(() => setInlineNotice(undefined), 8000);
    return () => globalThis.clearTimeout(timer);
  }, [inlineNotice]);
  // On the Board there is nothing ticked for a note about ticks to stay beside.
  const onBoard = askedView === 'board';
  useEffect(() => {
    if (!onBoard || !selectionHint) return;
    const timer = globalThis.setTimeout(() => setSelectionHint(undefined), 12_000);
    return () => globalThis.clearTimeout(timer);
  }, [onBoard, selectionHint]);

  // What “Back to Returns” on a return comes back to.
  const rememberList = useCallback((search: URLSearchParams) => {
    const kept = keptListSearch(search);
    writeTaxSession(returnListReturnKey(context), kept);
    rememberReturnOrigin(context, `${TAX_RETURNS_PATH}${kept}`);
  }, [context]);

  // Filters live in the URL, so back, reload and a shared link land on the same list (UX-05).
  const setParam = useCallback((updates: Record<string, string | null>, replace = true) => {
    const next = changeAddress((address) => {
      Object.entries(updates).forEach(([key, value]) => {
        if (value === null || value === '') address.delete(key);
        else address.set(key, value);
      });
    }, replace);
    // Now, not once the list is drawn again: a return opened straight away still comes back here.
    rememberList(next);
  }, [changeAddress, rememberList]);

  const searchFor = useCallback((next: string) => setParam({ q: next || null, page: null }), [setParam]);
  const { text: searchText, setText: setSearchText, query, taxNumber } = useListSearch(params.get('q') ?? '', searchFor);

  useEffect(() => { rememberList(new URLSearchParams(location.search)); }, [location.search, rememberList]);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [stagesAttempt]);

  useEffect(() => {
    if (!clientId) return;
    const controller = new AbortController();
    taxPracticeApi.getClient(clientId, controller.signal)
      .then((client) => { if (!controller.signal.aborted) setClientName({ id: client.id, name: client.display_name, type: client.client_type }); })
      .catch(() => undefined);
    return () => controller.abort();
  }, [clientId]);

  const selectedStage = useMemo(() => stages.find((stage) => stage.id === stageId), [stages, stageId]);
  // Only the List has finished returns, so an address that asks for them opens it.
  const asksFinished = (rawState && rawState !== 'open') || selectedStage?.is_terminal;
  const view: ReturnsView = askedView ?? (asksFinished ? 'list' : chosenView ?? 'list');
  const board = view === 'board';
  const effectiveState: StateFilter = board ? 'open' : rawState ?? (selectedStage?.is_terminal ? 'all' : 'open');
  const reviewerFilter: TaxReturnFilters['reviewed_by_id'] = reviewerParam === 'me'
    ? context.user_id
    : reviewerParam === 'unassigned' ? 'none' : positiveId(reviewerParam);

  // Every filter runs on the server, so the list, its pages and its total stay right at any size.
  const serverFilters = useMemo<Omit<TaxReturnFilters, 'page' | 'per_page'>>(() => ({
    q: query || undefined, tax_year: year, tax_workflow_stage_id: board ? undefined : stageId, return_type: returnType, jurisdiction,
    payment_status: payment, assigned_to_id: assigned === 'me' ? context.user_id : assigned, tax_client_id: clientId,
    state: board ? undefined : effectiveState, due: dueFilter, balance: unpaidOnly ? 'unpaid' : undefined, quick: board ? undefined : quickStage,
    review: reviewMine ? 'me' : undefined, reviewed_by_id: reviewerFilter,
  }), [board, query, year, stageId, returnType, jurisdiction, payment, assigned, clientId, effectiveState, dueFilter, unpaidOnly,
    quickStage, reviewMine, reviewerFilter, context.user_id]);
  const filterKey = JSON.stringify(serverFilters);

  // A new filter starts a new selection.
  useEffect(() => {
    setSelectedIds(new Set());
    setAllMatching(false);
  }, [filterKey]);

  // A ticked return that leaves the page it was ticked on isn't ticked any more, so a change never reaches one
  // nobody can see. Ticks on other pages stay.
  const ticked = useRef(selectedIds);
  const shownPage = useRef<TaxReturnPage>(undefined);
  useLayoutEffect(() => { ticked.current = selectedIds; }, [selectedIds]);
  useLayoutEffect(() => {
    // A failed load shows nothing; the one after it is compared with the last page that did show.
    if (!result) return;
    const before = shownPage.current;
    shownPage.current = result;
    if (!before || before.page !== result.page) return;
    const now = new Set(result.items.map((item) => item.id));
    const gone = before.items.filter((item) => !now.has(item.id) && ticked.current.has(item.id)).map((item) => item.id);
    if (gone.length === 0) return;
    setSelectedIds((current) => new Set([...current].filter((id) => !gone.includes(id))));
    setSelectionHint(gone.length === 1 ? 'A return you’d selected left this page, so it isn’t selected now.' : `${gone.length} returns you’d selected left this page, so they aren’t selected now.`);
  }, [result]);

  // The Board shows every open stage, so a status or "finished" still in the address narrows nothing there.
  const filtered = query !== '' || Boolean(
    year || returnType || jurisdiction || payment || assigned || clientId || reviewMine || dueFilter || reviewerParam || unpaidOnly
    || (!board && (stageId || quickStage || (rawState && rawState !== 'open'))),
  );

  useEffect(() => {
    if (board) {
      setResult(undefined);
      setLoadError(undefined);
      setLoading(false);
      return undefined;
    }
    const controller = new AbortController();
    setLoading(true);
    setLoadError(undefined);
    const filters = JSON.parse(filterKey) as Omit<TaxReturnFilters, 'page' | 'per_page'>;
    taxPracticeApi.listReturns({ ...filters, counts: true, page, per_page: PER_PAGE }, controller.signal)
      .then((paged) => { if (!controller.signal.aborted) setResult(paged); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setResult(undefined);
        setLoadError(error instanceof ApiError && error.status === 422
          ? 'One of the filters isn’t valid any more. Clear the filters and try again.'
          : 'Returns couldn’t be loaded. Check your connection and try again.');
      })
      .finally(() => { if (!controller.signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [board, filterKey, page, attempt]);

  const lanes = useReturnsBoard({ enabled: board, filterKey, attempt, startWith: boardPlace?.sizes });

  // A change by somebody else shows by itself, without moving the list under whoever is using it.
  const listRef = useRef<HTMLDivElement>(null);
  const readAgain = useCallback((signal: AbortSignal) => taxPracticeApi.listReturns({
    ...(JSON.parse(filterKey) as Omit<TaxReturnFilters, 'page' | 'per_page'>), counts: true, page, per_page: PER_PAGE, refresh: true,
  }, signal), [filterKey, page]);
  const moving = savingRowId !== null || bulkBusy || params.has('new') || Boolean(movePrompt?.open);
  const liveList = useLiveReturns({
    shape: LIST_SHAPE, listRef, result, setResult, read: readAgain, listKey: `${page}:${filterKey}`, choosing: selectedIds.size > 0,
    paused: loading || moving || allMatching || Boolean(bulkConfirm?.open),
    onRefused: () => setAttempt((value) => value + 1),
  });
  const boardRef = useRef<HTMLDivElement>(null);
  const boardAreaRef = useRef<HTMLDivElement>(null);
  const boardScrollRef = useRef<HTMLDivElement>(null);
  const liveBoard = useLiveReturns({
    shape: BOARD_SHAPE, listRef: boardRef, areaRef: boardAreaRef, result: lanes.board, setResult: lanes.setBoard, read: lanes.read, listKey: filterKey, choosing: false,
    paused: lanes.loading || moving || lanes.loadingLane !== undefined,
    onRefused: () => setAttempt((value) => value + 1),
  });
  const live = board ? liveBoard : liveList;
  // Show more left something waiting to move, so read the whole Board again. In an effect after useLiveReturns'
  // own, which has just stopped being paused.
  const checkBoard = useRef(liveBoard.checkNow);
  useLayoutEffect(() => { checkBoard.current = liveBoard.checkNow; });
  useEffect(() => { if (lanes.checks > 0) checkBoard.current(); }, [lanes.checks]);

  const boardItems = useMemo(() => lanes.board?.lanes.flatMap((entry) => entry.returns), [lanes.board]);
  const staffPeople = useTaxStaffPeople(context, { seedReturns: board ? boardItems : result?.items, skipReturnsFetch: true });

  const meName = useMemo(
    () => staffPeople.find((person) => person.id === context.user_id)?.name,
    [staffPeople, context.user_id],
  );
  const otherPeople = useMemo(
    () => staffPeople.filter((person) => person.id !== context.user_id),
    [staffPeople, context.user_id],
  );

  const counts = board ? lanes.board?.counts : result?.counts;
  // Every stage in use, plus one that was turned off while returns are still in it.
  const stageChips = useMemo(() => {
    const byStage = new Map(counts?.by_stage.map((row) => [row.stage_id, row.count]));
    return stages
      .map((stage) => ({ stage, count: counts ? byStage.get(stage.id) ?? 0 : undefined }))
      .filter(({ stage, count }) => stage.is_active || Boolean(count) || stage.id === stageId);
  }, [stages, counts, stageId]);
  const workValues: Record<WorkKey, string | undefined> = {
    due: dueFilter, assigned, review: reviewMine ? 'me' : undefined, balance: unpaidOnly ? 'unpaid' : undefined,
  };
  const workCount = Object.values(workValues).filter(Boolean).length;
  const pickedChip = WORK_CHIPS.find((chip) => workValues[chip.param] === chip.value);
  // A saved link can mix filters no single chip stands for. The chip still
  // shows as picked, without a count, since its count is for the chip alone.
  const exactChip = pickedChip && workCount === 1 && (board || (!quickStage && (rawState ?? 'open') === (pickedChip.state ?? 'open'))) ? pickedChip : undefined;
  const allOpen = workCount === 0 && (board || (!stageId && !quickStage && effectiveState === 'open'));

  function pickWork(chip: WorkChip): void {
    const off = exactChip === chip && (board || !stageId);
    setParam({ ...NO_CHIPS, ...(off ? {} : { [chip.param]: chip.value, state: (!board && chip.state) || null }) });
  }

  // Finished returns the filters would also find. They have no lane, so the Board says where they are.
  const finishedBeside = useMemo(() => {
    const finished = new Set(stages.filter((stage) => stage.is_terminal).map((stage) => stage.id));
    return counts?.by_stage.reduce((sum, row) => (row.stage_id && finished.has(row.stage_id) ? sum + row.count : sum), 0) ?? 0;
  }, [stages, counts]);

  // The lane a picked status becomes: the Board shows every stage, so it goes there instead of hiding the rest.
  const laneOfStage = useCallback((): string | null => {
    if (stageId) return String(stageId);
    const quick = quickStage && stages.find((stage) => (quickStage === 'in_review' ? isInReviewStage(stage) : isReadyForPickupStage(stage)));
    return quick ? String(quick.id) : null;
  }, [stageId, quickStage, stages]);

  // Says in the address which view this is once someone has chosen one, so a link or Back opens the same one.
  // What the Board has no use for leaves it too: a status becomes its lane, and finished returns are only on the List.
  const leftFromList = Boolean(stageId || quickStage || params.has('state'));
  useEffect(() => {
    if ((stageId || quickStage) && stages.length === 0 && (board || !askedView)) return;
    if (board && leftFromList) setParam({ view: 'board', lane: lane ?? laneOfStage(), stage: null, quick: null, page: null, state: null });
    else if (!askedView && chosenView && !asksFinished) setParam({ view: chosenView });
  }, [askedView, asksFinished, board, chosenView, lane, laneOfStage, leftFromList, quickStage, setParam, stageId, stages.length]);

  function switchView(next: ReturnsView): void {
    if (next === view) return;
    writeReturnsView(context, next);
    // Drawn with the address, like every filter: sooner, and it would load with the filters of the address before.
    startTransition(() => setChosenView(next));
    setInlineError(undefined);
    setInlineNotice(undefined);
    const ticked = selectedCount;
    clearSelection();
    if (next === 'board') {
      setParam({ view: next, lane: selectedStage?.is_terminal ? null : laneOfStage(), stage: null, quick: null, page: null, state: null });
      if (ticked > 0) setSelectionHint(`${ticked === 1 ? 'The return you’d selected isn’t' : `The ${ticked} returns you’d selected aren’t`} selected any more. Choosing several is on the List.`);
    } else {
      // Every stage was on the Board, so the List shows every stage too.
      setParam({ view: next, lane: null, stage: null, state: unpaidOnly ? 'all' : null });
    }
  }

  const seeFinished = () => setParam({ view: 'list', lane: null, stage: null, quick: null, page: null, state: unpaidOnly ? 'all' : 'finished' });

  function pickStage(id: number): void {
    setParam({ stage: id === stageId ? null : String(id), quick: null, state: unpaidOnly ? 'all' : null, page: null });
  }

  // Bring the picked chip into view when a link or the back button picked one off screen. Counts make
  // the chips wider when they arrive, so look again then.
  const pickedKey = `${exactChip?.label ?? pickedChip?.label ?? ''}:${stageId ?? ''}:${stageChips.length}:${Boolean(counts)}`;
  useEffect(() => { showPickedChip(chipsRef.current?.querySelector<HTMLElement>('[data-scroll-row]')); }, [pickedKey]);

  // One lane at a time: the one in the address, or the one that makes sense for this person.
  const boardLanes = lanes.board?.lanes;
  const askedLane = boardLanes?.find((entry) => laneKey(entry) === lane);
  // A status in the address counts from the start, before the stages are here to turn it into a lane.
  const shownLane = askedLane ?? boardLanes?.find((entry) => stageId !== undefined && entry.stage_id === stageId) ?? (boardLanes && startingLane(boardLanes));
  const settledFor = useRef<string>(undefined);
  useEffect(() => {
    if (sideBySide || leftFromList || !boardLanes || !shownLane || lanes.loadedKey !== filterKey) return;
    // New filters can empty the lane on screen; go where there is something. Nothing else ever changes the lane.
    const emptied = settledFor.current !== undefined && settledFor.current !== filterKey && shownLane.total === 0;
    settledFor.current = filterKey;
    const next = emptied ? startingLane(boardLanes) : shownLane;
    if (next && laneKey(next) !== lane) setParam({ lane: laneKey(next) });
  }, [boardLanes, filterKey, lane, lanes.loadedKey, leftFromList, setParam, shownLane, sideBySide]);
  const shownLaneKey = shownLane && laneKey(shownLane);
  useEffect(() => {
    if (!sideBySide) showPickedChip(boardAreaRef.current?.querySelector<HTMLElement>('[data-scroll-row]'));
  }, [shownLaneKey, sideBySide]);

  // Back from a return, the Board opens at the same place; from the List or a link, at the lane picked there.
  const boardShown = boardLanes !== undefined;
  // Only ever a lane that's really there: the address can say anything.
  const askedLaneKey = askedLane && laneKey(askedLane);
  const placeToShow = useRef(boardPlace);
  const laneShown = useRef<string>(undefined);
  useEffect(() => { writeTaxSession(boardPlaceKey(context), null); }, [context]);
  useLayoutEffect(() => {
    if (!boardShown) {
      laneShown.current = undefined;
      return;
    }
    const across = boardScrollRef.current;
    const place = placeToShow.current;
    placeToShow.current = undefined;
    if (place && boardRef.current) {
      if (across) Object.assign(across, { scrollTop: place.down, scrollLeft: place.across });
      appScroller(boardRef.current).scrollTop = place.page;
      boardRef.current.querySelector<HTMLElement>(`[data-return-row="${place.id}"] [data-board-link]`)?.focus({ preventScroll: true });
    } else if (across && askedLaneKey && laneShown.current !== lane) {
      const column = across.querySelector<HTMLElement>(`[data-lane="${askedLaneKey}"]`);
      if (column) across.scrollLeft += column.getBoundingClientRect().left - across.getBoundingClientRect().left - (column.previousElementSibling ? 40 : 0);
    }
    laneShown.current = lane ?? '';
  }, [boardShown, lane, askedLaneKey]);

  function openFromBoard({ id }: { id: number }): void {
    const across = boardScrollRef.current;
    const place: BoardPlace = {
      search: location.search, sizes: lanes.sizes(), page: appScroller(boardRef.current).scrollTop, down: across?.scrollTop ?? 0, across: across?.scrollLeft ?? 0, id,
    };
    writeTaxSession(boardPlaceKey(context), JSON.stringify(place));
  }

  // Saving turns the pickers off for a moment, which drops keyboard focus: put it back on the one just used.
  const lastPicker = useRef<string | null>(null);
  const backToPicker = useCallback(() => {
    const name = lastPicker.current;
    // The question before a move keeps the focus until it has closed, and calls this then.
    if (!name || document.querySelector('[data-dialog-portal]')) return;
    lastPicker.current = null;
    const active = document.activeElement;
    if (active && active !== document.body) return;
    Array.from(document.querySelectorAll<HTMLElement>(`[data-return-picker="${name}"]`))
      .find((element) => element.offsetParent !== null)?.focus({ preventScroll: true });
  }, []);
  useEffect(() => { if (savingRowId === null && !loading) backToPicker(); }, [savingRowId, loading, backToPicker]);

  const displayedItems = useMemo(() => result?.items ?? [], [result?.items]);
  const totalMatching = result?.total ?? 0;
  const pageCount = result ? Math.max(1, Math.ceil(result.total / PER_PAGE)) : 1;
  const pastEnd = Boolean(result && result.total > 0 && result.items.length === 0);
  const range = useMemo(() => {
    if (!result || displayedItems.length === 0) return '';
    const first = (page - 1) * PER_PAGE + 1;
    const last = first + displayedItems.length - 1;
    return `${first}–${last} of ${result.total}`;
  }, [result, displayedItems.length, page]);
  const selectedCount = allMatching ? totalMatching : selectedIds.size;
  // "All matching" covers every page, so each page reads as fully selected.
  const pageFullySelected = displayedItems.length > 0
    && (allMatching || displayedItems.every((item) => selectedIds.has(item.id)));
  const pagePartlySelected = !pageFullySelected && displayedItems.some((item) => selectedIds.has(item.id));
  // Rows and totals on screen belong to the filters that loaded them, so
  // nothing can be selected or changed while a new list is loading.
  const selectionLocked = loading || bulkBusy;
  const years = useMemo(() => {
    const current = Number(guamToday().slice(0, 4));
    return Array.from({ length: 7 }, (_, index) => current - index);
  }, []);
  const shownClient = clientId && clientName?.id === clientId ? clientName.name : result?.items[0]?.client_display_name;

  function toggleRow(id: number): void {
    if (selectionLocked) return;
    if (allMatching) {
      // Leaving "all matching": keep this page selected except the row tapped.
      setAllMatching(false);
      setSelectedIds(new Set(displayedItems.map((item) => item.id).filter((itemId) => itemId !== id)));
      setSelectionHint('Now only the returns on this page are selected.');
      return;
    }
    setSelectionHint(undefined);
    setSelectedIds((current) => {
      const next = new Set(current);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  }

  function togglePage(): void {
    if (selectionLocked) return;
    setSelectionHint(undefined);
    if (allMatching) {
      setAllMatching(false);
      setSelectedIds(new Set());
      return;
    }
    setSelectedIds((current) => {
      const next = new Set(current);
      if (pageFullySelected) displayedItems.forEach((item) => next.delete(item.id));
      else displayedItems.forEach((item) => next.add(item.id));
      return next;
    });
  }

  function clearSelection(): void {
    setSelectedIds(new Set());
    setAllMatching(false);
    setSelectionHint(undefined);
  }

  function selectForRetry(ids: number[]): void {
    setAllMatching(false);
    setSelectedIds(new Set(ids));
    setSelectionHint(`${ids.length} ${ids.length === 1 ? 'return that didn’t change is' : 'returns that didn’t change are'} selected. Some may be on other pages.`);
    setBulkReport(undefined);
  }

  function requestBulk(action: TaxBulkAction, value: string | number | null, label: string): void {
    if (selectionLocked || unfinishedRun) return;
    setBulkReport(undefined);
    // Changing every matching return always asks first; so does a big page selection.
    if (allMatching || selectedIds.size > 10) {
      setBulkConfirm({ action, value, label, open: true });
      return;
    }
    void runBulk(action, value, label);
  }

  async function waitForRun(run: TaxBulkRun, signal: AbortSignal): Promise<TaxBulkRun> {
    let current = run;
    let delay = POLL_FIRST_MS;
    const stopAt = Date.now() + POLL_FOR_MS;
    while (current.token && (current.status === 'queued' || current.status === 'running')) {
      setBulkProgress({ processed: current.processed, total: current.total });
      if (Date.now() + delay > stopAt) throw new StillRunning();
      await sleep(delay, signal);
      delay = Math.min(Math.round(delay * 1.5), POLL_MAX_MS);
      current = await taxPracticeApi.getBulkRun(current.token, signal);
    }
    return current;
  }

  function reportRun(run: TaxBulkRun, label: string, names: Map<number, string>): void {
    const failures = run.results
      .filter((row) => row.outcome === 'failed')
      .map((row) => ({ id: row.id, name: names.get(row.id) ?? `Return #${row.id}`, message: row.message ?? 'This return couldn’t be changed.' }));
    const parts = [`${label}: ${run.changed} changed`];
    if (run.unchanged > 0) parts.push(`${run.unchanged} already set`);
    if (run.failed > 0) parts.push(`${run.failed} couldn’t change`);
    const stopped = run.status === 'failed';
    const retryIds = run.remaining_ids ?? failures.map((failure) => failure.id);
    let message = `${parts.join(', ')}.`;
    if (stopped) {
      const reason = run.error === 'access_ended' ? ' because your Tax access ended' : '';
      message = `${parts.join(', ')}. The change stopped before it finished${reason}.`;
    }
    setBulkReport({ tone: stopped || run.failed > 0 ? 'error' : 'success', message, failures, retryIds: retryIds.length > 0 ? retryIds : undefined });
  }

  async function runBulk(action: TaxBulkAction, value: string | number | null, label: string): Promise<void> {
    if (bulkBusy || unfinishedRun) return;
    const names = new Map((result?.items ?? []).map((item) => [item.id, `${item.client_display_name ?? 'Tax client'} ${returnTitle(item)}`]));
    const selection: TaxBulkSelection = allMatching
      ? { filters: serverFilters, expected_total: totalMatching }
      : { ids: Array.from(selectedIds) };
    pollRef.current?.abort();
    const controller = new AbortController();
    pollRef.current = controller;
    setBulkBusy(true);
    setInlineError(undefined);
    setInlineNotice(undefined);
    setSelectionHint(undefined);
    let accepted: TaxBulkRun | undefined;
    try {
      accepted = await taxPracticeApi.bulkUpdateReturns(action, value, selection);
      const run = await waitForRun(accepted, controller.signal);
      if (controller.signal.aborted) return;
      reportRun(run, label, names);
      clearSelection();
      setAttempt((current) => current + 1);
    } catch (error) {
      if (controller.signal.aborted) return;
      const activeRun = error instanceof ApiError && errorCode(error) === 'bulk_run_active'
        ? (error.data as { run?: TaxBulkRun } | undefined)?.run
        : undefined;
      if (accepted?.token) {
        // The change was accepted and may still be running: keep its token.
        holdUnfinished(accepted.token, label, error instanceof StillRunning
          ? 'This change is still running in the background. Check again in a few minutes.'
          : 'We couldn’t confirm the result. It may still be running in the background. Check again in a moment, or check the returns list.');
        clearSelection();
      } else if (activeRun?.token) {
        holdUnfinished(activeRun.token, 'Your earlier change', 'Your earlier change to several returns is still running. Check on it before starting another. Nothing new was changed.');
      } else if (errorCode(error) === 'bulk_selection_changed') {
        setBulkReport({ tone: 'error', message: 'The list changed while you were choosing. Check the new count and try again. Nothing was changed.', failures: [] });
        setAllMatching(false);
        setAttempt((current) => current + 1);
      } else if (error instanceof ApiError && error.status === 422) {
        setBulkReport({ tone: 'error', message: `${validationMessage(error, 'The change couldn’t be made.')} Nothing was changed.`, failures: [] });
      } else {
        setBulkReport({ tone: 'error', message: 'We couldn’t confirm the result. Check the returns list before trying again.', failures: [] });
        clearSelection();
        setAttempt((current) => current + 1);
      }
    } finally {
      if (!controller.signal.aborted) {
        setBulkBusy(false);
        setBulkProgress(undefined);
      }
    }
  }

  function holdUnfinished(token: string, label: string, message: string): void {
    setUnfinishedRun({ token, label });
    setBulkReport({ tone: 'info', failures: [], pendingToken: token, label, message });
  }

  async function checkPendingRun(token: string, label: string): Promise<void> {
    pollRef.current?.abort();
    const controller = new AbortController();
    pollRef.current = controller;
    setBulkBusy(true);
    try {
      const run = await waitForRun(await taxPracticeApi.getBulkRun(token, controller.signal), controller.signal);
      if (controller.signal.aborted) return;
      setUnfinishedRun(undefined);
      reportRun(run, label, new Map((result?.items ?? []).map((item) => [item.id, `${item.client_display_name ?? 'Tax client'} ${returnTitle(item)}`])));
      setAttempt((current) => current + 1);
    } catch (error) {
      if (controller.signal.aborted) return;
      holdUnfinished(token, label, error instanceof StillRunning
        ? 'This change is still running in the background. Check again in a few minutes.'
        : 'We still couldn’t confirm the result. Check the returns list, or try again in a moment.');
    } finally {
      if (!controller.signal.aborted) {
        setBulkBusy(false);
        setBulkProgress(undefined);
      }
    }
  }

  const activeMoreCount = [year, reviewerParam, returnType, jurisdiction, payment, effectiveState !== 'open' && !stageId && exactChip?.state !== effectiveState].filter(Boolean).length;
  const clearFilters = () => {
    setSearchText('');
    const kept = board ? ['view', 'lane'] : ['view'];
    changeAddress((address) => { [...address.keys()].forEach((key) => { if (!kept.includes(key)) address.delete(key); }); });
  };

  async function handleInlineStageChange(item: TaxReturnSummary, nextStageValue: string): Promise<void> {
    const nextStageId = Number(nextStageValue);
    if (!nextStageId || nextStageId === item.stage?.id || savingRef.current) return;
    lastPicker.current = `status-${item.id}`;
    const targetStage = stages.find((stage) => stage.id === nextStageId);
    // Same as on the return: with no reviewer yet, ask who first, and say so before the client is emailed.
    if (targetStage && asksBeforeMove(item, targetStage)) {
      setInlineError(undefined);
      setInlineNotice(undefined);
      setMovePrompt((current) => ({ item, stage: targetStage, open: true, turn: (current?.turn ?? 0) + 1 }));
      return;
    }
    await moveReturn(item, nextStageId, targetStage);
  }

  // The prompt's text stays while the dialog fades out, so it never flashes empty.
  const closeMovePrompt = (): void => setMovePrompt((current) => (current ? { ...current, open: false } : current));

  async function confirmMove(choices: RowMoveChoices): Promise<void> {
    if (!movePrompt?.open || savingRef.current) return;
    await moveReturn(movePrompt.item, movePrompt.stage.id, movePrompt.stage, choices);
    closeMovePrompt();
  }

  async function moveReturn(item: TaxReturnSummary, nextStageId: number, targetStage?: TaxWorkflowStage, { reviewerId = null, emailClient }: RowMoveChoices = {}): Promise<void> {
    if (savingRef.current) return;
    const nextCard = board ? cardAfter(item.id) : undefined;
    let moved = false;
    savingRef.current = true;
    setSavingRowId(item.id);
    setInlineError(undefined);
    setInlineNotice(undefined);
    try {
      const { return: saved, client_email: clientEmail } = await taxPracticeApi.moveReturn(item.id, nextStageId, emailChoice(emailClient));
      const emailed = clientEmailOutcome(clientEmail, emailClient !== undefined);
      if (stageEmailChanged(targetStage, clientEmail)) setStagesAttempt((value) => value + 1);
      lanes.applyMove(item, saved);
      const removed = Boolean(stageId && saved.stage?.id !== stageId);
      setResult((current) => {
        if (!current) return current;
        if (removed) {
          return {
            ...current,
            total: Math.max(0, current.total - 1),
            items: current.items.filter((row) => row.id !== item.id),
          };
        }
        return {
          ...current,
          items: current.items.map((row) => (row.id === item.id ? {
            ...row,
            stage: saved.stage,
            late: saved.late,
            next_step: saved.next_step,
          } : row)),
        };
      });
      moved = true;
      // The card has gone to its new lane: go on with the one that took its place.
      if (nextCard) lastPicker.current = nextCard;
      const clientLabel = item.client_display_name ?? 'Return';
      const stageName = saved.stage?.name ?? targetStage?.name ?? 'new stage';
      const also = [
        emailed, board && (saved.stage ?? targetStage)?.is_terminal && 'It’s finished, so it’s on the List now.',
      ].filter(Boolean).map((sentence) => ` ${sentence}`).join('');
      if (reviewerId === null) {
        setInlineNotice(`${clientLabel} moved to ${stageName}.${also}`);
        return;
      }
      try {
        const updated = await taxPracticeApi.updateReturn(item.id, { reviewed_by_id: reviewerId });
        if (!removed) {
          setResult((current) => (current ? {
            ...current,
            items: current.items.map((row) => (row.id === item.id ? { ...row, reviewed_by: updated.reviewed_by, next_step: updated.next_step } : row)),
          } : current));
        }
        setInlineNotice(updated.reviewed_by?.name
          ? `Sent ${clientLabel} to ${stageName} for ${updated.reviewed_by.name}.${also}`
          : `${clientLabel} moved to ${stageName}.${also}`);
      } catch (error) {
        setInlineError({
          returnId: item.id,
          message: `${clientLabel} moved to ${stageName}, but the reviewer couldn’t be assigned (${validationMessage(error, 'try again')}). Open the return to pick the reviewer.${emailed ? ` ${emailed}` : ''}`,
        });
      }
    } catch (error) {
      if (errorCode(error) === SIGNATURE_REFUSAL) {
        setInlineError({
          returnId: item.id,
          message: `${item.client_display_name ?? 'This return'} needs the taxpayer’s signature marked Signed or Waived before moving to ${targetStage?.name ?? 'that stage'}. Nothing was changed.`,
        });
      } else {
        setInlineError({
          returnId: errorCode(error) === REVIEW_REFUSAL ? item.id : undefined,
          message: `${validationMessage(error, 'The status couldn’t be changed.')} ${item.client_display_name ?? 'The return'} stayed in ${item.stage?.name ?? 'its current status'}.`,
        });
      }
    } finally {
      savingRef.current = false;
      setSavingRowId(null);
      // The page and its counts come from the server: reload them so a moved
      // return lands where the filters and sorting now put it.
      if (moved) {
        deselect(item.id);
        setAttempt((current) => current + 1);
      }
    }
  }

  /** The picker that takes the focus when this card leaves its lane: the next card's, the one before, or the lane's name. */
  function cardAfter(id: number): string | undefined {
    const from = boardLanes?.find((entry) => entry.returns.some((card) => card.id === id));
    if (!from) return undefined;
    const at = from.returns.findIndex((card) => card.id === id);
    const next = from.returns[at + 1] ?? from.returns[at - 1];
    return next ? `status-${next.id}` : `lane-${laneKey(from)}`;
  }

  // A row edited inline may fall outside the list's filters once the page
  // reloads: don't keep it selected unseen.
  function deselect(id: number): void {
    setSelectedIds((current) => {
      if (!current.has(id)) return current;
      const next = new Set(current);
      next.delete(id);
      return next;
    });
  }

  async function handleInlinePreparerChange(item: TaxReturnSummary, nextValue: string): Promise<void> {
    const nextId = nextValue ? Number(nextValue) : null;
    if (nextId === (item.assigned_to?.id ?? null) || savingRef.current) return;
    lastPicker.current = `person-${item.id}`;
    savingRef.current = true;
    setSavingRowId(item.id);
    setInlineError(undefined);
    setInlineNotice(undefined);
    try {
      const saved = await taxPracticeApi.updateReturn(item.id, { assigned_to_id: nextId });
      setResult((current) => {
        if (!current) return current;
        return {
          ...current,
          items: current.items.map((row) => (row.id === item.id ? { ...row, assigned_to: saved.assigned_to, next_step: saved.next_step } : row)),
        };
      });
      deselect(item.id);
      setAttempt((current) => current + 1);
      setInlineNotice(saved.assigned_to?.name
        ? `${item.client_display_name ?? 'Return'} assigned to ${saved.assigned_to.name}.`
        : `Nobody is assigned to ${item.client_display_name ?? 'the return'} now.`);
    } catch (error) {
      setInlineError({
        message: `${validationMessage(error, 'The person couldn’t be changed.')} Nothing was changed.`,
      });
    } finally {
      savingRef.current = false;
      setSavingRowId(null);
    }
  }

  // Finished returns the same search and "More filters" would also find.
  const finishedCount = counts?.finished ?? 0;
  const offerFinished = allOpen && finishedCount > 0;
  const showFinished = () => setParam({ ...NO_CHIPS, state: 'finished' });
  // What the page shows, whichever view it is.
  const shownError = board ? lanes.error : loadError;
  const shownTotal = board ? lanes.board?.total : result?.total;
  const busyLoading = board ? lanes.loading : loading;
  const nothing = board ? lanes.board?.total === 0 : Boolean(result) && displayedItems.length === 0;
  const hasMessage = Boolean(inlineError || inlineNotice || selectionHint || bulkReport || live.waiting || live.outOfDate);
  const narrowed = query !== '' || Boolean(clientId || year || reviewerParam || returnType || jurisdiction || payment);

  return (
    <div className="mx-auto max-w-7xl space-y-3">
      <div className="flex flex-wrap items-center gap-2 sm:gap-3">
        <div className="mr-auto flex min-w-0 items-center gap-2 sm:gap-3">
          <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950">Returns</h1>
          <ViewSwitch view={view} disabled={bulkBusy} onPick={switchView} />
        </div>
        {/* Search and filters stay put while a change runs, so its result matches the list on screen. */}
        <fieldset disabled={bulkBusy} className="order-last flex w-full min-w-0 items-center gap-2 sm:order-none sm:w-auto">
          <legend className="sr-only">Search and filter returns</legend>
          <div className="relative min-w-0 flex-1 sm:w-64 sm:flex-none">
            <Search aria-hidden="true" className="pointer-events-none absolute left-3.5 top-1/2 z-10 h-4 w-4 -translate-y-1/2 text-neutral-500" />
            <Input aria-label="Search returns" type="search" placeholder="Name, business or phone" className="rounded-full pl-10" value={searchText} onChange={(event) => setSearchText(event.target.value)} />
          </div>
          <Button type="button" variant="outline" aria-label={activeMoreCount > 0 ? `More filters, ${activeMoreCount} active` : 'More filters'} aria-expanded={moreOpen} aria-controls="returns-more-filters" className={cn('shrink-0 px-3', activeMoreCount > 0 && 'border-primary-300 bg-primary-50 text-primary-800')} onClick={() => setMoreOpen((open) => !open)}>
            <SlidersHorizontal aria-hidden="true" className="h-4 w-4" />
            <span className="ml-2 hidden sm:inline">More filters</span>
            {activeMoreCount > 0 && <span className="ml-1.5 inline-flex h-5 min-w-5 items-center justify-center rounded-full bg-primary-700 px-1.5 text-xs font-bold text-white">{activeMoreCount}</span>}
          </Button>
        </fieldset>
        <Button type="button" onClick={() => setParam({ new: 'return' }, false)}>
          <Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />New<span className="max-sm:sr-only">&nbsp;return</span>
        </Button>
      </div>

      <SearchNote show={taxNumber} />

      {clientId && (
        <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <span>
            Showing returns for{' '}
            <Link to={taxClientPath(clientId, 'returns')} className="font-semibold text-primary-800 underline underline-offset-4">{shownClient ?? 'one client'}</Link>.
          </span>
          <Button type="button" variant="outline" onClick={() => setParam({ client: null, page: null })}>Show every client</Button>
        </Alert>
      )}


      <fieldset ref={chipsRef} disabled={bulkBusy} aria-label="Filter returns" className="min-w-0 space-y-3 disabled:opacity-80">
        {moreOpen && (
          <div id="returns-more-filters" className="grid min-w-0 grid-cols-2 gap-3 rounded-2xl border border-neutral-200 bg-white p-3 sm:flex sm:flex-wrap sm:items-end sm:p-4">
            <div className="min-w-0 sm:w-32">
              <Select label="Tax year" value={year ? String(year) : ''} onChange={(event) => setParam({ year: event.target.value || null, page: null })}>
                <option value="">All years</option>
                {years.map((value) => <option key={value} value={value}>{value}</option>)}
              </Select>
            </div>
            {!board && <div className="min-w-0 sm:w-40">
              <Select label="Open or finished" value={effectiveState} onChange={(event) => setParam({ state: event.target.value === 'open' && !selectedStage?.is_terminal ? null : event.target.value, page: null })}>
                <option value="open">Open</option>
                <option value="finished">Finished</option>
                <option value="all">Open and finished</option>
              </Select>
            </div>}
            {!board && <div className="min-w-0 sm:w-44">
              <Select label="Status" value={stageId ? String(stageId) : ''} onChange={(event) => setParam({ stage: event.target.value || null, quick: null, state: unpaidOnly ? 'all' : null, page: null })}>
                <option value="">Any status</option>
                {stages.map((stage) => <option key={stage.id} value={stage.id}>{stage.name}{stage.is_active ? '' : ' (turned off)'}</option>)}
              </Select>
            </div>}
            <div className="min-w-0 sm:w-44">
              <Select label="Reviewer" value={reviewerParam} onChange={(event) => setParam({ reviewer: event.target.value || null, page: null })}>
                <option value="">Any reviewer</option>
                <option value="me">{meName ? `${meName} (Me)` : 'Me'}</option>
                <option value="unassigned">Nobody yet</option>
                {otherPeople.map((person) => <option key={person.id} value={String(person.id)}>{person.name}</option>)}
              </Select>
            </div>
            <div className="min-w-0 sm:w-44">
              <Select label="Type" value={returnType ?? ''} onChange={(event) => setParam({ type: event.target.value || null, page: null })}>
                <option value="">All types</option>
                {RETURN_TYPES.map((value) => <option key={value} value={value}>{RETURN_TYPE_LABELS[value]}</option>)}
              </Select>
            </div>
            <div className="min-w-0 sm:w-40">
              <Select label="Agency" value={jurisdiction ?? ''} onChange={(event) => setParam({ agency: event.target.value || null, page: null })}>
                <option value="">All agencies</option>
                {JURISDICTIONS.map((value) => <option key={value} value={value}>{JURISDICTION_LABELS[value]}</option>)}
              </Select>
            </div>
            <div className="min-w-0 sm:w-40">
              <Select label="Payment" value={payment ?? ''} onChange={(event) => setParam({ payment: event.target.value || null, page: null })}>
                <option value="">Any payment</option>
                {PAYMENT_STATUSES.map((value) => <option key={value} value={value}>{PAYMENT_STATUS_LABELS[value]}</option>)}
              </Select>
            </div>
            <Link to={TAX_STAGES_PATH} className="col-span-2 inline-flex min-h-11 items-center gap-2 justify-self-start rounded-full px-2 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
              <Settings2 aria-hidden="true" className="h-4 w-4" />How stages work
            </Link>
          </div>
        )}
        <FilterChipRow ariaLabel="Which returns to show" onPage className="-mr-3 sm:mr-0">
          <FilterChip plainCount label="All open" active={allOpen} count={counts?.open} onClick={() => setParam({ ...NO_CHIPS })} />
          {WORK_CHIPS.map((chip) => {
            const picked = workValues[chip.param] === chip.value;
            return (
              <FilterChip
                key={chip.label}
                plainCount
                label={chip.label}
                danger={chip.danger}
                active={picked}
                count={picked && exactChip !== chip ? undefined : counts?.[chip.count]}
                onClick={() => pickWork(chip)}
              />
            );
          })}
          {dueFilter === 'week' && <RemovableChip label="Due in 7 days" onRemove={() => setParam({ due: null, page: null })} />}
          {dueFilter === 'three_weeks' && <RemovableChip label="Due in 3 weeks" onRemove={() => setParam({ due: null, page: null })} />}
          {!board && quickStage && <RemovableChip label={quickStage === 'in_review' ? 'In review' : 'Ready for pickup'} onRemove={() => setParam({ quick: null, page: null })} />}
          {!board && rawState === 'finished' && <RemovableChip label="Finished" onRemove={() => setParam({ state: null, page: null })} />}
          {filtered && (
            <button type="button" onClick={clearFilters} className="inline-flex min-h-11 shrink-0 items-center gap-1 whitespace-nowrap rounded-full px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-10">
              <X aria-hidden="true" className="h-4 w-4" />Clear filters
            </button>
          )}
          {!board && <FilterChipDivider />}
          {!board && stageChips.map(({ stage, count }) => (
            <FilterChip
              key={stage.id}
              plainCount
              dot={stageColor(stage.color)}
              label={stage.is_active ? stage.name : `${stage.name} (turned off)`}
              active={stageId === stage.id}
              count={stageId === stage.id && rawState && !unpaidOnly ? undefined : count}
              onClick={() => pickStage(stage.id)}
            />
          ))}
        </FilterChipRow>
      </fieldset>

      <div aria-live="polite" className="sr-only">{!busyLoading && shownTotal !== undefined ? `${shownTotal} returns` : ''}</div>

      {board && finishedBeside > 0 && !allOpen && !nothing && !shownError && <FinishedNote count={finishedBeside} onSee={seeFinished} />}

      {shownError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{shownError}</span>
          <span className="flex flex-col gap-2 sm:flex-row">
            {filtered && <Button type="button" variant="ghost" onClick={clearFilters}>Clear filters</Button>}
            <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </span>
        </Alert>
      ) : busyLoading && shownTotal === undefined ? (
        <div className="space-y-2" role="status" aria-label="Loading returns">
          {[0, 1, 2, 3, 4, 5].map((row) => <Skeleton key={row} className="h-11 w-full rounded-xl" />)}
        </div>
      ) : nothing ? (
        <div className="space-y-3">
          <div className="rounded-2xl border border-dashed border-neutral-300 bg-white px-5 py-10 text-center">
            {pastEnd ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">This page is past the end of the list</h2>
                <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ page: null })}>Back to page 1</Button>
              </>
            ) : board && finishedBeside > 0 ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">{filtered ? 'No open returns match' : 'No open returns right now'}</h2>
                <p className="mt-1 text-sm text-neutral-700">{finishedBeside === 1 ? '1 finished return' : `${finishedBeside} finished returns`}{filtered ? (finishedBeside === 1 ? ' does.' : ' do.') : finishedBeside === 1 ? ' is on the List.' : ' are on the List.'}</p>
                <Button type="button" variant="outline" className="mt-4" onClick={seeFinished}>Show {finishedBeside} finished</Button>
              </>
            ) : offerFinished ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">{narrowed ? 'No open returns match' : 'No open returns right now'}</h2>
                <p className="mt-1 text-sm text-neutral-700">{narrowed
                  ? finishedCount === 1 ? '1 finished return does.' : `${finishedCount} finished returns do.`
                  : finishedCount === 1 ? '1 return is finished.' : `${finishedCount} returns are finished.`}</p>
                <Button type="button" variant="outline" className="mt-4" onClick={showFinished}>Show {finishedCount} finished</Button>
              </>
            ) : exactChip && !narrowed && (board || !stageId) ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">{exactChip.empty}</h2>
                <Button type="button" variant="outline" className="mt-4" onClick={() => setParam({ ...NO_CHIPS })}>Show all open returns</Button>
              </>
            ) : filtered ? (
              <>
                <h2 className="text-base font-bold text-neutral-950">No returns match</h2>
                <p className="mt-1 text-sm text-neutral-700">Try another search, or clear the filters.</p>
                <Button type="button" variant="outline" className="mt-4" onClick={clearFilters}>Clear filters</Button>
              </>
            ) : (
              <>
                <h2 className="text-base font-bold text-neutral-950">No returns yet</h2>
                <p className="mt-1 text-sm text-neutral-600">Create a return or a notice response for one of your clients.</p>
                <Button type="button" className="mt-4" onClick={() => setParam({ new: 'return' }, false)}>
                  <Plus aria-hidden="true" className="mr-1.5 h-4 w-4" />New return
                </Button>
              </>
            )}
          </div>
          {!board && pageCount > 1 && (
            <nav aria-label="Return pages" className="flex items-center justify-end gap-2 text-sm text-neutral-600">
              <Button type="button" variant="outline" disabled={page <= 1 || bulkBusy} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)} aria-label="Previous page">
                <ChevronLeft aria-hidden="true" className="h-4 w-4" />
              </Button>
              <Button type="button" variant="outline" disabled={page >= pageCount || bulkBusy} onClick={() => setParam({ page: String(page + 1) }, false)} aria-label="Next page">
                <ChevronRight aria-hidden="true" className="h-4 w-4" />
              </Button>
            </nav>
          )}
        </div>
      ) : board && lanes.board ? (
        <div className={cn(lanes.loading && 'opacity-60 transition-opacity motion-reduce:transition-none')} aria-busy={lanes.loading || undefined}>
          <TaxReturnsBoard
            lanes={lanes.board.lanes}
            perLane={lanes.board.perLane}
            maxPerLane={lanes.board.maxPerLane}
            phone={!sideBySide}
            shownLane={shownLane}
            onPickLane={(entry) => setParam({ lane: laneKey(entry) })}
            stages={stages}
            busy={savingRowId !== null || bulkBusy}
            areaRef={boardAreaRef}
            listRef={boardRef}
            scrollRef={boardScrollRef}
            loadingLane={lanes.loadingLane}
            failedLane={lanes.failedLane}
            reading={lanes.loading}
            onShowMore={(entry) => lanes.showMore(entry, liveBoard.waiting)}
            onSeeInList={(entry) => setParam({ view: 'list', lane: null, stage: entry.stage_id ? String(entry.stage_id) : null, state: unpaidOnly ? 'all' : null })}
            onStage={(item, value) => { void handleInlineStageChange(item, value); }}
            onOpen={openFromBoard}
          />
          {finishedBeside > 0 && allOpen && <div className="mt-1"><FinishedNote count={finishedBeside} onSee={seeFinished} /></div>}
        </div>
      ) : result ? (
        <div ref={listRef} tabIndex={-1} className={cn('outline-none', loading && 'opacity-60 transition-opacity motion-reduce:transition-none')} aria-busy={loading || undefined}>
          <TaxReturnRows
            items={displayedItems}
            stages={stages}
            people={staffPeople}
            userId={context.user_id}
            busy={savingRowId !== null || bulkBusy}
            selectionLocked={selectionLocked}
            isSelected={(id) => allMatching || selectedIds.has(id)}
            pageFullySelected={pageFullySelected}
            pagePartlySelected={pagePartlySelected}
            onToggle={toggleRow}
            onTogglePage={togglePage}
            onStage={(item, value) => { void handleInlineStageChange(item, value); }}
            onPerson={(item, value) => { void handleInlinePreparerChange(item, value); }}
          />
          <nav aria-label="Return pages" className="mt-3 flex flex-wrap items-center justify-between gap-3 text-sm text-neutral-600">
            <span>
              <span>{range}</span>
              {offerFinished && (
                <> · <button type="button" onClick={showFinished} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4 sm:min-h-0">Show {finishedCount} finished</button></>
              )}
              {' · '}Dates are Guam time.
            </span>
            {pageCount > 1 && (
              <span className="flex gap-2">
                <Button type="button" variant="outline" disabled={page <= 1 || bulkBusy} onClick={() => setParam({ page: page - 1 > 1 ? String(page - 1) : null }, false)} aria-label="Previous page">
                  <ChevronLeft aria-hidden="true" className="h-4 w-4" />
                </Button>
                <Button type="button" variant="outline" disabled={page >= pageCount || bulkBusy} onClick={() => setParam({ page: String(page + 1) }, false)} aria-label="Next page">
                  <ChevronRight aria-hidden="true" className="h-4 w-4" />
                </Button>
              </span>
            )}
          </nav>
        </div>
      ) : null}

      {/* Messages and the bar for chosen returns sit at the bottom of the screen, in
          view wherever the change was made, so no row moves when one appears. */}
      <div className="sticky bottom-0 z-30 space-y-2">
        <div aria-live="polite" className={cn('space-y-2 *:shadow-lg', hasMessage && 'pb-3')}>
          {inlineError && (
            <Alert tone="error" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <span>{inlineError.message}</span>
              <span className="flex items-center gap-2">
                {inlineError.returnId && (
                  <Link to={taxReturnPath(inlineError.returnId)} onClick={() => { if (board && inlineError.returnId) openFromBoard({ id: inlineError.returnId }); }} className="inline-flex min-h-11 items-center rounded-full border border-danger-300 bg-white px-3.5 text-sm font-semibold text-danger-800 hover:bg-danger-50">
                    Open return
                  </Link>
                )}
                <Button type="button" variant="ghost" onClick={() => setInlineError(undefined)}>Dismiss</Button>
              </span>
            </Alert>
          )}
          {inlineNotice && <Alert tone="success" role="status">{inlineNotice}</Alert>}
          {live.outOfDate && (
            <Alert className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <span>We couldn’t check for changes, so {board ? 'the Board' : 'this list'} may be out of date. We’ll keep trying.</span>
              <Button type="button" variant="outline" loading={live.checking} onClick={live.checkNow}>Check now</Button>
            </Alert>
          )}
          {live.waiting && !live.outOfDate && (
            <Alert tone="info" className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <span>The {board ? 'Board' : 'list'} changed while you were using it.</span>
              <Button type="button" variant="outline" onClick={live.showLatest}>Show the latest</Button>
            </Alert>
          )}
          {selectionHint && <Alert tone="info" role="status">{selectionHint}</Alert>}
          {bulkReport && (
            <Alert tone={bulkReport.tone} className="space-y-2">
              <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
                <span>{bulkReport.message}</span>
                <span className="flex flex-col gap-2 sm:flex-row">
                  {bulkReport.retryIds && !board && (
                    <Button type="button" variant="outline" disabled={selectionLocked} onClick={() => selectForRetry(bulkReport.retryIds ?? [])}>
                      Select the {bulkReport.retryIds.length} that didn’t change
                    </Button>
                  )}
                  {bulkReport.pendingToken && (
                    <Button type="button" variant="outline" disabled={bulkBusy} onClick={() => { void checkPendingRun(bulkReport.pendingToken ?? '', bulkReport.label ?? 'Change'); }}>
                      Check again
                    </Button>
                  )}
                  {!bulkReport.pendingToken && (
                    <Button type="button" variant="ghost" onClick={() => setBulkReport(undefined)}>Dismiss</Button>
                  )}
                </span>
              </div>
              {bulkReport.failures.length > 0 && (
                <ul aria-label="Returns that couldn’t change" className="max-h-[40dvh] space-y-1 overflow-y-auto text-sm">
                  {bulkReport.failures.slice(0, 20).map((failure) => (
                    <li key={failure.id}>
                      <Link to={taxReturnPath(failure.id)} className="font-semibold underline underline-offset-4">{failure.name}</Link>: {failure.message}
                    </li>
                  ))}
                  {bulkReport.failures.length > 20 && <li>…and {bulkReport.failures.length - 20} more.</li>}
                </ul>
              )}
            </Alert>
          )}
        </div>
        {(selectedCount > 0 || bulkBusy) && !loadError && displayedItems.length > 0 && (
          <TaxReturnsBulkBar
            selectedCount={selectedCount}
            totalMatching={totalMatching}
            pageFullySelected={pageFullySelected}
            allMatching={allMatching}
            busy={bulkBusy}
            disabled={loading || Boolean(unfinishedRun)}
            notice={unfinishedRun ? 'Check on your earlier change before starting another.' : undefined}
            progress={bulkProgress}
            stages={stages}
            people={staffPeople}
            userId={context.user_id}
            onSelectAllMatching={() => setAllMatching(true)}
            onClear={clearSelection}
            onApply={requestBulk}
          />
        )}
      </div>

      <TaxDialog
        open={Boolean(bulkConfirm?.open)}
        onOpenChange={(open) => { if (!open) setBulkConfirm((current) => (current ? { ...current, open: false } : current)); }}
        title={`Change ${selectedCount} ${selectedCount === 1 ? 'return' : 'returns'}?`}
        description={bulkConfirm
          ? `${bulkConfirm.label} on ${allMatching ? `every return matching this list (${totalMatching})` : `the ${selectedCount} selected returns`}. Each return keeps its own rules, so some may not change. You’ll see which ones.`
          : undefined}
        footer={(
          <>
            <Button type="button" variant="ghost" onClick={() => setBulkConfirm((current) => (current ? { ...current, open: false } : current))}>Cancel</Button>
            <Button
              type="button"
              onClick={() => {
                if (!bulkConfirm) return;
                const { action, value, label } = bulkConfirm;
                setBulkConfirm({ ...bulkConfirm, open: false });
                void runBulk(action, value, label);
              }}
            >
              Change {selectedCount}
            </Button>
          </>
        )}
      >
        <p className="text-sm text-neutral-700">Large changes keep running if you stay on this page, and the count updates as they go.</p>
      </TaxDialog>

      <TaxNewReturnDialog
        open={params.get('new') === 'return'}
        stages={stages}
        people={staffPeople}
        clientId={clientId ?? null}
        client={clientId && clientName?.id === clientId ? clientName : undefined}
        onClose={() => setParam({ new: null })}
        onStarted={(started) => navigate(taxReturnPath(started.id), { replace: true })}
      />

      {movePrompt && (
        <TaxRowMoveDialog
          key={movePrompt.turn}
          item={movePrompt.item}
          stage={movePrompt.stage}
          open={movePrompt.open}
          people={staffPeople}
          userId={context.user_id}
          busy={savingRowId !== null}
          onCancel={closeMovePrompt}
          onConfirm={(choices) => { void confirmMove(choices); }}
          onAfterClose={backToPicker}
        />
      )}
    </div>
  );
}

/** Finished returns have no lane: says how many there are, and opens them on the List. */
function FinishedNote({ count, onSee }: { count: number; onSee: () => void }): ReactElement {
  return (
    <p className="text-sm text-neutral-700">
      The Board has open returns only.{' '}
      <button type="button" onClick={onSee} className="inline-flex min-h-11 items-center rounded font-semibold text-primary-800 underline underline-offset-4 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-0 sm:pointer-coarse:min-h-11">
        Show {count} finished on the List
      </button>
    </p>
  );
}
