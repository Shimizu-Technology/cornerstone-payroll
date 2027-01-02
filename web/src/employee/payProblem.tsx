// "Something looks wrong?" at the end of every pay stub, and under the stub's
// PDF on a phone (round 1: "Pay looks short", every tester). It names the
// company's Help contacts with their phone and email as text and Call, Text and
// Email links, or Help's fallback when none are set up. Workers have no
// messages in the app, so nothing is sent from here: each link opens the
// phone's own call, text or mail.
import type { ReactElement } from 'react';
import { useContext, useId } from 'react';
import { formatDate } from '@/lib/display-date';
import { EmployeeSessionContext, useBrand, useIsContractor } from './contexts';
import { ContactsOrFallback } from './whoToTell';

export function SomethingLooksWrong({ payDate }: { payDate: string | null }): ReactElement {
  const brand = useBrand();
  const contractor = useIsContractor();
  const allowCopy = useContext(EmployeeSessionContext)?.readOnly === false;
  const headingId = useId();
  const company = brand.isFallback ? (contractor ? 'the company' : 'your employer') : brand.name;
  const payday = payDate ? `the payday (${formatDate(payDate)})` : 'the payday';
  const example = contractor ? 'an amount that doesn’t match your invoice' : 'missing hours or a wrong amount';
  const day = payDate ? formatDate(payDate) : null;
  // Which payment it is, so the company doesn't have to ask. No amounts: this can land in a shared inbox.
  const message = {
    subject: day ? `Question about my ${day} ${contractor ? 'payment' : 'pay stub'}` : `Question about my ${contractor ? 'payment' : 'pay stub'}`,
    body: day
      ? `Hi, something looks wrong with my ${contractor ? 'payment' : 'pay'} dated ${day}${brand.isFallback ? '' : ` from ${brand.name}`}. What looks wrong: `
      : `Hi, something looks wrong with my ${contractor ? 'payment' : 'pay'}${brand.isFallback ? '' : ` from ${brand.name}`}. What looks wrong: `,
  };
  return (
    <section aria-labelledby={headingId} className="emp-stub-problem space-y-3" data-testid="stub-something-wrong">
      <h3 id={headingId} className="emp-h3">Something looks wrong?</h3>
      <p className="text-neutral-700">
        Tell {company}. Have these ready: {payday}, and what looks wrong, like {example}.
      </p>
      <ContactsOrFallback allowCopy={allowCopy} lead="Call, text or email:" message={message}
        hint={`Call, Text and Email open your device’s apps.${day ? ` A text or email starts with which ${contractor ? 'payment' : 'payday'} it is.` : ''}`} />
    </section>
  );
}
