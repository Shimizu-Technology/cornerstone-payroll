// "Go paperless?": one short question after sign-up or adding access, and
// small Home cards that keep asking until the employee answers. Answering never
// blocks the app and never turns paper off: paper continues for everyone until
// electronic-only delivery is switched on (ElectronicOnlyReadiness). Yes runs
// the same pay statement consent as My info (step-up, counsel-draft disclosure
// verbatim behind "Read the full disclosure"); Keep paper records the answer
// without a consent. W-2GU consent stays on Tax forms, with its PDF check.
import { useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { Navigate, useLocation, useNavigate } from 'react-router';
import { Mail, ShieldCheck, X } from 'lucide-react';
import { formatDate } from '@/lib/display-date';
import { DisclosureBody } from './consent';
import { consentErrorMessage, KIND_COPY } from './consentCopy';
import { EmployeeApiError } from './api';
import type { DeliveryConsentItem, DeliveryConsentsState, DeliveryConsentKind } from './contracts';
import { useEmployeeAuth, useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { afterSignUpPath } from './signupState';
import {
  deliveryCardHidden, hideDeliveryCard, inW2GuSeason, PAPERLESS_PATH, paperlessLine, PAY_STUB_DELIVERY_ANCHOR, upcomingW2GuYear, type DeliveryCardKind,
} from './paperlessState';
import { Card, EmpButton, EmpButtonLink, FormMessage, LoadProblem, Page, SkeletonRows } from './ui';
import { useDeliveryConsents, type DeliveryConsents } from './deliveryConsents';
import { isSessionError } from './useEmployeeData';

function itemFor(state: DeliveryConsentsState, kind: DeliveryConsentKind): DeliveryConsentItem | undefined {
  return state.consents.find((entry) => entry.kind === kind);
}

/** Who can be asked: the switch is on, and this is the employee's own current job. */
function useCanAsk(): boolean {
  const { state, isFormer, isViewOnly } = useReadySession();
  return state.info.features.deliveryConsent && !isFormer && !isViewOnly;
}

// ---------- The step ----------

export function PaperlessStep(): ReactElement {
  if (!useCanAsk()) return <Navigate to={afterSignUpPath()} replace />;
  return <PaperlessQuestion />;
}

function PaperlessQuestion(): ReactElement {
  const { api, state: session, reportError } = useReadySession();
  const { stepUp, openAccountSettings } = useEmployeeAuth();
  const { state, reload, update } = useDeliveryConsents();
  const navigate = useNavigate();
  const location = useLocation();
  const fromHome = (location.state as { from?: unknown } | null)?.from === 'home';

  const [choosingYes, setChoosingYes] = useState(false);
  const [disclosureOpen, setDisclosureOpen] = useState(false);
  const [agreed, setAgreed] = useState(false);
  const [saving, setSaving] = useState<'yes' | 'paper' | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [needsTwoStep, setNeedsTwoStep] = useState(false);
  // Set before the answer reaches the shared data, so the "already answered"
  // redirect below never races the confirmation sent to Home.
  const answered = useRef(false);
  const yesHeading = useRef<HTMLHeadingElement>(null);
  const yesButton = useRef<HTMLButtonElement>(null);
  const agreeCheckbox = useRef<HTMLInputElement>(null);

  const finish = (notice?: string): void => {
    answered.current = true;
    focusHeadingOnNextScreen();
    // A W-4 invite opens the W-4 next; otherwise Home.
    navigate(afterSignUpPath(), { replace: true, state: notice ? { deliveryNotice: notice } : null });
  };

  const decideLater = (): void => {
    // Asked from the Home card: don't ask again there for the rest of this visit.
    if (fromHome) hideDeliveryCard(session.link.id, 'pay_statements');
    finish();
  };

  if (state.status === 'loading') {
    return <Page title="Go paperless?"><Card><SkeletonRows rows={3} label="Loading" /></Card></Page>;
  }
  if (state.status === 'error') {
    return (
      <Page title="Go paperless?">
        <Card>
          <div className="space-y-4">
            <LoadProblem kind={state.kind} onRetry={reload} what="this question" />
            <EmpButton variant="quiet" block className="emp-narrow-button" onClick={() => finish()}>Continue to the app</EmpButton>
          </div>
        </Card>
      </Page>
    );
  }

  const item = itemFor(state.data, 'pay_statements');
  const disclosure = item?.disclosure ?? null;
  if (!answered.current && (!item || !disclosure || item.answer !== 'not_answered')) return <Navigate to={afterSignUpPath()} replace />;
  if (!item || !disclosure) return <Navigate to={afterSignUpPath()} replace />;

  const failed = (failure: unknown, fallback: string): void => {
    if (failure instanceof EmployeeApiError && failure.kind === 'mfa_enrollment_required') {
      setNeedsTwoStep(true);
      setError('Not saved. Set up two-step sign-in first, then try again.');
    } else if (isSessionError(failure)) {
      reportError(failure);
    } else {
      setError(consentErrorMessage(failure, fallback));
      if (failure instanceof EmployeeApiError && failure.kind === 'disclosure_outdated') {
        // Agreeing covered the old text: clear it and show the new wording.
        setAgreed(false);
        setDisclosureOpen(true);
        void refreshDisclosure();
      }
    }
  };

  // Loads the new wording in place (no loading screen), keeping the message on screen.
  const refreshDisclosure = async (): Promise<void> => {
    try {
      update(await api.deliveryConsents(session.link.id));
    } catch {
      reload();
    }
  };

  const goPaperless = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!agreed) {
      setError('To go paperless, check the box to agree.');
      agreeCheckbox.current?.focus();
      return;
    }
    setSaving('yes');
    setError(null);
    setNeedsTwoStep(false);
    try {
      const next = await stepUp(() => api.giveDeliveryConsent(session.link.id, {
        kind: 'pay_statements',
        disclosureVersion: disclosure.version,
        disclosureDigest: disclosure.digest,
      }));
      answered.current = true;
      update(next);
      finish(itemFor(next, 'pay_statements')?.paperContinues === false
        ? "You're set to go paperless. Your pay stubs now come only in this app."
        : "You're set to go paperless. Paper pay stubs still come for now.");
    } catch (failure) {
      failed(failure, "Couldn't save your answer. Try again in a minute.");
    } finally {
      setSaving(null);
    }
  };

  const keepPaper = async (): Promise<void> => {
    setSaving('paper');
    setError(null);
    setNeedsTwoStep(false);
    try {
      const next = await api.keepPaperDelivery(session.link.id, 'pay_statements');
      answered.current = true;
      update(next);
      finish("Saved. You'll keep getting paper pay stubs.");
    } catch (failure) {
      failed(failure, "Couldn't save your answer. Try again in a minute.");
    } finally {
      setSaving(null);
    }
  };

  const disclosureId = 'emp-paperless-disclosure';
  const busy = saving !== null;

  return (
    <Page title="Go paperless?">
      <Card className="emp-paperless">
        <div className="space-y-4">
          <p className="emp-lead">Get your pay stubs in this app instead of on paper.</p>
          <ul className="emp-paperless-points">
            {item.electronicOnlyReady ? (
              <li>If you say yes, paper pay stubs stop.</li>
            ) : (
              <>
                <li>Paper pay stubs keep coming for now.</li>
                <li>We save your answer for when paperless delivery starts.</li>
              </>
            )}
            <li>You can change it any time in My info.</li>
          </ul>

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

          {choosingYes ? (
            <form
              className="emp-form"
              aria-labelledby="emp-paperless-yes"
              onSubmit={(event) => { void goPaperless(event); }}
              noValidate
            >
              <h2 id="emp-paperless-yes" ref={yesHeading} tabIndex={-1} className="emp-h2">Go paperless</h2>
              <div>
                <button
                  type="button"
                  className="emp-disclosure-toggle"
                  aria-expanded={disclosureOpen}
                  aria-controls={disclosureId}
                  onClick={() => setDisclosureOpen((open) => !open)}
                >
                  {disclosureOpen ? 'Hide the full disclosure' : 'Read the full disclosure'}
                </button>
                <div id={disclosureId} className="emp-disclosure-panel space-y-2" hidden={!disclosureOpen}>
                  <p className="emp-label-quiet">{disclosure.title}</p>
                  <DisclosureBody text={disclosure.text} />
                </div>
              </div>
              <label className="emp-checkbox-row" htmlFor="emp-paperless-agree">
                <input
                  ref={agreeCheckbox}
                  id="emp-paperless-agree"
                  type="checkbox"
                  className="emp-checkbox"
                  checked={agreed}
                  aria-invalid={error && !agreed ? true : undefined}
                  onChange={(event) => {
                    setAgreed(event.target.checked);
                    if (event.target.checked && error === 'To go paperless, check the box to agree.') setError(null);
                  }}
                  disabled={busy}
                />
                <span>{KIND_COPY.pay_statements.agreeLabel}</span>
              </label>
              <p className="emp-hint emp-inline-icon">
                <ShieldCheck aria-hidden="true" className="size-5 shrink-0" />
                To keep your account safe, we'll ask you to confirm it's you.
              </p>
              <div className="emp-paperless-actions">
                <EmpButton type="submit" block disabled={busy} aria-busy={saving === 'yes'}>
                  {saving === 'yes' ? 'Saving…' : 'Go paperless'}
                </EmpButton>
                <EmpButton
                  variant="quiet"
                  block
                  disabled={busy}
                  onClick={() => {
                    setChoosingYes(false);
                    setError(null);
                    window.requestAnimationFrame(() => yesButton.current?.focus());
                  }}
                >
                  Back
                </EmpButton>
              </div>
            </form>
          ) : (
            <div className="emp-paperless-actions">
              <EmpButton
                ref={yesButton}
                block
                disabled={busy}
                onClick={() => {
                  setChoosingYes(true);
                  setError(null);
                  window.requestAnimationFrame(() => yesHeading.current?.focus());
                }}
              >
                Yes, go paperless
              </EmpButton>
              <EmpButton variant="secondary" block disabled={busy} aria-busy={saving === 'paper'} onClick={() => { void keepPaper(); }}>
                {saving === 'paper' ? 'Saving…' : 'Keep paper'}
              </EmpButton>
              <EmpButton variant="quiet" block disabled={busy} onClick={decideLater}>
                Decide later
              </EmpButton>
            </div>
          )}
        </div>
      </Card>
    </Page>
  );
}

// ---------- Pay and Tax forms ----------

/**
 * "How you get pay stubs", on Pay and Tax forms, where people looked for the
 * choice: the answer so far, what choosing does, and the way in. Unanswered
 * opens the "Go paperless?" step; answered opens My info's card to change it.
 */
export function PayStubDeliveryChoice({ card = false, loaded }: {
  card?: boolean;
  /** The answers, when the page already loaded them (Tax forms): the server logs each read. */
  loaded?: DeliveryConsents;
}): ReactElement | null {
  if (!useCanAsk()) return null;
  return loaded ? <PayStubDeliveryLine card={card} state={loaded.state} /> : <OwnPayStubDeliveryLine card={card} />;
}

function OwnPayStubDeliveryLine({ card }: { card: boolean }): ReactElement | null {
  return <PayStubDeliveryLine card={card} state={useDeliveryConsents().state} />;
}

function PayStubDeliveryLine({ card, state }: { card: boolean; state: DeliveryConsents['state'] }): ReactElement | null {
  // Quiet: a load problem here never gets in the way of pay or tax forms.
  if (state.status !== 'ready') return null;
  const item = itemFor(state.data, 'pay_statements');
  if (!item?.disclosure) return null;
  const unanswered = item.answer === 'not_answered';
  const answer = item.status === 'consented' ? 'You chose paperless.'
    : item.status === 'withdrawn' || item.answer === 'keep_paper' ? 'You chose paper.' : null;
  const body = (
    <div className="space-y-4" data-testid="pay-stub-delivery">
      {!card && <h3 className="emp-label-quiet">How you get pay stubs</h3>}
      <p className="text-neutral-700">{answer ? `${answer} ` : ''}{paperlessLine(item)}</p>
      <EmpButtonLink
        to={unanswered ? PAPERLESS_PATH : `/my-info#${PAY_STUB_DELIVERY_ANCHOR}`}
        variant="secondary"
        className="emp-btn-small"
        // My info brings focus to its pay stub card instead of its heading.
        onClick={unanswered ? focusHeadingOnNextScreen : undefined}
      >
        {unanswered ? 'Choose paper or paperless' : 'Change how you get pay stubs'}
      </EmpButtonLink>
    </div>
  );
  return card ? <Card title="How you get pay stubs">{body}</Card> : <div className="emp-pay-delivery">{body}</div>;
}

// ---------- Home ----------

/**
 * The cards that ask until there's an answer. The step's confirmation shows at
 * the top of Home instead (HomeTab), where the redirect lands.
 */
export function DeliveryHomeCards({ now }: { now?: Date } = {}): ReactElement | null {
  const canAsk = useCanAsk();
  return canAsk ? <DeliveryAskCards now={now} /> : null;
}

function DeliveryAskCards({ now }: { now?: Date }): ReactElement | null {
  const { state: session } = useReadySession();
  const linkId = session.link.id;
  const { state } = useDeliveryConsents();
  const [hidden, setHidden] = useState(() => ({
    pay_statements: deliveryCardHidden(linkId, 'pay_statements'),
    w2gu: deliveryCardHidden(linkId, 'w2gu'),
  }));
  // Quiet on Home: a load problem here never gets in the way of pay.
  if (state.status !== 'ready') return null;

  const unanswered = (kind: DeliveryConsentKind): boolean => {
    const item = itemFor(state.data, kind);
    return Boolean(item?.disclosure && item.answer === 'not_answered' && !hidden[kind]);
  };
  const hide = (kind: DeliveryCardKind): void => {
    hideDeliveryCard(linkId, kind);
    setHidden((current) => ({ ...current, [kind]: true }));
    // Keep keyboard and screen reader users in place: the other card's link, else the page heading.
    window.requestAnimationFrame(() => {
      const next = document.querySelector<HTMLElement>(`[data-ask-card]:not([data-ask-card="${kind}"]) a`)
        ?? document.querySelector<HTMLElement>('.emp-page h1');
      next?.focus();
    });
  };
  const at = now ?? new Date();
  const showPay = unanswered('pay_statements');
  // A 1099 contractor gets no W-2GU.
  const showW2 = session.info.workerType !== '1099' && unanswered('w2gu') && inW2GuSeason(at);
  if (!showPay && !showW2) return null;
  // Once paperless delivery has started, a yes stops paper, so "for now either way" is no longer true.
  const started = (kind: DeliveryCardKind): boolean => itemFor(state.data, kind)?.electronicOnlyReady === true;

  return (
    <div className="emp-ask-cards">
      {showPay && (
        <AskCard
          kind="pay_statements"
          title="Choose how you get pay stubs"
          onHide={() => hide('pay_statements')}
          to={PAPERLESS_PATH}
          state={{ from: 'home' }}
          linkLabel="Choose"
        >
          Go paperless or keep paper. {started('pay_statements') ? 'Paper pay stubs come until you say yes to paperless.' : 'Paper pay stubs keep coming for now either way.'}
        </AskCard>
      )}
      {showW2 && (
        <AskCard
          kind="w2gu"
          title="Get your W-2GU online?"
          onHide={() => hide('w2gu')}
          to="/taxes"
          linkLabel="Choose for W-2GU"
        >
          Your {upcomingW2GuYear(at)} Form W-2GU comes by {session.info.taxFormsDue?.taxYear === upcomingW2GuYear(at) ? formatDate(session.info.taxFormsDue.dueOn) : 'January 31'}. You can choose to get it in this app. {started('w2gu') ? 'A paper copy comes unless you do.' : 'Paper copies keep coming for now.'}
        </AskCard>
      )}
    </div>
  );
}

function AskCard({ kind, title, onHide, to, state, linkLabel, children }: {
  kind: DeliveryCardKind;
  title: string;
  onHide: () => void;
  to: string;
  state?: unknown;
  linkLabel: string;
  children: ReactNode;
}): ReactElement {
  return (
    <div data-ask-card={kind}>
      <Card
        title={title}
        className="emp-ask-card"
        action={(
          <EmpButton variant="quiet" className="emp-icon-button" aria-label={`Not now: ${title}`} onClick={onHide}>
            <X aria-hidden="true" className="size-5" />
          </EmpButton>
        )}
      >
        <div className="emp-ask-card-body">
          <Mail aria-hidden="true" className="size-6 shrink-0 text-[var(--action)]" />
          <div className="min-w-0 flex-1 space-y-3">
            <p className="text-neutral-700">{children}</p>
            <EmpButtonLink to={to} state={state} variant="secondary" className="emp-btn-small" onClick={focusHeadingOnNextScreen}>
              {linkLabel}
            </EmpButtonLink>
          </div>
        </div>
      </Card>
    </div>
  );
}
