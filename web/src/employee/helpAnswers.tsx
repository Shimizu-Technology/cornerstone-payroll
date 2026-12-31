// Help's common questions, answered from what this company has turned on, so
// an answer never sends someone to a screen that isn't there (round 1, H1-I2).
// When a part is off, the answer names the person to tell instead.
// Kept apart from help.tsx so each switch can be tested on its own.
import type { ReactNode } from 'react';
import type { EmployeeContextInfo } from './contracts';
import { InlineLink as To } from './inlineLink';
import { taxFormDueText } from './taxFormDue';
import { BLANK_W4_URL } from './w4Paper';
import { WITHHOLDING_PATH } from './withholding';

export interface HelpAnswerInput {
  features: EmployeeContextInfo['features'];
  contractor: boolean;
  /** The company by name, or "your employer" / "the company" without branding. */
  company: string;
  /** The person to tell: the first Help contact, or the fallback (whoToTell). */
  who: string;
  /** A view-only look or a former employee: nothing can be changed here. */
  readOnly: boolean;
  taxFormsDue?: EmployeeContextInfo['taxFormsDue'];
  /** The employer lets people sign in with a phone number and password (brand.phoneSignIn). */
  phoneSignIn?: boolean;
}

export interface HelpQuestion {
  id: 'pay-different' | 'stub-wrong' | 'contact-details' | 'w4' | 'w2gu' | '1099' | '1099-name' | 'time-off' | 'clock' | 'bank' | 'new-phone' | 'forgot-password' | 'home-screen';
  q: string;
  a: ReactNode;
  /** The answer says to tell or ask someone, so Help shows a button to call them under it. */
  call?: boolean;
}

export function helpQuestions({ features, contractor, company, who, readOnly, taxFormsDue, phoneSignIn = false }: HelpAnswerInput): HelpQuestion[] {
  const questions: HelpQuestion[] = [];
  const canChange = !readOnly;

  questions.push({
    id: 'pay-different',
    q: 'Why is my pay different this time?',
    call: !features.stubs,
    a: features.stubs
      ? (contractor
        ? 'Open the pay stub and check each line. The line under take-home pay shows the dollar difference from your last payment when amounts are shown.'
        : 'Open the pay stub and check the hours and each line. The line under take-home pay compares hours with your last check, and shows the dollar difference too when amounts are shown.')
      : `Pay stubs aren't shown in this app. Ask ${who} to go over it with you.`,
  });

  questions.push({
    id: 'stub-wrong',
    q: 'Something on my pay stub looks wrong',
    call: !features.stubs,
    a: features.stubs
      ? <>Open the stub in <To to="/pay">Pay</To>. Under <strong>Something looks wrong?</strong> it shows who to call, text or email, and what to have ready.</>
      : `Tell ${who}. Have the payday ready, and say what looks wrong.`,
  });

  questions.push({
    id: 'contact-details',
    q: 'My address or phone number changed',
    call: !(features.profileRequests && canChange),
    a: features.profileRequests && canChange
      ? <>Update your phone, email and emergency contacts in <To to="/my-info">My info</To>. A new home address is sent to {company} to approve.</>
      : `Tell ${who}. Your contact details can't be changed in this app.`,
  });

  if (!contractor) {
    const signing = features.w4Drafts === true && canChange;
    questions.push({
      id: 'w4',
      q: 'How do I change the tax taken from my pay?',
      call: !signing && !readOnly,
      a: signing
        ? <>Fill out a new Form W-4 in the app: <To to={WITHHOLDING_PATH}>Tax forms, Change your W-4</To>.</>
        : readOnly
          ? (features.withholding ? <>Nothing can be changed here. The W-4 on file is in <To to={WITHHOLDING_PATH}>Tax forms</To>.</> : 'Nothing can be changed here.')
          : <>Fill out a paper Form W-4 (<a href={BLANK_W4_URL} className="emp-link-inline" target="_blank" rel="noreferrer">blank form from the IRS</a>) and give it to {who}.{features.withholding ? <> You can see the W-4 on file in <To to={WITHHOLDING_PATH}>Tax forms</To>.</> : null}</>,
    });
  }

  const due = (name: 'w2gu' | 'form_1099_nec'): string => (taxFormsDue ? `${taxFormDueText(name, taxFormsDue)} ` : '');
  if (!contractor) {
    questions.push({
      id: 'w2gu',
      q: 'When do I get my W-2GU?',
      a: <>{due('w2gu')}{features.taxForms ? 'It goes in Tax forms once it is posted. ' : 'It comes on paper. '}<To to="/taxes">Tax forms</To> says whether a paper copy comes and how it reaches you.</>,
    });
  } else {
    questions.push({
      id: '1099',
      q: 'When do I get my 1099-NEC?',
      call: !features.taxForms,
      a: <>{due('form_1099_nec')}{features.taxForms ? 'It goes in Tax forms once it is posted, and a paper copy comes too.' : `It comes on paper. Ask ${who} how it reaches you.`}</>,
    });
    // The 1099-NEC prints the name on the W-9 the company has.
    questions.push({
      id: '1099-name',
      q: 'Can my 1099-NEC be under my business name?',
      call: true,
      a: `Ask ${who}. Your 1099-NEC uses the name on your W-9, so ${company} will need a new W-9 from you with your business name.`,
    });
  }

  // A contractor has no time off to ask for.
  if (!contractor) {
    questions.push({
      id: 'time-off',
      q: 'How do I ask for time off?',
      call: !(features.leaveRequests && canChange),
      a: features.leaveRequests && canChange
        ? <>Use <To to="/leave">Time off</To>. You see the answer there too.</>
        : `Ask ${who}. Time off isn't requested in this app.`,
    });
  }

  // Someone who doesn't clock in (a flat-fee contractor, a salaried worker) only sees this when the clock is theirs.
  if (features.phoneClock || !contractor) {
    questions.push({
      id: 'clock',
      q: 'I forgot to clock in or out',
      call: true,
      a: features.phoneClock && canChange
        ? <>Open the <To to="/clock">Time clock</To> and use <strong>Fix a missed punch</strong>. If that day is already approved, ask {who}.</>
        : `Tell ${who} which day it was and the times you worked.`,
    });
  }

  // Nobody changes bank details in the app.
  questions.push({
    id: 'bank',
    q: 'My bank account changed',
    call: true,
    a: `Bank details can't be changed in this app. Ask ${who} how to update where your pay goes.`,
  });

  // How sign-in works here (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4, §5): email
  // sign-ins reset by email and can use backup codes; a phone sign-in takes only
  // the text code (no backup codes, no reset by text), so a new number or a
  // forgotten password means a new sign-up code after an in-person check.
  // `phoneSignIn` is true wherever phone sign-in might be how this person signs
  // in, so its lines always start "If you sign in with your phone number".
  questions.push({
    id: 'new-phone',
    q: 'I got a new phone',
    call: true,
    a: (
      <div className="space-y-2">
        <p><strong>Same phone number:</strong> sign in as usual. Text codes come to your number on the new phone. If you sign in with your email, we may email you a code to check it’s you.</p>
        <p><strong>If you sign in with your email</strong> and your codes came from an app on your old phone or went to an old number: sign in with one of your backup codes, then set up two-step sign-in again under <strong>My info</strong>, <strong>Sign-in &amp; security</strong>. No backup codes? Ask {who}.</p>
        {phoneSignIn && <p><strong>If you sign in with your phone number</strong> and it changed: backup codes don’t work there. Ask {who}. After someone checks it’s you in person, you get a new sign-up code for the new number.</p>}
      </div>
    ),
  });

  questions.push({
    id: 'forgot-password',
    q: 'I forgot my password',
    call: true,
    a: (
      <div className="space-y-2">
        <p>On the sign-in screen, choose <strong>Forgot password?</strong> and we’ll email you a code to set a new one.</p>
        {phoneSignIn && <p><strong>If you sign in with your phone number:</strong> there’s no reset by text, to keep your pay safe. Ask {who}. After someone checks it’s you in person, you get a new sign-up code and choose a new password.</p>}
        <p>Still stuck? Ask {who}.</p>
      </div>
    ),
  });

  questions.push({
    id: 'home-screen',
    q: 'Add this app to your Home Screen',
    a: (
      <div className="space-y-2">
        <p><strong>iPhone (Safari):</strong> Tap the Share button, scroll down and tap <strong>Add to Home Screen</strong>, then tap <strong>Add</strong>.</p>
        <p><strong>Android (Chrome):</strong> Tap the three-dot menu, tap <strong>Add to Home screen</strong> or <strong>Install app</strong>, then confirm.</p>
      </div>
    ),
  });
  return questions;
}
