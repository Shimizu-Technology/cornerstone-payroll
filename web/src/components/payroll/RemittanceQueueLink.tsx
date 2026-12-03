import { useEffect, useState } from 'react';
import { Link } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { remittanceQueueApi } from '@/services/remittance-queue';

export function RemittanceQueueLink() {
  const { user } = useAuth();
  const { activeOrganizationId } = useCompany();
  const scope = `${user?.id}:${activeOrganizationId}`;
  const [availableScope, setAvailableScope] = useState<string | null>(null);

  useEffect(() => {
    if (!user?.id) return;
    const controller = new AbortController();
    void remittanceQueueApi.availability(controller.signal).then(
      ({ available }) => { if (!controller.signal.aborted) setAvailableScope(available ? scope : null); },
      () => { if (!controller.signal.aborted) setAvailableScope(null); },
    );
    return () => controller.abort();
  }, [scope, user?.id]);

  if (availableScope !== scope) return null;
  return <Link className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline underline-offset-4" to="/app/remittance-queue">Withheld money</Link>;
}
