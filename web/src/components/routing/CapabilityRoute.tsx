import type { ReactNode } from 'react';
import { Navigate } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability, type ClientCapability } from '@/hooks/useSelectedCompanyCapability';

function RouteLoader() {
  return (
    <div className="flex min-h-[260px] items-center justify-center">
      <div className="text-center">
        <div className="mx-auto h-8 w-8 animate-spin rounded-full border-2 border-primary-600 border-t-transparent" />
        <p className="mt-3 text-sm text-neutral-500">Loading…</p>
      </div>
    </div>
  );
}

export function CapabilityRoute({
  children,
  capability,
  clientCapability,
}: {
  children: ReactNode;
  capability: string;
  clientCapability?: ClientCapability;
}) {
  const { hasCapability, isLoading } = useAuth();
  const hasClientCapability = useSelectedCompanyCapability(clientCapability ?? 'manage_client_configuration');
  const { loading: companyLoading } = useCompany();

  if (isLoading || (clientCapability && companyLoading)) return <RouteLoader />;
  if (!(clientCapability ? hasClientCapability : hasCapability(capability))) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}
