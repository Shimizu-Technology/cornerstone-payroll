import { sentenceStart } from '@/lib/firmName';
import { Fragment, useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Navigate, useLocation } from 'react-router';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, StepUpCancelledError, StepUpRequiredError } from './api';
import { usePayrollFirmName, useEmployeeAuth, useReadySession } from './contexts';
import type { EmployeeProfile } from './contracts';
import { DeliveryNotice } from './deliveryNotice';
import { keepFormNames } from './formNames';
import { focusHeadingOnNextScreen } from './focus';
import { longDate } from './format';
import { Card, EmpButton, EmpButtonLink, Field, FormMessage, Page, SkeletonRows } from './ui';
import { isSessionError } from './useEmployeeData';
import { useProfile } from './useProfile';
import { WITHHOLDING_PATH, W4Download, W4Selections } from './withholding';
import {
  W4ApiProblem, W4_STEPS, w4AmountInCents, w4CreditsHeading, w4PageLayout, w4Step2WhoFor, type W4Confirmation, type W4Copy, type W4Draft,
  type W4DraftState, type W4Entries, type W4Receipt, type W4Step,
} from './w4-contracts';
import { IrsText, W4References } from './w4-worksheets';
import { useWhoToTell } from './helpContacts';

/** Notice 1392: a treaty exemption is claimed on Form 8233, given to the employer, not on Form W-4. */
const FORM_8233_URL = 'https://www.irs.gov/pub/irs-pdf/f8233.pdf';

type Screen = W4Step | 'confirm' | 'sign' | 'receipt';

const headings: Record<Screen, string> = {
  identity: 'Step 1(a)–(b) · Personal information',
  filing: 'Step 1(c) · Filing status',
  jobs: 'Step 2 · Multiple jobs or spouse works',
  credits: 'Step 3 · Claim dependent and other credits',
  adjustments: 'Step 4 · Other adjustments',
  exempt: 'Exempt from withholding',
  review: 'Review your W-4',
  confirm: 'Confirm it’s you',
  sign: 'Sign your W-4',
  receipt: 'W-4 received',
};

const identityFields = [
  ['first_name', 'First name', true],
  ['middle_initial', 'Middle initial', false],
  ['last_name', 'Last name', true],
  ['address_line1', 'Mailing address', true],
  ['address_line2', 'Apartment or unit', false],
  ['city', 'City or town', true],
  ['state', 'State or territory', true],
  ['zip', 'ZIP code', true],
] as const;

const amountFields = {
  credits: [
    ['step3_children_credit', 'Step 3(a) · Qualifying children amount'],
    ['step3_other_dependents_credit', 'Step 3(b) · Other dependents amount'],
    ['w4_dependent_credit', 'Step 3 · Total credits'],
  ],
  adjustments: [
    ['w4_step4a_other_income', 'Step 4(a) · Other income'],
    ['w4_step4b_deductions', 'Step 4(b) · Deductions'],
    ['additional_withholding', 'Step 4(c) · Extra withholding per pay period'],
  ],
} as const;

function textValue(values: W4Entries, field: string): string {
  const value = values[field];
  return typeof value === 'string' ? value : '';
}

function dependentCredits(entries: W4Entries): number {
  return (w4AmountInCents(textValue(entries, 'step3_children_credit')) ?? 0) +
    (w4AmountInCents(textValue(entries, 'step3_other_dependents_credit')) ?? 0);
}

function pick(values: W4Entries, keys: readonly string[]): W4Entries {
  return Object.fromEntries(keys.filter((key) => values[key] !== undefined).map((key) => [key, values[key]]));
}

/** A change to the worker's home address is still waiting, and this form doesn't already have the new one. */
function addressChangeWaiting(profile: EmployeeProfile | null, entries: W4Entries): boolean {
  const request = profile?.addressRequest?.status === 'pending' ? profile.addressRequest.requested : null;
  // Someone else's request, or one from an earlier sign-in: the app isn't told which address.
  if (!request) return profile?.otherRequest?.address === true;
  const plain = (value: string): string => value.trim().replace(/\s+/g, ' ').toLowerCase();
  return ([['address_line1', 'line1'], ['address_line2', 'line2'], ['city', 'city'], ['state', 'state'], ['zip', 'zip']] as const)
    .some(([field, key]) => plain(textValue(entries, field)) !== plain(request[key]));
}

function nextPage(draft: W4Draft | null): Screen {
  if (draft?.review) return 'confirm';
  return W4_STEPS.find((step) => !draft?.steps.includes(step)) ?? 'review';
}

function w4Message(error: unknown): string {
  if (error instanceof W4ApiProblem) return error.message;
  if (error instanceof StepUpCancelledError) return 'Confirmation was canceled. Your draft is saved.';
  if (error instanceof EmployeeApiError && (error.kind === 'offline' || error.kind === 'network')) {
    return 'We couldn’t reach the server. Check your connection and try again.';
  }
  if (error instanceof EmployeeApiError && error.kind === 'rate_limited') return 'Too many attempts. Wait a moment and try again.';
  if (error instanceof EmployeeApiError && error.kind === 'employee_app_unavailable') return EMPLOYEE_APP_UNAVAILABLE_MESSAGE;
  if (error instanceof EmployeeApiError && error.kind === 'resource_not_found') return 'Online W-4 signing is unavailable. You can give your employer a paper Form W-4.';
  return 'We couldn’t finish that step. Try again or check Withholding for a signed copy.';
}

function YesNo({ field, label, value, onChange }: {
  field: string; label: string; value: boolean | null | undefined; onChange: (value: boolean) => void;
}): ReactElement {
  return <fieldset className="space-y-2">
    <legend className="font-semibold">{keepFormNames(label)}</legend>
    {[true, false].map((answer) => <label key={String(answer)} className="flex min-h-11 items-center gap-3">
      <input type="radio" name={field} required checked={value === answer} onChange={() => onChange(answer)} />
      {answer ? 'Yes' : 'No'}
    </label>)}
  </fieldset>;
}

function W4AnswerFields({ screen, year, copy, entries, setEntry }: {
  screen: 'filing' | 'jobs' | 'credits' | 'adjustments' | 'exempt'; year: number; copy: W4Copy;
  entries: W4Entries; setEntry: (key: string, value: string | boolean) => void;
}): ReactElement {
  const firm = usePayrollFirmName();
  const nra = entries.nonresident_alien === true;
  const exempt = entries.exempt_intent === true;
  const pages = w4PageLayout(year);
  const official = (text: string): ReactElement => <IrsText text={text} nra={nra} pages={pages} />;

  if (screen === 'exempt') return <>
    <p>{official(copy.exempt)}</p>
    <p>Exempt from withholding means your employer would take no income tax out of your pay.</p>
    {nra ? <p>Notice 1392 says, “Do not claim that you are exempt.”</p> :
      <YesNo field="withholding_exempt" label="Do you claim exemption from withholding?" value={entries.withholding_exempt === true ? true : entries.withholding_exempt === false ? false : null}
        onChange={(checked) => setEntry('withholding_exempt', checked)} />}
    <p>Claiming exemption clears Steps 1(c) through 4.</p>
  </>;

  return <>
    {exempt && <p>These entries are blank when you claim exemption.</p>}
    {screen === 'filing' && <>
      <fieldset className="space-y-3" disabled={exempt || nra}>
        <legend className="font-semibold">Filing status</legend>
        {Object.entries(copy.filing.options).map(([value, label]) => <label key={value} className="flex min-h-11 items-start gap-3">
          <input type="radio" name="filing_status" required className="mt-1.5" value={value}
            checked={entries.filing_status === value} onChange={() => setEntry('filing_status', value)} />
          {label}
        </label>)}
      </fieldset>
      {nra && <p>Notice 1392 requires Single or Married filing separately, regardless of your actual filing status.</p>}
    </>}
    {screen === 'jobs' && <>
      {!exempt && <p className="font-semibold">{w4Step2WhoFor(nra)}</p>}
      <p>{official(copy.jobs.intro)}</p><p>{official(copy.jobs.a)}</p><p>{official(copy.jobs.b)}</p><p>{official(copy.jobs.c)}</p>
      <label className="flex min-h-11 items-center gap-3 font-semibold">
        <input type="checkbox" checked={entries.w4_step2_multiple_jobs === true} disabled={exempt}
          onChange={(event) => setEntry('w4_step2_multiple_jobs', event.target.checked)} />
        Check the box in Step 2(c)
      </label>
      <p>{official(copy.jobs.end)}</p>
      {nra && <>
        <p>Under {official('Notice 1392')}, Step 2 is for your own jobs only, not a spouse’s job. If you use Step 2(b), “Nonresident Alien” goes on only one Form <span className="emp-nowrap">W-4</span>. If you use Step 2(c), which is for two jobs only, it goes only on the form for your highest paying job. Otherwise, it goes on your Form <span className="emp-nowrap">W-4</span>.</p>
        <YesNo field="nra_notation" label="Should “Nonresident Alien” appear on this Form W-4?"
          value={typeof entries.nra_notation === 'boolean' ? entries.nra_notation : null}
          onChange={(checked) => setEntry('nra_notation', checked)} />
      </>}
    </>}
    {screen === 'credits' && <>
      <p>{official(copy.credits.intro)}</p>
      {nra && <p>See {official('Notice 1392')} for which nonresident aliens may claim credits in Step 3. {sentenceStart(firm)} reviews entries you make here.</p>}
    </>}
    {screen === 'adjustments' && nra && <p>{official('Notice 1392')} explains limits on itemized deductions that may apply to you.</p>}
    {(screen === 'credits' || screen === 'adjustments') && amountFields[screen].map(([key, label]) => (
      <Field key={key} id={`w4-${key}`} label={label} hint={official(copy[screen][key])} inputMode="decimal"
        autoComplete="off" maxLength={11} pattern={'[0-9]{1,8}(\\.[0-9]{1,2})?'} disabled={exempt}
        value={textValue(entries, key)} onChange={(event) => setEntry(key, event.target.value)} />
    ))}
  </>;
}

/** What the form asks for, in its own order, before the first page is filled in. The form's own words start below it. */
function W4Before(): ReactElement {
  return <Card title="Before you start">
    <div className="space-y-3" data-testid="w4-before">
      <p>It takes about 10 minutes. Each page is saved when you continue, so you can stop and come back. In order, you’ll need:</p>
      <ol className="list-decimal space-y-1 pl-6">
        <li>Your name, mailing address and Social Security number, and whether you’re a nonresident alien for tax purposes</li>
        <li>Your filing status, like single or married</li>
        <li>Whether you have another job, or your spouse works</li>
        <li>Your children and other people you support, if any</li>
        <li>Other income, deductions, or extra tax you want taken out, if any</li>
        <li>Whether you claim exemption from withholding. The page gives the form’s conditions.</li>
        <li>A last look, then a code to confirm it’s you, and your signature</li>
      </ol>
      <p>Pages 2 to 6 have the official instructions under the questions.</p>
    </div>
  </Card>;
}

function W4Filling({ initial, reopen }: { initial: W4DraftState; reopen: () => void }): ReactElement {
  const { api, state, memory, reportError } = useReadySession();
  const firm = usePayrollFirmName();
  const who = useWhoToTell();
  const { stepUp } = useEmployeeAuth();
  const linkId = state.link.id;
  const { state: profile } = useProfile({ enabled: state.info.features.profileRequests === true });
  const [draft, setDraft] = useState(initial.draft);
  const [screen, setScreen] = useState<Screen>(() => nextPage(initial.draft));
  const [year, setYear] = useState(initial.draft?.year ?? initial.editions[0]?.year);
  const [entries, setEntries] = useState(initial.draft?.entries ?? { ...initial.suggested_entries, nonresident_alien: null });
  const [typedName, setTypedName] = useState('');
  const [confirmation, setConfirmation] = useState<W4Confirmation | null>(null);
  const [receipt, setReceipt] = useState<W4Receipt | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const errorContainer = useRef<HTMLDivElement>(null);
  // Saving turns the buttons off, which drops focus. A refusal takes it to the message, on screen.
  useEffect(() => {
    if (busy || error === null) return;
    const container = errorContainer.current;
    const message = container?.querySelector<HTMLElement>('[role="alert"]');
    if (!container || !message) return;
    message.tabIndex = -1;
    message.focus({ preventScroll: true });
    container.scrollIntoView({ block: 'start' });
  }, [busy, error]);

  const edition = initial.editions.find((item) => item.year === year);
  const preview = draft?.review ?? draft?.preview;
  const nra = entries.nonresident_alien === true;
  const draftChanged = error instanceof W4ApiProblem && ['w4_draft_changed', 'w4_payload_changed'].includes(error.code);
  const errorCode = error instanceof W4ApiProblem ? error.code : null;

  function go(next: Screen, problem: unknown = null): void {
    focusHeadingOnNextScreen();
    setError(problem);
    setTypedName('');
    setScreen(next);
  }

  function setEntry(key: string, value: string | boolean): void {
    setEntries((old) => {
      const updated = { ...old, [key]: value };
      if (key === 'w4_dependent_credit') return { ...updated, step3_total_manual: true };
      if (key !== 'step3_children_credit' && key !== 'step3_other_dependents_credit') return updated;

      const savedTotal = w4AmountInCents(textValue(old, 'w4_dependent_credit'));
      const manual = typeof old.step3_total_manual === 'boolean' ? old.step3_total_manual :
        savedTotal !== null && savedTotal !== dependentCredits(old);
      const total = dependentCredits(updated);
      const hasComponent = textValue(updated, 'step3_children_credit') || textValue(updated, 'step3_other_dependents_credit');
      return { ...updated, step3_total_manual: manual,
        w4_dependent_credit: manual ? old.w4_dependent_credit : hasComponent ? (total / 100).toFixed(2) : '' };
    });
  }

  function stepValues(step: W4Step): W4Entries {
    switch (step) {
      case 'identity': return pick(entries, [...identityFields.map(([name]) => name), 'nonresident_alien', 'exempt_intent']);
      case 'filing': return pick(entries, ['filing_status']);
      case 'jobs': return entries.exempt_intent ? {} : pick(entries,
        ['w4_step2_multiple_jobs', 'nra_notation', 'additional_withholding'].filter((field) => entries[field] !== null));
      case 'credits': return pick(entries, [...amountFields.credits.map(([name]) => name),
        ...(typeof entries.step3_total_manual === 'boolean' ? ['step3_total_manual'] : [])]);
      case 'adjustments': return pick(entries, amountFields.adjustments.map(([name]) => name));
      case 'exempt': return { withholding_exempt: !nra && entries.withholding_exempt === true };
      case 'review': return {};
    }
  }

  async function perform(action: () => Promise<void>): Promise<void> {
    if (busy) return;
    setBusy(true);
    setError(null);
    try {
      await action();
    } catch (problem) {
      if (isSessionError(problem)) reportError(problem);
      else if (problem instanceof StepUpRequiredError) go('confirm', new Error('Confirm your identity again to sign.'));
      else if (problem instanceof W4ApiProblem && problem.code === 'w4_ssn_mismatch' && screen !== 'identity') go('identity', problem);
      else if (problem instanceof W4ApiProblem && (problem.code === 'w4_ceremony_changed' || problem.code === 'w4_confirmation_required')) go('confirm', problem);
      else setError(problem);
    } finally {
      setBusy(false);
    }
  }

  function advance(step: W4Step, form: HTMLFormElement): void {
    void perform(async () => {
      if (!edition) return;
      const ssnInput = step === 'identity' ? form.querySelector<HTMLInputElement>('#w4-ssn') : null;
      const ssn = ssnInput?.value;
      if (ssnInput) ssnInput.value = '';
      const saved = await api.saveW4Step(linkId, {
        year: edition.year, step, draft_id: draft?.id, w4_entries: stepValues(step),
        ...(ssn ? { ssn } : {}),
        ...(step === 'review' && preview ? { payload_sha256: preview.payload_sha256 } : {}),
      });
      memory.delete(`${linkId}:w4-history`);
      setDraft(saved);
      setEntries(saved.entries);
      go(nextPage(saved));
    });
  }

  function submit(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    if (screen === 'confirm' && draft?.review) {
      const payload = { draft_id: draft.id, payload_sha256: draft.review.payload_sha256 };
      void perform(async () => {
        setConfirmation(await stepUp(() => api.confirmW4(linkId, payload)));
        go('sign');
      });
    } else if (screen === 'sign' && draft && confirmation) {
      void perform(async () => {
        const result = await api.signW4(linkId, {
          draft_id: draft.id, w4_entries: confirmation.review.entries, payload_sha256: confirmation.review.payload_sha256,
          ceremony_version_id: confirmation.ceremony.id, ceremony_digest: confirmation.ceremony.digest, typed_name: typedName,
        });
        memory.delete(`${linkId}:w4-history`);
        setConfirmation(null);
        setDraft(null);
        setEntries({});
        setReceipt(result);
        go('receipt');
      });
    } else if (screen !== 'receipt' && screen !== 'confirm' && screen !== 'sign') {
      advance(screen, event.currentTarget);
    }
  }

  const loadedProfile = profile.status === 'ready' ? profile.data : null;
  // On page 1 it goes by the saved address, so it doesn't come and go while someone types.
  const checkAddress = addressChangeWaiting(loadedProfile, draft?.entries ?? initial.suggested_entries);
  // Beside the address on the pages that show it back before signing. Only the worker changes the form.
  const addressNote = (shown: W4Entries): ReactElement | undefined => (addressChangeWaiting(loadedProfile, shown) ? (
    <div className="emp-notice-inline mt-2 space-y-2" role="note" data-testid="w4-address-waiting">
      <p>A change to your home address is still waiting for approval, so check the address above. If this form should have a different one, change it before you sign. Your other answers stay filled in.</p>
      <EmpButton variant="secondary" className="emp-btn-small" onClick={() => go('identity')}>Change the address on this form</EmpButton>
    </div>
  ) : undefined);

  const index = W4_STEPS.indexOf(screen as W4Step);
  const heading = screen === 'credits' ? w4CreditsHeading(edition?.year) : headings[screen];
  const referenceStep = screen === 'filing' || screen === 'jobs' || screen === 'credits' || screen === 'adjustments' || screen === 'exempt' ? screen : null;
  // A W-4 invite's sign-up lands here, with the go-paperless confirmation.
  const before = <>
    <EmpButtonLink to={WITHHOLDING_PATH} variant="quiet" onClick={focusHeadingOnNextScreen}>Back to Withholding</EmpButtonLink>
    <DeliveryNotice />
  </>;

  if (!edition) return <Page title="Online W-4 unavailable" before={before}>
    <p>You can give your employer a paper Form <span className="emp-nowrap">W-4</span>.</p>
  </Page>;

  if (!initial.ssn_on_file || errorCode === 'w4_ssn_missing') return <Page title={headings.identity} before={before}>
    <Card><FormMessage tone="bad">Your SSN isn't on file. Give your manager a paper W-4.</FormMessage></Card>
  </Page>;

  const submitLabel = busy ? 'Working…' : screen === 'review' ? 'Save and continue' : screen === 'confirm' ? 'Confirm it’s you' : screen === 'sign' ? 'Sign W-4' : 'Continue';
  const actions = (afterInstructions = false): ReactElement => (
    <div className="flex flex-wrap gap-2">
      <EmpButton type="submit" form="employee-w4-step" className="emp-clear-tabbar"
        aria-label={afterInstructions && !busy ? `${submitLabel} after instructions` : undefined}
        disabled={busy || draftChanged || errorCode === 'w4_ssn_attempt_limit'}>
        {submitLabel}
      </EmpButton>
      {(index > 0 || screen === 'confirm') && <EmpButton variant="quiet" className="emp-clear-tabbar"
        aria-label={afterInstructions ? 'Back after instructions' : undefined} disabled={busy}
        onClick={() => go(screen === 'confirm' ? 'review' : W4_STEPS[index - 1])}>
        Back
      </EmpButton>}
    </div>
  );

  return (
    <Page title={heading} key={screen} before={before}>
      <div className="space-y-1">
        <p className="emp-lead">{state.link.companyName} · {edition.year} Form <span className="emp-nowrap">W-4</span></p>
        {index >= 0 && <p className="text-sm text-neutral-700">Page {index + 1} of {W4_STEPS.length}</p>}
      </div>
      {receipt && <Card><div className="space-y-4">
        <p>Received {longDate(receipt.received_on)}. {sentenceStart(firm)} is reviewing your <span className="emp-nowrap">W-4</span>.</p>
        {receipt.expected_pay_date && <p>{sentenceStart(firm)} usually applies it to the payroll paid {longDate(receipt.expected_pay_date)}.</p>}
        <p>{receipt.apply_by_pay_date ? `It should apply no later than the payroll paid ${longDate(receipt.apply_by_pay_date)}.` :
          `It should apply no later than the first payroll paid on or after ${longDate(receipt.due_on)}.`}</p>
        <W4Download id={receipt.id} year={receipt.year} receivedOn={receipt.received_on} />
      </div></Card>}
      {screen === 'identity' && !draft && <W4Before />}
      {screen !== 'receipt' && <Card>
        <form id="employee-w4-step" aria-label={heading} className="space-y-5" autoComplete="off" data-ph-no-autocapture onSubmit={submit} aria-busy={busy}>
          {error !== null && <div ref={errorContainer} className="scroll-mt-4">
            <FormMessage tone="bad">{error instanceof Error && error.message === 'Confirm your identity again to sign.' ? error.message : w4Message(error)}</FormMessage>
          </div>}
          {draftChanged && <EmpButton variant="secondary" onClick={reopen}>Reload draft</EmpButton>}
          <fieldset disabled={busy} className="min-w-0 space-y-5">
            {screen === 'identity' && <>
              <p>You can give your employer a paper Form <span className="emp-nowrap">W-4</span>. <a href={edition.source_url} className="emp-link-inline" target="_blank" rel="noreferrer">View the official IRS form</a>.</p>
              <p>Guam employers use the federal Form <span className="emp-nowrap">W-4</span> for Guam income tax withholding.</p>
              <p>Name on record: <strong>{initial.legal_name}</strong></p>
              {!draft && initial.editions.length > 1 && <label className="block font-semibold" htmlFor="w4-year">
                Form year <select id="w4-year" className="emp-input" value={year} onChange={(event) => setYear(Number(event.target.value))}>
                  {initial.editions.map((item) => <option key={item.year} value={item.year}>{item.year}</option>)}
                </select>
              </label>}
              {identityFields.map(([key, label, required]) => <Fragment key={key}>
                {key === 'address_line1' && checkAddress && <div className="emp-notice-inline" role="note" data-testid="w4-address-waiting">
                  <p>A change to your home address is still waiting for approval, so check the address below. If this form should have a different one, change it here. That changes this form only.</p>
                </div>}
                <Field id={`w4-${key}`} label={label} required={required}
                value={textValue(entries, key)} autoComplete="off" maxLength={key === 'middle_initial' ? 1 : key === 'state' ? 2 : key === 'zip' ? 10 : 80}
                pattern={key === 'state' ? '[A-Za-z]{2}' : key === 'zip' ? '[0-9]{5}(\\x2D[0-9]{4})?' : undefined}
                inputMode={key === 'zip' ? 'numeric' : undefined}
                onChange={(event) => setEntry(key, event.target.value)} />
              </Fragment>)}
              <Field label="Social Security number" id="w4-ssn" type="password" inputMode="numeric" required={!draft?.ssn_verified || errorCode === 'w4_ssn_mismatch'}
                autoComplete="off" maxLength={16} aria-invalid={errorCode === 'w4_ssn_mismatch' || undefined}
                hint={draft?.ssn_verified ? 'Your Social Security number was verified. Enter it again if you need to recheck it.'
                  : `Why we ask: Form W-4 needs it, and we check it matches the number ${state.link.companyName} has on file, so only you can sign your W-4. Enter all nine digits. After this, the app shows only the last four.`} />
              <YesNo field="nonresident_alien" label="Are you a nonresident alien for tax purposes?"
                value={typeof entries.nonresident_alien === 'boolean' ? entries.nonresident_alien : null} onChange={(answer) => setEntry('nonresident_alien', answer)} />
              <div className="space-y-2 text-neutral-700" data-testid="w4-nra-help">
                <p>Answer No if you’re a U.S. citizen or have a green card. If you’re neither, the IRS “substantial presence test” (how many days you’ve been here) usually decides it.</p>
                <p><IrsText text="Notice 1392" nra={nra} /> is the IRS’s extra set of <span className="emp-nowrap">W-4</span> instructions for nonresident aliens. If you answer Yes, read it before you go on.</p>
                <p>If a tax treaty says some or all of your pay isn’t taxed, don’t use this <span className="emp-nowrap">W-4</span>. Fill out paper <a href={FORM_8233_URL} className="emp-link-inline" target="_blank" rel="noreferrer">Form 8233</a> instead and give it to {who}.</p>
              </div>
              {!nra && <label className="flex min-h-11 items-start gap-3">
                <input className="mt-1.5" type="checkbox" checked={entries.exempt_intent === true}
                  onChange={(event) => setEntry('exempt_intent', event.target.checked)} />
                {/* One text item in the flex label, so the sentence doesn't split into columns. */}
                {keepFormNames('I plan to claim exemption from withholding. Form W-4 allows this only if you had no federal income tax liability last year and expect none this year; the “Exempt from withholding” step shows the full conditions.')}
              </label>}
            </>}
            {referenceStep && <W4AnswerFields screen={referenceStep} year={edition.year} copy={edition.text} entries={entries} setEntry={setEntry} />}
            {screen === 'review' && <>
              <W4Selections entries={preview?.entries ?? entries} ssnLast4={preview?.ssn_last4} addressNote={addressNote(preview?.entries ?? entries)} />
              <p>Next, we’ll save your selections and ask you to confirm your identity.</p>
            </>}
            {screen === 'confirm' && <p>Your draft is saved. Confirm it’s you with the code sent to your phone or email (or your passkey) to open the signing page.</p>}
            {screen === 'sign' && confirmation && <>
              <p>Name on record: <strong>{confirmation.legal_name}</strong></p>
              <W4Selections entries={confirmation.review.entries} ssnLast4={confirmation.review.ssn_last4} addressNote={addressNote(confirmation.review.entries)} />
              {confirmation.ceremony.text.split(/\n\s*\n/).map((paragraph) => <p key={paragraph}>{paragraph}</p>)}
              <Field id="w4-typed-name" label="Type your full legal name" autoComplete="off" maxLength={180} value={typedName} required
                aria-invalid={errorCode === 'w4_name_mismatch' || undefined} onChange={(event) => setTypedName(event.target.value)} />
            </>}
            {actions()}
            {referenceStep && <p>The official instructions for this step are below.</p>}
            {screen === 'filing' && <>
              {[edition.text.filing.caution, edition.text.filing.tip, edition.text.filing.skip].map((text) =>
                <p key={text}><IrsText text={text} nra={nra} pages={w4PageLayout(edition.year)} /></p>,
              )}
            </>}
          </fieldset>
        </form>
      </Card>}
      {referenceStep && <W4References active={referenceStep} year={edition.year} copy={edition.text} nra={nra} disabled={entries.exempt_intent === true || busy}
        onUseJobs={(value) => setEntries((old) => ({ ...old, additional_withholding: value, w4_step2_multiple_jobs: false }))}
        onUseDeductions={(value) => setEntry('w4_step4b_deductions', value)} />}
      {referenceStep && actions(true)}
    </Page>
  );
}

function LoadW4Draft(): ReactElement {
  const { api, state, reportError } = useReadySession();
  const linkId = state.link.id;
  const [attempt, setAttempt] = useState(0);
  const [result, setResult] = useState<{ attempt: number; data?: W4DraftState; error?: string } | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    api.w4Draft(linkId, controller.signal).then((data) => {
      if (controller.signal.aborted) return;
      focusHeadingOnNextScreen();
      setResult({ attempt, data });
    }, (error: unknown) => {
      if (controller.signal.aborted) return;
      if (isSessionError(error)) reportError(error);
      else setResult({ attempt, error: w4Message(error) });
    });
    return () => controller.abort();
  }, [api, attempt, linkId, reportError]);

  const reopen = (): void => setAttempt((old) => old + 1);
  if (result?.attempt === attempt && result.data) return <W4Filling key={attempt} initial={result.data} reopen={reopen} />;
  return <Page title="Form W-4" before={<EmpButtonLink to={WITHHOLDING_PATH} variant="quiet" onClick={focusHeadingOnNextScreen}>Back to Withholding</EmpButtonLink>}>
    {result?.attempt === attempt && result.error ? <div className="space-y-3">
      <FormMessage tone="bad">{result.error}</FormMessage>
      <EmpButton variant="secondary" onClick={reopen}>Try again</EmpButton>
    </div> : <SkeletonRows rows={3} label="Loading your W-4" />}
  </Page>;
}

export function W4FormScreen(): ReactElement {
  const { state, readOnly } = useReadySession();
  const location = useLocation();
  // Keep the go-paperless confirmation when online signing isn't open here.
  if (!state.info.features.w4Drafts || readOnly) return <Navigate to={WITHHOLDING_PATH} replace state={location.state} />;
  return <LoadW4Draft key={state.link.id} />;
}
