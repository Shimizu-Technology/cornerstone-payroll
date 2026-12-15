import type { ReactElement } from 'react';
import { TaxOnlyAccessNotice } from '@/components/auth/TaxOnlyAccessNotice';
import { useAuth } from '@/contexts/AuthContext';

/**
 * Where a Tax-only login goes. Merge-dark: Tax Practice opens only with a Tax
 * grant while the organization's workspace switch is on (both from /auth/me),
 * so a live Tax-only login keeps today's notice and never sends a refused
 * Tax request.
 */
export function TaxOnlyEntry({ workspace }: { workspace: ReactElement }): ReactElement {
  const { user } = useAuth();
  return user?.tax_staff === true && user.tax_workspace_active === true ? workspace : <TaxOnlyAccessNotice />;
}
