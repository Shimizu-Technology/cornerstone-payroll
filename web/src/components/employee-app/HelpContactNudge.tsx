import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { canWriteCompany } from '@/lib/company-write-access';
import { employeeAppSettingsPath } from '@/lib/routes';
import { employeeAppSettingsApi } from '@/services/employee-app-settings-api';

/**
 * Shown while turning the employee app on for a company with no Help
 * contacts: a nudge, never a block. Workers have no messages in the app, so
 * Help and the pay stub's "Something looks wrong?" are how they reach someone.
 * Only for someone who can set the contacts up; a failed lookup shows nothing.
 */
export function HelpContactNudge({ companyName }: { companyName: string }): ReactElement | null {
  const { activeCompany } = useCompany();
  const hasAdministration = useSelectedCompanyCapability('manage_client_administration');
  const canSet = hasAdministration && canWriteCompany(activeCompany, 'manage_client_administration');
  const companyId = activeCompany?.id ?? null;
  const [count, setCount] = useState<{ companyId: number; count: number } | null>(null);

  useEffect(() => {
    if (!canSet || companyId == null) return undefined;
    let cancelled = false;
    employeeAppSettingsApi('staff').get(companyId)
      .then((response) => { if (!cancelled) setCount({ companyId, count: response.data.help_contacts.length }); })
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, [canSet, companyId]);

  if (!canSet || companyId == null || count?.companyId !== companyId || count.count > 0) return null;
  return (
    <div role="note" className="rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm text-neutral-900" data-testid="help-contact-nudge">
      <p className="font-semibold">Add a Help contact too</p>
      <p className="mt-1 text-neutral-700">
        No one is set up yet. Employees with a question about their pay will only see “Ask your manager at {companyName}.”
        Add the name, phone and email of someone who can help. You can still turn the app on now.
      </p>
      <Link to={employeeAppSettingsPath(companyId)} className="mt-2 inline-flex min-h-11 items-center font-semibold text-primary-800 underline">
        Set up Help contacts
      </Link>
    </div>
  );
}
