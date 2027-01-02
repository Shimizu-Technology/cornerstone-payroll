// Electronic-delivery consent cards for pay statements and Form W-2GU (M4-6).
// Hidden unless the company's employee_portal.features.delivery_consent switch is on.
// Regular employees see disclosure text plainly; staff and dev see a small "Draft wording" marker
// while a disclosure is in draft status. Paper delivery continues during the pilot (D5).
import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { useLocation } from 'react-router';
import { CheckCircle2, FileText, Mail, Printer, ShieldCheck } from 'lucide-react';
import { LegalText, type LegalTextClasses } from '@/lib/legalText';
import { EmployeeApiError } from './api';
import { consentErrorMessage, KIND_COPY } from './consentCopy';
import {
  accessDay,
  type DeliveryConsentItem,
  type DeliveryConsentKind,
  type DeliveryConsentsState,
  type W2GuAccessProofChallenge,
  type WithdrawalConfirmation,
} from './contracts';
import { useEmployeeAuth, useReadySession } from './contexts';
import { longDate } from './format';
import { Card, Chip, EmpButton, Field, FormMessage, LoadProblem, SkeletonRows } from './ui';
import { useDeliveryConsents, type DeliveryConsents } from './deliveryConsents';
import { isSessionError } from './useEmployeeData';
import { paperlessLine, PAY_STUB_DELIVERY_ANCHOR } from './paperlessState';

const DISCLOSURE_CLASSES: LegalTextClasses = {
  root: 'emp-disclosure-box', section: 'emp-disclosure-section', heading: 'emp-disclosure-heading',
  paragraph: 'emp-disclosure-text', list: 'emp-disclosure-list',
};

function openBase64Pdf(base64: string, filename: string): boolean {
  try {
    const binary = atob(base64);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) {
      bytes[i] = binary.charCodeAt(i);
    }
    const blob = new Blob([bytes], { type: 'application/pdf' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = filename;
    link.rel = 'noopener';
    document.body.appendChild(link);
    link.click();
    link.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 60_000);
    return true;
  } catch {
    return false;
  }
}

// Admin-edited wording (Settings → Employee app legal text), rendered as text.
export function DisclosureBody({ text }: { text: string }): ReactElement {
  return <LegalText text={text} classes={DISCLOSURE_CLASSES} />;
}

function guamLongDate(timestamp: string): string {
  const day = accessDay(timestamp);
  return day ? longDate(day) : '';
}

function statusChip(item: DeliveryConsentItem): ReactElement {
  if (item.status === 'consented') {
    return <Chip tone="good" icon={CheckCircle2}>Electronic consent on file</Chip>;
  }
  if (item.status === 'withdrawn') {
    return <Chip tone="neutral">Paper delivery (withdrawn)</Chip>;
  }
  if (item.answer === 'keep_paper') {
    return <Chip tone="neutral">Paper delivery (your choice)</Chip>;
  }
  return <Chip tone="neutral">Paper delivery</Chip>;
}

// The withdrawal's written confirmation goes by email; when it can't, the
// employee asks their employer for it instead.
function WithdrawalConfirmationNote({ confirmation }: { confirmation: WithdrawalConfirmation }): ReactElement {
  if (confirmation.status === 'not_sent') {
    const why = confirmation.reason === 'email_not_verified'
      ? "We couldn't email you a confirmation because there's no verified email on file."
      : "We couldn't email you a confirmation.";
    return (
      <div className="emp-notice-inline emp-notice-warn" role="note">
        <p className="text-neutral-800">{why} Ask your employer for written confirmation of this change.</p>
      </div>
    );
  }
  return (
    <p className="emp-inline-icon text-neutral-700">
      <Mail aria-hidden="true" className="size-5 shrink-0" />
      {confirmation.status === 'sent'
        ? 'We emailed you a confirmation of this change.'
        : "We're emailing you a confirmation of this change."}
    </p>
  );
}

const HOLD_MS = 3_000;
const TAKES_OVER = ['pointerdown', 'wheel', 'touchstart', 'keydown'] as const;

/**
 * The cards above may still be loading when a link lands here, and change height once they have.
 * Keeps the card where the link put it until the person does something, or a few seconds pass.
 */
function holdInView(card: HTMLElement): (() => void) | undefined {
  if (typeof ResizeObserver === 'undefined' || !card.parentElement) return undefined;
  const observer = new ResizeObserver(() => card.scrollIntoView?.({ block: 'start' }));
  const stop = (): void => {
    observer.disconnect();
    window.clearTimeout(timer);
    TAKES_OVER.forEach(type => window.removeEventListener(type, stop, true));
  };
  const timer = window.setTimeout(stop, HOLD_MS);
  TAKES_OVER.forEach(type => window.addEventListener(type, stop, { capture: true, passive: true }));
  observer.observe(card.parentElement);
  return stop;
}

function ConsentCard({
  item,
  canConsent,
  canWithdraw,
  saved,
  isPrintTarget,
  onPrint,
  onUpdated,
  onRefresh,
}: {
  item: DeliveryConsentItem;
  canConsent: boolean;
  canWithdraw: boolean;
  /** What the last answer given here saved. */
  saved: string | null;
  isPrintTarget: boolean;
  onPrint: () => void;
  onUpdated: (next: DeliveryConsentsState, message: string) => void;
  /** Loads the latest wording in place, so this card and its message stay on screen. */
  onRefresh: () => void;
}): ReactElement {
  const { api, state, reportError } = useReadySession();
  const { stepUp, openAccountSettings } = useEmployeeAuth();
  const copy = KIND_COPY[item.kind];
  const disclosure = item.disclosure;

  const [acknowledged, setAcknowledged] = useState(false);
  const [disclosureOpen, setDisclosureOpen] = useState(false);
  const [challenge, setChallenge] = useState<W2GuAccessProofChallenge | null>(null);
  const [proofCode, setProofCode] = useState('');
  const [loadingPdf, setLoadingPdf] = useState(false);
  const [saving, setSaving] = useState(false);
  const [confirmingWithdraw, setConfirmingWithdraw] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [needsTwoStep, setNeedsTwoStep] = useState(false);
  const [pdfNotice, setPdfNotice] = useState<string | null>(null);

  const isConsented = item.status === 'consented' && item.activeConsent !== null;
  const needsReconsent = isConsented && item.activeConsent && !item.activeConsent.matchesCurrentDisclosure;
  const canAnswer = canConsent && disclosure !== null && (!isConsented || Boolean(needsReconsent));

  // Pay and Tax forms link here to change how pay stubs come.
  const anchor = item.kind === 'pay_statements' ? PAY_STUB_DELIVERY_ANCHOR : undefined;
  const cardRef = useRef<HTMLElement>(null);
  // The visit too: the same link followed again brings focus back here.
  const { hash, key: visit } = useLocation();
  const linkedHere = anchor !== undefined && hash === `#${anchor}`;
  // The terms are long, so they open when someone wants to choose, not on every look at the page.
  const [choosing, setChoosing] = useState(false);
  // An answer saved from the link's visit folds the form too; following the link again opens it.
  const [answeredVisit, setAnsweredVisit] = useState<string | null>(null);
  const fold = (): void => {
    setChoosing(false);
    setDisclosureOpen(false);
    setAnsweredVisit(visit);
  };

  const openTestPdf = async (): Promise<void> => {
    setLoadingPdf(true);
    setError(null);
    setPdfNotice(null);
    try {
      const next = await api.startW2GuAccessProof(state.link.id);
      setChallenge(next);
      setProofCode('');
      const opened = openBase64Pdf(next.pdfBase64, next.filename);
      setPdfNotice(
        opened
          ? 'Test PDF downloaded. Open it and enter the 6-character code shown inside.'
          : 'Test PDF is ready, but your browser blocked the download. Try again or allow downloads.',
      );
    } catch (failure) {
      if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setError(consentErrorMessage(failure, "Couldn't open the test PDF. Try again in a minute."));
      }
    } finally {
      setLoadingPdf(false);
    }
  };

  const giveConsent = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!disclosure) return;
    if (!acknowledged) {
      setError(`Confirm that you have read and agree to electronic delivery of your ${copy.shortLabel}.`);
      return;
    }
    if (item.requiresAccessProof && (!challenge || proofCode.trim().length < 6)) {
      setError('Open the test PDF first and enter the 6-character code shown inside it.');
      return;
    }

    setSaving(true);
    setError(null);
    setNeedsTwoStep(false);
    try {
      const next = await stepUp(() =>
        api.giveDeliveryConsent(state.link.id, {
          kind: item.kind,
          disclosureVersion: disclosure.version,
          disclosureDigest: disclosure.digest,
          ...(item.requiresAccessProof && challenge
            ? { accessProofToken: challenge.accessProofToken, accessProofCode: proofCode.trim() }
            : {}),
        }),
      );
      setAcknowledged(false);
      setChallenge(null);
      setProofCode('');
      setPdfNotice(null);
      const paperStopped = next.consents.find(row => row.kind === item.kind)?.paperContinues === false;
      fold();
      onUpdated(next, `Consent recorded for electronic ${copy.shortLabel}. ${paperStopped ? 'Yours now come only in this app.' : 'Paper copies still continue for now.'}`);
    } catch (failure) {
      if (failure instanceof EmployeeApiError && failure.kind === 'mfa_enrollment_required') {
        setNeedsTwoStep(true);
        setError('Not saved. Set up two-step sign-in first to record your consent.');
      } else if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setError(consentErrorMessage(failure, "Couldn't save your consent. Try again in a minute."));
        if (failure instanceof EmployeeApiError && failure.kind === 'disclosure_outdated') {
          // Agreeing (and the W-2GU PDF check) covered the old text: start again on the new wording.
          setAcknowledged(false);
          setChallenge(null);
          setProofCode('');
          setPdfNotice(null);
          onRefresh();
        }
      }
    } finally {
      setSaving(false);
    }
  };

  // An explicit "keep paper" answer: nothing about delivery changes, so no step-up.
  const keepPaper = async (): Promise<void> => {
    setSaving(true);
    setError(null);
    try {
      const next = await api.keepPaperDelivery(state.link.id, item.kind);
      setAcknowledged(false);
      fold();
      onUpdated(next, `Saved. You'll keep getting paper ${copy.shortLabel}.`);
    } catch (failure) {
      if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setError(consentErrorMessage(failure, "Couldn't save your choice. Try again in a minute."));
      }
    } finally {
      setSaving(false);
    }
  };

  const confirmWithdraw = async (): Promise<void> => {
    setSaving(true);
    setError(null);
    try {
      const next = await api.withdrawDeliveryConsent(state.link.id, item.kind);
      setConfirmingWithdraw(false);
      fold();
      onUpdated(next, "Saved. You'll get paper copies.");
    } catch (failure) {
      if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setError(consentErrorMessage(failure, "Couldn't withdraw consent. Try again in a minute."));
      }
    } finally {
      setSaving(false);
    }
  };

  const consentForm = useRef<HTMLDivElement>(null);
  const showConsentForm = canAnswer && (choosing || (linkedHere && answeredVisit !== visit) || Boolean(needsReconsent));

  const canSubmit = acknowledged && (!item.requiresAccessProof || (challenge !== null && proofCode.trim().length >= 6));
  // Consent is given only with the disclosure in view; it folds away after.
  const showDisclosure = showConsentForm || disclosureOpen || isPrintTarget;
  const disclosureId = `emp-disclosure-${item.kind}`;

  const showSaved = saved !== null && !showConsentForm && !confirmingWithdraw;
  const savedRef = useRef<HTMLDivElement>(null);
  // What was saved takes the place of the form (or of the switch-back question), and focus goes with it:
  // the button that was tapped is gone.
  useEffect(() => {
    if (showSaved) savedRef.current?.focus();
  }, [showSaved, saved]);

  useEffect(() => {
    const card = cardRef.current;
    if (!linkedHere || !card) return;
    card.scrollIntoView?.({ block: 'start' });
    card.focus({ preventScroll: true });
    return holdInView(card);
  }, [linkedHere, visit]);

  return (
    <Card
      ref={cardRef}
      id={anchor}
      tabIndex={anchor ? -1 : undefined}
      title={copy.heading}
      className="emp-consent-card"
      data-print-target={isPrintTarget ? 'true' : undefined}
      action={(
        <div className="flex flex-wrap items-center justify-end gap-2">
          {disclosure?.draftMarker && (
            <Chip tone="warn" data-testid="draft-wording-marker">Draft wording</Chip>
          )}
          {statusChip(item)}
        </div>
      )}
    >
      <div className="space-y-4">
        <div className="emp-notice-inline" role="note">
          <p className="text-neutral-700">{paperlessLine(item)}</p>
        </div>

        {isConsented && item.activeConsent && (
          <div className="space-y-2">
            <p className="text-neutral-700">
              Consent recorded on <strong>{guamLongDate(item.activeConsent.givenAt)}</strong> (version {item.activeConsent.disclosureVersion}).
            </p>
            {item.kind === 'w2gu' && item.emailNoticeLockedOn && (
              <p className="emp-inline-icon text-neutral-700">
                <Mail aria-hidden="true" className="size-5 shrink-0" />
                Tax document availability email notices stay on while electronic W-2GU consent is active.
              </p>
            )}
            {needsReconsent && (
              <div className="emp-notice-inline emp-notice-warn" role="note">
                <p className="text-neutral-800">Updated disclosure wording is available. Review and confirm below to update your consent.</p>
              </div>
            )}
          </div>
        )}

        {item.status === 'withdrawn' && item.lastWithdrawnAt && (
          <p className="text-neutral-700">
            You withdrew electronic consent on <strong>{guamLongDate(item.lastWithdrawnAt)}</strong>. Paper copies will continue.
          </p>
        )}
        {item.status === 'withdrawn' && item.withdrawalConfirmation && (
          <WithdrawalConfirmationNote confirmation={item.withdrawalConfirmation} />
        )}

        {showSaved && (
          <div ref={savedRef} tabIndex={-1} className="emp-no-print" data-testid="consent-saved">
            <FormMessage tone="good">{saved}</FormMessage>
          </div>
        )}

        {canAnswer && !showConsentForm && (
          <EmpButton variant="secondary" className="emp-narrow-button emp-no-print" block onClick={() => {
            setChoosing(true);
            window.requestAnimationFrame(() => consentForm.current?.focus());
          }}>
            {item.answer === 'not_answered' ? copy.chooseLabel : 'Change to paperless'}
          </EmpButton>
        )}

        {disclosure ? (
          <div ref={consentForm} tabIndex={-1} className="space-y-3">
            <div className="emp-no-print flex flex-wrap items-center justify-between gap-2">
              {showConsentForm ? <span /> : (
                <button
                  type="button"
                  className="emp-disclosure-toggle"
                  aria-expanded={showDisclosure}
                  aria-controls={disclosureId}
                  onClick={() => setDisclosureOpen((open) => !open)}
                >
                  {showDisclosure ? 'Hide the disclosure' : 'Read the disclosure'}
                </button>
              )}
              <EmpButton
                variant="quiet"
                className="emp-btn-small"
                onClick={onPrint}
              >
                <Printer aria-hidden="true" className="size-4" />
                Print
              </EmpButton>
            </div>
            <div id={disclosureId} className="emp-disclosure-panel space-y-2" hidden={!showDisclosure}>
              <p className="emp-label-quiet">{disclosure.title}</p>
              <DisclosureBody text={disclosure.text} />
            </div>
          </div>
        ) : (
          <p className="text-neutral-600">Disclosure text is not available right now.</p>
        )}

        {error && (
          <FormMessage tone="bad">
            <p>{error}</p>
            {needsTwoStep && (
              <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={openAccountSettings}>
                Set up two-step sign-in
              </EmpButton>
            )}
          </FormMessage>
        )}

        {showConsentForm && disclosure && (
          <form className="emp-form emp-no-print" onSubmit={(event) => { void giveConsent(event); }} noValidate>
            {item.requiresAccessProof && (
              <div className="emp-proof-box">
                <p className="font-bold text-neutral-900">Can you open this PDF?</p>
                <p className="text-neutral-700">
                  Before consenting to electronic Form W-2GU delivery, open the test PDF and enter the 6-character code shown inside it.
                </p>
                <EmpButton
                  variant="secondary"
                  className="emp-narrow-button"
                  block
                  onClick={() => { void openTestPdf(); }}
                  disabled={loadingPdf || saving}
                  aria-busy={loadingPdf}
                >
                  <FileText aria-hidden="true" className="size-5" />
                  {loadingPdf ? 'Preparing test PDF…' : challenge ? 'Open a new test PDF' : 'Open test PDF'}
                </EmpButton>
                {pdfNotice && <p className="emp-hint" role="status">{pdfNotice}</p>}
                {challenge && (
                  <Field
                    label="Code from the test PDF"
                    id={`emp-consent-proof-${item.kind}`}
                    value={proofCode}
                    onChange={(event) => setProofCode(event.target.value)}
                    placeholder="Example: K7M4RT"
                    autoCapitalize="characters"
                    autoCorrect="off"
                    spellCheck={false}
                    maxLength={12}
                    disabled={saving}
                  />
                )}
              </div>
            )}

            <label className="emp-checkbox-row" htmlFor={`emp-consent-agree-${item.kind}`}>
              <input
                id={`emp-consent-agree-${item.kind}`}
                type="checkbox"
                className="emp-checkbox"
                checked={acknowledged}
                onChange={(event) => setAcknowledged(event.target.checked)}
                disabled={saving}
              />
              <span>{copy.agreeLabel}</span>
            </label>

            <p className="emp-hint emp-inline-icon">
              <ShieldCheck aria-hidden="true" className="size-5 shrink-0" />
              To keep your account safe, we'll ask you to confirm it's you before recording consent.
            </p>

            <EmpButton
              type="submit"
              block
              className="emp-narrow-button"
              disabled={saving || !canSubmit}
              aria-busy={saving}
            >
              {saving ? 'Recording consent…' : `Consent to electronic ${copy.shortLabel}`}
            </EmpButton>
            {item.answer === 'not_answered' && (
              <EmpButton
                variant="quiet"
                block
                className="emp-narrow-button"
                disabled={saving}
                onClick={() => { void keepPaper(); }}
              >
                Keep paper {copy.shortLabel}
              </EmpButton>
            )}
          </form>
        )}

        {canWithdraw && isConsented && (
          <div className="emp-no-print space-y-3 border-t border-neutral-200 pt-4">
            {confirmingWithdraw ? (
              <div className="emp-notice-inline emp-notice-warn space-y-3" role="region" aria-label="Confirm paper delivery">
                <p className="font-bold text-neutral-900">Switch back to paper {copy.shortLabel}?</p>
                <p className="text-neutral-700">
                  You'll get paper copies for future {copy.shortLabel}.
                </p>
                <div className="emp-form-buttons">
                  <EmpButton
                    variant="danger"
                    disabled={saving}
                    aria-busy={saving}
                    onClick={() => { void confirmWithdraw(); }}
                  >
                    {saving ? 'Switching to paper…' : 'Confirm paper delivery'}
                  </EmpButton>
                  <EmpButton variant="quiet" disabled={saving} onClick={() => setConfirmingWithdraw(false)}>
                    Keep electronic consent
                  </EmpButton>
                </div>
              </div>
            ) : (
              <EmpButton
                variant="secondary"
                className="emp-narrow-button"
                block
                disabled={saving}
                onClick={() => {
                  setError(null);
                  setConfirmingWithdraw(true);
                }}
              >
                Switch back to paper (withdraw consent)
              </EmpButton>
            )}
          </div>
        )}
      </div>
    </Card>
  );
}

function LoadedConsentCards({ kinds }: { kinds: readonly DeliveryConsentKind[] }): ReactElement | null {
  return <DeliveryConsentCards kinds={kinds} loaded={useDeliveryConsents()} />;
}

function DeliveryConsentCards({ kinds, loaded: { state, reload, update } }: {
  kinds: readonly DeliveryConsentKind[]; loaded: DeliveryConsents;
}): ReactElement | null {
  const { api, state: session, isFormer, isViewOnly } = useReadySession();
  const [saved, setSaved] = useState<{ kind: DeliveryConsentKind; message: string } | null>(null);
  const [printingKind, setPrintingKind] = useState<DeliveryConsentKind | null>(null);

  useEffect(() => {
    if (!printingKind) return undefined;
    document.body.classList.add('emp-printing-disclosure');
    const clear = (): void => {
      document.body.classList.remove('emp-printing-disclosure');
      setPrintingKind(null);
    };
    window.addEventListener('afterprint', clear);
    window.print();
    return () => {
      window.removeEventListener('afterprint', clear);
      document.body.classList.remove('emp-printing-disclosure');
    };
  }, [printingKind]);

  if (state.status === 'loading') return <Card><SkeletonRows rows={3} label="Loading electronic delivery preferences" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="electronic delivery preferences" /></Card>;

  const visible = kinds
    .map((kind) => state.data.consents.find((entry) => entry.kind === kind))
    .filter((entry): entry is DeliveryConsentItem => Boolean(entry));

  if (visible.length === 0) return null;

  const canConsent = !isFormer && !isViewOnly;
  const canWithdraw = !isViewOnly;

  return (
    <>
      {visible.map((item) => (
        <ConsentCard
          key={item.kind}
          item={item}
          // A contractor's leftover W-2GU consent can be seen and withdrawn,
          // never given again (the API refuses it).
          canConsent={canConsent && !(session.info.workerType === '1099' && item.kind === 'w2gu')}
          canWithdraw={canWithdraw}
          saved={saved?.kind === item.kind ? saved.message : null}
          isPrintTarget={printingKind === item.kind}
          onPrint={() => setPrintingKind(item.kind)}
          onRefresh={() => {
            void api.deliveryConsents(session.link.id).then(update, reload);
          }}
          onUpdated={(next, message) => {
            update(next);
            setSaved({ kind: item.kind, message });
          }}
        />
      ))}
    </>
  );
}

export function DeliveryConsentSection({ kinds, loaded }: {
  kinds: readonly DeliveryConsentKind[];
  /** The answers, when the page already loaded them (Tax forms uses them for its paper lines too). */
  loaded?: DeliveryConsents;
}): ReactElement | null {
  const { state: session } = useReadySession();
  if (!session.info.features.deliveryConsent) return null;
  return loaded ? <DeliveryConsentCards kinds={kinds} loaded={loaded} /> : <LoadedConsentCards kinds={kinds} />;
}
