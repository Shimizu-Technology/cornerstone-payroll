// Help: the company's own contacts, set by its admins (M4-9a), each phone and
// email printed beside its buttons. With none set up, it says "Ask your manager
// at {company}", plus the company's main phone if there is one. It never falls
// back to Cornerstone (§8a). The answers follow what the company has turned on
// (helpAnswers.tsx).
import { useState, type ReactElement } from 'react';
import { askManager } from './brand';
import { useEmployeeTerms } from './terms';
import { useBrand, useReadySession } from './contexts';
import { formatPhone } from '@/lib/display-phone';
import { telHref } from './format';
import { helpQuestions, type HelpQuestion } from './helpAnswers';
import { Card, Page } from './ui';
import { useHelpContacts, whoToTell } from './helpContacts';
import { CallWho, ContactsCard } from './whoToTell';

/**
 * Under sign-in and on Welcome: generic, no named contacts before sign-in,
 * and the company's main phone only if the client shows it.
 * `phoneOffered`: the screen's own answer to whether it offers "Sign in with
 * my phone number" (usePhoneOffered), so this asks the server nothing more.
 * Welcome, which doesn't ask, also says yes at the shared address.
 */
export function CantSignIn({ phoneOffered }: { phoneOffered: boolean }): ReactElement {
  const brand = useBrand();
  return (
    <details className="emp-details">
      <summary>Can't sign in?</summary>
      <div className="space-y-2 pt-2 text-neutral-700">
        <p>Forgot your password? Choose <strong>Forgot password?</strong> on the sign-in screen and we'll email you a code.</p>
        <p>On a new phone or computer, we'll email you a code to check it's you.</p>
        <p>Sign in with your email and lost the phone your two-step codes go to? Use one of your backup codes.</p>
        {phoneOffered && <p>If you sign in with your phone number: there's no password reset by text, and backup codes don't work there. Ask your manager{brand.isFallback ? '' : ` at ${brand.name}`} for a new sign-up code.</p>}
        <p>{askManager(brand, 'Still stuck? Ask your manager')}</p>
        {brand.mainPhone && !brand.isFallback && (
          <p><a className="emp-link" href={telHref(brand.mainPhone)}>Call {formatPhone(brand.mainPhone)}</a></p>
        )}
      </div>
    </details>
  );
}

/** One question. Its call button is drawn only while it's open, so a closed answer never repeats a number on the page. */
function Answer({ question: { id, q, a, call }, contacts }: { question: HelpQuestion; contacts: ReturnType<typeof useHelpContacts> }): ReactElement {
  const [open, setOpen] = useState(false);
  return (
    <details className="emp-details" data-question={id} onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary>{q}</summary>
      {typeof a === 'string'
        ? <p className="pt-2 text-neutral-700">{a}</p>
        : <div className="pt-2 text-neutral-700">{a}</div>}
      {call && open && <CallWho contacts={contacts} />}
    </details>
  );
}

export function HelpTab(): ReactElement {
  const { terms } = useEmployeeTerms();
  const brand = useBrand();
  const { state: session, readOnly } = useReadySession();
  const contractor = session.info.workerType === '1099';
  // Read fresh once for the whole page, so the card and the answers always name the same person.
  const contacts = useHelpContacts({ fresh: true });
  const who = whoToTell(contacts.state.status === 'ready' ? contacts.state.data : null, brand, contractor);
  const company = brand.isFallback ? (contractor ? 'the company' : 'your employer') : brand.name;
  const questions = helpQuestions({
    features: session.info.features, contractor, company, who, readOnly: readOnly === true, taxFormsDue: session.info.taxFormsDue,
    // On the shared address the app can't tell how this person signs in.
    phoneSignIn: brand.phoneSignIn === true || brand.sharedAddress === true,
  });
  return (
    <Page title="Help">
      <div className="emp-cards-grid">
        <Card title={brand.isFallback ? 'Questions about your pay?' : `Ask ${brand.name}`}>
          <ContactsCard contacts={contacts} allowCopy={!readOnly} lead="Questions about your pay or this app? These people can help." fallbackTitle="Questions about your pay or this app?" />
        </Card>
        <Card title="Common questions">
          <div className="emp-faq">
            {questions.map((question) => <Answer key={question.id} question={question} contacts={contacts} />)}
          </div>
        </Card>
        {terms && (
          <Card title="Terms and privacy">
            <ul className="space-y-1">
              <li><a className="emp-link" href={terms.termsUrl} target="_blank" rel="noreferrer">{contractor ? 'App Terms' : 'Employee App Terms'}</a></li>
              <li><a className="emp-link" href={terms.privacyUrl} target="_blank" rel="noreferrer">Privacy Notice</a></li>
            </ul>
          </Card>
        )}
      </div>
    </Page>
  );
}
