import { sentenceStart } from '@/lib/firmName';
// Home and Pay: the latest check, the list by year, and the stub.
// Desktop (1024px+): Pay is the list on the left and the stub on the right,
// with Older and Newer. Phone: Pay opens directly on the full list by year,
// with the latest stub on top; a stub opens as its own screen.
import { lazy, Suspense, useCallback, useContext, useEffect, useMemo, useState, type ReactElement, type ReactNode } from 'react';
import { ArrowLeft, ArrowRight, Banknote, CalendarDays, ChevronLeft, ChevronRight, Download, FileText, House, Mail } from 'lucide-react';
import { Link, useLocation, useNavigate, useParams } from 'react-router';
import { formatDateRange } from '@/lib/display-date';
import { formatGuamDateTime } from '@/lib/utils';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError } from './api';
import { askManager } from './brand';
import type { AmountLine, EarlierVersion, EmployeeContextInfo, EarningLine, StatementDetail, StatementPage, StatementSummary, TaxLine } from './contracts';
import { usePayrollFirmName, EmployeeSessionContext, useBrand, useHideAmounts, useReadySession } from './contexts';
import { savePdf, useDownload } from './download';
import { guamDate } from './kiosk-pin';
import { emailOwnStatement, statementEmailProblem } from './statement-email';
import { focusHeadingOnNextScreen } from './focus';
import {
  comparisonLine, daysUntilLabel, formatHours, formatMoney, longDate, paymentLine, paymentStatus, pdfDownloadLabel, shortDate, splitCurrencySegments, stubHoursLabel, weekdayDate,
} from './format';
import { today } from './config';
import { Amount, HideAmountsToggle } from './HideAmounts';
import { JobLine } from './job';
import { DeliveryNotice } from './deliveryNotice';
import { DeliveryHomeCards, PayStubDeliveryChoice } from './paperless';
import { W9RequestCard } from './w9Card';
import { Card, Chip, EmpButton, EmpButtonLink, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData, type DataState } from './useEmployeeData';
import { useMediaQuery } from './useMediaQuery';

const WIDE_QUERY = '(min-width: 1024px)';
const NARROW_QUERY = '(max-width: 1023.98px)';
/** Below 600px the stub tables hide their This year column (employee.css). */
const PHONE_QUERY = '(max-width: 599.98px)';

/** A 1099 contractor (context worker_type). Safe outside a session, where it is false. */
function useContractor(): boolean {
  const session = useContext(EmployeeSessionContext);
  return session?.state.status === 'ready' && session.state.info.workerType === '1099';
}

/** Contractors are paid with nothing withheld, so "before taxes" would mislead them. */
function GrossLabel(): ReactElement {
  return useContractor()
    ? <>Total pay <span className="emp-term">(gross)</span></>
    : <>Pay before taxes <span className="emp-term">(gross)</span></>;
}

/** On a contractor's pay screens: their pay has no taxes taken out (the 1099-NEC comes later). */
function ContractorTaxNote(): ReactElement | null {
  if (!useContractor()) return null;
  return <p className="emp-hint" data-testid="contractor-tax-note">No taxes are withheld from contractor payments.</p>;
}

function Money({ value, fallback = '—' }: { value: string | null | undefined; fallback?: string }): ReactElement {
  const formatted = formatMoney(value);
  if (!formatted) return <span>{fallback}</span>;
  return <Amount>{formatted}</Amount>;
}

// ---------- Data ----------

type MoreState = 'idle' | 'working' | 'failed' | 'offline' | 'network' | 'employee_app_unavailable';

interface Statements {
  state: DataState<StatementPage>;
  reload: () => void;
  more: MoreState;
  /** Loads the next page onto the list, or null when there isn't one (or it's loading). */
  showMore: (() => void) | null;
}

/**
 * One year of checks (or the newest page across years when `year` is null).
 * "Show more" adds the next page to the year's list in session memory, so the
 * rows already shown stay while it loads, and are all still there after
 * opening a stub and coming back.
 */
function useStatements(year: number | null): Statements {
  const { api, state: session, reportError } = useReadySession();
  const linkId = session.link.id;
  const { state, reload, update } = useEmployeeData<StatementPage>(
    `statements:${year ?? 'latest'}`,
    (client, id, signal) => client.statements(id, { year, page: 1 }, signal),
  );
  const [more, setMore] = useState<{ year: number | null; state: MoreState }>({ year, state: 'idle' });
  const moreState = more.year === year ? more.state : 'idle';
  const loaded = state.status === 'ready' ? state.data : null;
  const nextPage = loaded?.nextPage ?? null;
  const showMore = loaded && nextPage && moreState !== 'working' ? (): void => {
    setMore({ year, state: 'working' });
    api.statements(linkId, { year, page: nextPage }).then((next) => {
      const known = new Set(loaded.statements.map((s) => s.id));
      update({
        statements: [...loaded.statements, ...next.statements.filter((s) => !known.has(s.id))],
        years: loaded.years.length ? loaded.years : next.years,
        nextPage: next.nextPage,
      });
      setMore({ year, state: 'idle' });
    }, (error: unknown) => {
      if (isSessionError(error)) reportError(error);
      else {
        const nextMore: MoreState = error instanceof EmployeeApiError && error.kind === 'offline' ? 'offline'
          : error instanceof EmployeeApiError && error.kind === 'network' ? 'network'
            : error instanceof EmployeeApiError && error.kind === 'employee_app_unavailable' ? 'employee_app_unavailable'
              : 'failed';
        setMore({ year, state: nextMore });
      }
    });
  } : null;
  return { state, reload, more: moreState, showMore };
}

function useStatement(id: string | null): { state: DataState<StatementDetail | null>; reload: () => void } {
  return useEmployeeData<StatementDetail | null>(id ? `statement:${id}` : null, async (api, linkId, signal) => {
    try {
      return await api.statement(linkId, id!, signal);
    } catch (error) {
      if (error instanceof EmployeeApiError && error.kind === 'resource_not_found') return null;
      throw error;
    }
  });
}

/** Payroll checks first, then "From QuickBooks records": the order the list shows and Older/Newer walk. */
function inListOrder(statements: StatementSummary[]): StatementSummary[] {
  return [...statements.filter((s) => s.source === 'payroll'), ...statements.filter((s) => s.source === 'quickbooks')];
}

/** ?year=2025 from the address, or null. */
function yearParam(search: string): number | null {
  const year = Number(new URLSearchParams(search).get('year'));
  return Number.isInteger(year) && year > 1900 && year < 3000 ? year : null;
}

// ---------- Pieces ----------

function PaidLine({ statement }: { statement: StatementSummary }): ReactElement {
  const status = paymentStatus(statement.payment);
  const method = paymentLine(statement.payment);
  return (
    <p className="flex flex-wrap items-center gap-x-2 gap-y-1 text-neutral-700">
      <span>{statement.withdrawn || status?.label === 'Voided' ? `Pay date ${longDate(statement.payDate)}` : `Paid ${longDate(statement.payDate)}`}</span>
      {method && <><span aria-hidden="true">·</span><span>{method}</span></>}
      {status && status.label !== 'Paid' && <Chip tone={status.tone}>{status.label}</Chip>}
      {statement.corrected && <Chip tone="warn">Corrected</Chip>}
    </p>
  );
}

function MaskedText({ text }: { text: string }): ReactElement {
  const segments = splitCurrencySegments(text);
  if (segments.length === 1 && !segments[0].isMoney) return <>{text}</>;
  return (
    <>
      {segments.map((segment, index) => (
        segment.isMoney ? <Amount key={index}>{segment.text}</Amount> : <span key={index}>{segment.text}</span>
      ))}
    </>
  );
}

function Comparison({ statement, statements }: { statement: StatementSummary; statements: StatementSummary[] }): ReactElement | null {
  const { hidden } = useHideAmounts();
  // While amounts are masked, keep the hours comparison visible and hide only the money part.
  const line = comparisonLine(statement, statements, { hideMoney: hidden });
  if (!line) return null;
  return <p className="emp-compare">{line}</p>;
}

function StatementRow({ statement, selected, to, onSelect }: { statement: StatementSummary; selected?: boolean; to: string; onSelect?: () => void }): ReactElement {
  const hours = stubHoursLabel(statement.totalHours, { contractor: useContractor() });
  const period = formatDateRange(statement.periodStart, statement.periodEnd);
  const status = paymentStatus(statement.payment);
  const details = [period, hours].filter(Boolean).join(' · ');
  return (
    <li>
      <Link
        to={to}
        className="emp-row"
        aria-current={selected ? 'page' : undefined}
        onClick={() => { onSelect?.(); focusHeadingOnNextScreen(); }}
      >
        <span className="min-w-0 flex-1">
          <span className="flex flex-wrap items-center gap-2">
            <span className="emp-row-title">{shortDate(statement.payDate)}</span>
            {status?.tone === 'bad' && <Chip tone="bad">{status.label}</Chip>}
            {statement.corrected && <Chip tone="warn">Corrected</Chip>}
          </span>
          {statement.notice && <span className="emp-row-sub">{statement.notice}</span>}
          {details && <span className="emp-row-sub">{details}</span>}
        </span>
        {!statement.withdrawn && <span className="emp-row-amount"><Money value={statement.netPay} /></span>}
        <ChevronRight aria-hidden="true" className="size-5 shrink-0 text-neutral-400" />
      </Link>
    </li>
  );
}

function StatementList({ statements, selectedId, linkTo }: { statements: StatementSummary[]; selectedId?: string | null; linkTo: (s: StatementSummary) => string }): ReactElement {
  const payroll = statements.filter((s) => s.source === 'payroll');
  const quickbooks = statements.filter((s) => s.source === 'quickbooks');
  return (
    <div className="space-y-4">
      {payroll.length > 0 && (
        <ul className="emp-rows" aria-label="Paychecks">
          {payroll.map((s) => <StatementRow key={s.id} statement={s} selected={s.id === selectedId} to={linkTo(s)} />)}
        </ul>
      )}
      {quickbooks.length > 0 && (
        <section aria-labelledby="emp-qb-heading" className="space-y-2">
          <div>
            <h3 id="emp-qb-heading" className="emp-h3">From QuickBooks records</h3>
            <p className="emp-hint">Checks paid before this app started.</p>
          </div>
          <ul className="emp-rows" aria-label="From QuickBooks records">
            {quickbooks.map((s) => <StatementRow key={s.id} statement={s} selected={s.id === selectedId} to={linkTo(s)} />)}
          </ul>
        </section>
      )}
    </div>
  );
}

function NoPayYet(): ReactElement {
  return (
    <Placeholder icon={Banknote} title="No pay stubs yet">
      <p>Your first pay stub will show here after your first payday in this app.</p>
    </Placeholder>
  );
}

/** Pay switched off for this employer, or not built on the API yet: say what will be here. */
function PayComingSoon(): ReactElement {
  return (
    <Placeholder icon={Banknote} title="Your pay stubs will show here">
      <p>Each paycheck will be listed here with its pay stub.</p>
    </Placeholder>
  );
}

// ---------- Home ----------

function LatestPay({ statement, statements }: { statement: StatementSummary; statements: StatementSummary[] }): ReactElement {
  const hours = stubHoursLabel(statement.totalHours, { contractor: useContractor() });
  return (
    <div className="space-y-4">
      <div>
        {statement.withdrawn ? <>
          <p className="emp-label-quiet">{formatDateRange(statement.periodStart, statement.periodEnd)}</p>
          <PaidLine statement={statement} />
          <p role="status">{statement.notice}</p>
        </> : <>
          <p className="emp-label-quiet">Take-home pay <span className="emp-term">(net pay)</span></p>
          <p className="emp-hero-amount"><Money value={statement.netPay} /></p>
          <PaidLine statement={statement} />
          {statement.notice && <p role="status">{statement.notice}</p>}
          {hours && <p className="text-neutral-700">{hours}</p>}
          <Comparison statement={statement} statements={statements} />
          <ContractorTaxNote />
        </>}
      </div>
      <EmpButtonLink to={`/pay/${statement.id}`} block onClick={focusHeadingOnNextScreen}>
        <FileText aria-hidden="true" className="size-6" />
        View pay stub
      </EmpButtonLink>
    </div>
  );
}

function YearSoFar({ latest }: { latest: StatementSummary }): ReactElement {
  const { state, reload } = useStatement(latest.id);
  if (state.status === 'loading') return <SkeletonRows rows={2} label="Loading this year's totals" />;
  if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="this year's totals" />;
  const detail = state.data;
  if (!detail) return <p className="emp-hint">No year-to-date totals are available for this pay stub.</p>;
  return (
    <div className="space-y-2">
      <YearTotals ytdNet={detail.ytdNet} ytdGross={detail.ytdGross} showMissing />
      <p className="emp-hint">{detail.taxYear} through {shortDate(detail.payDate)}</p>
    </div>
  );
}

/**
 * "Paid to you in 2026: $…" over that year's list: the year's total the newest stub prints, a
 * contractor's "Paid this year" or an employee's take-home pay. Nothing when the stub shows a dash.
 */
function PaidToYou({ year, statements }: { year: number; statements: StatementSummary[] }): ReactElement | null {
  const contractor = useContractor();
  const latest = inListOrder(statements).find((statement) => !statement.withdrawn);
  const { state } = useStatement(latest?.id ?? null);
  const detail = latest && state.status === 'ready' ? state.data : null;
  const paid = detail && detail.taxYear === year ? (contractor ? detail.ytdGross : detail.ytdNet) : null;
  // Holds the line's place while it loads, so the list under it doesn't move as someone taps.
  if (latest && state.status === 'loading') return <p aria-hidden="true" className="invisible">Paid to you</p>;
  if (!paid) return null;
  return (
    <p className="text-neutral-800" data-testid="paid-to-you">
      Paid to you in {year}: <strong><Money value={paid} /></strong>{!contractor && <span className="emp-hint"> take-home pay</span>}
    </p>
  );
}

/**
 * Only when this person was paid again this year after this stub: its totals
 * stop here, so they won't match the year's tax form, which counts it all.
 */
function LaterPaydayNote({ later, contractor }: { later: string; contractor: boolean }): ReactElement {
  const year = later.slice(0, 4);
  return (
    <p className="emp-hint">
      These totals stop at this pay stub. Your {year} {contractor ? '1099-NEC' : 'W-2GU'} also counts what you were paid after it, through {shortDate(later)}.
    </p>
  );
}

/**
 * The year's totals as of one stub. A contractor sees one "Paid this year", the same figure the PDF
 * prints under that name (round 1, I1 and I2); an employee sees take-home and pay before taxes.
 */
function YearTotals({ ytdNet, ytdGross, showMissing = false, taxes }: { ytdNet: string | null; ytdGross: string | null; showMissing?: boolean; taxes?: { ytd: string | null } }): ReactElement {
  const contractor = useContractor();
  // Always one row for a contractor, even when the stub has no year totals (a QuickBooks import): review 1, point 6.
  if (contractor) {
    return (
      <dl className="emp-totals" data-testid="paid-this-year">
        {(ytdGross || showMissing) && <div><dt>Paid this year</dt><dd><Money value={ytdGross} /></dd></div>}
      </dl>
    );
  }
  return (
    <dl className="emp-totals">
      {(ytdNet || showMissing) && <div><dt>Take-home pay</dt><dd><Money value={ytdNet} /></dd></div>}
      {(ytdGross || showMissing) && <div><dt><GrossLabel /></dt><dd><Money value={ytdGross} /></dd></div>}
      {taxes && <div data-testid="ytd-taxes"><dt>Total taxes taken out this year</dt><dd><Money value={taxes.ytd} /></dd></div>}
    </dl>
  );
}

function QuestionsCard(): ReactElement {
  const brand = useBrand();
  const contractor = useContractor();
  return (
    <Card title="Questions about your pay?">
      <p className="text-neutral-700">{askManager(brand, undefined, contractor)}</p>
      <Link to="/help" className="emp-link mt-2" onClick={focusHeadingOnNextScreen}>Go to Help</Link>
    </Card>
  );
}

function FormerNotice(): ReactElement | null {
  const { state, isFormer } = useReadySession();
  if (!isFormer) return null;
  const until = state.link.formerAccessUntil ?? state.info.formerAccessUntil;
  return (
    <div className="emp-notice-inline" role="note">
      <p className="font-bold">You're viewing your past pay</p>
      <p className="text-neutral-700">
        You can see your pay stubs and tax forms{until ? ` until ${longDate(until)}` : ''}. Nothing here can be changed.
      </p>
    </div>
  );
}

/** On Home, and on Pay, where people look for it first. */
function NextPayday(): ReactElement | null {
  const { state, isFormer } = useReadySession();
  const date = state.info.nextPayday;
  // A date the API is sure of, or the confirmed schedule's expected one (§8a); never for former employees, and never an amount.
  if (!date || isFormer) return null;
  // Counted in Guam days, whatever zone the phone is set to.
  const until = daysUntilLabel(date, today());
  if (!until) return null;
  return (
    <section className="emp-payday" aria-label="Next payday">
      <CalendarDays aria-hidden="true" className="size-6 shrink-0 text-[var(--action)]" />
      <div className="min-w-0 flex-1">
        <p className="emp-label-quiet">Next payday</p>
        <p className="emp-payday-date">{weekdayDate(date)}</p>
        <p className="emp-payday-countdown">{until}</p>
        {state.info.nextPaydayExpected && <p className="emp-hint">Expected. The date is set when payroll starts.</p>}
      </div>
    </section>
  );
}

/** Desktop: latest pay and recent pay on the left, the year and questions on the right. Phone: one column. */
// Only for employers with the phone clock: their code (and the clock screens it
// links to) loads alongside Home's own reads instead of in everyone's first download.
const ClockHomeCard = lazy(() => import('./clock').then((m) => ({ default: m.ClockHomeCard })));
const ScheduleHomeCard = lazy(() => import('./schedule').then((m) => ({ default: m.ScheduleHomeCard })));
const AskedForHomeLine = lazy(() => import('./askedForCards').then((m) => ({ default: m.AskedForHomeLine })));

export function HomeTab(): ReactElement {
  const { state: session } = useReadySession();
  const name = session.info.firstName;
  const stubsOn = session.info.features.stubs;
  return (
    <Page title={name ? `Hi, ${name}` : 'Welcome'}>
      {/* Go paperless sends the worker to the top of Home: its confirmation shows here, in view. */}
      <DeliveryNotice />
      <FormerNotice />
      {/* Someone who clocks in finds Clock in first, without scrolling on a phone (round 1, M2). The
          placeholder holds the card's place while its code loads, so nothing below jumps. */}
      {session.info.features.phoneClock && (
        <Suspense fallback={<Card><SkeletonRows rows={2} label="Loading your time clock" /></Card>}>
          <ClockHomeCard key={`clock:${session.link.id}`} />
        </Suspense>
      )}
      {/* The schedule isn't in the bottom bar, so it sits right under the clock (round 2, point 9). */}
      {session.info.features.phoneClock && (
        <Suspense fallback={null}>
          <ScheduleHomeCard key={`schedule:${session.link.id}`} />
        </Suspense>
      )}
      {/* What they asked for, only while it waits or was just answered. Nothing holds its place: most days there is nothing. */}
      <Suspense fallback={null}><AskedForHomeLine key={`asked:${session.link.id}`} /></Suspense>
      <NextPayday />
      <JobLine />
      {session.info.features.w4Drafts && <W4HomeTask key={session.link.id} initial={session.info} />}
      {/* A contractor's W-9, in the same place as the W-4 prompt (piece 3b). */}
      {session.info.workerType === '1099' && <W9RequestCard key={`w9:${session.link.id}`} />}
      <DeliveryHomeCards />
      {stubsOn ? <HomeWithPay /> : (
        <div className="emp-home-grid">
          <div className="emp-column">
            <Card title="Latest pay" className="emp-home-latest">
              <Placeholder icon={House} title="Your latest pay will show here">
                <p>You'll see your take-home pay and your pay stub here as soon as they're added.</p>
              </Placeholder>
            </Card>
            <Card title="Recent pay" className="emp-home-recent">
              <Placeholder icon={Banknote} title="Your recent paychecks will show here">
                <p>Each one links to its pay stub.</p>
              </Placeholder>
            </Card>
          </div>
          <div className="emp-column">
            <Card title="This year so far" className="emp-home-ytd">
              <Placeholder icon={CalendarDays} title="Your totals for the year will show here">
                <p>{session.info.workerType === '1099' ? 'What you were paid this year, added up.' : 'Take-home pay and pay before taxes, added up.'}</p>
              </Placeholder>
            </Card>
            <div className="emp-wide-only"><QuestionsCard /></div>
          </div>
        </div>
      )}
    </Page>
  );
}

// What the employer's W-4 request email said, in one line under the prompt.
const W4_REQUEST_LINES: Record<NonNullable<EmployeeContextInfo['w4Request']>['wording'], string> = {
  please_complete: 'It sets how much federal income tax comes out of your pay.',
  optional_update: "If you don't, your current withholding stays the same.",
  redo_requested: "If you don't, your current withholding stays the same.",
  exempt_renewal: 'Your exemption from withholding ends soon. To stay exempt, complete a new one.',
};

type W4HomeState = Pick<EmployeeContextInfo, 'w4Task' | 'w4Request'>;

function W4HomeTask({ initial }: { initial: W4HomeState }): ReactElement | null {
  const { api, state: session, reportError, memory } = useReadySession();
  const firm = usePayrollFirmName();
  const linkId = session.link.id;
  const info = session.info;
  const [{ w4Task: task, w4Request: request }, setTask] = useState<W4HomeState>(() => ({ w4Task: initial.w4Task, w4Request: initial.w4Request }));

  useEffect(() => {
    // Home refreshes the task each time it opens (a W-4 sent meanwhile shows as
    // submitted). The first Home after the session opened already has the
    // context it just read, so it doesn't ask again.
    const seenKey = `w4-task-context:${linkId}`;
    if (memory.get(seenKey) !== info) {
      memory.set(seenKey, info);
      return undefined;
    }
    const controller = new AbortController();
    void api.context(linkId, controller.signal).then(
      info => { if (!controller.signal.aborted) setTask({ w4Task: info.w4Task, w4Request: info.w4Request }); },
      error => { if (!controller.signal.aborted && isSessionError(error)) reportError(error); },
    );
    return () => controller.abort();
  }, [api, linkId, reportError, memory, info]);

  // A new hire's W-4 task comes first; otherwise the request the employer emailed.
  if (!task && request) {
    return (
      <Card title="Your employer asked you to complete a new W-4">
        {request.state === 'submitted' ? <p>Submitted. {sentenceStart(firm)} is reviewing your form.</p> : (
          <>
            <p>{W4_REQUEST_LINES[request.wording]}</p>
            <EmpButtonLink to="/taxes/withholding/form">Open your W-4</EmpButtonLink>
          </>
        )}
      </Card>
    );
  }
  if (!task) return null;

  return (
    <Card title="Complete your W-4">
      {task.state === 'submitted' ? <p>Submitted. {sentenceStart(firm)} is reviewing your form.</p> : (
        <>
          <p>{task.dueOn
            ? (task.dueOn < today()
              ? `This was due ${longDate(task.dueOn)}. Complete it as soon as you can.`
              : `Please complete it by ${longDate(task.dueOn)}.`)
            : 'Your employer asked you to fill out this form.'}</p>
          <EmpButtonLink to="/taxes/withholding">Go to your W-4</EmpButtonLink>
        </>
      )}
    </Card>
  );
}

function HomeWithPay(): ReactElement {
  const { state, reload } = useStatements(null);
  const statements = state.status === 'ready' ? inListOrder(state.data.statements) : [];
  const latest = statements[0];
  const recent = statements.slice(1, 4);
  const latestActive = statements.find((statement) => !statement.withdrawn);
  const body = (content: (latestCheck: StatementSummary) => ReactNode, empty: ReactNode, loading: ReactNode = <SkeletonRows label="Loading your pay" />): ReactNode => {
    if (state.status === 'loading') return loading;
    if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="your pay" />;
    return latest ? content(latest) : empty;
  };
  return (
    <div className="emp-home-grid">
      <div className="emp-column">
        <Card title="Latest pay" className="emp-home-latest" action={latestActive ? <HideAmountsToggle /> : undefined}>
          {body((check) => <LatestPay statement={check} statements={statements} />, <NoPayYet />, <LatestPaySkeleton />)}
        </Card>
        {(state.status !== 'ready' || recent.length > 0) && (
          <Card title="Recent pay" className="emp-home-recent">
            {body(() => (
              <div className="space-y-2">
                <StatementList statements={recent} linkTo={(s) => `/pay/${s.id}`} />
                <Link to="/pay" className="emp-link" onClick={focusHeadingOnNextScreen}>See all pay stubs</Link>
              </div>
            ), null)}
          </Card>
        )}
      </div>
      <div className="emp-column">
        <Card title="This year so far" className="emp-home-ytd">
          {body(() => latestActive ? <YearSoFar latest={latestActive} /> : <p className="text-neutral-600">Your totals will show here after your next active payday.</p>, <p className="text-neutral-600">Your totals will show here after your first payday.</p>)}
        </Card>
        <div className="emp-wide-only"><QuestionsCard /></div>
      </div>
    </div>
  );
}

// ---------- Pay ----------

/** Shaped like Latest pay (amount, date lines, button), so the card doesn't grow when it loads. */
export function LatestPaySkeleton(): ReactElement {
  return (
    <div className="space-y-4" aria-busy="true">
      <span className="sr-only" role="status">Loading your pay</span>
      <div aria-hidden="true" className="space-y-2">
        <div className="emp-skel h-4 w-1/3" />
        <div className="emp-skel h-11 w-1/2" />
        <div className="emp-skel h-4 w-2/3" />
        <div className="emp-skel h-4 w-1/4" />
      </div>
      <div aria-hidden="true" className="emp-skel h-[52px] w-full" />
    </div>
  );
}

/**
 * The list before the newest year is known. How many years there are isn't
 * known yet either, so it reserves only the plain year label's row (one year);
 * the taller year switch replaces it only for people with more than one year.
 */
export function PayListSkeleton(): ReactElement {
  return (
    <div className="space-y-4">
      <div aria-hidden="true" className="emp-skel h-6 w-14" />
      <SkeletonRows rows={5} label="Loading your pay stubs" />
    </div>
  );
}

function YearPicker({ years, year, onChange }: { years: number[]; year: number; onChange: (year: number) => void }): ReactElement | null {
  if (years.length < 2) return null;
  return (
    <div className="emp-segmented" role="group" aria-label="Year">
      {years.map((y) => (
        <button key={y} type="button" className="emp-segment" aria-pressed={y === year} onClick={() => onChange(y)}>{y}</button>
      ))}
    </div>
  );
}

/** The list for one year, with a year switch and "Show more". */
function PayHistory({ selectedId, linkTo, year, onYear }: { selectedId?: string | null; linkTo: (s: StatementSummary) => string; year: number; onYear: (year: number) => void }): ReactElement {
  const newest = useStatements(null);
  const { state, reload, more, showMore } = useStatements(year);
  const years = useMemo(() => {
    const known = newest.state.status === 'ready' ? newest.state.data.years : [];
    const listed = state.status === 'ready' ? state.data.years : [];
    const all = new Set([...known, ...listed, year]);
    return [...all].sort((a, b) => b - a);
  }, [newest.state, state, year]);

  return (
    <div className="space-y-4">
      {years.length >= 2 ? <YearPicker years={years} year={year} onChange={onYear} /> : <p className="emp-h3">{year}</p>}
      {state.status === 'loading' && <SkeletonRows rows={5} label="Loading your pay stubs" />}
      {state.status === 'error' && <LoadProblem kind={state.kind} onRetry={reload} what="your pay stubs" />}
      {state.status === 'ready' && (state.data.statements.length === 0
        ? <p className="text-neutral-600">No pay stubs in {year}.</p>
        : (
          <>
            <PaidToYou year={year} statements={state.data.statements} />
            <StatementList statements={state.data.statements} selectedId={selectedId} linkTo={linkTo} />
            {state.data.nextPage && (
              <EmpButton variant="secondary" block onClick={() => showMore?.()} disabled={more === 'working'} aria-busy={more === 'working'}>
                {more === 'working' ? 'Loading more…' : 'Show more'}
              </EmpButton>
            )}
            {more === 'failed' && <p className="emp-field-error" role="alert">Couldn't load more pay stubs. Try again.</p>}
            {more === 'offline' && <p className="emp-field-error" role="alert">You're offline. Connect to load more pay stubs.</p>}
            {more === 'network' && <p className="emp-field-error" role="alert">We couldn't reach the server. Check your Wi-Fi or signal.</p>}
            {more === 'employee_app_unavailable' && <p className="emp-field-error" role="alert">{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</p>}
          </>
        ))}
    </div>
  );
}

/** The year Pay opens on: the newest year with checks. Null while the newest checks load or if they failed. */
function useDefaultYear(): { year: number | null; newest: Statements } {
  const newest = useStatements(null);
  if (newest.state.status !== 'ready') return { year: null, newest };
  const first = newest.state.data.statements[0];
  return { year: newest.state.data.years[0] ?? (first ? first.taxYear : Number(today().slice(0, 4))), newest };
}

/** /pay, /pay/all and /pay/:id. */
export function PayTab(): ReactElement {
  const { state: session } = useReadySession();
  const wide = useMediaQuery(WIDE_QUERY);
  if (!session.info.features.stubs) {
    return (
      <Page title="Pay stubs">
        <NextPayday />
        <div className="emp-pay-grid">
          <Card title="Your pay"><PayComingSoon /></Card>
          <Card title="Pay stub" className="emp-wide-only">
            <Placeholder icon={FileText} title="Pay stub details will show here">
              <p>Pick a paycheck to see what you earned, what was taken out and your take-home pay.</p>
            </Placeholder>
          </Card>
        </div>
      </Page>
    );
  }
  return wide ? <PayDesktop /> : <PayPhone />;
}

function PayDesktop(): ReactElement {
  const { statementId } = useParams();
  const location = useLocation();
  const navigate = useNavigate();
  const { year: defaultYear, newest } = useDefaultYear();
  // The year lives in the address (?year=), like the phone's list, so a
  // reload or Back keeps it. A stub opened without one (from Home or an
  // email) shows its own year's list.
  const selected = useStatement(statementId ?? null);
  // The year the API lists the stub under, which a check date can't move.
  const stubYear = selected.state.status === 'ready' ? selected.state.data?.taxYear : null;
  const year = yearParam(location.search) ?? stubYear ?? (statementId && selected.state.status === 'loading' ? null : defaultYear);
  const { state } = useStatements(year);

  const listed = state.status === 'ready' ? inListOrder(state.data.statements) : [];
  const fallbackId = listed[0]?.id ?? (newest.state.status === 'ready' ? inListOrder(newest.state.data.statements)[0]?.id : undefined);
  const selectedId = statementId ?? fallbackId ?? null;
  const suffix = year ? `?year=${year}` : '';
  const hasAmounts = listed.some((statement) => !statement.withdrawn)
    || (selected.state.status === 'ready' && selected.state.data !== null && !selected.state.data.withdrawn);

  return (
    <Page title="Pay stubs" actions={hasAmounts ? <HideAmountsToggle /> : undefined}>
      <NextPayday />
      <div className="emp-pay-grid">
        <Card title="Your pay">
          <ContractorTaxNote />
          {year === null
            ? (newest.state.status === 'error' ? <LoadProblem kind={newest.state.kind} onRetry={newest.reload} what="your pay stubs" /> : <PayListSkeleton />)
            : newest.state.status === 'ready' && newest.state.data.statements.length === 0 ? <NoPayYet />
              : (
                <PayHistory
                  year={year}
                  onYear={(y) => navigate(`/pay?year=${y}`, { replace: true })}
                  selectedId={selectedId}
                  linkTo={(s) => `/pay/${s.id}${suffix}`}
                />
              )}
          <PayStubDeliveryChoice />
        </Card>
        <Card title="Pay stub">
          {selectedId
            ? <StubDetail id={selectedId} siblings={listed} linkSuffix={suffix} />
            : (
              <Placeholder icon={FileText} title="Pay stub details will show here">
                <p>Pick a paycheck to see what you earned, what was taken out and your take-home pay.</p>
              </Placeholder>
            )}
        </Card>
      </div>
    </Page>
  );
}

function PayPhone(): ReactElement {
  const { statementId } = useParams();
  // Keyed, so each stub opens as a new screen: scrolled to the top, focus on its heading.
  if (statementId) return <StubScreen key={statementId} id={statementId} />;
  return <PayListPhone />;
}

function BackLink({ to, replace, children }: { to: string; replace?: boolean; children: ReactNode }): ReactElement {
  return (
    <Link to={to} replace={replace} className="emp-back self-start" onClick={focusHeadingOnNextScreen}>
      <ChevronLeft aria-hidden="true" className="size-[26px]" />
      {children}
    </Link>
  );
}

function PayListPhone(): ReactElement {
  const { year: defaultYear, newest } = useDefaultYear();
  const location = useLocation();
  const navigate = useNavigate();
  // The year lives in the address so Back from a stub returns to it.
  const year = yearParam(location.search) ?? defaultYear;
  let body: ReactNode;
  if (newest.state.status === 'ready' && newest.state.data.statements.length === 0) {
    body = <NoPayYet />;
  } else if (year !== null) {
    body = <PayHistory year={year} onYear={(y) => navigate(`/pay?year=${y}`, { replace: true })} linkTo={(s) => `/pay/${s.id}?year=${year}`} />;
  } else if (newest.state.status === 'error') {
    body = <LoadProblem kind={newest.state.kind} onRetry={newest.reload} what="your pay stubs" />;
  } else {
    body = <PayListSkeleton />;
  }
  const shown = useStatements(year);
  const hasAmounts = shown.state.status === 'ready' && shown.state.data.statements.some((statement) => !statement.withdrawn);
  return (
    <Page title="Pay stubs" actions={hasAmounts ? <HideAmountsToggle /> : undefined}>
      <NextPayday />
      {/* The desktop card's title, for screen readers: its sections' h3s don't skip a level. */}
      <Card><h2 className="sr-only">Your pay</h2><ContractorTaxNote />{body}<PayStubDeliveryChoice /></Card>
    </Page>
  );
}

/** The `pdf` value for a stub's own PDF. */
const OWN_PDF = 'own';

function StubScreen({ id }: { id: string }): ReactElement {
  const location = useLocation();
  const year = yearParam(location.search);
  const suffix = year ? `?year=${year}` : '';
  const back = `/pay${suffix}`;
  const list = useStatements(year);
  const statement = useStatement(id);
  const pdfParam = new URLSearchParams(location.search).get('pdf');
  if (pdfParam) {
    // "own" is this stub's own PDF (a word, since any number can be an earlier version's id); anything else is one of its earlier versions, opened from here so
    // Back returns to this stub and Download keeps that version's own file name (review 1, point 8).
    const detail = statement.state.status === 'ready' ? statement.state.data : null;
    const pdfId = pdfParam === OWN_PDF ? id : pdfParam;
    const filename = pdfParam === OWN_PDF
      ? (detail ? stubPdfFilename(detail) : `pay-stub-${id}.pdf`)
      : (detail ? earlierPdfFilename(detail.earlierVersions, pdfId, detail.payDate) : null) ?? `pay-stub-${pdfId}.pdf`;
    return <StubPdfScreen key={pdfId} id={pdfId} back={`/pay/${id}${suffix}`} filename={filename} payDate={detail?.payDate ?? null} />;
  }
  const siblings = list.state.status === 'ready' ? inListOrder(list.state.data.statements) : [];
  const hasAmounts = statement.state.status === 'ready' && statement.state.data !== null && !statement.state.data.withdrawn;
  return (
    <Page title="Pay stub" actions={hasAmounts ? <HideAmountsToggle /> : undefined} before={<BackLink to={back}>Pay</BackLink>}>
      <Card>
        <StubDetailView state={statement.state} reload={statement.reload} siblings={siblings} linkSuffix={suffix} newScreen />
      </Card>
    </Page>
  );
}

// "Something looks wrong?" loads with the stub, not with Home: it brings the phone-number formatter.
const SomethingLooksWrong = lazy(() => import('./payProblem').then((m) => ({ default: m.SomethingLooksWrong })));

// The PDF viewer is pdf.js: loaded only when someone opens a stub's PDF on a phone.
const PdfDocumentView = lazy(() => import('@/components/documents/PdfPreview').then((m) => ({ default: m.PdfDocumentView })));

/** Opens as wide as the screen, with Zoom in and Zoom out. */
const STUB_READER = {};

type PdfState = { status: 'loading' } | { status: 'ready'; blob: Blob } | { status: 'error'; kind: DownloadProblem };
type DownloadProblem = 'failed' | 'offline' | 'network' | 'employee_app_unavailable';

function PdfProblem({ kind }: { kind: DownloadProblem }): ReactElement {
  return (
    <p className="emp-field-error" role="alert">
      {kind === 'offline' ? "You're offline. Connect to open the PDF."
        : kind === 'network' ? "We couldn't reach the server. Check your Wi-Fi or signal."
          : kind === 'employee_app_unavailable' ? EMPLOYEE_APP_UNAVAILABLE_MESSAGE
            : "Couldn't open the PDF. Try again."}
    </p>
  );
}

function stubPdfFilename(stub: StatementDetail): string {
  return `${stub.source === 'quickbooks' ? 'original-pay-stub' : 'pay-stub'}-${stub.payDate}.pdf`;
}

/** An earlier version's own file name, the same on a phone and a wide screen; null when it isn't one of them. */
function earlierPdfFilename(versions: EarlierVersion[], versionId: string, payDate: string): string | null {
  const index = versions.findIndex((version) => version.id === versionId);
  if (index < 0) return null;
  return index === versions.length - 1 ? `original-pay-stub-${payDate}.pdf` : `earlier-pay-stub-${payDate}-${versionId}.pdf`;
}

/**
 * A phone opens the stub's PDF here, the page as wide as the screen, with Zoom in and a Back
 * link, instead of a download the phone shows too small to read (round 1, I2 and R1).
 */
function StubPdfScreen({ id, back, filename, payDate }: { id: string; back: string; filename: string; payDate: string | null }): ReactElement {
  const { api, state: session, reportError } = useReadySession();
  const linkId = session.link.id;
  const [attempt, setAttempt] = useState(0);
  const [pdf, setPdf] = useState<PdfState>({ status: 'loading' });
  useEffect(() => {
    let cancelled = false;
    setPdf({ status: 'loading' });
    api.statementPdf(linkId, id).then((blob) => {
      if (!cancelled) setPdf({ status: 'ready', blob });
    }, (error: unknown) => {
      if (cancelled) return;
      if (isSessionError(error)) {
        reportError(error);
        return;
      }
      const kind = (error as { kind?: string } | null)?.kind;
      setPdf({ status: 'error', kind: kind === 'offline' || kind === 'network' || kind === 'employee_app_unavailable' ? kind : 'failed' });
    });
    return () => { cancelled = true; };
  }, [api, linkId, id, reportError, attempt]);
  return (
    <Page title="Pay stub PDF" before={<BackLink to={back} replace>Back to pay stub</BackLink>}>
      {pdf.status === 'loading' && <SkeletonRows rows={6} label="Loading the PDF" />}
      {pdf.status === 'error' && (
        <div className="space-y-3">
          <PdfProblem kind={pdf.kind} />
          <EmpButton variant="secondary" onClick={() => setAttempt((n) => n + 1)}>Try again</EmpButton>
        </div>
      )}
      {pdf.status === 'ready' && (
        <>
          <div className="emp-pdf-bleed" data-testid="stub-pdf-view">
            <Suspense fallback={<SkeletonRows rows={6} label="Loading the PDF" />}>
              <PdfDocumentView blob={pdf.blob} reader={STUB_READER} className="h-[75dvh] min-h-[420px]" />
            </Suspense>
          </div>
          <EmpButton variant="secondary" block className="emp-narrow-button" onClick={() => savePdf(pdf.blob, filename)}>
            <Download aria-hidden="true" className="size-6" />
            Download PDF
          </EmpButton>
        </>
      )}
      <Card><Suspense fallback={null}><SomethingLooksWrong payDate={payDate} /></Suspense></Card>
    </Page>
  );
}

// ---------- The stub ----------

function StubPdfButton({ id, filename, label, stubId }: { id: string; filename: string; label: string; stubId?: string }): ReactElement {
  const { api, state: session } = useReadySession();
  const { hidden } = useHideAmounts();
  const location = useLocation();
  // Only a screen that reports itself narrow gets the in-app viewer; anything else keeps the download.
  const narrow = useMediaQuery(NARROW_QUERY);
  const linkId = session.link.id;
  const fetchPdf = useCallback(() => api.statementPdf(linkId, id), [api, linkId, id]);
  const { state, start } = useDownload(fetchPdf, filename);
  if (narrow) {
    // A phone opens it in the app, readable, with a way back to the stub.
    // An earlier version opens from the stub it belongs to (stubId), so Back returns there.
    const search = new URLSearchParams(location.search);
    search.set('pdf', stubId ? id : OWN_PDF);
    return (
      <EmpButtonLink to={`/pay/${stubId ?? id}?${search.toString()}`} variant="secondary" block className="emp-narrow-button" onClick={focusHeadingOnNextScreen}>
        <FileText aria-hidden="true" className="size-6" />
        {pdfDownloadLabel(label.replace(/^Download /, 'Open '), hidden)}
      </EmpButtonLink>
    );
  }
  const buttonLabel = pdfDownloadLabel(label, hidden);
  return (
    <div className="space-y-2">
      <EmpButton variant="secondary" block className="emp-narrow-button" onClick={start} disabled={state === 'working'} aria-busy={state === 'working'}>
        <Download aria-hidden="true" className="size-6" />
        {state === 'working' ? 'Downloading…' : buttonLabel}
      </EmpButton>
      {state === 'failed' && <p className="emp-field-error" role="alert">Couldn't download the PDF. Try again.</p>}
      {state === 'offline' && <p className="emp-field-error" role="alert">You're offline. Connect to download the PDF.</p>}
      {state === 'network' && <p className="emp-field-error" role="alert">We couldn't reach the server. Check your Wi-Fi or signal.</p>}
      {state === 'employee_app_unavailable' && <p className="emp-field-error" role="alert">{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</p>}
    </div>
  );
}

function EarlierStubs({ stubId, versions, payDate, corrected, ytdChanged }: { stubId: string; versions: EarlierVersion[]; payDate: string; corrected: boolean; ytdChanged: boolean }): ReactElement {
  return (
    <details className="rounded-xl border border-neutral-200 px-3">
      <summary className="min-h-11 cursor-pointer py-2.5 font-semibold">{corrected ? 'Corrected — see the original' : 'See earlier versions'}</summary>
      {ytdChanged && <p className="text-sm text-neutral-700">Year-to-date figures updated</p>}
      <p className="pb-3 text-sm text-neutral-700">Earlier stubs are available as they were issued.</p>
      <ul className="divide-y divide-neutral-200">
        {versions.map((version, index) => {
          const original = index === versions.length - 1;
          const title = original ? 'Original pay stub' : version.corrected ? 'Earlier correction' : 'Earlier pay stub';
          return (
            <li key={version.id} className="space-y-2 py-3">
              <h3 className="emp-h3">{title}</h3>
              {version.postedAt && <p className="text-sm text-neutral-700">Posted {formatGuamDateTime(version.postedAt, { second: undefined })}</p>}
              {version.ytdChanged && <p className="text-sm text-neutral-700">Year-to-date figures updated</p>}
              {version.paymentLine && <p className="text-sm text-neutral-700">{version.paymentLine}</p>}
              <StubPdfButton id={version.id} stubId={stubId}
                filename={earlierPdfFilename(versions, version.id, payDate) ?? `pay-stub-${version.id}.pdf`}
                label={original ? 'Download original PDF' : 'Download earlier PDF'} />
            </li>
          );
        })}
      </ul>
    </details>
  );
}

function isYtdOnlyEarning(line: EarningLine): boolean {
  return line.amount !== null && Number(line.amount) === 0 && Number(line.ytd) !== 0
    && !Number(line.hours) && line.rate === null;
}

function EarningRow({ line }: { line: EarningLine }): ReactElement {
  const hours = formatHours(line.hours);
  const rate = formatMoney(line.rate);
  const hasHours = Boolean(hours && Number(line.hours) !== 0);
  return (
    <tr className={isYtdOnlyEarning(line) ? 'emp-ytd-only' : undefined}>
      <th scope="row">
        <span className="block"><MaskedText text={line.label} /></span>
        {hasHours && (
          <span className="emp-term block">
            {hours} hrs{rate && <> × <Amount>{rate}</Amount></>}
          </span>
        )}
        {/* A salary or flat fee has no hours: its rate is what the PDF prints in the Rate column (review 1, point 7). */}
        {!hasHours && rate && line.payBasis && (
          <span className="emp-term block" data-testid="stub-line-rate">
            {line.payBasis === 'salary' ? <><Amount>{rate}</Amount> a year</> : <>Rate <Amount>{rate}</Amount></>}
          </span>
        )}
      </th>
      <td><Money value={line.amount} /></td>
      <td className="emp-ytd"><Money value={line.ytd} /></td>
    </tr>
  );
}

function AmountRow({ line, tax, notes }: { line: TaxLine; tax: true; notes?: string[] } | { line: AmountLine; tax?: false; notes?: string[] }): ReactElement {
  const label = tax ? line.displayLabel ?? line.label : line.label;
  const term = tax && line.kind === 'guam_income_tax' ? 'Withholding'
    : tax && (line.kind === 'social_security' || line.kind === 'medicare' || line.kind === 'additional_medicare') ? 'FICA' : null;
  return (
    <tr>
      <th scope="row">
        <span className="block"><MaskedText text={label} /></span>
        {term && <span className="emp-term block">{term}</span>}
        {notes?.map((note, idx) => <span key={idx} className="emp-term block"><MaskedText text={note} /></span>)}
      </th>
      <td><Money value={line.amount} /></td>
      <td className="emp-ytd"><Money value={line.ytd} /></td>
    </tr>
  );
}

/**
 * Phones hide the "This year" column, so its numbers sit in one closed section under the current
 * amounts: the same figures the wide table shows, line by line (review 1, point 7). Amounts follow
 * the hide-amounts setting like every other Money. Hidden from 600px, where the column shows.
 */
function YearByLine({ groups }: { groups: { caption: string; lines: { label: string; ytd: string | null }[] }[] }): ReactElement | null {
  const phone = useMediaQuery(PHONE_QUERY);
  // Its lines are drawn only while it's open, so a closed section never repeats a label on the page.
  const [open, setOpen] = useState(false);
  const shown = groups.filter((group) => group.lines.length > 0);
  if (!phone || !shown.some((group) => group.lines.some((line) => line.ytd !== null))) return null;
  return (
    <details className="emp-details emp-ytd-lines" data-testid="ytd-by-line" onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary>This year, line by line</summary>
      {open && <div className="space-y-3 pb-3">
        {shown.map((group) => (
          <section key={group.caption} aria-label={`${group.caption} this year`}>
            <h4 className="emp-label-quiet">{group.caption}</h4>
            <dl className="emp-totals">
              {group.lines.map((line, index) => (
                <div key={`${line.label}-${index}`}><dt><MaskedText text={line.label} /></dt><dd><Money value={line.ytd} /></dd></div>
              ))}
            </dl>
          </section>
        ))}
      </div>}
    </details>
  );
}

function StubTable({ caption, term, total, children, ytdOnly = false }: { caption: string; term?: string; total?: string | null; children: ReactNode; ytdOnly?: boolean }): ReactElement {
  return (
    <table className={ytdOnly ? 'emp-stub-table emp-stub-table-ytd-only' : 'emp-stub-table'}>
      <caption>
        <span className="emp-caption-row">
          <span className="min-w-0">{caption}{term && <span className="emp-term"> ({term})</span>}</span>
          {total !== undefined && <span className="emp-stub-total"><Money value={total} /></span>}
        </span>
      </caption>
      <thead className="sr-only sm:not-sr-only">
        <tr><th scope="col">Item</th><th scope="col">This check</th><th scope="col" className="emp-ytd">This year</th></tr>
      </thead>
      <tbody>{children}</tbody>
    </table>
  );
}

function sum(lines: AmountLine[]): string | null {
  let cents = 0;
  for (const line of lines) {
    if (line.amount === null) return null;
    cents += Math.round(Number(line.amount) * 100);
  }
  return (cents / 100).toFixed(2);
}

function PrevNext({ siblings, id, linkSuffix, className, newScreen }: { siblings: StatementSummary[]; id: string; linkSuffix: string; className: string; newScreen: boolean }): ReactElement | null {
  const index = siblings.findIndex((s) => s.id === id);
  if (index < 0 || siblings.length < 2) return null;
  // The list is newest first: "Older" is the earlier check, "Newer" the later one.
  const older = siblings[index + 1];
  const newer = siblings[index - 1];
  const link = (target: StatementSummary | undefined, label: string, icon: ReactNode, after = false): ReactElement => (target
    ? (
      <Link
        to={`/pay/${target.id}${linkSuffix}`}
        className="emp-btn emp-btn-secondary emp-btn-small"
        aria-label={`${label}: ${longDate(target.payDate)}`}
        onClick={newScreen ? focusHeadingOnNextScreen : undefined}
      >
        {!after && icon}{label}{after && icon}
      </Link>
    )
    : <span className="emp-btn emp-btn-secondary emp-btn-small" aria-disabled="true">{!after && icon}{label}{after && icon}</span>);
  return (
    <nav className={`emp-prevnext ${className}`} aria-label="Other pay stubs">
      {link(older, 'Older', <ArrowLeft aria-hidden="true" className="size-5" />)}
      {link(newer, 'Newer', <ArrowRight aria-hidden="true" className="size-5" />, true)}
    </nav>
  );
}

/** `newScreen`: on a phone each stub is its own screen, so Older and Newer move focus to its heading. */
function StubDetail({ id, siblings, linkSuffix = '', newScreen = false }: { id: string; siblings: StatementSummary[]; linkSuffix?: string; newScreen?: boolean }): ReactElement {
  const { state, reload } = useStatement(id);
  return <StubDetailView state={state} reload={reload} siblings={siblings} linkSuffix={linkSuffix} newScreen={newScreen} />;
}

/**
 * Email this stub to yourself as a link (#880). The outcome line is reserved
 * up front, so the button never moves when it appears (UI-07).
 */
function StubEmailButton({ id }: { id: string }): ReactElement | null {
  const { api, state: session, readOnly, isFormer } = useReadySession();
  const linkId = session.link.id;
  const [state, setState] = useState<'idle' | 'working' | 'sent' | 'failed' | 'confirm_email'>('idle');
  const [message, setMessage] = useState('');
  if (!session.info.features.statementEmail) return null;
  const send = async (): Promise<void> => {
    setState('working');
    setMessage('');
    try {
      const sent = await emailOwnStatement(api, linkId, id);
      setState('sent');
      setMessage(`Sent to your email. The link works ${sent.maxUses} times until ${guamDate(sent.expiresAt)}.`);
    } catch (error) {
      if (error instanceof EmployeeApiError && error.kind === 'statement_email_unconfirmed') {
        setState('confirm_email');
      } else {
        setState('failed');
        setMessage(statementEmailProblem(error));
      }
    }
  };
  return (
    <div className="space-y-2">
      <EmpButton variant="secondary" block className="emp-narrow-button" onClick={() => { void send(); }}
        disabled={state === 'working'} aria-busy={state === 'working'}>
        <Mail aria-hidden="true" className="size-6" />
        {state === 'working' ? 'Sending…' : 'Email it to me'}
      </EmpButton>
      <p className={state === 'failed' || state === 'confirm_email' ? 'emp-field-error' : 'emp-hint'}
        role={state === 'failed' || state === 'confirm_email' ? 'alert' : 'status'} style={{ minHeight: '1.5em' }}>
        {state === 'confirm_email'
          ? <>The email you already have on file needs confirming. {session.info.features.profileRequests && !readOnly && !isFormer
            ? <Link to="/my-info#personal-email" className="emp-link-inline">Go to Personal email</Link>
            : <Link to="/help" className="emp-link-inline" onClick={focusHeadingOnNextScreen}>See who can help</Link>}.</>
          : message}
      </p>
    </div>
  );
}

export function StubDetailView({
  state,
  reload,
  siblings,
  linkSuffix = '',
  newScreen = false,
}: {
  state: DataState<StatementDetail | null>;
  reload: () => void;
  siblings: StatementSummary[];
  linkSuffix?: string;
  newScreen?: boolean;
}): ReactElement {
  const contractor = useContractor();
  if (state.status === 'loading') return <SkeletonRows rows={6} label="Loading the pay stub" />;
  if (state.status === 'error') return <LoadProblem kind={state.kind} onRetry={reload} what="this pay stub" />;
  const stub = state.data;
  if (!stub) return (
    <div className="space-y-2">
      <p className="font-semibold" role="status">We couldn't find that pay stub.</p>
      <BackLink to={`/pay${linkSuffix}`}>Back to pay stubs</BackLink>
    </div>
  );
  const period = formatDateRange(stub.periodStart, stub.periodEnd);
  const hours = stubHoursLabel(stub.totalHours, { contractor });
  const problemId = `emp-stub-problem-${stub.id}`;
  const quickbooks = stub.source === 'quickbooks';
  const hasOnlyYtdEarnings = stub.earnings.length > 0 && stub.earnings.every(isYtdOnlyEarning);
  return (
    <article className="emp-stub" aria-labelledby={`emp-stub-${stub.id}`}>
      <header className="space-y-2">
        <div className="flex flex-wrap items-start justify-between gap-2">
          <h2 id={`emp-stub-${stub.id}`} className="emp-stub-title">{period || longDate(stub.payDate)}</h2>
          {/* Desktop: beside the heading. Phone: at the end of the stub, where the thumb is. */}
          <PrevNext siblings={siblings} id={stub.id} linkSuffix={linkSuffix} className="emp-prevnext-top" newScreen={newScreen} />
        </div>
        {quickbooks && <Chip tone="neutral">From QuickBooks records</Chip>}
        <PaidLine statement={stub} />
        {stub.notice && <p role="status">{stub.notice}</p>}
        {!stub.withdrawn && hours && <p className="text-neutral-700">{hours}</p>}
        {/* The contacts are at the end of a long stub: this goes straight to them. */}
        {!stub.withdrawn && (
          <button type="button" className="emp-link" data-testid="stub-problem-link" onClick={() => {
            const contacts = document.getElementById(problemId);
            contacts?.scrollIntoView?.({ block: 'start' });
            contacts?.focus({ preventScroll: true });
          }}>Something looks wrong? See who to tell</button>
        )}
      </header>

      {!stub.withdrawn && <>
        {stub.earlierVersions.length > 0 && <EarlierStubs key={stub.id} stubId={stub.id} versions={stub.earlierVersions} payDate={stub.payDate} corrected={stub.corrected} ytdChanged={stub.ytdChanged} />}

        <div className="emp-net">
          <p className="emp-label-quiet">Take-home pay <span className="emp-term">(net pay)</span></p>
          <p className="emp-hero-amount"><Money value={stub.netPay} /></p>
          <Comparison statement={stub} statements={siblings} />
          <ContractorTaxNote />
        </div>

        {stub.note && <p className="emp-hint"><MaskedText text={stub.note} /></p>}

        {hasOnlyYtdEarnings && <p className="emp-no-current-earnings emp-hint">No earnings this pay period.</p>}
        {stub.earnings.length > 0 && (
          <StubTable caption={contractor ? 'Total pay' : 'Pay before taxes'} term="gross pay" total={stub.grossPay} ytdOnly={hasOnlyYtdEarnings}>
            {stub.earnings.map((line, index) => <EarningRow key={`${line.label}-${index}`} line={line} />)}
          </StubTable>
        )}
        {stub.earnings.length === 0 && stub.grossPay && (
          <dl className="emp-totals"><div><dt><GrossLabel /></dt><dd><Money value={stub.grossPay} /></dd></div></dl>
        )}
        {stub.taxes.length > 0 && (
          <StubTable caption="Taxes" total={sum(stub.taxes)}>
            {stub.taxes.map((line, index) => <AmountRow key={`${line.label}-${index}`} line={line} tax />)}
          </StubTable>
        )}
        {stub.deductions.length > 0 && (
          <StubTable caption="Deductions" total={sum(stub.deductions)}>
            {stub.deductions.map((line, index) => {
              const rowLoanNotes = stub.loanNotes
                .filter((note) => note.kind === 'deduction' && note.deductionLabel === line.label)
                .flatMap((note) => note.lines);
              return <AmountRow key={`${line.label}-${index}`} line={line} notes={rowLoanNotes.length ? rowLoanNotes : undefined} />;
            })}
          </StubTable>
        )}
        {stub.loanNotes.filter((note) => note.kind === 'statement').map((note, index) => (
          <div key={`${note.loanName}-${index}`} role="status" className="space-y-1">
            {note.lines.map((line, lineIdx) => <p key={lineIdx} className="emp-hint"><MaskedText text={line} /></p>)}
          </div>
        ))}
        {stub.otherPay.length > 0 && (
          <StubTable caption="Added after taxes" total={sum(stub.otherPay)}>
            {stub.otherPay.map((line, index) => <AmountRow key={`${line.label}-${index}`} line={line} />)}
          </StubTable>
        )}
        {stub.employerContributions.length > 0 && (
          <>
            <StubTable caption="Paid by your employer" total={sum(stub.employerContributions)}>
              {stub.employerContributions.map((line, index) => <AmountRow key={`${line.label}-${index}`} line={line} />)}
            </StubTable>
            <p className="emp-hint">Your employer pays these on top of your pay. They don&apos;t change your take-home pay.</p>
          </>
        )}

        <YearByLine key={stub.id} groups={[
          { caption: contractor ? 'Total pay' : 'Pay before taxes', lines: stub.earnings },
          { caption: 'Taxes', lines: stub.taxes.map((line) => ({ label: line.displayLabel ?? line.label, ytd: line.ytd })) },
          { caption: 'Deductions', lines: stub.deductions },
          { caption: 'Added after taxes', lines: stub.otherPay },
          { caption: 'Paid by your employer', lines: stub.employerContributions },
        ]} />

        {(contractor ? stub.ytdGross : stub.ytdNet || stub.ytdGross) && (
          <section aria-label="This year so far" className="space-y-2">
            <h3 className="emp-h3">This year so far</h3>
            {/* No tax lines, no total. A missing year amount on any line is a dash here too. */}
            <YearTotals ytdNet={stub.ytdNet} ytdGross={stub.ytdGross} taxes={stub.taxes.length > 0 ? { ytd: stub.ytdTaxes } : undefined} />
            {stub.ytdNote && <p role="status" className="emp-hint">{stub.ytdNote}</p>}
            {stub.laterPaydayOn && <LaterPaydayNote later={stub.laterPaydayOn} contractor={contractor} />}
          </section>
        )}

        {(quickbooks ? stub.originalPdf : stub.pdfAvailable) && (
          <StubPdfButton id={stub.id} filename={stubPdfFilename(stub)}
            label={quickbooks ? 'View original stub (PDF)' : 'Download PDF'} />
        )}
        {(quickbooks ? stub.originalPdf : stub.pdfAvailable) && <StubEmailButton key={`email:${stub.id}`} id={stub.id} />}
        {/* A QuickBooks note is the recorded-adjustment note: the amounts above include it, the PDF doesn't. */}
        {quickbooks && stub.originalPdf && stub.note && (
          <p className="emp-hint">This PDF is the original QuickBooks stub from before the recorded adjustment, so its amounts differ from the ones above.</p>
        )}
      </>}
      <div id={problemId} tabIndex={-1} className="scroll-mt-4">
        <Suspense fallback={null}><SomethingLooksWrong payDate={stub.payDate} /></Suspense>
      </div>
      <PrevNext siblings={siblings} id={stub.id} linkSuffix={linkSuffix} className="emp-prevnext-bottom" newScreen={newScreen} />
    </article>
  );
}

// Re-exported for the Help and Tax forms screens' "Questions" card.
export { QuestionsCard, FormerNotice };
