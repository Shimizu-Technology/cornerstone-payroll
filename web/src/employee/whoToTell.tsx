// Who a worker tells when something needs a person: the company's Help
// contacts (M4-9a), with each phone number and email printed as text beside
// Call, Text and Email, so they work on a phone with no mail app set up
// (round 1). With no contacts set up, the same fallback Help has always used:
// "Ask your manager at {company}" and the company's main line. Never Cornerstone.
// Nothing here sends anything: every action is the phone's own call, text or mail.
import { useState, type ReactElement } from 'react';
import { CircleHelp, Copy, Mail, MessageSquare, Phone } from 'lucide-react';
import { formatPhone } from '@/lib/display-phone';
import { askManager, possessive } from './brand';
import type { HelpContact } from './contracts';
import { useBrand, useIsContractor } from './contexts';
import { mailtoHref, smsHref, telHref } from './format';
import { EmpButton, LoadProblem, Placeholder, SkeletonRows } from './ui';
import { useHelpContacts } from './helpContacts';

/** What an email or text starts with. Nothing is sent until the person presses Send in their own app. */
export interface ReadyMessage { subject: string; body: string }

export function ContactRow({ contact, allowCopy = false, message }: { contact: HelpContact; allowCopy?: boolean; message?: ReadyMessage }): ReactElement {
  const [copyStatus, setCopyStatus] = useState('');
  const phone = contact.phone ? formatPhone(contact.phone) : null;
  async function copyPhone(): Promise<void> {
    if (!phone) return;
    try {
      await navigator.clipboard.writeText(phone);
      setCopyStatus('Number copied.');
    } catch {
      setCopyStatus('Select the number above to copy it.');
    }
  }
  return (
    <li className="emp-contact">
      <div className="min-w-0">
        <p className="emp-row-title break-words">{contact.name}</p>
        {contact.role && <p className="emp-row-sub">{contact.role}</p>}
        {/* Printed as well as linked: a phone with no mail app, or a desk phone, still has them. */}
        {phone && <p className="emp-contact-text" data-testid="contact-phone">{phone}</p>}
        {contact.email && <p className="emp-contact-text break-all" data-testid="contact-email">{contact.email}</p>}
      </div>
      <div className="emp-contact-actions">
        {contact.phone && (
          <a className="emp-btn emp-btn-primary emp-btn-small" href={telHref(contact.phone)} aria-label={`Call ${contact.name}, ${phone}`}>
            <Phone aria-hidden="true" className="size-5" />Call
          </a>
        )}
        {phone && allowCopy && (
          <EmpButton variant="secondary" className="emp-btn-small" aria-label={`Copy number for ${contact.name}`} onClick={() => { void copyPhone(); }}>
            <Copy aria-hidden="true" className="size-5" />Copy number
          </EmpButton>
        )}
        {contact.phone && contact.textOk && (
          <a className="emp-btn emp-btn-secondary emp-btn-small" href={smsHref(contact.phone, message?.body)} aria-label={`Text ${contact.name}, ${phone}`}>
            <MessageSquare aria-hidden="true" className="size-5" />Text
          </a>
        )}
        {contact.email && (
          <a className="emp-btn emp-btn-secondary emp-btn-small" href={mailtoHref(contact.email, message)} aria-label={`Email ${contact.name}, ${contact.email}`}>
            <Mail aria-hidden="true" className="size-5" />Email
          </a>
        )}
      </div>
      <span className={copyStatus ? 'emp-hint basis-full' : 'sr-only'} role="status">{copyStatus}</span>
    </li>
  );
}

/** The company's main line, printed and linked, when the client shows it. Never for the fallback brand. */
export function CallCompany({ variant = 'primary' }: { variant?: 'primary' | 'secondary' }): ReactElement | null {
  const brand = useBrand();
  if (!brand.mainPhone || brand.isFallback) return null;
  const phone = formatPhone(brand.mainPhone);
  return (
    <div className="space-y-1">
      <p className="emp-contact-text" data-testid="main-line-text">{possessive(brand.name)} main line: {phone}</p>
      <a href={telHref(brand.mainPhone)} className={`emp-btn emp-btn-${variant} emp-btn-block emp-narrow-button`} aria-label={`Call ${possessive(brand.name)} main line, ${phone}`}>
        <Phone aria-hidden="true" className="size-6" />
        Call {possessive(brand.name)} main line
      </a>
    </div>
  );
}

/**
 * One button under a Help answer that says to tell or ask someone: the first Help contact with a
 * phone or, with no contacts set, the company's main line when it shows one (its own setting says
 * "on Help when no contacts are set"). Nothing when there is no number to call.
 */
export function CallWho({ contacts: { state } }: { contacts: ReturnType<typeof useHelpContacts> }): ReactElement | null {
  const brand = useBrand();
  if (state.status === 'loading') return null;
  const contacts = state.status === 'ready' ? state.data : [];
  const person = contacts.find((contact) => contact.phone);
  const name = person ? person.name : brand.name;
  const phone = person ? person.phone : contacts.length === 0 && !brand.isFallback ? brand.mainPhone : null;
  if (!phone) return null;
  return (
    <a href={telHref(phone)} className="emp-btn emp-btn-secondary emp-btn-small mt-3" data-testid="call-who">
      <Phone aria-hidden="true" className="size-5 shrink-0" />
      <span className="min-w-0 break-words">Call {name}, <span className="whitespace-nowrap">{formatPhone(phone)}</span></span>
    </a>
  );
}

/**
 * The contacts, or the fallback when there are none. `lead` introduces the list.
 * With `fallbackTitle`, the fallback is Help's own card; without it, one line.
 * `hint` shows only when there is a button to press.
 */
export function ContactsOrFallback(props: { lead: string; fallbackTitle?: string; hint?: string; allowCopy?: boolean; message?: ReadyMessage }): ReactElement {
  return <ContactsCard {...props} contacts={useHelpContacts()} />;
}

/** The same card for a page that already loaded the contacts, so they're asked for once. */
export function ContactsCard({ contacts: { state, reload }, lead, fallbackTitle, hint, allowCopy, message }: {
  contacts: ReturnType<typeof useHelpContacts>; lead: string; fallbackTitle?: string; hint?: string; allowCopy?: boolean; message?: ReadyMessage;
}): ReactElement {
  const brand = useBrand();
  const contractor = useIsContractor();
  if (state.status === 'loading') return <SkeletonRows rows={2} label="Loading Help contacts" />;
  if (state.status === 'ready' && state.data.length > 0) {
    return (
      <div className="space-y-4">
        <p className="text-neutral-700">{lead}</p>
        <ul className="space-y-2">{state.data.map((contact, index) => <ContactRow key={`${index}-${contact.name}`} contact={contact} allowCopy={allowCopy} message={message} />)}</ul>
        {hint && <p className="emp-hint">{hint}</p>}
      </div>
    );
  }
  const mainLine = Boolean(brand.mainPhone && !brand.isFallback);
  return (
    <div className="space-y-4">
      {state.status === 'error' && <LoadProblem kind={state.kind} onRetry={reload} what="the Help contacts" />}
      {fallbackTitle ? (
        <Placeholder icon={CircleHelp} title={fallbackTitle}>
          <p>{askManager(brand, undefined, contractor)}</p>
        </Placeholder>
      ) : <p className="text-neutral-700">{askManager(brand, undefined, contractor)}</p>}
      <CallCompany />
      {hint && mainLine && <p className="emp-hint">{hint}</p>}
    </div>
  );
}
