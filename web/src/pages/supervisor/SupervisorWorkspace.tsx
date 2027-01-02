import { useEffect, useState, type ReactElement } from 'react';
import { Navigate, NavLink, Outlet, Route, Routes, useLocation, useMatch } from 'react-router';
import { KioskLockedBanner, KioskPinHelpPanel } from '@/components/timekeeping/KioskPinHelpPanel';
import { LocationRulesSummary } from '@/components/timekeeping/LocationRulesSummary';
import { RolesAccessGuidePanel } from '@/components/timekeeping/RolesAccessGuidePanel';
import { StatementRequestsBanner, WorkerStatementsPanel } from '@/components/timekeeping/WorkerStatementsPanel';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { useAuth } from '@/contexts/AuthContext';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';
import TimekeepingActivityHistory from '@/pages/TimekeepingActivityHistory';
import TimekeepingLeave from '@/pages/TimekeepingLeave';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import TimekeepingToday from '@/pages/TimekeepingToday';
import TimekeepingWorkforceExports from '@/pages/TimekeepingWorkforceExports';
import api from '@/services/api';
import { supervisorActivityHistoryApi } from '@/services/timekeeping-activity-history';
import { supervisorKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import { timekeepingLocationRulesApi, type LocationRules } from '@/services/timekeeping-location-rules';
import { supervisorTimekeepingLeaveApi } from '@/services/timekeeping-leave';
import { supervisorStatementsApi } from '@/services/timekeeping-statements';
import { supervisorTimekeepingTodayApi } from '@/services/timekeeping-today';
import {
  supervisorTimekeepingReviewsApi,
  timekeepingRolesAccessApi,
  type EmployeeViewLink,
  type RolesAccessGuide,
  type SupervisorContext,
} from '@/services/timekeeping-roles-access';
import { supervisorWorkforceExportsApi } from '@/services/timekeeping-workforce-exports';

function SupervisorRolesAccess(): ReactElement {
  const [guide, setGuide] = useState<RolesAccessGuide | null>(null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    let cancelled = false;
    timekeepingRolesAccessApi.getSupervisorGuide().then(
      (result) => { if (!cancelled) setGuide(result); },
      () => { if (!cancelled) setFailed(true); },
    );
    return () => { cancelled = true; };
  }, []);

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Roles &amp; access</h1>
        <p className="text-sm text-muted-foreground">What you and others can see and change for this company&apos;s time.</p>
      </div>
      {failed && <Alert tone="error">The Roles &amp; access guide did not load. Refresh the page to try again.</Alert>}
      {!guide && !failed && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {guide && <RolesAccessGuidePanel guide={guide} />}
    </div>
  );
}

/** Read-only site location rules (p3.03), so a supervisor knows why a clock-in was refused. */
function SupervisorLocationRules(): ReactElement {
  const [rules, setRules] = useState<LocationRules | null>(null);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    let cancelled = false;
    timekeepingLocationRulesApi.getForSupervisor().then(
      (result) => { if (!cancelled) setRules(result); },
      () => { if (!cancelled) setFailed(true); },
    );
    return () => { cancelled = true; };
  }, []);

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Site location rules</h1>
        <p className="text-sm text-muted-foreground">Where phone clock-ins count as on site. Your firm administrator changes these.</p>
      </div>
      {failed && <Alert tone="error">Site location rules did not load. Refresh the page to try again.</Alert>}
      {!rules && !failed && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {rules && <LocationRulesSummary rules={rules} />}
    </div>
  );
}

function singleView(url: string | null | undefined): EmployeeViewLink[] {
  return url ? [{ company_id: 0, company_name: '', url }] : [];
}

const navLinkClass = ({ isActive }: { isActive: boolean }): string =>
  `inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold ${isActive ? 'bg-primary-50 text-primary-800' : 'text-neutral-700 hover:bg-neutral-100'}`;

const TODAY_PATH = '/supervisor/today';
const REVIEW_PATH = '/supervisor/shifts';
const KIOSK_PINS_PATH = '/supervisor/kiosk-pins';

function SupervisorKioskPins(): ReactElement {
  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Time clock PINs</h1>
        <p className="text-sm text-muted-foreground">Unlock a team member&apos;s number or give them a new PIN, so they can clock in right away.</p>
      </div>
      <KioskPinHelpPanel helpApi={supervisorKioskPinHelpApi} audience="supervisor" />
    </div>
  );
}

const PAY_STUBS_PATH = '/supervisor/pay-stubs';

function SupervisorPayStubs(): ReactElement {
  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Pay stubs</h1>
        <p className="text-sm text-muted-foreground">Send a team member a link to their own pay stub, at the email on their record.</p>
      </div>
      <WorkerStatementsPanel statementsApi={supervisorStatementsApi} audience="supervisor" />
    </div>
  );
}

/**
 * `/supervisor` opens Today (who's in, then what needs attention) where the company has it, and
 * Review shifts otherwise. A link that carries a review filter (`/supervisor?status=pending`, as
 * Today's own links and older emails do) goes straight to Review shifts with the filter kept.
 */
function SupervisorHome({ todayOpen }: { todayOpen: boolean }): ReactElement {
  const { search } = useLocation();
  return <Navigate to={todayOpen && !search ? TODAY_PATH : `${REVIEW_PATH}${search}`} replace />;
}

/**
 * The banners above every page except Today, which lists these requests itself. Only real pages sit
 * inside this layout, so a path that just redirects (`/`, `/supervisor`, an unknown link) never
 * mounts a banner or asks for its data.
 */
function SupervisorBannerLayout({ companyId, statementsOpen }: { companyId: number; statementsOpen: boolean }): ReactElement {
  const onKioskPins = useMatch(KIOSK_PINS_PATH) !== null;
  const onPayStubs = useMatch(PAY_STUBS_PATH) !== null;
  return (
    <>
      {!onKioskPins && <KioskLockedBanner key={companyId} helpApi={supervisorKioskPinHelpApi} to={KIOSK_PINS_PATH} />}
      {statementsOpen && !onPayStubs && (
        <StatementRequestsBanner key={`stubs-${companyId}`} statementsApi={supervisorStatementsApi} to={PAY_STUBS_PATH} />
      )}
      <Outlet />
    </>
  );
}

/**
 * The company-scoped time supervisor workspace (#874): team time review,
 * team leave requests (#878), team hours exports and activity history (#883),
 * time clock PIN help for their review groups (#877), pay stub links to the
 * worker's own email (#880), and the Roles & access guide, nothing else. The API decides every company,
 * review group and self-review question; this shell only chooses a company.
 */
export default function SupervisorWorkspace(): ReactElement {
  const { user } = useAuth();
  const leave = useSignOutToLogin();
  const [context, setContext] = useState<SupervisorContext | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [companyId, setCompanyId] = useState<number | null>(null);

  // The review page is keyed by company and mounts only after this resolves, so
  // its first request already carries the company.
  const selectCompany = (id: number): void => {
    api.setActiveCompanyId(id);
    setCompanyId(id);
  };

  useEffect(() => {
    let cancelled = false;
    timekeepingRolesAccessApi.getSupervisorContext().then(
      (result) => {
        if (cancelled) return;
        const first = result.companies[0]?.id ?? null;
        if (first !== null) api.setActiveCompanyId(first);
        setContext(result);
        setCompanyId(first);
      },
      () => { if (!cancelled) setLoadFailed(true); },
    );
    return () => {
      cancelled = true;
      api.setActiveCompanyId(null);
    };
  }, []);

  const hasCompanies = context !== null && context.companies.length > 0;

  // On a phone the everyday pages show and the rest wait behind More, so the page itself starts
  // near the top. The page you're on always shows.
  const { pathname } = useLocation();
  const [moreOpen, setMoreOpen] = useState(false);
  const moreLinkClass = ({ isActive }: { isActive: boolean }): string =>
    `${navLinkClass({ isActive })} ${moreOpen || isActive ? '' : 'max-sm:hidden'}`;
  useEffect(() => { setMoreOpen(false); }, [pathname]);

  const company = context?.companies.find((item) => item.id === companyId) ?? null;
  // Today needs only the phone clock. Leave requests (#878) follow the Phase 3 rollout:
  // demo companies, or real companies opted into cutoff controls.
  const leaveOpen = company?.leave_requests_available === true;
  const todayOpen = company?.today_available === true;
  // Pay stub links can be off for a company; then nothing asks for pay stub requests (no refused call).
  const statementsOpen = company?.statements_available === true;
  const statementsHidden = company?.statements_available === false;
  // The auth payload's URL only stands in until the context loads; after that
  // the context is the answer, including "none".
  const employeeViews: EmployeeViewLink[] = context
    ? (context.employee_app_urls?.length
      ? [...context.employee_app_urls].sort((a, b) => Number(b.company_id === companyId) - Number(a.company_id === companyId))
      : singleView(context.employee_app_url))
    : (user?.employee_app_urls?.length ? user.employee_app_urls : singleView(user?.employee_app_url));

  // Toasts belong to the login and the selected company: a company switch
  // clears them, while moving between pages of one company keeps a success.
  const feedbackScope = `${user?.id ?? 'signed-out'}:supervisor:${companyId ?? 'none'}`;

  return (
    <FeedbackProvider scopeKey={feedbackScope}>
      <div className="min-h-dvh bg-neutral-50">
        <header className="border-b border-neutral-200 bg-white">
          <div className="mx-auto flex max-w-6xl flex-wrap items-center justify-between gap-3 px-4 py-3 sm:px-6">
            <div className="min-w-0">
              <p className="text-base font-semibold text-neutral-950">Team time</p>
              <p className="truncate text-sm text-neutral-600">{company ? company.name : user?.name}</p>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              {employeeViews.map((view) => (
                <a key={view.company_id} href={view.url} className="inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-primary-700 underline underline-offset-4">
                  {employeeViews.length > 1 ? `My employee view · ${view.company_name}` : 'My employee view'}
                </a>
              ))}
              <Button type="button" variant="outline" size="sm" onClick={() => { void leave(); }}>Sign out</Button>
            </div>
          </div>
          {hasCompanies && (
            <div className="mx-auto flex max-w-6xl flex-col gap-2 px-4 pb-3 sm:flex-row sm:items-center sm:justify-between sm:px-6">
              <nav aria-label="Supervisor" className="grid min-w-0 grid-cols-2 gap-1 sm:flex sm:flex-wrap">
                {todayOpen && <NavLink to={TODAY_PATH} className={navLinkClass}>Today</NavLink>}
                <NavLink to={REVIEW_PATH} className={navLinkClass}>Review shifts</NavLink>
                {leaveOpen && <NavLink to="/supervisor/leave" className={navLinkClass}>Leave requests</NavLink>}
                <NavLink to="/supervisor/hours" className={navLinkClass}>Team hours</NavLink>
                <button
                  type="button"
                  aria-expanded={moreOpen}
                  aria-controls="supervisor-more-pages"
                  onClick={() => setMoreOpen((open) => !open)}
                  className="inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-neutral-700 hover:bg-neutral-100 sm:hidden"
                >
                  {moreOpen ? 'Show less' : 'More pages'}
                </button>
                <div id="supervisor-more-pages" className="contents">
                  <NavLink to="/supervisor/activity" className={moreLinkClass}>Activity</NavLink>
                  <NavLink to={KIOSK_PINS_PATH} className={moreLinkClass}>Time clock PINs</NavLink>
                  {!statementsHidden && <NavLink to={PAY_STUBS_PATH} className={moreLinkClass}>Pay stubs</NavLink>}
                  <NavLink to="/supervisor/roles-access" className={moreLinkClass}>Roles &amp; access</NavLink>
                  <NavLink to="/supervisor/location-rules" className={moreLinkClass}>Location rules</NavLink>
                </div>
              </nav>
              {context.companies.length > 1 && (
                <label className="flex shrink-0 items-center gap-2 text-sm text-neutral-700">
                  Company
                  <select
                    className="min-h-11 max-w-[14rem] rounded-lg border border-neutral-300 bg-white px-2 text-sm"
                    value={companyId ?? ''}
                    onChange={(event) => selectCompany(Number(event.target.value))}
                  >
                    {context.companies.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
                  </select>
                </label>
              )}
            </div>
          )}
        </header>
        <main className="mx-auto max-w-6xl px-4 py-6 sm:px-6">
          {loadFailed && <Alert tone="error">Your supervisor workspace did not load. Refresh the page to try again.</Alert>}
          {!context && !loadFailed && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
          {context && context.companies.length === 0 && (
            <Alert tone="info">No company has team time review switched on for you yet. Your firm administrator turns it on.</Alert>
          )}
          {context && companyId !== null && (
            <Routes>
              {todayOpen && (
                <Route
                  path={TODAY_PATH}
                  element={<TimekeepingToday key={companyId} audience="supervisor" todayApi={supervisorTimekeepingTodayApi} />}
                />
              )}
              <Route path="/supervisor" element={<SupervisorHome todayOpen={todayOpen} />} />
              <Route element={<SupervisorBannerLayout companyId={companyId} statementsOpen={statementsOpen} />}>
                <Route
                  path={REVIEW_PATH}
                  element={
                    <TimekeepingShiftReview
                      key={companyId}
                      audience="supervisor"
                      reviewsApi={supervisorTimekeepingReviewsApi}
                      todayPath={todayOpen ? TODAY_PATH : undefined}
                    />
                  }
                />
                {leaveOpen && (
                  <Route
                    path="/supervisor/leave"
                    element={<TimekeepingLeave key={companyId} audience="supervisor" leaveApi={supervisorTimekeepingLeaveApi} />}
                  />
                )}
                <Route
                  path="/supervisor/hours"
                  element={<TimekeepingWorkforceExports key={companyId} audience="supervisor" exportsApi={supervisorWorkforceExportsApi} />}
                />
                <Route
                  path="/supervisor/activity"
                  element={<TimekeepingActivityHistory key={companyId} audience="supervisor" historyApi={supervisorActivityHistoryApi} />}
                />
                <Route path={KIOSK_PINS_PATH} element={<SupervisorKioskPins key={companyId} />} />
                {/* Where pay stub links are off the page has nothing to load, so the route falls through to the redirect. */}
                {!statementsHidden && <Route path={PAY_STUBS_PATH} element={<SupervisorPayStubs key={companyId} />} />}
                <Route path="/supervisor/roles-access" element={<SupervisorRolesAccess key={companyId} />} />
                <Route path="/supervisor/location-rules" element={<SupervisorLocationRules key={companyId} />} />
              </Route>
              <Route path="*" element={<Navigate to="/supervisor" replace />} />
            </Routes>
          )}
        </main>
      </div>
    </FeedbackProvider>
  );
}
