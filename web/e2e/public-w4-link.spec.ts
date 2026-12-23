import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';

// The login-free W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md), with
// the API mocked: the emailed code, the W-4 pages, signing and the receipt.

const SYNTHETIC_SSN = '900-43-1010';
const evidenceDir = process.env.W4_LINK_EVIDENCE_DIR;

const copy = {
  filing: {
    options: {
      single: 'Single or Married filing separately',
      married: 'Married filing jointly or Qualifying surviving spouse',
      head_of_household: 'Head of household',
    },
    caution: 'Caution: Synthetic sample of the IRS caution.',
    tip: 'TIP: Synthetic sample of the IRS tip.',
    skip: 'Complete Steps 2–4 only if they apply to you.',
  },
  jobs: {
    intro: 'Complete this step if you hold more than one job at a time.',
    a: '(a) Use the estimator.',
    b: '(b) Use the Multiple Jobs Worksheet.',
    c: '(c) If there are only two jobs total, you may check this box.',
    end: 'TIP: Synthetic sample.',
  },
  credits: {
    intro: 'If your total income will be $200,000 or less, complete this step.',
    step3_children_credit: 'Multiply the number of qualifying children by $2,200.',
    step3_other_dependents_credit: 'Multiply the number of other dependents by $500.',
    w4_dependent_credit: 'Add the amounts above.',
  },
  adjustments: {
    w4_step4a_other_income: 'Other income not from jobs.',
    w4_step4b_deductions: 'Deductions other than the standard deduction.',
    additional_withholding: 'Any additional tax you want withheld each pay period.',
  },
  exempt: 'You may claim exemption from withholding for 2026 if you meet both of the conditions.',
  instructions: ['Synthetic instructions paragraph.'],
  privacy: ['Synthetic privacy notice paragraph.'],
  jobs_worksheet: { title: 'Multiple Jobs Worksheet', instructions: [], lines: [] },
  deductions_worksheet: { title: 'Deductions Worksheet', instructions: [], lines: [] },
  tables: [{ title: 'Married Filing Jointly or Qualifying Surviving Spouse', rows: [{ range: '$0 - 9,999', values: [0] }] }],
};

const entries = {
  first_name: 'Rowan', middle_initial: 'Q', last_name: 'Synthetic', address_line1: '101 Sample St', city: 'Agana', state: 'GU',
  zip: '96910', nonresident_alien: false, exempt_intent: false, filing_status: 'single', w4_step2_multiple_jobs: false,
  step3_children_credit: '', step3_other_dependents_credit: '', w4_dependent_credit: '', w4_step4a_other_income: '',
  w4_step4b_deductions: '', additional_withholding: '', withholding_exempt: false,
};
const review = { entries, ssn_last4: '1010', payload_sha256: 'f'.repeat(64) };
const steps = ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt', 'review'];

async function checkAccessibility(page: Page) {
  await expect(page.getByRole('main')).toHaveCount(1);
  const result = await new AxeBuilder({ page }).include('main')
    .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'best-practice']).analyze();
  expect(result.violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

async function noSideScroll(page: Page) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
}

async function evidence(page: Page, name: string, width: number) {
  if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/w4-link-${name}-${width}.png`, fullPage: true });
}

for (const width of [390, 1280]) {
  test(`a W-2 employee signs a Form W-4 from an emailed link with no app login at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    let authMeCalled = 0;
    let signCalled = 0;
    let draftSteps: string[] = [];
    await page.route('**/api/v1/auth/me', (route) => {
      authMeCalled += 1;
      return route.fulfill({ status: 401, json: { error: 'Not signed in' } });
    });
    await page.route(/\/api\/v1\/public\/w4_invites\/.*$/, async (route) => {
      const request = route.request();
      const action = new URL(request.url()).pathname.split('/').pop();
      expect(request.method()).toBe('POST');
      expect(request.url()).not.toContain('tok-w4-demo');
      if (action === 'exchange') {
        expect(request.postDataJSON()).toEqual({ token: 'tok-w4-demo' });
        return route.fulfill({ json: { data: { state: 'ready', link_session: 'w4-link-session-demo' } } });
      }
      expect(JSON.stringify(request.headers()) + (request.postData() ?? '')).not.toContain('tok-w4-demo');
      if (action === 'send_otp') {
        expect(request.headers()['x-w4-link-session']).toBe('w4-link-session-demo');
        return route.fulfill({ json: { data: { state: 'code_sent' } } });
      }
      if (action === 'verify_otp') {
        expect(request.postDataJSON()).toEqual({ code: '246810' });
        return route.fulfill({ json: { data: {
          session_token: 'w4-session-demo', verified_at: '2026-12-22T00:01:00Z', session_expires_at: '2026-12-22T00:31:00Z',
          request: { company_name: 'Harbor Synthetic Co', demo_company: false,
            paper_alternative_notice: "You don't have to sign electronically. You can give Harbor Synthetic Co a signed paper Form W-4 instead." },
        } } });
      }
      expect(request.headers()['x-w4-session-token']).toBe('w4-session-demo');
      if (action === 'draft') {
        return route.fulfill({ json: { data: {
          legal_name: 'Rowan Q Synthetic', ssn_on_file: true,
          suggested_entries: { first_name: 'Rowan', middle_initial: 'Q', last_name: 'Synthetic' },
          editions: [{ year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: copy }], draft: null,
        } } });
      }
      if (action === 'save_step') {
        const body = request.postDataJSON() as { step: string; ssn?: string };
        if (body.step === 'identity') expect(body.ssn).toBe(SYNTHETIC_SSN);
        else expect(body.ssn).toBeUndefined();
        draftSteps = steps.slice(0, steps.indexOf(body.step) + 1);
        const done = body.step === 'review';
        return route.fulfill({ json: { data: {
          id: '41', year: 2026, entries, steps: draftSteps, ssn_verified: true, preview: review, ...(done ? { review } : {}),
        } } });
      }
      if (action === 'confirm') {
        return route.fulfill({ json: { data: {
          review, legal_name: 'Rowan Q Synthetic',
          ceremony: { id: '3', digest: 'd'.repeat(64), text: 'Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.\n\nWhen you select Sign W-4, you are making the declaration above.' },
        } } });
      }
      if (action === 'sign') {
        signCalled += 1;
        expect(request.postDataJSON()).toMatchObject({ draft_id: '41', typed_name: 'Rowan Q Synthetic', ceremony_version_id: '3' });
        return route.fulfill({ status: 201, json: { data: {
          year: 2026, received_on: '2026-12-22', expected_pay_date: '2027-01-08', apply_by_pay_date: null, due_on: '2027-01-21',
        } } });
      }
      return route.fulfill({ status: 404, json: { error: "This Form W-4 link can't be used.", code: 'link_unavailable' } });
    });

    await page.goto('/w4#t=tok-w4-demo');
    await expect(page.getByRole('button', { name: 'Send code' })).toBeVisible();
    expect(new URL(page.url()).hash).toBe('');
    await expect(page.getByText(/You don't need an account or a password/)).toBeVisible();
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '1-verify', width);

    await page.getByRole('button', { name: 'Send code' }).click();
    await page.getByLabel('6-digit verification code').fill('246810');
    await evidence(page, '2-code', width);
    await page.getByRole('button', { name: 'Verify code & continue' }).click();

    await expect(page.getByRole('heading', { name: 'Step 1(a)–(b) · Personal information' })).toBeVisible();
    await expect(page.getByText('Harbor Synthetic Co', { exact: true })).toBeVisible();
    await expect(page.getByLabel('First name')).toHaveValue('Rowan');
    await expect(page.getByLabel('Mailing address')).toHaveValue('');
    await page.getByLabel('Mailing address').fill('101 Sample St');
    await page.getByLabel('City or town').fill('Agana');
    await page.getByLabel('State or territory').fill('GU');
    await page.getByLabel('ZIP code').fill('96910');
    await page.getByLabel('Social Security number').fill(SYNTHETIC_SSN);
    await page.getByRole('radio', { name: 'No' }).check();
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '3-identity', width);
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeVisible();
    await expect(page.locator('body')).not.toContainText(SYNTHETIC_SSN);
    await page.getByRole('radio', { name: 'Single or Married filing separately' }).check();
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '4-filing', width);
    await page.getByRole('button', { name: 'Continue' }).click();

    for (const heading of ['Step 2 · Multiple jobs or spouse works', 'Step 3 · Claim dependent and other credits', 'Step 4 · Other adjustments']) {
      await expect(page.getByRole('heading', { name: heading })).toBeVisible();
      await noSideScroll(page);
      await page.getByRole('button', { name: 'Continue' }).click();
    }
    await expect(page.getByRole('heading', { name: 'Exempt from withholding' })).toBeVisible();
    await page.getByRole('radio', { name: 'No' }).check();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: 'Review your W-4' })).toBeVisible();
    await noSideScroll(page);
    await evidence(page, '5-review', width);
    await page.getByRole('button', { name: 'Continue to sign' }).click();

    await expect(page.getByRole('heading', { name: 'Sign your W-4' })).toBeVisible();
    await expect(page.getByText(/Under penalties of perjury/)).toBeVisible();
    await page.getByLabel('Type your full legal name').fill('Rowan Q Synthetic');
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '6-sign', width);
    await page.getByRole('button', { name: 'Sign W-4' }).click();

    await expect(page.getByRole('heading', { name: /W-4 received on Dec 22, 2026/ })).toBeVisible();
    await expect(page.getByText('This link is used up.', { exact: false })).toBeVisible();
    await expect(page.locator('body')).not.toContainText(SYNTHETIC_SSN);
    await expect(page.locator('body')).not.toContainText('101 Sample St');
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '7-receipt', width);
    expect(signCalled).toBe(1);
    expect(authMeCalled).toBe(0);
  });

  test(`a W-4 link that can't be used shows one message at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await page.route('**/api/v1/public/w4_invites/*', (route) =>
      route.fulfill({ status: 404, json: { error: "This Form W-4 link can't be used. Ask your employer for a new link.", code: 'link_unavailable' } }));
    await page.goto('/w4#t=tok-w4-used');
    await expect(page.getByRole('alert')).toContainText("This Form W-4 link can't be used.");
    await checkAccessibility(page);
    await noSideScroll(page);
    await evidence(page, '8-unavailable', width);
    await page.reload();
    await expect(page.getByText('Open the link in your email again to continue.')).toBeVisible();
  });
}
