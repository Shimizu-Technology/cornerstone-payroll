import { expect, test } from '@playwright/test';
import { context, employeeBaseUrl, mockEmployeeApi, signIn } from './employee-fixtures';

// F5: a W-4 request the employer emailed shows on Home and leads to the form.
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
