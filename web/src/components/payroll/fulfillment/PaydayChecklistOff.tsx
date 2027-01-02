import type { ReactElement } from 'react';
import { Mail } from 'lucide-react';
import { ButtonLink } from '@/components/ui/button';
import { buttonClassName } from '@/components/ui/button-styles';
import { Alert } from '@/components/ui/alert';
import { useAuth } from '@/contexts/AuthContext';
import { companyPackagePath, organizationPackagePath } from '@/lib/routes';

/** The client switch's name on the client's plan & features page. */
export const CLIENT_STEPS_SWITCH = 'Run deadlines & cycle reminders';
const FIRM_FEATURES_TAB = 'switches';

/** What the whole checklist is for, before anyone is asked to turn it on. */
function whatItDoes(scope: 'firm' | 'client'): string {
  return scope === 'firm'
    ? 'When it’s on, every payroll you finish gets a list of what is left to do, such as confirming a tax deposit or sending the client a summary. Staff tick each one off, so nothing is missed on payday.'
    : 'When they’re on, every payroll you finish for this client gets these steps, each with a person and a due date.';
}

/**
 * One message and one button for a checklist that is switched off. The firm
 * switch adds the list to pay runs; the client switch adds the check steps.
 * People who can turn it on go straight to the switch; everyone else gets an
 * email to send to the person who can. Nothing is turned on from here.
 */
export function PaydayChecklistOff({ scope, companyId, companyName }: { scope: 'firm' | 'client'; companyId: number; companyName: string }): ReactElement {
  const auth = useAuth();
  const canTurnOn = scope === 'firm'
    ? auth.hasCapability('manage_organization_modules')
    : auth.isAdmin && auth.hasCapability('manage_organization');
  const title = scope === 'firm' ? 'The payday checklist is off for your firm' : `The standard steps are off for ${companyName}`;
  const to = scope === 'firm' ? organizationPackagePath(FIRM_FEATURES_TAB) : `${companyPackagePath(companyId)}#company-modules`;
  const where = scope === 'firm' ? 'Firm plan & defaults, under Firm features' : `${companyName}’s plan & features, called “${CLIENT_STEPS_SWITCH}”`;
  const email = `mailto:?${[
    ['subject', `Please turn on the payday checklist${scope === 'client' ? ` for ${companyName}` : ''}`],
    ['body', `Could you turn on the payday checklist${scope === 'client' ? ` for ${companyName}` : ' for our firm'}? The switch is in ${where}:\n${window.location.origin}${to}`],
  ].map(([key, value]) => `${key}=${encodeURIComponent(value)}`).join('&')}`;

  return (
    <Alert tone="info" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div className="min-w-0 space-y-1">
        <p className="text-base font-semibold text-neutral-950">{title}</p>
        <p>{whatItDoes(scope)}</p>
        <p>{canTurnOn
          ? `The switch is in ${where}.`
          : `${scope === 'firm' ? 'An organization admin at your firm' : 'An admin at your firm'} can turn it on.`}</p>
      </div>
      {canTurnOn
        ? <ButtonLink to={to} className="shrink-0">Go to the switch</ButtonLink>
        : <a href={email} className={buttonClassName({}, 'shrink-0')}><Mail aria-hidden="true" className="mr-2 h-4 w-4" />Ask an admin</a>}
    </Alert>
  );
}
