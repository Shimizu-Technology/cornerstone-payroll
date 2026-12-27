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
}

export interface HelpQuestion {
  id: 'pay-different' | 'stub-wrong' | 'contact-details' | 'w4' | 'w2gu' | '1099' | 'time-off' | 'clock' | 'bank' | 'home-screen';
  q: string;
  a: ReactNode;
}

export function helpQuestions({ features, contractor, company, who, readOnly, taxFormsDue }: HelpAnswerInput): HelpQuestion[] {
  const questions: HelpQuestion[] = [];
  const canChange = !readOnly;

  questions.push({
    id: 'pay-different',
    q: 'Why is my pay different this time?',
    a: features.stubs
      ? (contractor
        ? 'Open the pay stub and check each line. The line under take-home pay shows the dollar difference from your last payment when amounts are shown.'
        : 'Open the pay stub and check the hours and each line. The line under take-home pay compares hours with your last check, and shows the dollar difference too when amounts are shown.')
      : `Pay stubs aren't shown in this app. Ask ${who} to go over it with you.`,
  });

  questions.push({
    id: 'stub-wrong',
    q: 'Something on my pay stub looks wrong',
    a: features.stubs
      ? <>Open the stub in <To to="/pay">Pay</To>. Under <strong>Something looks wrong?</strong> it shows who to call, text or email, and what to have ready.</>
      : `Tell ${who}. Have the payday ready, and say what looks wrong.`,
  });

  questions.push({
    id: 'contact-details',
    q: 'My address or phone number changed',
    a: features.profileRequests && canChange
      ? <>Update your phone, email and emergency contacts in <To to="/my-info">My info</To>. A new home address is sent to {company} to approve.</>
      : `Tell ${who}. Your contact details can't be changed in this app.`,
  });

  if (!contractor) {
    const signing = features.w4Drafts === true && canChange;
    questions.push({
      id: 'w4',
      q: 'How do I change the tax taken from my pay?',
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
      a: <>{due('form_1099_nec')}{features.taxForms ? 'It goes in Tax forms once it is posted, and a paper copy comes too.' : `It comes on paper. Ask ${who} how it reaches you.`}</>,
    });
  }

  // A contractor has no time off to ask for.
  if (!contractor) {
    questions.push({
      id: 'time-off',
      q: 'How do I ask for time off?',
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
      a: features.phoneClock && canChange
        ? <>Open the <To to="/clock">Time clock</To> and use <strong>Fix a missed punch</strong>. If that day is already approved, ask {who}.</>
        : `Tell ${who} which day it was and the times you worked.`,
    });
  }

  // Nobody changes bank details in the app.
  questions.push({
    id: 'bank',
    q: 'My bank account changed',
    a: `Bank details can't be changed in this app. Ask ${who} how to update where your pay goes.`,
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
