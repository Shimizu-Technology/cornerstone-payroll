// @vitest-environment jsdom
import { cleanup, render } from '@testing-library/react';
import type { ReactNode } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it } from 'vitest';
import type { EmployeeContextInfo } from './contracts';
import { helpQuestions, type HelpAnswerInput, type HelpQuestion } from './helpAnswers';

afterEach(cleanup);

const ALL_OFF: EmployeeContextInfo['features'] = { stubs: false, taxForms: false, profileRequests: false, deliveryConsent: false };
const ALL_ON: EmployeeContextInfo['features'] = {
  stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true, withholding: true, w4Drafts: true, phoneClock: true, leaveRequests: true,
};

function input(overrides: Partial<HelpAnswerInput> = {}): HelpAnswerInput {
  return { features: ALL_OFF, contractor: false, company: 'Harbor Finch Kitchen', who: 'Ana Example (Office manager)', readOnly: false, ...overrides };
}

/** The answer as a reader sees it, with each link's destination. */
function answer(questions: HelpQuestion[], id: HelpQuestion['id']): { text: string; links: string[] } | null {
  const question = questions.find((item) => item.id === id);
  if (!question) return null;
  const { container } = render(<MemoryRouter>{question.a as ReactNode}</MemoryRouter>);
  const result = {
    text: container.textContent ?? '',
    links: [...container.querySelectorAll('a')].map((link) => link.getAttribute('href') ?? ''),
  };
  cleanup();
  return result;
}

// Each switch, on and off: the answer leads to the screen only while it is there,
// and otherwise names the person to tell (round 1, H1-I2).
describe.each([
  { name: 'address and contact updates', id: 'contact-details', on: { profileRequests: true }, link: '/my-info' },
  { name: 'online W-4 signing', id: 'w4', on: { withholding: true, w4Drafts: true }, link: '/taxes/withholding' },
  { name: 'time off', id: 'time-off', on: { leaveRequests: true, phoneClock: true }, link: '/leave' },
  { name: 'phone time clock', id: 'clock', on: { phoneClock: true }, link: '/clock' },
  { name: 'pay stubs', id: 'stub-wrong', on: { stubs: true }, link: '/pay' },
] as const)('Help with $name', ({ id, on, link }) => {
  it('points to the screen when it is on', () => {
    const shown = answer(helpQuestions(input({ features: { ...ALL_OFF, ...on } })), id);
    expect(shown?.links).toContain(link);
  });

  it('names who to tell, and never the screen, when it is off', () => {
    const shown = answer(helpQuestions(input()), id);
    expect(shown?.links).not.toContain(link);
    expect(shown?.text).toMatch(/Ana Example \(Office manager\)/);
  });

  it('never offers the screen to a view-only look, which can\'t change anything', () => {
    if (id === 'stub-wrong' || id === 'w4') return;
    const shown = answer(helpQuestions(input({ features: ALL_ON, readOnly: true })), id);
    expect(shown?.links).not.toContain(link);
  });
});

describe('Help questions that depend on the worker and company', () => {
  it('W-4 with signing off: the official blank form and who to give it to', () => {
    const shown = answer(helpQuestions(input({ features: { ...ALL_OFF, withholding: true } })), 'w4');
    expect(shown?.links).toContain('https://www.irs.gov/pub/irs-pdf/fw4.pdf');
    expect(shown?.text).toContain('give it to Ana Example (Office manager)');
    // The W-4 on file is still shown when withholding history is on.
    expect(shown?.links).toContain('/taxes/withholding');
  });

  it('W-4 in a view-only look: nothing to change, only the copy on file', () => {
    const shown = answer(helpQuestions(input({ features: ALL_ON, readOnly: true })), 'w4');
    expect(shown?.text).not.toMatch(/Change your W-4|paper Form W-4/);
    expect(shown?.links).toEqual(['/taxes/withholding']);
  });

  it('W-4 fully off: no link to a W-4 screen that isn\'t there', () => {
    const shown = answer(helpQuestions(input()), 'w4');
    expect(shown?.links).toEqual(['https://www.irs.gov/pub/irs-pdf/fw4.pdf']);
  });

  it.each([true, false])('tax forms in the app %s: says when, and where the paper copy is explained', (taxForms) => {
    const due = { taxYear: 2026, dueOn: '2027-02-01' };
    const shown = answer(helpQuestions(input({ features: { ...ALL_OFF, taxForms }, taxFormsDue: due })), 'w2gu');
    expect(shown?.text).toContain('Your 2026 W-2GU is due to you by Mon, Feb 1, 2027.');
    expect(shown?.text).toContain(taxForms ? 'It goes in Tax forms once it is posted.' : 'It comes on paper.');
  });

  it('bank details are never changed in the app, so the answer always names who to ask', () => {
    for (const features of [ALL_OFF, ALL_ON]) {
      const shown = answer(helpQuestions(input({ features })), 'bank');
      expect(shown?.links).toEqual([]);
      expect(shown?.text).toContain('Ask Ana Example (Office manager)');
    }
  });

  it('a contractor reads about the 1099-NEC, never a W-2GU, W-4 or time off, and no clock unless they have one', () => {
    const due = { taxYear: 2026, dueOn: '2027-02-01' };
    const off = helpQuestions(input({ contractor: true, who: 'Harbor Finch Kitchen', taxFormsDue: due }));
    expect(off.map((item) => item.id)).toEqual(['pay-different', 'stub-wrong', 'contact-details', '1099', '1099-name', 'bank', 'new-phone', 'forgot-password', 'home-screen']);
    expect(answer(off, '1099')?.text).toContain('Your 2026 1099-NEC is due to you by Mon, Feb 1, 2027.');
    const withClock = helpQuestions(input({ contractor: true, features: ALL_ON, who: 'Harbor Finch Kitchen' }));
    expect(withClock.map((item) => item.id)).toContain('clock');
    for (const item of withClock) {
      const shown = answer(withClock, item.id);
      expect(shown?.text).not.toMatch(/W-2GU|manager|Cornerstone/);
    }
  });

  it('a contractor asking for a 1099-NEC under a business name is told to ask the company, who needs a new W-9', () => {
    for (const readOnly of [false, true]) {
      const questions = helpQuestions(input({ contractor: true, readOnly }));
      expect(questions.find((item) => item.id === '1099-name')?.q).toBe('Can my 1099-NEC be under my business name?');
      expect(answer(questions, '1099-name')?.text).toBe('Ask Ana Example (Office manager). Your 1099-NEC uses the name on your W-9, so Harbor Finch Kitchen will need a new W-9 from you with your business name.');
    }
    expect(helpQuestions(input({ features: ALL_ON })).map((item) => item.id)).not.toContain('1099-name');
  });

  it('an employee sees every question, with W-2GU and no 1099-NEC', () => {
    expect(helpQuestions(input({ features: ALL_ON })).map((item) => item.id)).toEqual([
      'pay-different', 'stub-wrong', 'contact-details', 'w4', 'w2gu', 'time-off', 'clock', 'bank', 'new-phone', 'forgot-password', 'home-screen',
    ]);
  });

  it('a new phone and a forgotten password: true for email sign-in, and for phone sign-in only where the employer has it', () => {
    const email = helpQuestions(input());
    const newPhone = answer(email, 'new-phone')?.text ?? '';
    expect(newPhone).toContain('Same phone number: sign in as usual.');
    expect(newPhone).toContain('If you sign in with your email and your codes came from an app on your old phone or went to an old number: sign in with one of your backup codes, then set up two-step sign-in again under My info, Sign-in & security. No backup codes? Ask Ana Example (Office manager).');
    expect(newPhone).not.toContain('Account');
    expect(newPhone).not.toContain('sign in with your phone number');
    const forgot = answer(email, 'forgot-password')?.text ?? '';
    expect(forgot).toContain('choose Forgot password? and we’ll email you a code to set a new one.');
    expect(forgot).toContain('Still stuck? Ask Ana Example (Office manager).');
    expect(forgot).not.toContain('no reset by text');

    const phone = helpQuestions(input({ phoneSignIn: true }));
    expect(answer(phone, 'forgot-password')?.text).toContain('If you sign in with your phone number: there’s no reset by text, to keep your pay safe. Ask Ana Example (Office manager). After someone checks it’s you in person, you get a new sign-up code and choose a new password.');
    // A phone sign-in takes only the text code, so backup codes are for email sign-ins.
    expect(answer(phone, 'new-phone')?.text).toContain('If you sign in with your phone number and it changed: backup codes don’t work there. Ask Ana Example (Office manager).');
  });
});
