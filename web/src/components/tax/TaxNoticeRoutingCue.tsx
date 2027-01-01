import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import { formatDate } from '@/lib/display-date';
import { LETTER_AGENCIES, PAYROLL_LETTERS_PATH } from '@/lib/tax-practice';
import type { TaxNoticeRouting } from '@/services/tax-practice';

export function useCanOpenPayrollLetters(): boolean {
  const { user } = useAuth();
  return user?.role !== 'tax_only' && user?.role !== 'client' && user?.capabilities.includes('payroll_operations') === true;
}

export function TaxNoticeRoutingCue({ routing, where = 'form' }: {
  routing?: TaxNoticeRouting;
  where?: 'form' | 'page';
}): ReactElement {
  const canOpen = useCanOpenPayrollLetters();
  const destination = canOpen
    ? <Link to={PAYROLL_LETTERS_PATH} target={where === 'form' ? '_blank' : undefined} rel={where === 'form' ? 'noopener noreferrer' : undefined} className="font-semibold underline underline-offset-4">Tax agency letters</Link>
    : 'Tax agency letters';
  const letter = routing?.letter;
  return (
    <section aria-label="Where this notice belongs" className="space-y-2 rounded-2xl border border-neutral-200 bg-neutral-50 p-4 text-sm leading-6 text-neutral-800">
      {where === 'page' && letter && (
        <div className="[overflow-wrap:anywhere]">
          <p className="font-semibold">{letter.subject} · {LETTER_AGENCIES[letter.agency]}{letter.number ? ` · ${letter.number}` : ''}</p>
          <p>{letter.printed_on && `Dated ${formatDate(letter.printed_on)} · `}{letter.received_on && `Received ${formatDate(letter.received_on)} · `}{letter.answer_by ? `Answer by ${formatDate(letter.answer_by)}` : 'No answer-by date yet'}</p>
        </div>
      )}
      <p>Use {destination} for payroll. If a letter covers both, log the payroll part there and add its reference here.</p>
    </section>
  );
}
