// Form W-9 signed in the employee app (piece 3b). Five steps: name and tax
// classification (lines 1-4), address (lines 5-7), the tax number on its own
// step (Part I), the Part II statements, then review and sign.
//
// The number is checked on its step by the server, with the same rules the
// final check uses (W9TinCheck), and a plain reason when it's wrong. It is
// held only in this screen's state while it's open: never in session memory,
// the browser's storage, a URL or a log. Leaving the form keeps the other
// answers for this session (session memory, cleared on sign-out) and asks for
// the number again.
//
// The plain lines beside the form's words (disregarded entity, sole
// proprietor, ITIN, FATCA, exempt payee code, backup withholding) come from the Form W-9 (Rev. March 2024)
// instructions; the form's own labels, the certification and the signing notice come from the
// server, unchanged. The app never says which tax classification is someone's.
import { useEffect, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { Navigate } from 'react-router';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, StepUpCancelledError, StepUpRequiredError } from './api';
import { useEmployeeAuth, useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import { longDate } from './format';
import { useWhoToTell } from './helpContacts';
import { Card, EmpButton, EmpButtonLink, Field, FormMessage, Page, SkeletonRows } from './ui';
import { isSessionError } from './useEmployeeData';
import { PaperW9 } from './w9Card';
import {
  EMPTY_W9_ANSWERS, W9ApiProblem, W9_CLASSIFICATIONS, W9_LOOKS_LIKE_ITIN, w9Entries, w9RequestKey, w9StoredRequest, w9IsBusiness, w9Line3bApplies, w9NameDiffers, w9StepForField, w9TinTypesFor,
  type W9Answers, type W9FormInfo, type W9Preview, type W9Receipt, type W9Step, type W9TinType,
} from './w9-contracts';

const TAXES_PATH = '/taxes';
const STEPS: W9Step[] = ['about', 'address', 'number', 'certify', 'sign'];

/** The fields each step shows, so a refusal about one shows beside it. */
const STEP_FIELDS: Record<W9Step, string[]> = {
  about: ['line1_name', 'line2_business_name', 'line3a_tax_classification', 'line3a_llc_tax_code', 'line3a_other_description',
    'line4_exempt_payee_code', 'line4_fatca_exemption_code'],
  address: ['line5_address', 'line6_city', 'line6_state', 'line6_zip', 'line7_account_numbers'],
  number: ['tin', 'tin_type'],
  certify: [],
  sign: ['typed_name', 'signer_title'],
};

const HEADINGS: Record<W9Step | 'done', string> = {
  about: 'Your name and tax classification',
  address: 'Your address',
  number: 'Your taxpayer number',
  certify: 'The statements you sign',
  sign: 'Check and sign your W-9',
  done: 'W-9 signed',
};

const TIN_KINDS: Record<W9TinType, { label: string; field: string; hint: string }> = {
  ssn: { label: 'Social Security number (SSN)', field: 'Social Security number', hint: '9 digits, like 123-45-6789.' },
  itin: { label: 'Individual taxpayer identification number (ITIN)', field: 'ITIN', hint: '9 digits that start with 9, like 9XX-XX-XXXX.' },
  ein: { label: 'Employer identification number (EIN)', field: 'EIN', hint: '9 digits, like 12-3456789.' },
  applied_for: { label: "Applied For (I've applied for a number, or will soon)", field: '', hint: '' },
};

const LLC_CODES = [
  { value: 'C', label: 'C = C corporation' },
  { value: 'S', label: 'S = S corporation' },
  { value: 'P', label: 'P = Partnership' },
] as const;

interface Saved {
  answers: W9Answers;
  step: W9Step;
}

/** Whether this browser can draw a text box as dots; one that can't (older Firefox) gets a password box, so the number is never in plain sight. */
function drawsDots(): boolean {
  return typeof CSS === 'undefined' || typeof CSS.supports !== 'function' || CSS.supports('-webkit-text-security', 'disc');
}

function answersKey(linkId: string): string {
  return `${linkId}:w9-answers`;
}

/** Back to the number step at most: the number isn't kept, so it's asked again. */
function resumeStep(step: W9Step): W9Step {
  return STEPS.indexOf(step) > STEPS.indexOf('number') ? 'number' : step;
}

function problemMessage(error: unknown, who: string): string {
  if (error instanceof W9ApiProblem) {
    if (error.code === 'foreign_payee_w8_required') return `Form W-9 is only for U.S. citizens and other U.S. persons. Give ${who} a paper Form W-8 or Form 8233 instead.`;
    return error.message;
  }
  if (error instanceof StepUpCancelledError) return 'Confirming it was you was canceled. Your answers are still here.';
  if (error instanceof EmployeeApiError && (error.kind === 'offline' || error.kind === 'network')) return "We couldn't connect. Check your Wi-Fi or signal and try again.";
  if (error instanceof EmployeeApiError && error.kind === 'rate_limited') return 'Too many tries. Wait a moment and try again.';
  if (error instanceof EmployeeApiError && error.kind === 'employee_app_unavailable') return EMPLOYEE_APP_UNAVAILABLE_MESSAGE;
  if (error instanceof EmployeeApiError && (error.kind === 'resource_not_found' || error.kind === 'not_found')) {
    return `Signing online isn't available right now. You can give ${who} a paper Form W-9.`;
  }
  return "We couldn't finish that step. Try again.";
}

function Radio({ name, checked, onChange, describedBy, children }: { name: string; checked: boolean; onChange: () => void; describedBy?: string; children: ReactNode }): ReactElement {
  return (
    <label className="flex min-h-11 items-start gap-3 py-2.5">
      <input type="radio" name={name} className="mt-1" required checked={checked} aria-describedby={describedBy} onChange={onChange} />
      <span>{children}</span>
    </label>
  );
}

/** The approved certification, line by line, with item 2 crossed out when the person says it applies. */
function Certification({ text, strikeItem2 }: { text: string; strikeItem2: boolean }): ReactElement {
  return (
    <div className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-4 leading-6" data-testid="w9-certification">
      {text.split('\n').map((line) => line.trim()).filter(Boolean).map((line) => {
        const item = /^(\d+\.)\s+(.*)$/.exec(line);
        if (!item) return <p key={line} className="font-semibold">{line}</p>;
        return (
          <p key={line} className="flex gap-2">
            <span>{item[1]}</span>
            {item[1] === '2.' && strikeItem2
              ? <s className="text-neutral-600"><span className="sr-only">Crossed out: </span>{item[2]}</s>
              : <span>{item[2]}</span>}
          </p>
        );
      })}
      {strikeItem2 && <p className="font-semibold text-amber-800" data-testid="w9-item2-note">Item 2 above is crossed out on your signed Form W-9.</p>}
    </div>
  );
}

/** Line 3b, said from the side that has the foreign partners: the one filling in this form (Form W-9, Rev. March 2024, line 3b). */
function line3bLabel(answers: W9Answers): string {
  const subject = answers.line3a_tax_classification === 'trust_estate' ? 'My trust or estate'
    : answers.line3a_tax_classification === 'llc' ? 'My LLC (taxed as a partnership)' : 'My partnership';
  return `Line 3b · ${subject} has foreign partners, owners or beneficiaries, and I'm giving this form to another partnership, trust or estate it owns part of.`;
}

function classificationLabel(value: unknown): string {
  return W9_CLASSIFICATIONS.find((option) => option.value === value)?.label ?? '';
}

function W9Filling({ form }: { form: W9FormInfo }): ReactElement {
  const { api, state: session, memory, reportError } = useReadySession();
  const { stepUp } = useEmployeeAuth();
  const who = useWhoToTell();
  const linkId = session.link.id;
  const company = form.companyName || session.link.companyName;
  const [saved] = useState(() => memory.get(answersKey(linkId)) as Saved | undefined);
  // Line 1 starts with the name on their record; they can change it.
  const nameOnRecord = form.nameOnRecord;
  const [answers, setAnswers] = useState<W9Answers>(() => saved?.answers ?? { ...EMPTY_W9_ANSWERS, line1_name: nameOnRecord ?? '' });
  // "Is this your full legal name?" is asked once, where the name was typed, and never stops anyone.
  const [nameQuestion, setNameQuestion] = useState<'not_asked' | 'about' | 'sign' | 'asked'>('not_asked');
  const [step, setStep] = useState<W9Step | 'done'>(() => (saved ? resumeStep(saved.step) : 'about'));
  // The number: this screen's state only, gone when it closes.
  const [tin, setTin] = useState('');
  const [showTin, setShowTin] = useState(false);
  const [preview, setPreview] = useState<W9Preview | null>(null);
  const [typedName, setTypedName] = useState('');
  const [signerTitle, setSignerTitle] = useState('');
  const [receipt, setReceipt] = useState<W9Receipt | null>(null);
  const [busy, setBusy] = useState(false);
  // A second tap lands before the state above re-renders: the ref stops it.
  const busyRef = useRef(false);
  const signedRef = useRef(false);
  const [problem, setProblem] = useState<unknown>(null);
  const business = w9IsBusiness(answers.line3a_tax_classification);
  const kinds = w9TinTypesFor(answers.line3a_tax_classification);
  const fieldProblem = problem instanceof W9ApiProblem ? problem.field : null;
  // Came back past the number step: everything else is still here, the number isn't.
  const resumed = Boolean(saved) && STEPS.indexOf(saved?.step ?? 'about') >= STEPS.indexOf('number');
  const problemShownInline = Boolean(fieldProblem && step !== 'done' && STEP_FIELDS[step].includes(fieldProblem));

  // What's safe to keep: every answer but the number, and the step reached.
  useEffect(() => {
    if (step === 'done') memory.delete(answersKey(linkId));
    else memory.set(answersKey(linkId), { answers, step } satisfies Saved);
  }, [answers, step, linkId, memory]);

  // A refusal about one field puts the cursor in it.
  useEffect(() => {
    if (!fieldProblem) return;
    const target = document.querySelector<HTMLElement>(`[data-w9-field="${fieldProblem}"]`);
    target?.focus();
  }, [fieldProblem, step]);

  function set<K extends keyof W9Answers>(key: K, value: W9Answers[K]): void {
    setAnswers((old) => {
      const next = { ...old, [key]: value };
      if (key === 'line3a_tax_classification') {
        if (value !== 'llc') next.line3a_llc_tax_code = '';
        if (value !== 'other') next.line3a_other_description = '';
        // A business puts its own name on line 1, so the person's name we started it with goes (and comes back).
        if (nameOnRecord && w9IsBusiness(next.line3a_tax_classification) && next.line1_name === nameOnRecord) next.line1_name = '';
        else if (nameOnRecord && !w9IsBusiness(next.line3a_tax_classification) && !next.line1_name) next.line1_name = nameOnRecord;
        if (!w9TinTypesFor(next.line3a_tax_classification).includes(next.tin_type as W9TinType)) next.tin_type = '';
      }
      if (!w9Line3bApplies(next)) next.line3b_foreign_partners = false;
      return next;
    });
    // A new classification can need another kind of number; not a U.S. person means no W-9. Either way the number goes.
    if ((key === 'line3a_tax_classification' && value !== answers.line3a_tax_classification) || (key === 'us_person_certified' && value === false)) {
      setTin('');
      setShowTin(false);
    }
    // A changed answer means the review is no longer the one being signed.
    setPreview(null);
  }

  function go(next: W9Step | 'done', nextProblem: unknown = null): void {
    focusHeadingOnNextScreen();
    // Leaving the number step hides the number again.
    setShowTin(false);
    setProblem(nextProblem);
    setStep(next);
  }

  async function perform(action: () => Promise<void>): Promise<void> {
    if (busyRef.current || signedRef.current) return;
    busyRef.current = true;
    setBusy(true);
    setProblem(null);
    try {
      await action();
    } catch (error) {
      // Signed already: a late answer from an earlier tap changes nothing.
      if (signedRef.current) return;
      if (isSessionError(error)) reportError(error);
      else if (error instanceof StepUpRequiredError) setProblem(new StepUpCancelledError());
      else if (error instanceof W9ApiProblem && error.status === 409) {
        // The review went stale (entries or the request changed): review again.
        setPreview(null);
        go('certify', error);
      } else if (error instanceof W9ApiProblem) {
        const fieldStep = w9StepForField(error.field);
        if (fieldStep && fieldStep !== step) go(fieldStep, error);
        else setProblem(error);
      } else setProblem(error);
    } finally {
      busyRef.current = false;
      setBusy(false);
    }
  }

  /** True the one time a typed name is far from the record: the question shows, and the next press goes on. */
  function askAboutName(typed: string, where: 'about' | 'sign'): boolean {
    if (nameQuestion !== 'not_asked') {
      if (nameQuestion === where) setNameQuestion('asked');
      return false;
    }
    if (business || !w9NameDiffers(typed, nameOnRecord)) return false;
    setNameQuestion(where);
    return true;
  }

  function submit(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    if (step === 'about' && askAboutName(answers.line1_name, 'about')) return;
    if (step === 'sign' && preview && askAboutName(typedName, 'sign')) return;
    if (step === 'about') go('address');
    else if (step === 'address') go('number');
    else if (step === 'number') {
      void perform(async () => {
        await api.checkW9Tin(linkId, {
          tin_type: answers.tin_type, tin: answers.tin_type === 'applied_for' ? '' : tin,
          line3a_tax_classification: answers.line3a_tax_classification,
        });
        go('certify');
      });
    } else if (step === 'certify') {
      if (answers.us_person_certified !== true) return;
      void perform(async () => {
        setPreview(await stepUp(() => api.previewW9(linkId, w9Entries(answers, tin))));
        setTypedName('');
        go('sign');
      });
    } else if (step === 'sign' && preview) {
      void perform(async () => {
        const result = await stepUp(() => api.signW9(linkId, {
          w9: w9Entries(answers, tin), payload_sha256: preview.payloadSha256, preview_token: preview.previewToken,
          typed_name: typedName.trim(), ...(business ? { signer_title: signerTitle.trim() } : {}),
          ceremony_version_id: preview.ceremony.id,
        }));
        signedRef.current = true;
        setTin('');
        setPreview(null);
        setReceipt(result);
        // The cards say it's signed until the next context read replaces it.
        memory.set(w9RequestKey(linkId), { state: 'signed', signedOn: result.receivedOn });
        go('done');
      });
    }
  }

  const index = step === 'done' ? -1 : STEPS.indexOf(step);
  const heading = HEADINGS[step];
  const before = <EmpButtonLink to={TAXES_PATH} variant="quiet" onClick={focusHeadingOnNextScreen}>Back to Tax forms</EmpButtonLink>;
  const errorFor = (field: string): string | undefined => (fieldProblem === field ? problemMessage(problem, who) : undefined);

  if (step === 'done' && receipt) {
    return (
      <Page title={heading} before={before}>
        <Card>
          <div className="space-y-3" data-testid="w9-receipt">
            <FormMessage tone="good">{`Signed on ${longDate(receipt.receivedOn)}.`}</FormMessage>
            <p>{company} checks your W-9 next. You don't need to do anything else.</p>
            <p>Taxpayer number on it: {receipt.appliedFor ? 'Applied For' : receipt.maskedTin ?? 'on file'}.</p>
            {receipt.appliedFor && <p>When your number comes, give {company} a new W-9 with it.</p>}
            {receipt.item2Struck && <p>Item 2 is crossed out on your signed W-9, because the IRS told you backup withholding applies.</p>}
            {receipt.receiptEmailed
              ? <p>A receipt is on its way to your email.</p>
              : <p>This app doesn't keep a copy to download. If you need one, ask {who}.</p>}
          </div>
        </Card>
      </Page>
    );
  }

  const tinKind = answers.tin_type ? TIN_KINDS[answers.tin_type] : null;
  const looksLikeItin = problem instanceof W9ApiProblem && problem.code !== null && W9_LOOKS_LIKE_ITIN.includes(problem.code) && answers.tin_type === 'ssn';
  const nextButton = step === 'certify' ? 'Confirm it’s you and review' : step === 'sign' ? 'Sign W-9' : 'Continue';
  const nameQuestionBox = nameQuestion === step && nameOnRecord && (
    <div className="emp-message emp-message-info" role="status" data-testid="w9-name-question">
      <p className="font-semibold">Is this your full legal name?</p>
      <p>{company || 'The company'} has you as {nameOnRecord}. Use the name on your income tax return. If it's right, press {nextButton} again.</p>
    </div>
  );

  return (
    <Page title={heading} key={step} before={before}>
      <div className="space-y-1">
        <p className="emp-lead">{company} · Form <span className="emp-nowrap">W-9</span></p>
        {index >= 0 && <p className="text-sm text-neutral-700">Step {index + 1} of {STEPS.length}</p>}
      </div>
      <Card>
        <form aria-label={heading} method="post" className="space-y-5" autoComplete="off" data-ph-no-autocapture
          onSubmit={submit} aria-busy={busy}>
          {problem !== null && !problemShownInline && (
            <FormMessage tone="bad">{problemMessage(problem, who)}</FormMessage>
          )}
          <fieldset disabled={busy} className="min-w-0 space-y-5">
            {step === 'about' && <>
              <p>Signing online is optional. You can give {who} a paper Form <span className="emp-nowrap">W-9</span> instead. <a href={form.officialFormUrl} className="emp-link-inline" target="_blank" rel="noreferrer">See the official IRS form</a>.</p>
              <Field id="w9-line1" data-w9-field="line1_name" label="Line 1 · Name, as shown on your income tax return" required maxLength={120}
                hint={business ? "The business's name, as shown on its tax return." : "For a sole proprietor or a disregarded entity, the owner's name."} error={errorFor('line1_name')}
                value={answers.line1_name} onChange={(event) => set('line1_name', event.target.value)} />
              <div className="space-y-2">
                <Field id="w9-line2" data-w9-field="line2_business_name" label="Line 2 · Business name or disregarded entity name (optional)" maxLength={120}
                  hint="Only if it's different from line 1: a business name, trade name, DBA name or disregarded entity name. Leave it blank if you don't have one."
                  error={errorFor('line2_business_name')}
                  value={answers.line2_business_name} onChange={(event) => set('line2_business_name', event.target.value)} />
                <p className="emp-hint" data-testid="w9-disregarded-help">
                  <strong>Disregarded entity</strong> means a business with one owner, such as a one-owner LLC, that isn't a corporation. The IRS doesn't treat it as separate from its owner, so the owner's name goes on line 1 and the business's name goes here.
                </p>
              </div>
              <fieldset className="space-y-2" data-w9-field="line3a_tax_classification" tabIndex={-1}
                aria-describedby={errorFor('line3a_tax_classification') ? 'w9-line3a-help w9-line3a-error' : 'w9-line3a-help'}
                aria-invalid={fieldProblem === 'line3a_tax_classification' || undefined}>
                <legend className="font-semibold">Line 3a · Federal tax classification of the person or business on line 1</legend>
                <p id="w9-line3a-help" className="emp-hint">
                  <strong>Tax classification</strong> means how you, or your business, file taxes with the IRS. Choose one. This app can't tell you which one is yours. If you're not sure, read the line 3a instructions in the official IRS form, or ask a tax professional.
                </p>
                {W9_CLASSIFICATIONS.map((option) => (
                  <div key={option.value}>
                    <Radio name="w9-line3a" checked={answers.line3a_tax_classification === option.value}
                      describedBy={option.value === 'individual_sole_proprietor' ? 'w9-sole-proprietor-help' : undefined}
                      onChange={() => set('line3a_tax_classification', option.value)}>{option.label}</Radio>
                    {option.value === 'individual_sole_proprietor' && (
                      <p id="w9-sole-proprietor-help" className="emp-hint pb-2 pl-8">
                        <strong>Sole proprietor</strong> means one person who works for themselves and didn't set up a corporation or partnership.
                      </p>
                    )}
                  </div>
                ))}
                <p className="emp-hint">From the form: an LLC that is a disregarded entity checks the box for its owner's tax classification, not LLC.</p>
                {errorFor('line3a_tax_classification') && <p id="w9-line3a-error" className="emp-field-error">{errorFor('line3a_tax_classification')}</p>}
              </fieldset>
              {answers.line3a_tax_classification === 'llc' && (
                <div className="emp-field">
                  <label htmlFor="w9-llc-code" className="emp-label">LLC tax classification</label>
                  <select id="w9-llc-code" data-w9-field="line3a_llc_tax_code" className="emp-input" required value={answers.line3a_llc_tax_code}
                    aria-invalid={fieldProblem === 'line3a_llc_tax_code' || undefined}
                    aria-describedby={errorFor('line3a_llc_tax_code') ? 'w9-llc-code-error' : undefined}
                    onChange={(event) => set('line3a_llc_tax_code', event.target.value as W9Answers['line3a_llc_tax_code'])}>
                    <option value="">Choose C, S or P</option>
                    {LLC_CODES.map((code) => <option key={code.value} value={code.value}>{code.label}</option>)}
                  </select>
                  {errorFor('line3a_llc_tax_code') && <p id="w9-llc-code-error" className="emp-field-error">{errorFor('line3a_llc_tax_code')}</p>}
                </div>
              )}
              {answers.line3a_tax_classification === 'other' && (
                <Field id="w9-other" data-w9-field="line3a_other_description" label="Line 3a · Describe the other classification" required maxLength={100}
                  error={errorFor('line3a_other_description')}
                  value={answers.line3a_other_description} onChange={(event) => set('line3a_other_description', event.target.value)} />
              )}
              {w9Line3bApplies(answers) && (
                <label className="flex min-h-11 items-start gap-3">
                  <input type="checkbox" className="mt-1.5" checked={answers.line3b_foreign_partners}
                    onChange={(event) => set('line3b_foreign_partners', event.target.checked)} />
                  <span>{line3bLabel(answers)}</span>
                </label>
              )}
              <Field id="w9-exempt-payee" data-w9-field="line4_exempt_payee_code" label="Line 4 · Exempt payee code (optional)" inputMode="numeric" maxLength={2}
                hint="A code for payees the IRS lets off backup withholding. Most people leave this blank. The codes apply only to certain entities, not individuals: the IRS says individuals and sole proprietors generally aren't exempt."
                error={errorFor('line4_exempt_payee_code')}
                value={answers.line4_exempt_payee_code} onChange={(event) => set('line4_exempt_payee_code', event.target.value.trim())} />
              <div className="space-y-2">
                <Field id="w9-fatca" data-w9-field="line4_fatca_exemption_code" label="Line 4 · FATCA exemption code (optional)" maxLength={1}
                  hint="Most people leave this blank." error={errorFor('line4_fatca_exemption_code')}
                  value={answers.line4_fatca_exemption_code} onChange={(event) => set('line4_fatca_exemption_code', event.target.value.trim().toUpperCase())} />
                <p className="emp-hint" data-testid="w9-fatca-help">
                  <strong>FATCA</strong> is a U.S. law about accounts kept outside the United States by foreign banks and other financial institutions. Its codes A to M apply only to certain entities with such accounts, not individuals. If this form isn't for an account outside the United States, you can leave it blank.
                </p>
              </div>
            </>}

            {step === 'address' && <>
              <Field id="w9-line5" data-w9-field="line5_address" label="Line 5 · Street address, with apartment or suite" required maxLength={150}
                autoComplete="off" error={errorFor('line5_address')}
                value={answers.line5_address} onChange={(event) => set('line5_address', event.target.value)} />
              <Field id="w9-city" data-w9-field="line6_city" label="Line 6 · City or town" required maxLength={80} error={errorFor('line6_city')}
                value={answers.line6_city} onChange={(event) => set('line6_city', event.target.value)} />
              <Field id="w9-state" data-w9-field="line6_state" label="State or territory" hint="Two letters, like GU." required maxLength={2}
                pattern="[A-Za-z]{2}" error={errorFor('line6_state')}
                value={answers.line6_state} onChange={(event) => set('line6_state', event.target.value.toUpperCase())} />
              <Field id="w9-zip" data-w9-field="line6_zip" label="ZIP code" required maxLength={10} inputMode="numeric"
                pattern={'[0-9]{5}(\\x2D[0-9]{4})?'} error={errorFor('line6_zip')}
                value={answers.line6_zip} onChange={(event) => set('line6_zip', event.target.value.trim())} />
              <Field id="w9-line7" data-w9-field="line7_account_numbers" label="Line 7 · Account numbers (optional)" maxLength={120}
                hint={`Only if ${company} asked for one. If not, leave it blank.`} error={errorFor('line7_account_numbers')}
                value={answers.line7_account_numbers} onChange={(event) => set('line7_account_numbers', event.target.value)} />
            </>}

            {step === 'number' && <>
              {resumed && !tin && <FormMessage tone="info">Your other answers are saved. Enter your number again: the app doesn't keep it.</FormMessage>}
              <p>Why we ask: Form <span className="emp-nowrap">W-9</span> needs it so {company} can report what it pays you to the IRS. After this step, the app shows only its last four digits, and it isn't kept on this phone.</p>
              <fieldset className="space-y-2" data-w9-field="tin_type" tabIndex={-1} aria-invalid={fieldProblem === 'tin_type' || undefined}>
                <legend className="font-semibold">Which number do you have?</legend>
                {business && <p className="emp-hint">With the classification you chose on line 3a, the number is an EIN.</p>}
                {kinds.map((kind) => (
                  <Radio key={kind} name="w9-tin-type" checked={answers.tin_type === kind}
                    describedBy={kind === 'itin' ? 'w9-itin-help' : undefined}
                    onChange={() => { set('tin_type', kind); setTin(''); }}>{TIN_KINDS[kind].label}</Radio>
                ))}
                {kinds.includes('itin') && (
                  <p id="w9-itin-help" className="emp-hint">
                    <strong>ITIN</strong> is the number the IRS gives people who can't get a Social Security number, so they can file taxes. It starts with 9.
                  </p>
                )}
                {errorFor('tin_type') && <p className="emp-field-error" role="alert">{errorFor('tin_type')}</p>}
              </fieldset>
              {answers.tin_type === 'applied_for' && (
                <p>Choose Applied For if you've applied for a number or will soon. When it comes, give {company} a new <span className="emp-nowrap">W-9</span> with it.</p>
              )}
              {tinKind && answers.tin_type !== 'applied_for' && (
                <div className="space-y-2">
                  <Field id="w9-tin" data-w9-field="tin" label={tinKind.field} required
                    hint={`${tinKind.hint} ${showTin ? 'Shown as you type.' : 'Hidden as you type.'}`}
                    className={showTin ? undefined : 'emp-field-masked'}
                    type={showTin || drawsDots() ? 'text' : 'password'} inputMode="numeric" autoComplete="off" autoCorrect="off" autoCapitalize="off" spellCheck={false} maxLength={32}
                    data-1p-ignore="true" data-lpignore="true" data-bwignore="true" data-form-type="other"
                    error={fieldProblem === 'tin' ? problemMessage(problem, who) : undefined}
                    value={tin} onChange={(event) => setTin(event.target.value.replace(/\s+/g, ''))} />
                  {looksLikeItin && (
                    // Keeps the number they typed; Continue checks it again as an ITIN.
                    <EmpButton variant="secondary" size="sm" onClick={() => {
                      set('tin_type', 'itin');
                      setProblem(null);
                      document.getElementById('w9-tin')?.focus();
                    }}>It's an ITIN. Keep my number.</EmpButton>
                  )}
                  <EmpButton variant="quiet" size="sm" aria-controls="w9-tin" aria-pressed={showTin} onClick={() => setShowTin((shown) => !shown)}>
                    {showTin ? 'Hide number' : 'Show number'}
                  </EmpButton>
                </div>
              )}
            </>}

            {step === 'certify' && form.ceremony && <>
              <fieldset className="space-y-2" data-w9-field="us_person_certified" tabIndex={-1}>
                <legend className="font-semibold">Are you a U.S. citizen or other U.S. person? (Part II, item 3)</legend>
                <p className="emp-hint">U.S. persons include U.S. citizens and resident aliens, partnerships, corporations, companies and associations created or organized in the United States, and U.S. estates and trusts.</p>
                <Radio name="w9-us-person" checked={answers.us_person_certified === true} onChange={() => set('us_person_certified', true)}>
                  Yes, I'm a U.S. citizen or other U.S. person
                </Radio>
                <Radio name="w9-us-person" checked={answers.us_person_certified === false} onChange={() => set('us_person_certified', false)}>
                  No, I'm a foreign person or a foreign business
                </Radio>
              </fieldset>
              {answers.us_person_certified === false ? (
                <div className="space-y-2" role="note" data-testid="w9-foreign">
                  <p className="font-semibold">Don't use Form <span className="emp-nowrap">W-9</span>.</p>
                  <p>It's only for U.S. citizens and other U.S. persons. Give {who} a paper form instead:</p>
                  <ul className="list-disc space-y-1 pl-5">
                    <li>Form W-8BEN, for a foreign person</li>
                    <li>Form W-8BEN-E, for a foreign business</li>
                    <li>Form 8233, for a nonresident alien claiming a tax treaty exemption for their services</li>
                  </ul>
                </div>
              ) : <>
                <label className="flex min-h-11 items-start gap-3">
                  <input type="checkbox" className="mt-1.5" checked={answers.backup_withholding_item2_struck}
                    onChange={(event) => set('backup_withholding_item2_struck', event.target.checked)} />
                  <span>The IRS told me I'm currently subject to backup withholding because I failed to report all interest or dividends on my tax return. (This crosses out item 2 below. Leave it unchecked if the IRS hasn't told you this.)</span>
                </label>
                <p className="emp-hint" data-testid="w9-backup-help">
                  <strong>Backup withholding</strong> means the company that pays you has to hold back part of each payment (24%) and send it to the IRS.
                </p>
                <p>These are the statements you sign, word for word from the form:</p>
                <Certification text={form.ceremony.certificationText} strikeItem2={answers.backup_withholding_item2_struck} />
                <p>Next, you'll confirm it's you and check everything before you sign.</p>
              </>}
            </>}

            {step === 'sign' && preview && <>
              <dl className="grid grid-cols-1 gap-3 rounded-lg border border-neutral-200 p-4" data-testid="w9-review">
                <div><dt className="emp-hint">Line 1 name</dt><dd className="break-words font-semibold">{String(preview.entries.line1_name ?? '')}</dd></div>
                {Boolean(preview.entries.line2_business_name) && (
                  <div><dt className="emp-hint">Line 2 business name</dt><dd className="break-words font-semibold">{String(preview.entries.line2_business_name)}</dd></div>
                )}
                <div><dt className="emp-hint">Line 3a tax classification</dt><dd className="font-semibold">
                  {classificationLabel(preview.entries.line3a_tax_classification)}{preview.entries.line3a_llc_tax_code ? ` (${String(preview.entries.line3a_llc_tax_code)})` : ''}
                  {preview.entries.line3a_other_description ? `: ${String(preview.entries.line3a_other_description)}` : ''}
                </dd></div>
                {w9Line3bApplies(answers) && (
                  <div><dt className="emp-hint">Line 3b foreign partners, owners or beneficiaries</dt><dd className="font-semibold">{preview.entries.line3b_foreign_partners === true ? 'Yes, checked' : 'Not checked'}</dd></div>
                )}
                {Boolean(preview.entries.line4_exempt_payee_code) && (
                  <div><dt className="emp-hint">Line 4 exempt payee code</dt><dd className="font-semibold">{String(preview.entries.line4_exempt_payee_code)}</dd></div>
                )}
                {Boolean(preview.entries.line4_fatca_exemption_code) && (
                  <div><dt className="emp-hint">Line 4 FATCA exemption code</dt><dd className="font-semibold">{String(preview.entries.line4_fatca_exemption_code)}</dd></div>
                )}
                <div><dt className="emp-hint">Taxpayer number</dt><dd className="font-semibold">{preview.maskedTin ?? 'Applied For'}</dd></div>
                <div><dt className="emp-hint">Address</dt><dd className="break-words font-semibold">
                  {String(preview.entries.line5_address ?? '')}, {String(preview.entries.line6_city ?? '')}, {String(preview.entries.line6_state ?? '')} {String(preview.entries.line6_zip ?? '')}
                </dd></div>
                {Boolean(preview.entries.line7_account_numbers) && (
                  <div><dt className="emp-hint">Line 7 account numbers</dt><dd className="break-words font-semibold">{String(preview.entries.line7_account_numbers)}</dd></div>
                )}
              </dl>
              <Certification text={preview.ceremony.certificationText} strikeItem2={preview.entries.backup_withholding_item2_struck === true} />
              <p>{preview.ceremony.programNotice}</p>
              <Field id="w9-typed-name" data-w9-field="typed_name" label="Type your full legal name to sign" required maxLength={120} autoComplete="off"
                error={errorFor('typed_name')} value={typedName} onChange={(event) => setTypedName(event.target.value)} />
              {business && (
                <Field id="w9-signer-title" data-w9-field="signer_title" label="Your title, such as Owner, Member or President" required maxLength={80}
                  autoComplete="off" error={errorFor('signer_title')} value={signerTitle} onChange={(event) => setSignerTitle(event.target.value)} />
              )}
            </>}

            {nameQuestionBox}
            <div className="flex flex-wrap gap-2">
              {!(step === 'certify' && answers.us_person_certified === false) && (
                <EmpButton type="submit" disabled={busy || (step === 'certify' && answers.us_person_certified !== true)}>
                  {busy ? 'Working…' : nextButton}
                </EmpButton>
              )}
              {index > 0 && (
                <EmpButton variant="quiet" disabled={busy} onClick={() => go(step === 'sign' ? 'certify' : STEPS[index - 1])}>Back</EmpButton>
              )}
            </div>
          </fieldset>
        </form>
      </Card>
    </Page>
  );
}

/** Opens the form: the wording and whether this contractor can sign. Only from the W-9 button. */
function LoadW9(): ReactElement {
  const { api, state, reportError } = useReadySession();
  const who = useWhoToTell();
  const linkId = state.link.id;
  const [attempt, setAttempt] = useState(0);
  const [result, setResult] = useState<{ attempt: number; form?: W9FormInfo; error?: unknown } | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    api.w9Form(linkId, controller.signal).then((form) => {
      if (controller.signal.aborted) return;
      focusHeadingOnNextScreen();
      setResult({ attempt, form });
    }, (error: unknown) => {
      if (controller.signal.aborted) return;
      if (isSessionError(error)) reportError(error);
      else setResult({ attempt, error });
    });
    return () => controller.abort();
  }, [api, attempt, linkId, reportError]);

  const before = <EmpButtonLink to={TAXES_PATH} variant="quiet" onClick={focusHeadingOnNextScreen}>Back to Tax forms</EmpButtonLink>;
  const current = result?.attempt === attempt ? result : null;
  if (current?.form?.canSign && current.form.ceremony) return <W9Filling form={current.form} />;
  if (current?.form) {
    return <Page title="Form W-9" before={before}><Card><PaperW9 /></Card></Page>;
  }
  return (
    <Page title="Form W-9" before={before}>
      {current?.error !== undefined ? (
        <div className="space-y-3">
          <FormMessage tone="bad">{problemMessage(current.error, who)}</FormMessage>
          <EmpButton variant="secondary" onClick={() => setAttempt((old) => old + 1)}>Try again</EmpButton>
          <Card><PaperW9 /></Card>
        </div>
      ) : <SkeletonRows rows={3} label="Loading your W-9" />}
    </Page>
  );
}

export function W9FormScreen(): ReactElement {
  const { state, readOnly, memory } = useReadySession();
  // Decided when the route opens: only from an open request where signing online works (the context says so),
  // never to check. Signing marks the W-9 signed, so coming back (browser Back or Forward) goes to Tax forms.
  const [allowed] = useState(() => {
    const request = w9StoredRequest(memory, state.link.id, state.info);
    return !readOnly && state.info.workerType === '1099' && request?.state === 'open' && request.canSignOnline;
  });
  if (!allowed) {
    return <Navigate to={TAXES_PATH} replace />;
  }
  return <LoadW9 key={state.link.id} />;
}

