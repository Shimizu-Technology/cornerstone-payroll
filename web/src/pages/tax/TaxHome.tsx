import { useCallback, useEffect, useMemo, useRef, useState, type ReactElement } from 'react';
import { Link, useNavigate } from 'react-router';
import { ArrowRight, Mail, Plus } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button, ButtonLink } from '@/components/ui/button';
import { Skeleton } from '@/components/ui/skeleton';
import { FilterChipLink, FilterChipRow } from '@/components/tax/FilterChipRow';
import { TaxFindBox } from '@/components/tax/TaxFindBox';
import { TaxNewReturnDialog } from '@/components/tax/TaxNewReturnDialog';
import { useTaxPractice } from '@/components/tax/TaxPracticeContext';
import { TaxLogLetterDialog } from '@/components/tax/TaxLogLetterDialog';
import { TaxWhosIn } from '@/components/tax/TaxWhosIn';
import { useCompany } from '@/contexts/CompanyContext';
import { useHeld } from '@/hooks/useHeld';
import { useInUse } from '@/hooks/useInUse';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { useTaxStaffPeople } from '@/hooks/useTaxStaffPeople';
import { typedClient, type StartDraft } from '@/lib/tax-new-return';
import {
  boardDateLabel, guamDueLabel, guamToday, letterLine, letterSubject, readTaxSession, returnTitle, skippedReturnsKey, TAX_DAILY_TASKS_PATH,
  TAX_LETTERS_PATH, TAX_RETURNS_PATH, taxClientPath, taxReturnPath, validationMessage, writeTaxSession,
} from '@/lib/tax-practice';
import { cn, formatGuamDate } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxHomeData, type TaxHomeStage, type TaxNextUpItem, type TaxReturnSummary, type TaxWorkflowStage } from '@/services/tax-practice';
import { taxPortalAccessApi, type TaxPortalShareRequest } from '@/services/tax-portal-access';
import { taxWorkApi, type DailyTask, type DailyTaskStatus } from '@/services/tax-practice-work';
import { getFirmWhosWorking, type WhosWorkingBoardData } from '@/services/timekeeping-today';

/** How often the page reads itself again while it's open in front of someone. */
const REFRESH_MS = 60_000;
/** Who's in is read with every third refresh: it changes less, and the page's own work comes first. */
const WHOS_IN_EVERY = 3;
const MAX_SKIPPED = 200;
const INVITES_SHOWN = 6;
const NO_TASKS: DailyTask[] = [];
const LOAD_FAILED = 'Your work couldn’t be loaded. Check your connection and try again. You can still look for a client above.';
const STAGE_LABELS: Record<TaxHomeStage['kind'], string> = { sign: 'Ready to sign', file: 'To file', pickup: 'Ready for pickup' };

function readSkipped(key: string): number[] {
  try {
    const stored: unknown = JSON.parse(readTaxSession(key) ?? '[]');
    return Array.isArray(stored) ? stored.filter((id): id is number => Number.isInteger(id) && id > 0).slice(-MAX_SKIPPED) : [];
  } catch {
    return [];
  }
}

/** The firm's stage by what it is; its own name when it has more than one of a kind. */
function stageLabel(stage: TaxHomeStage, stages: TaxHomeStage[]): string {
  return stages.filter((other) => other.kind === stage.kind).length > 1 ? stage.name : STAGE_LABELS[stage.kind];
}

const isLetter = (item: TaxNextUpItem) => item.return.return_type === 'notice';

/** What it is, for the line above the name: "2026 Individual · Form 1040", or "Letter CP2000 · IRS · Proposed changes". */
function whatItIs(item: TaxNextUpItem): string {
  return isLetter(item) ? letterLine(item.return) : returnTitle(item.return);
}

function DueText({ item }: { item: TaxNextUpItem }): ReactElement | null {
  const { due_on: due, late } = item.return;
  if (late) return <> · <span className="font-semibold text-danger-700">{isLetter(item) ? 'Late, answer was due' : 'Late, was due'} {guamDueLabel(due)}</span></>;
  // The letter's own next step already says when to answer by.
  if (!due || item.return.next_step?.key === 'letter') return null;
  return <> · {isLetter(item) ? 'Answer by' : 'Due'} {guamDueLabel(due)}</>;
}

function thenText(item: TaxNextUpItem): string {
  const { due_on: due, late, next_step: step } = item.return;
  const subject = isLetter(item) ? letterSubject(item.return) : null;
  const about = subject ? ` (${subject})` : '';
  if (step?.key === 'letter' && due && !late) return `letter to answer by ${guamDueLabel(due)}${about}`;
  const text = step?.text ?? 'Open it';
  return `${late ? 'late. ' : ''}${isLetter(item) ? `Letter${about}: ` : ''}${text}`;
}

interface NextUpProps {
  items: TaxNextUpItem[];
  total: number;
  skipped: number;
  /** No return of any kind at the firm yet. */
  firstDay: boolean;
  held: boolean;
  onShowLatest: () => void;
  onSkip: (id: number) => void;
  onUnskip: () => void;
}

/** The one to open now, and the three after it, as the server put them in order. */
function NextUp({ items, total, skipped, firstDay, held, onShowLatest, onSkip, onUnskip }: NextUpProps): ReactElement {
  const [first, ...rest] = items;
  return (
    <section aria-labelledby="tax-home-next-title">
      <div className="flex flex-wrap items-baseline justify-between gap-x-3">
        <h2 id="tax-home-next-title" className="text-lg font-bold text-neutral-950">Your next one</h2>
        {total > 0 && <p className="text-sm text-neutral-600">{total} {total === 1 ? 'thing' : 'things'} to do</p>}
      </div>
      <div className="mt-2 rounded-2xl border border-neutral-200 bg-white p-4 sm:px-5">
        {/* One live region for both, so a change from one to the other is read out too. */}
        <div aria-live="polite">
          {first ? (
            <>
              <p className="text-sm text-neutral-700">
                {first.new_paper && <><Badge variant="info">New paper</Badge>{' '}</>}
                <span className="font-semibold">{whatItIs(first)}</span>
                <DueText item={first} />
              </p>
              <h3 className="mt-0.5 font-display text-2xl font-extrabold leading-tight tracking-tight text-neutral-950 wrap-anywhere">{first.return.client_display_name ?? 'Tax client'}</h3>
              <p className="mt-1 text-base wrap-anywhere text-neutral-950">
                {first.return.next_step?.text}{first.return.next_step?.text && !/[.!?]$/.test(first.return.next_step.text) ? '.' : ''}{' '}
                {first.return.next_step?.detail && <span className="text-neutral-600">{first.return.next_step.detail}</span>}
              </p>
            </>
          ) : (
            <p className="text-sm text-neutral-700">
              {skipped > 0
                ? `You’ve skipped everything that was waiting for you (${skipped}).`
                : firstDay ? 'No returns yet. Look for a client above, or choose Someone new to start the first one.' : 'Nothing is waiting for you right now.'}
            </p>
          )}
        </div>
        {first && (
          <div className="mt-3 flex flex-col gap-1 sm:flex-row sm:items-center sm:gap-2">
            <ButtonLink to={taxReturnPath(first.return.id)}>
              <ArrowRight aria-hidden="true" className="mr-2 h-4 w-4" />Open it
            </ButtonLink>
            <Button type="button" variant="ghost" onClick={() => onSkip(first.return.id)}>Skip for now</Button>
          </div>
        )}
      </div>
      {rest.length > 0 && (
        <ul aria-label="After that" className="divide-y divide-neutral-200 border-b border-neutral-200">
          {rest.map((item) => (
            <li key={item.return.id}>
              <Link to={taxReturnPath(item.return.id)} className="flex min-h-11 items-center px-4 py-2 text-sm text-neutral-700 hover:bg-white focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary-300 sm:px-5">
                <span className="min-w-0 wrap-anywhere">
                  Then: <span className="font-semibold text-neutral-950">{item.return.client_display_name ?? 'Tax client'}</span>, {thenText(item)}
                  {item.new_paper && <>{' '}<Badge variant="info">New paper</Badge></>}
                </span>
              </Link>
            </li>
          ))}
        </ul>
      )}
      {(skipped > 0 || held) && (
        <p className="mt-1 flex flex-wrap items-center gap-x-4 text-sm text-neutral-700">
          {skipped > 0 && (
            <span>{skipped} skipped. <button type="button" onClick={onUnskip} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Show {skipped === 1 ? 'it' : 'them'} again</button></span>
          )}
          {held && (
            <span>This changed while you were here. <button type="button" onClick={onShowLatest} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Show the latest</button></span>
          )}
        </p>
      )}
    </section>
  );
}

interface TodaysTasksProps {
  today: string;
  tasks: DailyTask[];
  /** How many they have today, when that's more than fits here. */
  total: number;
  saving: ReadonlySet<number>;
  failure?: string;
  held: boolean;
  onShowLatest: () => void;
  onToggle: (task: DailyTask) => void;
}

/** My tasks for today, ticked off where they are. Done ones stay, so a slip can be undone. */
function TodaysTasks({ today, tasks, total, saving, failure, held, onShowLatest, onToggle }: TodaysTasksProps): ReactElement {
  return (
    <section aria-labelledby="tax-home-tasks-title" className="min-w-0 rounded-2xl border border-neutral-200 bg-white p-4">
      <div className="flex items-center justify-between gap-3">
        <h2 id="tax-home-tasks-title" className="text-base font-bold text-neutral-950">Today’s tasks</h2>
        <Link to={TAX_DAILY_TASKS_PATH} className="-my-2.5 inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline-offset-4 hover:underline">Everyone’s</Link>
      </div>
      {failure && <Alert tone="error" className="mt-2">{failure}</Alert>}
      {tasks.length === 0 ? (
        <p className="mt-2 text-sm text-neutral-700">No tasks for you today.</p>
      ) : (
        <ul aria-label="Today’s tasks" className="mt-1 divide-y divide-neutral-200">
          {tasks.map((task) => {
            const href = task.tax_return_id ? taxReturnPath(task.tax_return_id) : task.tax_client_id ? taxClientPath(task.tax_client_id) : undefined;
            const late = !task.done && task.due_on !== null && task.due_on < today;
            return (
              <li key={task.id} className="flex min-h-11 items-center justify-between gap-2">
                <label className="flex min-h-11 min-w-0 flex-1 cursor-pointer items-center gap-3 py-2 text-sm">
                  <input
                    type="checkbox"
                    className="h-[1.125rem] w-[1.125rem] shrink-0 cursor-pointer rounded border-neutral-400 text-primary-700 focus-visible:ring-2 focus-visible:ring-primary-300"
                    checked={task.done}
                    aria-busy={saving.has(task.id) || undefined}
                    onChange={() => onToggle(task)}
                  />
                  <span className={cn('min-w-0 wrap-anywhere', task.done ? 'text-neutral-600 line-through' : 'text-neutral-950')}>
                    {task.title}
                    {late && <> <span className="font-semibold text-danger-700">Late</span></>}
                  </span>
                </label>
                {href && (
                  <Link to={href} aria-label={`${task.tax_return_id ? 'Open return' : 'Open client'} for ${task.title}`} className="inline-flex min-h-11 shrink-0 items-center text-sm font-semibold text-primary-800 underline-offset-4 hover:underline">
                    {task.tax_return_id ? 'Open return' : 'Open client'}
                  </Link>
                )}
              </li>
            );
          })}
        </ul>
      )}
      {total > tasks.length && (
        <p className="mt-1 text-sm text-neutral-700">
          Showing {tasks.length} of your {total} tasks. The rest are in <Link to={TAX_DAILY_TASKS_PATH} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Daily tasks</Link>.
        </p>
      )}
      {held && (
        <p className="mt-1 text-sm text-neutral-700">
          Your tasks changed. <button type="button" onClick={onShowLatest} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">Show the latest</button>
        </p>
      )}
    </section>
  );
}

/** People clients asked to share with, waiting for an invitation. */
function PeopleToInvite({ requests, canInvite }: { requests: TaxPortalShareRequest[]; canInvite: boolean }): ReactElement {
  return (
    <section aria-labelledby="tax-home-share-title" className="rounded-2xl border border-warning-200 bg-warning-50/60 p-4">
      <div className="flex items-center gap-2">
        <h2 id="tax-home-share-title" className="text-base font-bold text-neutral-950">People to invite</h2>
        <Badge variant="warning">{requests.length}</Badge>
      </div>
      <p className="mt-1 text-sm text-neutral-700">These clients signed a form asking you to let someone see their returns.{canInvite ? '' : ' A Tax admin sends the invitation.'}</p>
      <ul aria-label="People to invite" className="mt-3 divide-y divide-warning-200">
        {requests.slice(0, INVITES_SHOWN).map((item) => (
          <li key={item.id} className="flex flex-col gap-2 py-3 first:pt-1 last:pb-0 sm:flex-row sm:items-center sm:justify-between">
            <div className="min-w-0">
              <p className="break-words font-semibold text-neutral-950">{item.client_name} wants to share with {item.person_name}</p>
              <p className="text-xs text-neutral-700">Signed {formatGuamDate(item.requested_at)}</p>
            </div>
            <ButtonLink variant="outline" wrap to={taxClientPath(item.tax_client_id, canInvite ? 'portal' : 'consents')}>
              {canInvite ? `Invite ${item.person_name}` : 'See the signed form'}
            </ButtonLink>
          </li>
        ))}
      </ul>
      {requests.length > INVITES_SHOWN && <p className="mt-3 text-sm text-neutral-700">Showing the first {INVITES_SHOWN} of {requests.length}. More appear as you finish these.</p>}
    </section>
  );
}

/** Whether a refresh was refused, not just lost: what's on screen may no longer be theirs to see. */
const refused = (error: unknown) => error instanceof ApiError && [401, 403, 404].includes(error.status);

/**
 * Tax Home: who someone is helping, how much is where, what to open next,
 * their tasks for today and who's in. Everything but Who's in comes in one
 * read, which the page repeats by itself while it's in front of someone.
 */
export function TaxHome(): ReactElement {
  const context = useTaxPractice();
  const navigate = useNavigate();
  const { companies } = useCompany();
  const skippedKey = skippedReturnsKey(context);
  // fresh: it came from opening the page or from something this person did, so it may move what they're using.
  const [home, setHome] = useState<{ data: TaxHomeData; fresh: boolean }>();
  const [skipped, setSkipped] = useState<number[]>(() => readSkipped(skippedKey));
  const skippedRef = useRef(skipped);
  const [loadError, setLoadError] = useState<string>();
  const [outOfDate, setOutOfDate] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [stages, setStages] = useState<TaxWorkflowStage[]>([]);
  const [shareRequests, setShareRequests] = useState<TaxPortalShareRequest[]>([]);
  const [canInvite, setCanInvite] = useState(false);
  const [dialog, setDialog] = useState<'new' | 'letter'>();
  const [letterSaved, setLetterSaved] = useState<{ text: string; link: string; href: string }>();
  const [typed, setTyped] = useState<Partial<StartDraft>>();
  const [savingTasks, setSavingTasks] = useState<ReadonlySet<number>>(new Set());
  // Set before any await, so a double press can't save twice before the page draws again.
  const savingRef = useRef(new Set<number>());
  // Ticks made here, shown over whatever list is on screen until the server's own answer has them.
  const [ticked, setTicked] = useState<ReadonlyMap<number, DailyTask>>(new Map());
  const [taskFailure, setTaskFailure] = useState<string>();
  // What each ticked task was before, to put it back.
  const taskBefore = useRef(new Map<number, DailyTaskStatus>());
  // Goes up with each change made here, so an answer that began before it never undoes it.
  const changes = useRef(0);
  // Goes up with each answer shown, so a read that failed late never takes a newer one away.
  const answers = useRef(0);
  const shown = useRef(false);
  // Opening the page and reading it again after a change share this: only the newest of them counts.
  const request = useRef<AbortController>(undefined);
  const newRequest = useCallback((): AbortSignal => {
    request.current?.abort();
    request.current = new AbortController();
    return request.current.signal;
  }, []);
  const nextRef = useRef<HTMLDivElement>(null);
  const tasksRef = useRef<HTMLDivElement>(null);

  const load = useCallback(async (signal: AbortSignal, { refresh, fresh }: { refresh: boolean; fresh: boolean }) => {
    const started = changes.current;
    const data = await taxPracticeApi.getHome({ skip: skippedRef.current, refresh }, signal);
    if (signal.aborted || changes.current !== started) return;
    answers.current += 1;
    shown.current = true;
    setHome({ data, fresh });
    setTicked((current) => new Map([...current].filter(([id]) => savingRef.current.has(id) || !data.tasks.some((task) => task.id === id))));
    setOutOfDate(false);
    setLoadError(undefined);
  }, []);

  useEffect(() => {
    const signal = newRequest();
    const started = answers.current;
    setLoadError(undefined);
    load(signal, { refresh: false, fresh: true }).catch(() => {
      if (signal.aborted || answers.current !== started) return;
      shown.current = false;
      setHome(undefined);
      setLoadError(LOAD_FAILED);
    });
    return () => request.current?.abort();
  }, [load, newRequest, attempt]);

  useEffect(() => {
    const controller = new AbortController();
    taxPracticeApi.listWorkflowStages(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setStages(next); })
      .catch(() => undefined);
    return () => controller.abort();
  }, []);

  // A failure here never hides the rest of the page; each client's Portal access lists them too.
  useEffect(() => {
    const controller = new AbortController();
    taxPortalAccessApi.shareRequests(undefined, controller.signal)
      .then((response) => {
        if (controller.signal.aborted) return;
        setShareRequests(response.share_requests ?? []);
        setCanInvite(response.can_invite === true);
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [attempt]);

  // Who's in: the firm's own company, for the people Payroll already shows it to, when its clock is on.
  const firmCompanyId = companies.find((company) => (
    company.timekeeping_practice_company === true && company.phone_clock_on === true && company.organization_id === context.organization_id
  ))?.id;
  const [whosIn, setWhosIn] = useState<{ companyId: number; board: WhosWorkingBoardData | null; stale: boolean }>();
  const whosInRequest = useRef<AbortController>(undefined);
  const loadWhosIn = useCallback(async (companyId: number) => {
    // Only the newest request counts, so a slow earlier one never replaces its answer.
    whosInRequest.current?.abort();
    const controller = new AbortController();
    whosInRequest.current = controller;
    const { signal } = controller;
    try {
      const board = await getFirmWhosWorking(companyId, signal);
      if (signal.aborted) return;
      const allowed = Array.isArray(board?.working) && (board.whole_team === true || board.review_groups_assigned !== false);
      setWhosIn({ companyId, board: allowed ? board : null, stale: false });
    } catch (error) {
      if (signal.aborted) return;
      // Refused or switched off: no card. Anything else keeps the last answer, if there is one, and says so.
      setWhosIn((current) => {
        if (refused(error)) return { companyId, board: null, stale: false };
        return { companyId, board: current?.companyId === companyId ? current.board : null, stale: true };
      });
    }
  }, []);
  const refreshes = useRef(0);
  useEffect(() => {
    if (!firmCompanyId) return;
    refreshes.current = 0;
    void loadWhosIn(firmCompanyId);
    return () => whosInRequest.current?.abort();
  }, [firmCompanyId, loadWhosIn, attempt]);
  const whosInBoard = firmCompanyId && whosIn?.companyId === firmCompanyId ? whosIn.board : null;
  // It has never loaded, and nothing said this person may not see it: ask again at each refresh.
  const whosInMissed = whosIn?.companyId === firmCompanyId && whosIn?.stale === true && whosIn.board === null;

  const live = useLiveRefresh({
    intervalMs: REFRESH_MS,
    enabled: home !== undefined,
    paused: dialog !== undefined || savingTasks.size > 0,
    onRefresh: async (signal) => {
      refreshes.current += 1;
      // Beside the page's own read, never instead of it or in its way.
      if (firmCompanyId && (whosInMissed || (whosInBoard && refreshes.current % WHOS_IN_EVERY === 0))) void loadWhosIn(firmCompanyId);
      const started = changes.current;
      try {
        await load(signal, { refresh: true, fresh: false });
      } catch (error) {
        // After a change made here the page is read again by itself: this older read says nothing about it.
        if (refused(error) || changes.current === started) throw error;
      }
    },
    onError: (error) => {
      if (refused(error)) setAttempt((value) => value + 1);
      else setOutOfDate(true);
    },
  });

  const data = home?.data;
  const nextInUse = useInUse(nextRef, data !== undefined);
  const tasksInUse = useInUse(tasksRef, data !== undefined);
  const items = useMemo(() => (data?.next_up.items ?? []).filter((item) => !skipped.includes(item.return.id)), [data, skipped]);
  // What the server already left out, plus any skipped since it answered.
  const skippedCount = (data?.next_up.skipped ?? 0) + (data?.next_up.items.length ?? 0) - items.length;
  const waiting = useMemo(() => ({ items, total: data?.next_up.total ?? 0, skipped: skippedCount }), [items, data, skippedCount]);
  const next = useHeld(waiting, items.map((item) => item.return.id).join(','), nextInUse && home?.fresh === false);
  const myTasks = data?.tasks ?? NO_TASKS;
  // How many there are in all is held with the list it counts.
  const waitingTasks = useMemo(() => ({ list: myTasks, total: data?.task_total ?? myTasks.length }), [myTasks, data]);
  const tasks = useHeld(waitingTasks, myTasks.map((task) => task.id).join(','), tasksInUse && home?.fresh === false);

  // Held rows keep their order, but each shows its newest state: a tick made here, then the server's latest.
  const shownTasks = useMemo(() => {
    const newest = new Map(myTasks.map((task) => [task.id, task]));
    return tasks.shown.list.map((task) => ticked.get(task.id) ?? newest.get(task.id) ?? task);
  }, [tasks.shown, myTasks, ticked]);

  const staffPeople = useTaxStaffPeople(context, { skipReturnsFetch: true });

  /** Reads the page again after a change made here, in place, whatever it was waiting to show. */
  function reload(): void {
    changes.current += 1;
    const signal = newRequest();
    load(signal, { refresh: false, fresh: true }).catch((error: unknown) => {
      if (signal.aborted) return;
      if (refused(error)) setAttempt((value) => value + 1);
      else if (shown.current) setOutOfDate(true);
      else setLoadError(LOAD_FAILED);
    });
  }

  function keepSkipped(ids: number[]): void {
    const kept = ids.slice(-MAX_SKIPPED);
    writeTaxSession(skippedKey, kept.length > 0 ? JSON.stringify(kept) : null);
    skippedRef.current = kept;
    setSkipped(kept);
    // The ones after it show now; the server fills in the last place.
    setHome((current) => (current ? { ...current, fresh: true } : current));
    reload();
  }

  function showSavedLetter(letter: TaxReturnSummary, withFile: boolean): void {
    const subject = letterSubject(letter);
    setDialog(undefined);
    setLetterSaved({
      text: `${withFile ? 'Letter and its file' : 'Letter'} saved for ${letter.client_display_name ?? 'the client'}${subject ? `: ${subject}` : ''}.`,
      link: 'Open it', href: taxReturnPath(letter.id, withFile ? 'documents' : undefined),
    });
    reload();
  }

  function closeLetter(saved: boolean): void {
    setDialog(undefined);
    if (!saved) return;
    setLetterSaved({ text: 'The letter was saved. To add its file or change it, open it from Letters.', link: 'Open Letters', href: TAX_LETTERS_PATH });
    reload();
  }

  async function toggleTask(task: DailyTask): Promise<void> {
    if (savingRef.current.has(task.id)) return;
    savingRef.current.add(task.id);
    const status: DailyTaskStatus = task.done ? taskBefore.current.get(task.id) ?? 'not_started' : 'completed';
    if (!task.done) taskBefore.current.set(task.id, task.status);
    const show = (changed: DailyTask) => setTicked((current) => new Map(current).set(changed.id, changed));
    changes.current += 1;
    setTaskFailure(undefined);
    setSavingTasks((current) => new Set(current).add(task.id));
    show({ ...task, status, done: !task.done });
    try {
      const saved = await taxWorkApi.updateDailyTask(task.id, { status });
      show({ ...task, ...saved });
    } catch (error) {
      show(task);
      setTaskFailure(error instanceof ApiError && error.status > 0 && error.status < 500
        ? `“${task.title}” wasn’t changed. ${validationMessage(error, 'Open Daily tasks to see it')}`.replace(/\.?$/, '.')
        : `We couldn’t tell whether “${task.title}” was saved. Check your connection and try again.`);
    } finally {
      changes.current += 1;
      savingRef.current.delete(task.id);
      setSavingTasks((current) => {
        const left = new Set(current);
        left.delete(task.id);
        return left;
      });
    }
  }

  function startSomeoneNew(text: string): void {
    const start = typedClient(text);
    setTyped(Object.keys(start).length > 0 ? start : undefined);
    setDialog('new');
  }

  const counts = data?.counts;
  return (
    <div className="mx-auto max-w-[53.75rem] space-y-6">
      <div>
        <h1 className="mb-3 font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Who are you helping?</h1>
        <TaxFindBox onSomeoneNew={startSomeoneNew} />
        <div className="mt-3 flex flex-wrap gap-2">
          <Button type="button" variant="outline" onClick={() => startSomeoneNew('')}>
            <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Someone new
          </Button>
          <Button type="button" variant="outline" onClick={() => { setLetterSaved(undefined); setDialog('letter'); }}>
            <Mail aria-hidden="true" className="mr-2 h-4 w-4" />A letter came in
          </Button>
        </div>
        {/* Always here, so a screen reader hears it. */}
        <div role="status">
          {letterSaved && (
            <Alert tone="success" className="mt-3 flex flex-wrap items-center justify-between gap-x-3">
              <span className="min-w-0 wrap-anywhere">{letterSaved.text}</span>
              <Link to={letterSaved.href} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-4">{letterSaved.link}</Link>
            </Alert>
          )}
        </div>
      </div>

      {loadError ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{loadError}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !data || !counts ? (
        <div className="space-y-6" role="status" aria-label="Loading Tax Home">
          <Skeleton className="h-11 w-full rounded-full" />
          <Skeleton className="h-44 w-full rounded-2xl" />
          <Skeleton className="h-36 w-full rounded-2xl" />
        </div>
      ) : (
        <>
          <div>
            <FilterChipRow ariaLabel="Jump to returns" onPage>
              <FilterChipLink label="Late" count={counts.late} danger={counts.late > 0} to={`${TAX_RETURNS_PATH}?due=late`} />
              {counts.waiting_for_my_review > 0 && (
                <FilterChipLink label="Waiting for my review" count={counts.waiting_for_my_review} to={`${TAX_RETURNS_PATH}?review=me`} />
              )}
              <FilterChipLink label="Mine" count={counts.mine} to={`${TAX_RETURNS_PATH}?assigned=me`} />
              {data.stages.map((stage) => (
                <FilterChipLink key={stage.stage_id} label={stageLabel(stage, data.stages)} count={stage.count} to={`${TAX_RETURNS_PATH}?stage=${stage.stage_id}`} />
              ))}
            </FilterChipRow>
            <ul aria-label="More returns to look at" className="mt-1 flex flex-wrap gap-x-5 text-sm text-neutral-700">
              {[
                { text: `${counts.due_soon} due in 7 days`, search: 'due=week' },
                // A server from before this count leaves it out.
                ...(counts.due_thirty_days === undefined ? [] : [{ text: `${counts.due_thirty_days} due in 30 days`, search: 'due=month' }]),
                { text: `${counts.nobody} with no one assigned`, search: 'assigned=none' },
                { text: `${counts.unpaid} with an unpaid balance`, search: 'balance=unpaid&state=all' },
              ].map(({ text, search }) => (
                <li key={search}>
                  <Link to={`${TAX_RETURNS_PATH}?${search}`} className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline-offset-4 hover:underline sm:min-h-8 sm:pointer-coarse:min-h-11">{text}</Link>
                </li>
              ))}
            </ul>
          </div>

          {outOfDate && (
            <Alert className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
              <span>This page couldn’t check for changes, so it may be out of date. We’ll keep trying.</span>
              <Button type="button" variant="outline" loading={live.isRefreshing} onClick={() => { void live.refreshNow(); }}>Check now</Button>
            </Alert>
          )}

          <div ref={nextRef} tabIndex={-1} className="outline-none">
            <NextUp
              items={next.shown.items}
              total={next.shown.total}
              skipped={next.shown.skipped}
              firstDay={counts.total === 0}
              held={next.held}
              onShowLatest={() => { next.showLatest(); nextRef.current?.focus(); }}
              onSkip={(id) => keepSkipped([...skipped, id])}
              onUnskip={() => { keepSkipped([]); nextRef.current?.focus(); }}
            />
          </div>

          <div className={cn('grid items-start gap-4', whosInBoard && 'md:grid-cols-2')}>
            <div ref={tasksRef} tabIndex={-1} className="min-w-0 outline-none">
              <TodaysTasks
                today={data.today}
                tasks={shownTasks}
                total={tasks.shown.total}
                saving={savingTasks}
                failure={taskFailure}
                held={tasks.held}
                onShowLatest={() => { tasks.showLatest(); tasksRef.current?.focus(); }}
                onToggle={(task) => { void toggleTask(task); }}
              />
            </div>
            {whosInBoard && <TaxWhosIn board={whosInBoard} stale={whosIn?.stale === true} />}
          </div>

          {shareRequests.length > 0 && <PeopleToInvite requests={shareRequests} canInvite={canInvite} />}
        </>
      )}

      <p className="text-xs text-neutral-600">{boardDateLabel(data?.today ?? guamToday())}. Dates and times are Guam time.</p>

      <TaxNewReturnDialog
        open={dialog === 'new'}
        stages={stages}
        people={staffPeople}
        typed={typed}
        onClose={() => setDialog(undefined)}
        onStarted={(started) => navigate(taxReturnPath(started.id))}
      />
      <TaxLogLetterDialog
        open={dialog === 'letter'}
        onClose={closeLetter}
        onSaved={(letter, withFile, open) => { if (open) navigate(taxReturnPath(letter.id)); else showSavedLetter(letter, withFile); }}
      />
    </div>
  );
}
