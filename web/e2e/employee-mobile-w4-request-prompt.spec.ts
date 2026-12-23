import { expect, test } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// Employee-app fixes from the W-4/W-9 walkthroughs (F4, F5, paperless notice).
test.use({ baseURL: employeeBaseUrl, reducedMotion: 'reduce' });

const evidence = process.env.E2E_EVIDENCE_DIR;

for (const width of [390, 1280]) {
  test(`Home asks for the requested W-4 at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    await mockEmployeeApi(page, {
      context: {
        ...context,
        features: { ...context.features, withholding: true, w4_drafts: true },
        w4_request: { state: 'open', wording: 'optional_update', requested_on: '2026-12-20' },
      },
    });
    await signIn(page);
    await page.goto('/');

    const prompt = page.getByRole('heading', { name: 'Your employer asked you to complete a new W-4' });
    await expect(prompt).toBeVisible();
    await expect(page.getByRole('link', { name: 'Open your W-4' })).toHaveAttribute('href', '/taxes/withholding/form');
    if (evidence) {
      await prompt.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${evidence}/${width}-employee-home-w4-request.png` });
    }
  });
}

// "Download signed W-4 (PDF)": the form name never splits across lines.
for (const width of [390, 1280]) {
  test(`W-4 copy buttons keep "W-4" on one line at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, withholding: true, w4_drafts: true } } });
    await page.route('**/api/v1/employee/w4', (route) => json(route, {
      can_sign: true, has_draft: false, paper_copies: false, locked_by_tax_agency: false,
      election: { filing_status: 'single', effective_on: '2026-12-04', default_withholding: false },
      signatures: [{ id: '15', year: 2026, received_on: '2026-12-03', status: 'applied', rejection_reason: null }],
    }));
    await page.route('**/api/v1/employee/w4_uploads', (route) => json(route, { w4_uploads: [] }));
    await signIn(page);
    await page.goto('/taxes/withholding');

    const button = page.getByRole('button', { name: /Download signed W-4/ });
    await expect(button).toBeVisible();
    const formName = button.locator('.emp-nowrap');
    await expect(formName).toHaveText('W-4');
    const lines = await formName.evaluate((node) => node.getClientRects().length);
    expect(lines).toBe(1);
    const inFlex = await page.locator('.emp-nowrap').evaluateAll((spans) => spans
      .filter((span) => /flex|grid/.test(getComputedStyle(span.parentElement!).display)).length);
    expect(inFlex).toBe(0);
    if (evidence) {
      await button.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${evidence}/${width}-employee-w4-download-button.png` });
    }
  });
}

// After "Go paperless", Home opens at the top with the confirmation in view.
const consentsFor = (answer: 'paperless' | 'not_answered') => ({
  paper_delivery_continues: true,
  consents: (['pay_statements', 'w2gu'] as const).map((kind) => ({
    kind, status: kind === 'pay_statements' && answer === 'paperless' ? 'consented' : 'not_consented',
    answer: kind === 'pay_statements' ? answer : 'not_answered', paper_chosen_at: null, active_consent: null, last_withdrawn_at: null,
    disclosure: { version: 'draft-1', title: 'Electronic Pay Statement Delivery Consent', text: 'Purpose and scope\nSample disclosure text.',
      digest: 'c'.repeat(64), published_at: '2026-11-25T00:00:00Z', draft_marker: false },
    requires_access_proof: kind === 'w2gu', email_notice_locked_on: false, paper_continues: true, electronic_only_ready: false,
  })),
});

for (const width of [390, 1280]) {
  test(`the go-paperless confirmation shows at the top of Home at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    await mockEmployeeApi(page, {
      context: { ...context, features: { ...context.features, delivery_consent: true, phone_clock: false } },
    });
    let answer: 'paperless' | 'not_answered' = 'not_answered';
    await page.route('**/api/v1/employee/delivery_consents**', (route) => {
      if (route.request().method() === 'GET') return json(route, consentsFor(answer));
      if (route.request().headers().authorization !== 'Bearer dev-preview-token-verified') {
        return json(route, { clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } } }, 403);
      }
      answer = 'paperless';
      return json(route, consentsFor(answer), 201);
    });
    await signIn(page);
    await page.goto(`/go-paperless?${tenantQuery}`);
    await page.getByRole('button', { name: 'Yes, go paperless' }).click();
    const form = page.getByRole('form', { name: 'Go paperless' });
    await form.getByRole('checkbox').check();
    await form.getByRole('button', { name: 'Go paperless' }).click();
    await page.getByTestId('dev-preview-step-up').getByRole('button', { name: 'Confirm' }).click();

    await expect(page.getByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeVisible();
    const notice = page.getByText("You're set to go paperless. Paper pay stubs still come for now.");
    await expect(notice).toBeInViewport();
    if (evidence) await page.screenshot({ path: `${evidence}/${width}-employee-home-paperless-confirmation.png` });
  });
}
