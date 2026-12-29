import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';
import { W4_STEPS, type W4Draft, type W4Entries, type W4Step } from '../src/employee/w4-contracts';

// The final 2027 Form W-4 renames Step 3 "Credits", raises 3(a) to $2,300, sends
// other credits to the new Credits Worksheet (pages 5–6), rewords 4(a), and moves
// every page reference because page 2 is blank. Fictional demo data only.
test.use({ baseURL: employeeBaseUrl, reducedMotion: 'reduce' });

const text = (year: number): unknown => JSON.parse(readFileSync(new URL(`../../api/lib/assets/irs_form_w4_${year}_text.json`, import.meta.url), 'utf8'));
const jurisdiction = { ...context, features: { ...context.features, withholding: true, w4_drafts: true } };
const identity = { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' };
const evidenceDir = process.env.W4_EVIDENCE_DIR;

async function mockDraft(page: Page): Promise<void> {
  let draft: W4Draft = {
    id: '270', year: 2027, ssn_verified: true, steps: ['identity', 'filing', 'jobs'],
    entries: { ...identity, nonresident_alien: false, exempt_intent: false, filing_status: 'single', w4_step2_multiple_jobs: false },
  };
  await mockEmployeeApi(page, { context: jurisdiction });
  await page.route('**/api/v1/employee/w4**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.split('/employee/').pop();
    if (path === 'w4_uploads') return json(route, { w4_uploads: [] });
    if (path === 'w4') return json(route, {
      can_sign: true, has_draft: true, paper_copies: false, signatures: [],
      election: { filing_status: 'single', effective_on: '2026-10-11', default_withholding: true, nonresident_alien: false },
    });
    if (path === 'w4/draft' && request.method() === 'GET') return json(route, {
      draft, ssn_on_file: true, legal_name: 'Tala Mendiola Reyes', suggested_entries: identity,
      editions: [
        { year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: text(2026) },
        { year: 2027, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: text(2027) },
      ],
    });
    expect(path).toBe('w4/draft');
    const { step, w4_entries } = request.postDataJSON() as { step: W4Step; w4_entries: W4Entries };
    const steps = W4_STEPS.slice(0, W4_STEPS.indexOf(step) + 1);
    draft = { ...draft, entries: { ...draft.entries, ...w4_entries }, steps };
    return json(route, draft);
  });
}

async function shoot(page: Page, name: string, width: number): Promise<void> {
  if (!evidenceDir) return;
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.screenshot({ path: join(evidenceDir, `w4-2027-${name}-${width}.png`) });
}

for (const width of [390, 1280]) {
  test(`2027 Form W-4 shows the 2027 Step 3, Step 4(a) and exempt wording at ${width} px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await signIn(page);
    await mockDraft(page);
    await page.goto(`/taxes/withholding/form?${tenantQuery}`);

    const heading = page.getByRole('heading', { level: 1, name: 'Step 3 · Credits' });
    await expect(heading).toBeVisible();
    await expect(page.locator('main').getByText('Coral Kitchen · 2027 Form W-4')).toBeVisible();
    await expect(page.getByRole('heading', { name: /Claim dependent/ })).toHaveCount(0);
    await expect(page.getByText('(a) Multiply the number of qualifying children under age 17 by $2,300')).toBeVisible();
    await expect(page.getByText(/by \$2,200/)).toHaveCount(0);
    const totalHint = page.getByText(/If you do not expect to claim any other credits, add the amounts from Steps 3\(a\) and 3\(b\) and enter the total here\. Otherwise, use the Credits Worksheet on/);
    await expect(totalHint).toBeVisible();
    await expect(page.getByText(/plus the amount for other credits/)).toHaveCount(0);

    const worksheet = page.getByRole('region', { name: 'Step 3—Credits Worksheet (Keep for your records.)' });
    await expect(worksheet).toBeVisible();
    await expect(worksheet.getByText(/^16\. Add lines 2, 4, 6, 7, 9, 11, 13, 14, and 15\. Enter the result here and in Step 3 of Form W-4$/)).toBeVisible();
    await totalHint.getByRole('link', { name: 'pages 5 and 6' }).click();
    await expect(page.locator('#w4-irs-page-5')).toBeFocused();
    await expect(page.locator('#w4-irs-page-5')).toHaveText('Credits Worksheet (pages 5 and 6)');
    expect(await page.locator('main').evaluate((main) => main.scrollWidth <= main.clientWidth)).toBe(true);
    await shoot(page, 'step3', width);

    await page.getByLabel('Step 3(a) · Qualifying children amount', { exact: true }).fill('4600');
    await expect(page.getByLabel('Step 3 · Total credits', { exact: true })).toHaveValue('4600.00');
    const next = page.getByRole('button', { name: 'Continue', exact: true });
    await expect(next).toBeVisible();
    expect(await worksheet.evaluate((element) => {
      const submit = document.querySelector<HTMLButtonElement>('button[type="submit"][form="employee-w4-step"]');
      return !!submit && !!(element.compareDocumentPosition(submit) & Node.DOCUMENT_POSITION_FOLLOWING);
    })).toBe(true);
    await next.focus();
    await next.press('Enter');

    const adjustments = page.getByRole('heading', { level: 1, name: 'Step 4 · Other adjustments' });
    await expect(adjustments).toBeFocused();
    await expect(page.getByText(/enter the total expected amount of other income here\. This may include self-employment, interest, dividends, and retirement income$/)).toBeVisible();
    await page.getByRole('link', { name: 'page 7' }).first().click();
    await expect(page.locator('#w4-irs-page-7')).toBeFocused();
    await page.getByRole('button', { name: 'Continue', exact: true }).click();

    await expect(page.getByRole('heading', { level: 1, name: 'Exempt from withholding' })).toBeVisible();
    await expect(page.getByText('I claim exemption from withholding for 2027, and I certify that I meet both of the conditions for exemption for 2027. See Exemption from withholding on page 3. I understand I will need to submit a new Form W-4 for 2028')).toBeVisible();
    await expect(page.getByText('Exempt from withholding means your employer would take no income tax out of your pay.')).toBeVisible();
    await page.getByRole('link', { name: 'page 3' }).click();
    await expect(page.locator('#w4-irs-page-3')).toBeFocused();
    await expect(page.locator('#w4-irs-page-3')).toHaveText('Form W-4 instructions (pages 3 and 4)');
    await expect(page.getByText(/You will need to submit a new Form W-4 by February 15, 2028\.$/)).toBeVisible();
    await shoot(page, 'exempt', width);
  });
}
