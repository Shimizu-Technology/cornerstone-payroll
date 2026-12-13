import type { ReactNode } from 'react';
import { Navigate } from 'react-router';
import { PageLoader } from '@/components/routing/PageLoader';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability, type ClientCapability } from '@/hooks/useSelectedCompanyCapability';

export function CapabilityRoute({
  children,
  capability,
  clientCapability,
  requireCompany = false,
}: {
  children: ReactNode;
  capability: string;
  clientCapability?: ClientCapability;
  requireCompany?: boolean;
}) {
  const { hasCapability, isLoading } = useAuth();
  const hasClientCapability = useSelectedCompanyCapability(clientCapability ?? 'manage_client_configuration');
  const { activeCompany, activeCompanyId, loading: companyLoading } = useCompany();

  if (isLoading || ((clientCapability || requireCompany) && companyLoading)) return <PageLoader />;
  if (requireCompany && (!activeCompany || activeCompanyId == null || activeCompany.id !== activeCompanyId)) {
    return <Navigate to="/app" replace />;
  }
  if (!(clientCapability ? hasClientCapability : hasCapability(capability))) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}
