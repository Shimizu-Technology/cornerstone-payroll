import { useContext, useEffect, useState } from 'react';
import { Link } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { RemittanceQueueAvailabilityContext } from '@/hooks/useRemittanceQueueAvailability';
import { remittanceQueueApi } from '@/services/remittance-queue';

export function RemittanceQueueLink() {
  const { user } = useAuth();
  const { activeOrganizationId } = useCompany();
  // Inside the signed-in layout the answer is already being fetched there.
  const layoutAvailable = useContext(RemittanceQueueAvailabilityContext);
  const scope = `${user?.id}:${activeOrganizationId}`;
  const [availableScope, setAvailableScope] = useState<string | null>(null);

  useEffect(() => {
    if (!user?.id || layoutAvailable !== null) return;
    const controller = new AbortController();
    void remittanceQueueApi.availability(controller.signal).then(
      ({ available }) => { if (!controller.signal.aborted) setAvailableScope(available ? scope : null); },
      () => { if (!controller.signal.aborted) setAvailableScope(null); },
    );
    return () => controller.abort();
  }, [layoutAvailable, scope, user?.id]);

  if (layoutAvailable === null ? availableScope !== scope : !layoutAvailable) return null;
  return <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4" to="/app/remittance-queue">Withheld money</Link>;
}
