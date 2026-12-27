import type { ReactElement } from 'react';
import { Mail, Phone } from 'lucide-react';
import { useCompany } from '@/contexts/CompanyContext';
import { useFirmContact } from '@/hooks/useFirmContact';
import { cn } from '@/lib/utils';
import { mailtoHref, telHref } from '@/employee/format';

const LINK = 'inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2 hover:text-primary-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 sm:min-h-9';

/**
 * Who a client calls or emails with a question: the firm running the open
 * company, with its phone number and email printed beside Call and Email (a
 * phone with no mail app still shows the address). With neither set it says
 * to ask a manager at the company, and never makes a number up.
 *
 * quiet: one small line for people who can also write in Messages, shown
 * only when the firm set a number or email.
 */
export function WhoToCall({ question = 'Questions?', quiet = false, className = '' }: {
  question?: string; quiet?: boolean; className?: string;
}): ReactElement | null {
  const { ready, contact } = useFirmContact();
  const { activeCompany } = useCompany();
  if (!ready) return null;

  const phone = contact?.support_phone ?? null;
  const email = contact?.support_email ?? null;
  const firm = contact?.firm_name ?? null;

  if (!phone && !email) {
    if (quiet) return null;
    const company = contact?.company_name || activeCompany?.name || 'your company';
    return (
      <p role="note" className={cn('text-sm text-neutral-700', className)} data-testid="who-to-call">
        {question} Ask a manager at {company}.
      </p>
    );
  }

  const verb = phone && email ? 'Call or email' : phone ? 'Call' : 'Email';
  const lines = (
    <>
      {phone && (
        <span className="flex flex-wrap items-center gap-x-2">
          <Phone className="h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />
          <span className="font-medium text-neutral-900">{phone}</span>
          <a className={LINK} href={telHref(phone)} aria-label={`Call ${firm}`}>Call</a>
        </span>
      )}
      {email && (
        <span className="flex min-w-0 flex-wrap items-center gap-x-2">
          <Mail className="h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />
          <span className="min-w-0 font-medium text-neutral-900 [overflow-wrap:anywhere]">{email}</span>
          <a className={LINK} href={mailtoHref(email)} aria-label={`Email ${firm}`}>Email</a>
        </span>
      )}
    </>
  );

  if (quiet) {
    return (
      <div role="note" className={cn('flex flex-wrap items-center gap-x-4 text-xs text-neutral-700', className)} data-testid="who-to-call">
        <span>Urgent? {verb} {firm}:</span>
        {lines}
      </div>
    );
  }

  return (
    <div role="note" className={cn('space-y-1 rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800', className)} data-testid="who-to-call">
      <p>{question} {verb} {firm}.</p>
      <div className="flex flex-col gap-y-0.5 sm:flex-row sm:flex-wrap sm:gap-x-6">{lines}</div>
    </div>
  );
}
