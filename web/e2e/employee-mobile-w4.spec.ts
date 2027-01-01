import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, PDF_BYTES, signIn, tenantQuery } from './employee-fixtures';
import { W4_STEPS, type W4Draft, type W4Entries, type W4SignatureHistory, type W4Step } from '../src/employee/w4-contracts';

test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 }, reducedMotion: 'reduce' });

const formText: unknown = JSON.parse(readFileSync(new URL('../../api/lib/assets/irs_form_w4_2026_text.json', import.meta.url), 'utf8'));
const jurisdiction = { ...context, features: { ...context.features, withholding: true, w4_drafts: true } };
const identity = { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' };
const jurat = 'Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.';
const ceremony = { id: '10', digest: 'c'.repeat(64), text: jurat + '\n\nWhen you select Sign W-4, you are making the declaration above.' };
const scanBytes = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aKy8AAAAASUVORK5CYII=', 'base64');
const realElection = { filing_status: 'married', w4_step2_multiple_jobs: false, additional_withholding: '15.50', withholding_exempt: false };
const cleared = ['filing_status', 'w4_step2_multiple_jobs', 'nra_notation', 'step3_children_credit', 'step3_other_dependents_credit',
  'w4_dependent_credit', 'w4_step4a_other_income', 'w4_step4b_deductions', 'additional_withholding'];
const personPagesBefore = process.env.PERSON_PAGES_BEFORE === '1';

async function personPagesShot(page: Page, name: string) {
  const evidence = process.env.PERSON_PAGES_EVIDENCE;
  if (!evidence) return;
  await page.screenshot({ path: `${evidence}/${personPagesBefore ? 'before' : 'after'}-${page.viewportSize()?.width}-${name}.png`, animations: 'disabled' });
}

async function mockWithholding(page: Page, update: boolean, {
  ssnOnFile = true, nonresident = false, history = [], signingOpen = true, suggestedNonresident,
}: { ssnOnFile?: boolean; nonresident?: boolean; history?: W4SignatureHistory[]; signingOpen?: boolean; suggestedNonresident?: boolean } = {}) {
  let draft: W4Draft | null = null;
  let signatures = history;
  const submissions: W4Entries[] = [];
  const suggestedEntries = { ...identity, ...(update ? realElection : {}),
    ...(suggestedNonresident === undefined ? {} : { nonresident_alien: suggestedNonresident }) };
  await mockEmployeeApi(page, { context: { ...jurisdiction, features: { ...jurisdiction.features, w4_drafts: signingOpen } } });
  await page.route('**/api/v1/employee/w4**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.split('/employee/').pop();
    expect(request.headers()['x-employee-link-id']).toBe('42');
    const proved = request.headers().authorization === 'Bearer dev-preview-token-verified';
    if (path === 'w4_uploads') return json(route, {
      w4_uploads: [{ id: '72', received_on: '2026-10-10', form_year: 2026, content_type: 'image/png', replaced_by_upload_id: null }],
    });
    if (path === 'w4_uploads/72/download') return route.fulfill({ status: 200, contentType: 'image/png', body: scanBytes });
    if (path === 'w4/15/pdf') return route.fulfill({ status: 200, contentType: 'application/pdf', body: PDF_BYTES });
    if (path === 'w4') return json(route, {
      can_sign: true, has_draft: draft !== null, paper_copies: true, signatures,
      election: { ...(update ? realElection : { filing_status: 'single' }), effective_on: '2026-10-11',
        default_withholding: !update, nonresident_alien: nonresident },
    });
    if (path === 'w4/draft' && request.method() === 'GET') return json(route, {
      draft, ssn_on_file: ssnOnFile, legal_name: 'Tala Mendiola Reyes', suggested_entries: suggestedEntries,
      editions: [{ year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: formText }],
    });

    if (path === 'w4/draft' && request.method() === 'DELETE') {
      draft = null;
      return route.fulfill({ status: 204 });
    }
    const body = request.postDataJSON();
    if (path === 'w4/draft') {
      const { step, w4_entries, ssn, payload_sha256 } = body as { step: W4Step; w4_entries: W4Entries; ssn?: string; payload_sha256?: string };
      if (step === 'identity' && !draft && ssn !== '900431010') return json(route, { code: 'w4_ssn_mismatch', error: 'That SSN doesn’t match your employer’s record.' }, 422);
      expect(step === 'identity' || ssn === undefined).toBe(true);
      const entries: W4Entries = { ...(draft?.entries ?? suggestedEntries), ...w4_entries };
      if (step === 'exempt') entries.exempt_intent = entries.withholding_exempt;
      if (entries.exempt_intent || entries.withholding_exempt) cleared.forEach((field) => { entries[field] = null; });
      const ix = W4_STEPS.indexOf(step);
      const needsFiling = step === 'exempt' && !entries.withholding_exempt && !entries.filing_status;
      const steps = W4_STEPS.slice(0, needsFiling ? 1 : ix + 1);
      const preview = { entries: Object.fromEntries(Object.entries(entries).filter(([key]) => !['exempt_intent', 'step3_total_manual'].includes(key))),
        payload_sha256: createHash('sha256').update(JSON.stringify(entries)).digest('hex'), ssn_last4: '1010' };
      if (step === 'review') expect(payload_sha256).toBe(preview.payload_sha256);
      draft = { id: '190', year: 2026, ssn_verified: true, entries, steps,
        ...(step === 'review' ? { review: preview } : step === 'exempt' && !needsFiling ? { preview } : {}) };
      return json(route, draft);
    }
    if (path === 'w4/confirm') {
      if (!proved) return json(route, {
        clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
      }, 403);
      expect(body.payload_sha256).toBe(draft?.review?.payload_sha256);
      return json(route, { review: draft?.review, ceremony, legal_name: 'Tala Mendiola Reyes' });
    }
    expect(path).toBe('w4/sign');
    expect(proved).toBe(true);
    expect(body.payload_sha256).toBe(draft?.review?.payload_sha256);
    expect(body.w4_entries).toEqual(draft?.review?.entries);
    expect(body.typed_name).toBe('Tala M Reyes');
    expect(body.ceremony_digest).toBe(ceremony.digest);
    expect(JSON.stringify(body)).not.toContain('900431010');
    submissions.push(body.w4_entries);
    const receipt = { id: '15', year: 2026, received_on: '2026-12-03' };
    signatures = [{ ...receipt, status: 'pending', rejection_reason: null }, ...signatures];
    draft = null;
    return json(route, { ...receipt, expected_pay_date: '2026-12-20', apply_by_pay_date: '2027-01-03', due_on: '2027-01-02' }, 201);
  });
  return submissions;
}

async function checkScreen(page: Page, name: string | RegExp): Promise<void> {
  const heading = page.getByRole('heading', { level: 1, name });
  await expect(heading).toBeFocused();
  await expect(page.locator('main').getByText('Coral Kitchen · 2026 Form W-4')).toBeVisible();
  expect(await page.locator('main').evaluate((main) => main.scrollWidth <= main.clientWidth)).toBe(true);
  await expectFormNamesInline(page);
}

/** A "W-4" kept on one line must sit in running text: inside a flex or grid box it would split its sentence into columns. */
async function expectFormNamesInline(page: Page): Promise<void> {
  const inFlex = await page.locator('.emp-nowrap').evaluateAll((spans) => spans
    .filter((span) => /flex|grid/.test(getComputedStyle(span.parentElement!).display))
    .map((span) => span.parentElement!.textContent));
  expect(inFlex, 'W-4 spans directly inside a flex or grid box').toEqual([]);
}

for (const width of [390, 1280]) {
  test.describe(`W-4 entry at ${width} px`, () => {
    test.use({ viewport: { width, height: 844 }, isMobile: width === 390, hasTouch: width === 390 });

    test('reveals the amounts on the current W-4', async ({ page }) => {
      await signIn(page);
      await mockWithholding(page, true);
      await page.goto(`/taxes/withholding?${tenantQuery}`);
      const current = page.getByRole('region', { name: 'Current withholding' });
      await expect(current.getByText('$•••', { exact: true })).toBeVisible();
      await personPagesShot(page, 'worker-withholding');
      if (personPagesBefore) return;
      await current.getByRole('button', { name: 'Show amounts' }).press('Enter');
      await expect(current.getByText('$15.50', { exact: true })).toBeVisible();
      await personPagesShot(page, 'worker-withholding-shown');
      await current.getByRole('button', { name: 'Hide amounts' }).press('Enter');
      await expect(current.getByText('$15.50', { exact: true })).toHaveCount(0);
    });

    test('requires a fresh answer about nonresident status and keeps the saved answer', async ({ page }) => {
      await signIn(page);
      await mockWithholding(page, true, { suggestedNonresident: false });
      await page.goto(`/taxes/withholding/form?${tenantQuery}`);
      const answer = page.getByRole('group', { name: 'Are you a nonresident alien for tax purposes?' });
      await answer.scrollIntoViewIfNeeded();
      await personPagesShot(page, 'worker-w4');
      if (personPagesBefore) return;
      const no = answer.getByRole('radio', { name: 'No', exact: true });
      await expect(no).not.toBeChecked();
      await expect(answer.getByRole('radio', { name: 'Yes', exact: true })).not.toBeChecked();
      await page.getByLabel('Social Security number', { exact: true }).fill('900431010');
      await page.getByRole('button', { name: 'Continue', exact: true }).click();
      await expect(answer).toBeVisible();
      await expect(answer.locator('input:invalid')).toHaveCount(2);
      await no.check();
      await page.getByRole('button', { name: 'Continue', exact: true }).click();
      await expect(page.getByRole('heading', { level: 1, name: /Filing status/ })).toBeVisible();
      await page.reload();
      await page.getByRole('button', { name: 'Back', exact: true }).click();
      await expect(no).toBeChecked();
    });

    for (const open of [false, true]) {
      test(`signing ${open ? 'appears when ready' : 'stays closed when a gate fails'}`, async ({ page }) => {
        await signIn(page);
        await mockWithholding(page, false, { signingOpen: open });
        await page.goto(`/taxes?${tenantQuery}`);
        await page.getByRole('link', { name: 'See what your W-4 says now' }).click();
        await expect(page.getByRole('heading', { name: 'Current withholding' })).toBeVisible();
        await expect(page.getByRole('link', { name: 'Complete my W-4' })).toHaveCount(open ? 1 : 0);
        if (open) await page.getByRole('link', { name: 'Complete my W-4' }).click();
        else await page.goto(`/taxes/withholding/form?${tenantQuery}`);
        await expect(page).toHaveURL(open ? /\/taxes\/withholding\/form/ : /\/taxes\/withholding(\?|$)/);
      });
    }
  });
}

for (const scenario of ['new hire', 'update', 'exempt'] as const) {
  test(`${scenario} submits at 390 px, and the copies remain in Withholding`, async ({ page, browserName }) => {
    const update = scenario === 'update';
    const exempt = scenario === 'exempt';
    const tab = browserName === 'webkit' ? 'Alt+Tab' : 'Tab';
    await signIn(page);
    const submissions = await mockWithholding(page, update);
    await page.goto(`/taxes?${tenantQuery}`);
    await page.getByRole('link', { name: 'See what your W-4 says now' }).click();
    await expect(page.getByRole('heading', { name: 'Withholding (W-4)' })).toBeVisible();

    if (scenario === 'new hire') {
      const download = page.waitForEvent('download');
      await page.getByRole('button', { name: /Download paper W-4 scan \(PNG\)/ }).click();
      const paper = await download;
      expect(paper.suggestedFilename()).toBe('w-4-paper-2026-10-10.png');
      expect(await readFile(await paper.path())).toEqual(scanBytes);
    }
    await page.getByRole('link', { name: update ? 'Change my W-4' : 'Complete my W-4' }).click();
    await checkScreen(page, /Personal information/);
    const form = page.getByRole('form', { name: /Personal information/ });
    if (process.env.E2E_EVIDENCE_DIR && scenario === 'update') {
      // The exemption checkbox label is a flex row: its sentence must stay one block of text.
      const exempt = form.getByRole('checkbox', { name: /I plan to claim exemption from withholding/ });
      await exempt.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/390-employee-w4-exempt-checkbox.png` });
    }
    await expect(form.getByText('Guam employers use the federal Form W-4 for Guam income tax withholding.')).toBeVisible();
    await expect(form.getByLabel('First name')).toHaveValue('Tala');
    const ssn = form.getByLabel('Social Security number', { exact: true });
    await ssn.focus();
    await page.keyboard.press(tab);
    await expect(form.getByRole('group', { name: 'Are you a nonresident alien for tax purposes?' }).getByRole('radio', { name: 'Yes' })).toBeFocused();
    await form.getByRole('radio', { name: 'No', exact: true }).check();
    if (exempt) await form.getByRole('checkbox', { name: /I plan to claim exemption/ }).check();

    if (scenario === 'new hire') {
      await ssn.fill('900431011');
      await expect(ssn).toHaveJSProperty('defaultValue', '');
      await form.getByRole('button', { name: 'Continue' }).click();
      await expect(form.getByRole('alert')).toHaveText('That SSN doesn’t match your employer’s record.');
      await expect(ssn).toHaveAttribute('aria-invalid', 'true');
      await expect(ssn).toHaveValue('');
      await form.getByLabel('Mailing address', { exact: true }).fill('105 Example Rd');
    }
    await ssn.fill('900431010');
    const next = page.getByRole('button', { name: 'Continue', exact: true });
    await next.click();
    await checkScreen(page, /Filing status/);
    const single = page.getByRole('radio', { name: 'Single or Married filing separately', exact: true });
    if (exempt) await expect(single).toBeDisabled();
    else if (update) await expect(page.getByRole('radio', { name: /Married filing jointly/ })).toBeChecked();
    else await single.check();

    await next.click();
    await checkScreen(page, /Multiple jobs or spouse works/);
    if (update) {
      const jobWorksheet = page.getByRole('region', { name: /Step 2\(b\).*Multiple Jobs Worksheet/ });
      const twoJobs = jobWorksheet.getByLabel(/1\. Two jobs/);
      await jobWorksheet.locator('label').filter({ hasText: 'Two jobs.' }).first().click({ position: { x: 16, y: 8 } });
      await expect(twoJobs).toBeFocused();
      await jobWorksheet.getByRole('link', { name: 'page 5' }).first().click();
      await expect(page.locator('#w4-irs-page-5')).toBeFocused();
      await twoJobs.fill('260');
      await jobWorksheet.getByLabel(/3\. Enter the number/).fill('26');
      await jobWorksheet.getByRole('button', { name: 'Use amount in Step 4(c)' }).click();
      await expect(jobWorksheet.getByRole('status').filter({ hasText: 'is now' })).toHaveText('Step 4(c) is now $10.00.');
    }
    await next.click();
    await checkScreen(page, /Claim dependent and other credits/);
    if (update) {
      const children = page.getByLabel('Step 3(a) · Qualifying children amount', { exact: true });
      const other = page.getByLabel('Step 3(b) · Other dependents amount', { exact: true });
      const total = page.getByLabel('Step 3 · Total credits', { exact: true });
      await children.fill('50.50');
      await other.fill('25');
      await expect(total).toHaveValue('75.50');
      await total.fill('98.75');
      await other.fill('26');
      await expect(total).toHaveValue('98.75');
    }
    if (exempt) await expect(page.getByLabel('Step 3 · Total credits', { exact: true })).toBeDisabled();

    await next.click();
    await checkScreen(page, /Other adjustments/);
    if (update) {
      await expect(page.getByLabel(/Extra withholding per pay period/)).toHaveValue('10.00');
      const deductions = page.getByRole('region', { name: /Step 4\(b\).*Deductions Worksheet/ });
      await deductions.getByLabel(/1a\. Qualified tips/).fill('125');
      await deductions.getByRole('button', { name: 'Use amount in Step 4(b)' }).click();
      await expect(page.getByLabel('Step 4(b) · Deductions')).toHaveValue('125.00');
      const useAmount = deductions.getByRole('button', { name: 'Use amount in Step 4(b)' });
      await deductions.getByLabel(/1a\. Qualified tips/).clear();
      const mortgage = deductions.getByLabel(/6c\. Home mortgage interest/);
      const ageDeduction = deductions.getByLabel(/3a\. Enter/);
      const income = deductions.getByLabel(/8a\. Enter your total income/);
      const limit = deductions.getByLabel(/^9\. Enter/);
      await ageDeduction.fill('6000');
      await useAmount.click();
      await expect(page.getByLabel('Step 4(b) · Deductions')).toHaveValue('6000.00');
      await ageDeduction.clear();
      await mortgage.fill('30000');
      await deductions.getByLabel(/11\. Standard deduction/).fill('16100');
      await expect(deductions.getByText('Enter your total income on line 8a and the amount for your filing status on line 9.')).toBeVisible();
      await expect(useAmount).toBeDisabled();
      await income.fill('32000');
      await expect(useAmount).toBeDisabled();
      await limit.fill('640600');
      await useAmount.click();
      await expect(page.getByLabel('Step 4(b) · Deductions')).toHaveValue('13900.00');
      await income.fill('700000');
      await useAmount.click();
      await expect(page.getByLabel('Step 4(b) · Deductions')).toHaveValue('12100.00');
      await income.fill('32000');
      await useAmount.click();
    }
    await next.click();
    await checkScreen(page, 'Exempt from withholding');
    await expect(page.getByText(/I claim exemption from withholding for 2026/)).toBeVisible();
    await page.getByRole('group', { name: 'Do you claim exemption from withholding?' }).getByRole('radio', { name: exempt ? 'Yes' : 'No', exact: true }).check();

    await next.click();
    await checkScreen(page, 'Review your W-4');
    await expect(page.getByText('***-**-1010', { exact: true })).toBeVisible();
    if (update) await expect(page.getByText('$98.75', { exact: true })).toBeVisible();
    if (exempt) await expect(page.getByText('Claimed', { exact: true })).toBeVisible();
    await page.getByRole('button', { name: 'Save and continue' }).click();

    if (scenario === 'new hire') await page.reload();
    await checkScreen(page, 'Confirm it’s you');
    await expect(page.getByText("Confirm it’s you with the code sent to your phone or email (or your passkey) to open the signing page.", { exact: false })).toBeVisible();
    await page.getByRole('button', { name: 'Confirm it’s you' }).click();
    await page.getByTestId('dev-preview-step-up').getByRole('button', { name: 'Confirm' }).click();

    await checkScreen(page, 'Sign your W-4');
    const signForm = page.getByRole('form', { name: 'Sign your W-4' });
    await expect(signForm.getByText('***-**-1010', { exact: true })).toBeVisible();
    const exactJurat = signForm.getByText(jurat, { exact: true });
    await expect(exactJurat).toBeVisible();
    await expect(exactJurat.locator('xpath=preceding-sibling::*[1]')).toHaveJSProperty('tagName', 'DL');
    await expect(exactJurat.locator('xpath=following-sibling::*[1]')).toContainText('you are making the declaration above');
    const typedName = signForm.getByLabel('Type your full legal name');
    await typedName.focus();
    await typedName.fill('Tala M Reyes');
    await page.keyboard.press(tab);
    await expect(signForm.getByRole('button', { name: 'Sign W-4' })).toBeFocused();
    await page.keyboard.press('Enter');

    await checkScreen(page, 'W-4 received');
    await expect(page.getByText(/Tasa Bookkeeping is reviewing your W-4/)).toBeVisible();
    expect(submissions).toHaveLength(1);
    if (exempt) expect(submissions[0]).toMatchObject({ withholding_exempt: true, filing_status: null, additional_withholding: null });
    if (update) expect(submissions[0]).toMatchObject({ w4_dependent_credit: '98.75', w4_step4b_deductions: '13900.00', additional_withholding: '10.00' });
    if (scenario === 'new hire') expect(submissions[0]).toMatchObject({ address_line1: '105 Example Rd' });

    const download = page.waitForEvent('download');
    await page.getByRole('button', { name: /Download signed W-4/ }).click();
    expect((await download).suggestedFilename()).toBe('w-4-2026-2026-12-03.pdf');
    await page.getByRole('link', { name: 'Back to Withholding' }).click();
    await expect(page.getByRole('heading', { name: '2026 W-4 · Electronically signed' })).toBeVisible();
    await expect(page.getByText('Pending review', { exact: true })).toBeVisible();
    await expect(page.getByRole('heading', { name: '2026 W-4 · Paper scan' })).toBeVisible();
  });
}

test('locks edits and clears the SSN as soon as the identity save starts', async ({ page }) => {
  await signIn(page);
  await mockWithholding(page, false);
  let releaseSave: () => void = () => undefined;
  const pendingSave = new Promise<void>((resolve) => { releaseSave = resolve; });
  await page.route('**/api/v1/employee/w4/draft', async (route) => {
    if (route.request().method() === 'PATCH') await pendingSave;
    await route.fallback();
  });
  await page.goto(`/taxes/withholding/form?${tenantQuery}`);
  const form = page.getByRole('form', { name: /Personal information/ });
  const ssn = form.getByLabel('Social Security number', { exact: true });
  await ssn.fill('900431010');
  await form.getByRole('radio', { name: 'No', exact: true }).check();
  await form.getByRole('button', { name: 'Continue', exact: true }).click();

  try {
    await expect(form.getByRole('button', { name: 'Working…' })).toBeDisabled();
    await expect(ssn).toHaveValue('');
    await expect(form.getByLabel('Mailing address', { exact: true })).toBeDisabled();
    await expect(form.getByRole('radio', { name: 'No', exact: true })).toBeDisabled();
  } finally {
    releaseSave();
  }
  await checkScreen(page, /Filing status/);
});

test('resumes or discards a draft and explains an invalid certificate and manual withholding', async ({ page }) => {
  await signIn(page);
  await mockWithholding(page, true, {
    nonresident: true,
    history: [{ id: '15', year: 2026, received_on: '2026-12-03', status: 'invalid', rejection_reason: 'The signer’s identity could not be verified' }],
  });
  await page.goto(`/taxes/withholding?${tenantQuery}`);
  await expect(page.getByText('Tasa Bookkeeping figures your withholding by hand.')).toBeVisible();
  await expect(page.getByText('Invalid', { exact: true })).toBeVisible();
  await expect(page.getByText(/The signer’s identity could not be verified/)).toBeVisible();
  await page.getByRole('link', { name: 'Change my W-4' }).click();
  await page.getByLabel('Social Security number', { exact: true }).fill('900431010');
  await page.getByRole('radio', { name: 'No', exact: true }).check();
  await page.getByRole('button', { name: 'Continue' }).click();
  await checkScreen(page, /Filing status/);
  const back = page.getByRole('link', { name: 'Back to Withholding' });
  await back.click();
  const resume = page.getByRole('link', { name: 'Resume W-4 draft' });
  await resume.click();
  await checkScreen(page, /Filing status/);
  await back.click();
  await page.getByRole('button', { name: 'Discard draft', exact: true }).click();
  await page.getByRole('button', { name: 'Keep draft', exact: true }).click();
  await expect(resume).toBeVisible();
  await page.getByRole('button', { name: 'Discard draft', exact: true }).click();
  await page.getByRole('button', { name: 'Yes, discard draft' }).click();
  await expect(page.getByText('Draft discarded.')).toBeVisible();
  await page.reload();
  await expect(page.getByRole('link', { name: 'Change my W-4' })).toBeVisible();
  await expect(resume).toHaveCount(0);
});

test('directs an employee without an SSN on file to a paper W-4', async ({ page }) => {
  await signIn(page);
  await mockWithholding(page, false, { ssnOnFile: false });
  await page.goto(`/taxes/withholding/form?${tenantQuery}`);
  await expect(page.getByRole('alert')).toHaveText("Your SSN isn't on file. Give your manager a paper W-4.");
  await expect(page.getByLabel('Social Security number', { exact: true })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Continue' })).toHaveCount(0);
});

test('returns to filing after an exempt claim is removed, including after reload', async ({ page }) => {
  await signIn(page);
  await mockWithholding(page, false);
  await page.goto(`/taxes/withholding/form?${tenantQuery}`);
  await page.getByLabel('Social Security number', { exact: true }).fill('900431010');
  await page.getByRole('radio', { name: 'No', exact: true }).check();
  await page.getByRole('checkbox', { name: /I plan to claim exemption/ }).check();
  const next = page.getByRole('button', { name: 'Continue', exact: true });
  for (const step of [/Filing status/, /Multiple jobs or spouse works/, /Claim dependent and other credits/, /Other adjustments/]) {
    await next.click();
    await checkScreen(page, step);
  }
  await next.click();
  await page.getByRole('group', { name: 'Do you claim exemption from withholding?' }).getByRole('radio', { name: 'No', exact: true }).check();
  await next.click();
  await checkScreen(page, /Filing status/);
  await page.reload();
  await checkScreen(page, /Filing status/);
  await expect(page.getByRole('radio', { name: 'Single or Married filing separately', exact: true })).toBeEnabled();
});
