import { useState, type ReactElement, type ReactNode } from 'react';
import { Link } from 'react-router';
import { Signpost } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { Fold } from './ReturnCard';
import type { TaxNoticeRouting } from '@/services/tax-practice';

/** The employer payroll forms the server names (TaxReturn::NOTICE_ROUTING), used until a return supplies them. */
const DEFAULT_PAYROLL_FORMS = ['941', 'W-1', 'SSA', 'W-2'];

/**
 * Shown on every Notice Response, and while one is being created, so each
 * agency letter is logged once, in the right module: employer payroll
 * notices go to Payroll's Agency Notices; income-tax and Guam GRT notices
 * stay in Tax Practice.
 */
/** "941", "941 and W-2", "941, W-1, and W-2". */
function formList(forms: string[]): string {
  if (forms.length <= 2) return forms.join(' and ');
  return `${forms.slice(0, -1).join(', ')}, and ${forms[forms.length - 1]}`;
}

interface TaxNoticeRoutingCueProps {
  routing?: TaxNoticeRouting;
  /** In the create or edit form the reference field is below; on the return's page it's under Edit details. */
  where?: 'form' | 'page';
}

function useCanOpenPayrollLetters(): boolean {
  const { user } = useAuth();
  return user?.role !== 'tax_only' && user?.role !== 'client' && user?.capabilities.includes('payroll_operations') === true;
}

function AgencyLettersAnchor({ newTab = false }: { newTab?: boolean }): ReactElement {
  return <Link to="/app/agency-notices" target={newTab ? '_blank' : undefined} rel={newTab ? 'noopener noreferrer' : undefined} className="font-semibold underline underline-offset-4">Tax agency letters</Link>;
}

export function PayrollAgencyLettersLink(): ReactElement | null {
  if (!useCanOpenPayrollLetters()) return null;
  return (
    <>
      For employer payroll notices, open{' '}
      <AgencyLettersAnchor />.
    </>
  );
}

/** On the letter's own page the rest is one press away, so the letter itself comes first. */
function RoutingMore({ folded, children }: { folded: boolean; children: ReactNode }): ReactElement {
  const [open, setOpen] = useState(false);
  return folded ? <Fold label="Which letters go where" open={open} onOpenChange={setOpen}>{children}</Fold> : <>{children}</>;
}

export function TaxNoticeRoutingCue({ routing, where = 'form' }: TaxNoticeRoutingCueProps): ReactElement {
  const canOpen = useCanOpenPayrollLetters();
  const listed = routing?.payroll_agency_notice_forms?.length ? routing.payroll_agency_notice_forms : DEFAULT_PAYROLL_FORMS;
  const forms = listed.filter((form) => form !== 'SSA');
  const destination = 'Tax agency letters';
  const covered = [
    ...(forms.length ? [`Forms ${formList(forms)}`] : []),
    ...(listed.includes('SSA') ? ['SSA filings'] : []),
    'Guam DOL letters',
  ];
  return (
    <section
      aria-label="Where this notice belongs"
      className="rounded-2xl border border-warning-300 bg-warning-50 px-4 py-3 text-sm leading-6 text-warning-950"
    >
      <p className="flex items-start gap-2 font-bold">
        <Signpost aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
        <span>Is this an employer payroll notice? Log it in {canOpen ? <AgencyLettersAnchor newTab={where === 'form'} /> : destination}, not here.</span>
      </p>
      <RoutingMore folded={where === 'page'}>
      <p className="mt-1">
        Notices about {`${covered.slice(0, -1).join(', ')}, and ${covered[covered.length - 1]}`} belong in {destination}. Income-tax and Guam GRT notices stay here in Tax Practice.
      </p>
      <p className="mt-1">
        If one letter covers both, log the payroll part in {destination} and enter its reference as the “Payroll notice
        reference”{where === 'form' ? ' below' : ' under Edit details'}.
      </p>
      </RoutingMore>
    </section>
  );
}
