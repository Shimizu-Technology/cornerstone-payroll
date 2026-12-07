import { useEffect, useState, type ReactElement } from 'react';
import { Navigate, NavLink, Route, Routes } from 'react-router';
import { RolesAccessGuidePanel } from '@/components/timekeeping/RolesAccessGuidePanel';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import TimekeepingShiftReview from '@/pages/TimekeepingShiftReview';
import api from '@/services/api';
import {
  supervisorTimekeepingReviewsApi,
  timekeepingRolesAccessApi,
  type RolesAccessGuide,
  type SupervisorContext,
} from '@/services/timekeeping-roles-access';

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

const navLinkClass = ({ isActive }: { isActive: boolean }): string =>
  `inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold ${isActive ? 'bg-primary-50 text-primary-800' : 'text-neutral-700 hover:bg-neutral-100'}`;

/**
 * The company-scoped time supervisor workspace (#874): team time review and
 * the Roles & access guide, nothing else. The API decides every company,
 * review group and self-review question; this shell only chooses a company.
 */
export default function SupervisorWorkspace(): ReactElement {
  const { user, signOut } = useAuth();
  const [context, setContext] = useState<SupervisorContext | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [companyId, setCompanyId] = useState<number | null>(null);
  const [signingOut, setSigningOut] = useState(false);

  useEffect(() => {
    let cancelled = false;
    timekeepingRolesAccessApi.getSupervisorContext().then(
      (result) => {
        if (cancelled) return;
        setContext(result);
        setCompanyId(result.companies[0]?.id ?? null);
      },
      () => { if (!cancelled) setLoadFailed(true); },
    );
    return () => { cancelled = true; };
  }, []);

  // Set before the review page mounts (it is keyed by company) so its first request carries the company.
  if (companyId !== null && api.getActiveCompanyId() !== companyId) api.setActiveCompanyId(companyId);

  const company = context?.companies.find((item) => item.id === companyId) ?? null;
  const employeeAppUrl = context?.employee_app_url ?? user?.employee_app_url ?? null;

  const leave = async (): Promise<void> => {
    setSigningOut(true);
    try {
      await signOut({ redirectUrl: '/login' });
    } finally {
      setSigningOut(false);
    }
  };

  return (
    <div className="min-h-dvh bg-neutral-50">
      <header className="border-b border-neutral-200 bg-white">
        <div className="mx-auto flex max-w-6xl flex-wrap items-center justify-between gap-3 px-4 py-3 sm:px-6">
          <div className="min-w-0">
            <p className="text-base font-semibold text-neutral-950">Team time</p>
            <p className="truncate text-sm text-neutral-600">{company ? company.name : user?.name}</p>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {employeeAppUrl && (
              <a href={employeeAppUrl} className="inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-primary-700 underline underline-offset-4">
                My employee view
              </a>
            )}
            <Button type="button" variant="outline" size="sm" loading={signingOut} onClick={() => { void leave(); }}>Sign out</Button>
          </div>
        </div>
        <nav aria-label="Supervisor" className="mx-auto flex max-w-6xl flex-wrap items-center gap-2 px-4 pb-3 sm:px-6">
          <NavLink to="/supervisor" end className={navLinkClass}>Review shifts</NavLink>
          <NavLink to="/supervisor/roles-access" className={navLinkClass}>Roles &amp; access</NavLink>
          {context && context.companies.length > 1 && (
            <label className="ml-auto flex items-center gap-2 text-sm text-neutral-700">
              Company
              <select
                className="min-h-11 max-w-[14rem] rounded-lg border border-neutral-300 bg-white px-2 text-sm"
                value={companyId ?? ''}
                onChange={(event) => setCompanyId(Number(event.target.value))}
              >
                {context.companies.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
              </select>
            </label>
          )}
        </nav>
      </header>
      <main className="mx-auto max-w-6xl px-4 py-6 sm:px-6">
        {loadFailed && <Alert tone="error">Your supervisor workspace did not load. Refresh the page to try again.</Alert>}
        {!context && !loadFailed && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
        {context && context.companies.length === 0 && (
          <Alert tone="info">No company has team time review switched on for you yet. Your firm administrator turns it on.</Alert>
        )}
        {context && companyId !== null && (
          <Routes>
            <Route
              path="/supervisor"
              element={<TimekeepingShiftReview key={companyId} audience="supervisor" reviewsApi={supervisorTimekeepingReviewsApi} />}
            />
            <Route path="/supervisor/roles-access" element={<SupervisorRolesAccess key={companyId} />} />
            <Route path="*" element={<Navigate to="/supervisor" replace />} />
          </Routes>
        )}
      </main>
    </div>
  );
}
