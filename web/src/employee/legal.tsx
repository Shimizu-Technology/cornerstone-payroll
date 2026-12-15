// The Employee App Terms and Privacy Notice an admin published in Settings →
// Employee app legal text: the public page each version lives at, and the
// one-time question after a new version takes effect.
import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { useParams } from 'react-router';
import { LegalText, type LegalTextClasses } from '@/lib/legalText';
import { EmployeeApiError } from './api';
import { API_BASE_URL } from './config';
import { useEmployeeSession } from './contexts';
import type { EmployeeContextInfo } from './contracts';
import { longDate } from './format';
import { useDocumentTitle } from './hooks';
import { TermsCheckbox } from './signup';
import { fetchLegalDocument, type LegalDocument, type LegalDocumentKind } from './terms';
import { EmpButton, FormMessage } from './ui';

const DOCUMENT_CLASSES: LegalTextClasses = {
  root: 'emp-legal-body', section: 'emp-legal-section', heading: 'emp-legal-heading', subheading: 'emp-legal-subheading',
  paragraph: 'emp-legal-text', list: 'emp-legal-list',
};

/** /legal/terms/3 and /legal/privacy/2: readable signed in or not. */
export function LegalDocumentScreen(): ReactElement {
  const { kind, version } = useParams();
  const documentKind: LegalDocumentKind | null = kind === 'terms' || kind === 'privacy' ? kind : null;
  const [document, setDocument] = useState<LegalDocument | null | undefined>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  useDocumentTitle(document?.title ?? 'Employee App Terms');

  useEffect(() => {
    if (!documentKind || !version) {
      setDocument(null);
      return undefined;
    }
    const controller = new AbortController();
    setFailed(false);
    setDocument(undefined);
    fetchLegalDocument(API_BASE_URL, documentKind, version, controller.signal)
      .then((value) => { if (!controller.signal.aborted) setDocument(value); })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [documentKind, version, attempt]);

  return (
    <main className="emp-legal-page">
      {failed ? (
        <>
          <FormMessage tone="bad">Couldn’t load this page. Check your connection and try again.</FormMessage>
          <EmpButton onClick={() => setAttempt((value) => value + 1)}>Try again</EmpButton>
        </>
      ) : document === undefined ? (
        <p role="status" className="text-neutral-600">Loading…</p>
      ) : document === null ? (
        <FormMessage tone="bad">This version isn’t available.</FormMessage>
      ) : (
        <article>
          <h1 className="emp-h1">{document.title}</h1>
          <p className="emp-legal-meta">Version {document.version.replace(/^v/, '')} · Effective {longDate(document.effectiveDate)}</p>
          <LegalText text={document.body} classes={DOCUMENT_CLASSES} headingLevel={2} />
        </article>
      )}
    </main>
  );
}

function reacceptanceCopy(terms: NonNullable<EmployeeContextInfo['terms']>): { heading: string; summary: string } {
  const changed = new Set(terms.changedDocuments ?? []);
  const termsChanged = changed.has('terms');
  const privacyChanged = changed.has('privacy');

  if (privacyChanged && !termsChanged) {
    return {
      heading: 'Updated Privacy Notice',
      summary: 'An updated Privacy Notice is now in effect (covering what we collect and how it’s used, including phone clock-in location checks when enabled), so we’re asking you to review and accept again.',
    };
  }
  if (termsChanged && !privacyChanged) {
    return {
      heading: 'Updated Terms of Use',
      summary: `An updated version of the ${terms.title} is now in effect, so we’re asking you to review and accept again.`,
    };
  }
  if (termsChanged && privacyChanged) {
    return {
      heading: 'Updated Terms and Privacy Notice',
      summary: `An updated version of the ${terms.title} and Privacy Notice is now in effect, so we’re asking you to review and accept again.`,
    };
  }
  return {
    heading: 'Please review and accept again',
    summary: `An updated version of the ${terms.title} or Privacy Notice is now in effect, so we’re asking you to review and accept again.`,
  };
}

/**
 * Asked once after a new Terms or Privacy Notice version takes effect, before
 * the app opens. The answer is recorded for this employer's link (its staff
 * see it on Employee app status), so someone with several employers is asked
 * once for each; the screen names the employer and offers the others.
 */
export function TermsUpdateScreen({ terms, onSignOut }: { terms: NonNullable<EmployeeContextInfo['terms']>; onSignOut: () => void }): ReactElement {
  const { api, state, retry, chooseLink, switchFailure } = useEmployeeSession();
  const [agreed, setAgreed] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const { heading, summary } = reacceptanceCopy(terms);
  useDocumentTitle(heading);
  const linkId = state.status === 'ready' ? state.link.id : null;
  const employer = state.status === 'ready' ? state.link.companyName : '';
  const otherEmployers = state.status === 'ready' ? state.links.filter((link) => link.id !== linkId && link.companyName) : [];

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (saving || !linkId) return;
    if (!agreed) {
      setError('To keep using the app, agree to the Terms and Privacy Notice.');
      return;
    }
    setSaving(true);
    setError(null);
    try {
      await api.acceptTerms(linkId, terms.version);
      retry();
    } catch (caught) {
      // A newer version took effect while this screen was open: load it.
      if (caught instanceof EmployeeApiError && caught.kind === 'terms_updated') retry();
      else setError('Couldn’t save your answer. Check your connection and try again.');
    } finally {
      setSaving(false);
    }
  };

  return (
    <main className="emp-auth">
      <form className="emp-auth-grow emp-form" onSubmit={(event) => { void submit(event); }} noValidate>
        <h1 className="emp-h1">{heading}</h1>
        <p className="emp-lead">{summary}</p>
        <p className="emp-lead">
          Nothing is wrong with your account. Open the links below to review what changed, then check the box to keep using the app
          {employer ? <> with <strong>{employer}</strong></> : null}.
        </p>
        <TermsCheckbox terms={terms} loadFailed={false} reload={retry} checked={agreed}
          onChange={(checked) => { setAgreed(checked); if (checked) setError(null); }} error={error} />
        <EmpButton type="submit" block disabled={saving} aria-busy={saving}>{saving ? 'Saving…' : 'Agree and continue'}</EmpButton>
        {switchFailure && <FormMessage tone="bad">Couldn’t switch employers. Check your connection and try again.</FormMessage>}
        {otherEmployers.map((link) => (
          <EmpButton key={link.id} block variant="secondary" onClick={() => chooseLink(link.id)}>Switch to {link.companyName}</EmpButton>
        ))}
        <EmpButton block variant="quiet" onClick={onSignOut}>Sign out</EmpButton>
      </form>
    </main>
  );
}
