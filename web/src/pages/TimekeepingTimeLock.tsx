import { useCallback, useState, type ReactElement } from 'react';
import { Navigate } from 'react-router';
import { PageContainer } from '@/components/layout/PageContainer';
import { PageLoader } from '@/components/routing/PageLoader';
import { TimeLockPanel } from '@/components/timekeeping/TimeLockPanel';
import { Alert } from '@/components/ui/alert';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { staffCutoffApi } from '@/services/timekeeping-cutoff';

/**
 * The Time lock card on its own page, for staff given time-lock rights for a client who can't open
 * Review shifts (W-D). It never loads shift review. Review shifts has the same card for everyone else.
 */
export default function TimekeepingTimeLock(): ReactElement {
  const { isLoading } = useAuth();
  const { activeCompany, activeCompanyId, loading } = useCompany();
  const reviewsShifts = useSelectedCompanyCapability('manage_client_configuration');

  if (isLoading || loading) return <PageLoader />;
  if (!activeCompany || activeCompany.id !== activeCompanyId) return <Navigate to="/app" replace />;
  if (reviewsShifts) return <Navigate to={`/companies/${activeCompany.id}/timekeeping-review`} replace />;
  if (activeCompany.can_lock_time !== true) return <Navigate to="/app" replace />;
  return <TimeLockWorkspace key={activeCompany.id} companyName={activeCompany.name} />;
}

function TimeLockWorkspace({ companyName }: { companyName: string }): ReactElement {
  const [unavailable, setUnavailable] = useState(false);
  const [refreshToken, setRefreshToken] = useState(0);
  const markUnavailable = useCallback(() => setUnavailable(true), []);

  return (
    <PageContainer className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Time lock</h1>
        <p className="text-sm text-neutral-600">Close {companyName}’s time once its shifts are checked.</p>
      </div>
      {unavailable ? (
        <Alert tone="info">You can’t lock time for this client right now. Ask an organization admin if you still need to.</Alert>
      ) : (
        <TimeLockPanel
          audience="staff"
          cutoffApi={staffCutoffApi}
          showLocks
          canFixShifts={false}
          refreshToken={refreshToken}
          onLocksChanged={() => setRefreshToken((value) => value + 1)}
          onLocksUnavailable={markUnavailable}
        />
      )}
    </PageContainer>
  );
}
