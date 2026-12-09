import { useState, type ReactElement } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowRight } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { TaxCounselSection } from '@/components/tax-setup/TaxCounselSection';
import { TaxGrantsSection } from '@/components/tax-setup/TaxGrantsSection';
import { TaxSwitchesSection } from '@/components/tax-setup/TaxSwitchesSection';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { TAX_HOME_PATH } from '@/lib/tax-practice';
import { supportToken } from '@/support/grant';

/**
 * Tax Practice setup for organization and platform admins: the Tax switches
 * with their readiness checks, who has Tax access, and (platform admins)
 * counsel clearance. A platform admin opens another organization's setup
 * from Organizations (?organization=<id>).
 */
export function TaxPracticeSetup(): ReactElement {
  const { user, isSuperAdmin, refreshUser } = useAuth();
  const { activeOrganizationId } = useCompany();
  const [params] = useSearchParams();
  const [switchesKey, setSwitchesKey] = useState(0);
  // Grants and counsel clearance show only once the organization has Tax switches,
  // so a live organization without Tax Practice shows nothing to change.
  const [taxAvailable, setTaxAvailable] = useState<{ organizationId: number; available: boolean }>();
  const requested = Number(params.get('organization'));
  const organizationId = isSuperAdmin && Number.isSafeInteger(requested) && requested > 0
    ? requested
    : activeOrganizationId ?? user?.organization_id ?? null;

  return (
    <div>
      <Header
        title="Tax Practice setup"
        organizationWide
        description="Turn on Tax Practice for your firm and choose who can use it. Tax records stay separate from payroll."
      />
      <div className="mx-auto max-w-4xl space-y-8 p-4 sm:p-6 lg:p-8">
        {supportToken ? (
          <Alert tone="info">Support views can’t open Tax Practice setup. Leave the support view and sign in as yourself.</Alert>
        ) : !organizationId ? (
          <Alert tone="warning">Choose an organization first.</Alert>
        ) : (
          <>
            {user?.tax_staff && user.tax_workspace_active && (
              <Link to={TAX_HOME_PATH} className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-primary-700 underline-offset-4 hover:underline">
                Open Tax Practice<ArrowRight aria-hidden="true" className="h-4 w-4" />
              </Link>
            )}
            <TaxSwitchesSection
              key={`${organizationId}-${switchesKey}`}
              organizationId={organizationId}
              onLoaded={(available) => setTaxAvailable({ organizationId, available })}
              onSwitched={() => { void refreshUser().catch(() => undefined); }}
            />
            {taxAvailable?.organizationId === organizationId && taxAvailable.available && (
              <>
                <TaxGrantsSection organizationId={organizationId} />
                {isSuperAdmin && <TaxCounselSection organizationId={organizationId} onChanged={() => setSwitchesKey((value) => value + 1)} />}
              </>
            )}
          </>
        )}
      </div>
    </div>
  );
}
