import { expect, test, type Page } from '@playwright/test';
import { companyId, firmName, mockPaperW4App, type Calls } from './helpers/paper-w4-invites-fixtures';

// "They gave me a paper W-4" from the person's page and the W-4 list, by firm
// staff and by a client manager, whose turn it is on the list, and Invite on one
// person's row. Every API call is mocked; fictional people only; no SSN on screen.
// Set E2E_SCREENSHOT_DIR to save the 390px and 1280px evidence.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

async function shot(page: Page, name: string, width: number, fullPage = false) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  // Nothing on screen looks like a full SSN.
  expect(await page.evaluate(() => /\b\d{3}-\d{2}-\d{4}\b/.test(document.body.innerText))).toBe(false);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png`, fullPage });
}

/** Fill the paper W-4 entry that "They gave me a paper W-4" opened, then save. */
async function enterPaperW4(page: Page, { staff }: { staff: boolean }) {
  const box = page.getByRole('checkbox', { name: /Record a new paper Form W-4/i });
  await expect(box).toBeChecked();
  await expect(box).toBeFocused();
  expect(new URL(page.url()).searchParams.get('paper_w4')).toBe('1');
  await page.getByLabel(/Date signed/i).fill('2026-12-18');
  await page.getByLabel(/Date received/i).fill('2026-12-19');
  await page.getByLabel(/Who keeps the signed paper/i).selectOption('client_office');
  await page.getByLabel(/Where it.s kept/i).fill('HR binder B');
  if (staff) {
    await expect(page.getByText(/Pay date Jan 8, 2027/i)).toBeVisible();
    await page.locator('[name="w4_change_reason"]').fill('New paper W-4 from the employee');
  }
}

async function save(page: Page, calls: Calls) {
  await page.getByRole('button', { name: 'Update Employee' }).click();
  await expect.poll(() => calls.updates.length).toBe(1);
}

for (const width of [390, 1280]) {
  test.describe(`paper W-4 and row invites at ${width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.clock.setFixedTime(new Date('2026-12-21T02:00:00Z')); // Dec 21, 2026 at noon in Guam
      await page.setViewportSize({ width, height: 844 });
    });

    test('firm staff enter a paper W-4 from the person page', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'staff' });
      await page.goto(`/companies/${companyId}/employees/1/overview`);
      const entry = page.getByRole('link', { name: 'They gave me a paper W-4' });
      await expect(entry).toBeVisible();
      await shot(page, '01-staff-person-page', width);
      await entry.click();
      await expect(page).toHaveURL(/\/employees\/1\/edit\?paper_w4=1/);
      await enterPaperW4(page, { staff: true });
      await expect(page.getByLabel(/Who keeps the signed paper/i).locator('option')).toHaveText(
        ['Choose who keeps it…', 'The business, at its office', 'We do, in our files']);
      // Only the W-4 card: the staff form's SSN field stays out of the picture.
      const card = page.locator('#employee-tax');
      await card.scrollIntoViewIfNeeded();
      if (screenshotDir) await card.screenshot({ path: `${screenshotDir}/${width}-02-staff-paper-entry.png` });
      await save(page, calls);
      expect(calls.updates[0].path).toBe('/admin/employees/1');
      expect(calls.updates[0].body.employee).toMatchObject({ w4_paper_entry: true, w4_signed_on: '2026-12-18', received_on: '2026-12-19',
        w4_original_holder: 'client_office', w4_original_location: 'HR binder B' });
    });

    test('firm staff enter a paper W-4 from the W-4 list', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'staff' });
      await page.goto(`/companies/${companyId}/employees/forms`);
      const list = page.getByRole('list', { name: 'Workers and their forms' });
      const avery = list.getByTestId('forms-row').filter({ hasText: 'Avery Synthetic' });
      await expect(avery.getByTestId('forms-row-turn')).toHaveText('Your turn.');
      const casey = list.getByTestId('forms-row').filter({ hasText: 'Casey Synthetic' });
      await expect(casey.getByTestId('forms-row-turn')).toHaveText('Your turn: check the signed W-4 and apply it.');
      await expect(casey.getByRole('link', { name: /They gave me a paper W-4/ })).toHaveCount(0);
      // A request out says where it stands: a bounced link is the sender's to fix, not the worker's.
      await expect(list.getByTestId('forms-row').filter({ hasText: 'Devon Synthetic' }).getByTestId('forms-row-turn'))
        .toHaveText('The email didn’t reach them. Fix the address and send it again.');
      await expect(list.getByTestId('forms-row').filter({ hasText: 'Emery Synthetic' }).getByTestId('forms-row-turn'))
        .toHaveText('Their turn: it’s waiting in their employee app. They haven’t signed up yet.');
      await expect(list.getByTestId('forms-row').filter({ hasText: 'Finley Synthetic' }).getByTestId('forms-row-turn'))
        .toHaveText('Sending the W-4 link now.');
      await expect(list.getByText('Their turn: they have the W-4 link.')).toHaveCount(0);
      // Only the request that reached them still says it's waiting on them.
      await expect(list.getByText(/Waiting on them/)).toHaveCount(1);
      await shot(page, '03-staff-w4-list', width, true);
      // The requests out, scrolled into view (the list scrolls inside the page on a computer).
      await list.getByTestId('forms-row').filter({ hasText: 'Devon Synthetic' }).scrollIntoViewIfNeeded();
      await page.evaluate(() => window.scrollBy(0, -80));
      await shot(page, '03b-staff-w4-list-requests', width);
      await avery.getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' }).click();
      await enterPaperW4(page, { staff: true });
      await save(page, calls);
      expect(calls.updates[0].body.employee).toMatchObject({ w4_paper_entry: true, w4_original_holder: 'client_office' });
    });

    test('a client manager enters a paper W-4 from the W-4 list and the person page, and is told what happens', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'client' });
      await page.goto(`/companies/${companyId}/employees/forms`);
      const list = page.getByRole('list', { name: 'Workers and their forms' });
      const casey = list.getByTestId('forms-row').filter({ hasText: 'Casey Synthetic' });
      await expect(casey.getByTestId('forms-row-turn')).toHaveText(`${firmName} is checking this. Nothing for you to do.`);
      const blake = list.getByTestId('forms-row').filter({ hasText: 'Blake Synthetic' });
      await expect(blake.getByText(/Searched, not found: Sample Manager looked for the signed paper W-4 on Dec 18, 2026/)).toBeVisible();
      await expect(blake.getByText(/use it when you looked for their signed paper W-4 and it isn’t anywhere/)).toBeVisible();
      await expect(list.getByTestId('forms-row').filter({ hasText: 'Devon Synthetic' }).getByTestId('forms-row-turn'))
        .toHaveText('The email didn’t reach them. Fix the address and send it again.');
      await expect(list.getByTestId('forms-row').filter({ hasText: 'Emery Synthetic' }).getByTestId('forms-row-turn'))
        .toHaveText('Their turn: it’s waiting in their employee app. They haven’t signed up yet.');
      await shot(page, '04-client-w4-list', width, true);
      await list.getByTestId('forms-row').filter({ hasText: 'Devon Synthetic' }).scrollIntoViewIfNeeded();
      await page.evaluate(() => window.scrollBy(0, -80));
      await shot(page, '04b-client-w4-list-requests', width);

      await list.getByTestId('forms-row').filter({ hasText: 'Avery Synthetic' })
        .getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' }).click();
      await enterPaperW4(page, { staff: false });
      await expect(page.getByLabel(/Who keeps the signed paper/i).locator('option')).toHaveText(
        ['Choose who keeps it…', 'We do, at our office', `${firmName}, in their files`]);
      const why = page.getByText(new RegExp(`Saving sends it to ${firmName} as a W-4 to check`));
      await expect(why).toBeVisible();
      await why.scrollIntoViewIfNeeded();
      await shot(page, '05-client-paper-entry', width);
      await save(page, calls);
      expect(calls.updates[0].path).toBe('/client/employees/1');
      expect(calls.updates[0].body.employee).toMatchObject({ w4_paper_receipt: expect.objectContaining({ w4_signed_on: '2026-12-18' }) });

      await page.goto(`/companies/${companyId}/employees/2/overview`);
      await page.getByRole('link', { name: 'They gave me a paper W-4' }).click();
      await expect(page).toHaveURL(/\/employees\/2\/edit\?paper_w4=1/);
      await expect(page.getByRole('checkbox', { name: /Record a new paper Form W-4/i })).toBeChecked();
    });

    test('a client manager whose company has digital W-4s off is told to upload a photo or scan', async ({ page }) => {
      await mockPaperW4App(page, { role: 'client', digital: false });
      await page.goto(`/companies/${companyId}/employees/1/overview`);
      await expect(page.getByText(`Got a paper W-4? Take a photo or scan it and upload it; ${firmName} enters it.`)).toBeVisible();
      await expect(page.getByRole('link', { name: 'They gave me a paper W-4' })).toHaveCount(0);
      await shot(page, '06-client-upload-hint', width);
    });

    for (const lifecycle of ['approval_first', 'client_managed'] as const) {
      test(`a client manager at ${lifecycle === 'approval_first' ? 'an approval-first' : 'a client-managed'} company that can’t be written to gets no paper W-4 entry`, async ({ page }) => {
        await mockPaperW4App(page, { role: 'client', lifecycle, readOnly: true });
        await page.goto(`/companies/${companyId}/employees/1/overview`);
        await expect(page.getByRole('heading', { name: 'Avery Synthetic' })).toBeVisible();
        await expect(page.getByRole('link', { name: /They gave me a paper W-4/ })).toHaveCount(0);
        await page.goto(`/companies/${companyId}/employees/forms`);
        await expect(page.getByText('Avery Synthetic')).toBeVisible();
        await expect(page.getByRole('link', { name: /They gave me a paper W-4/ })).toHaveCount(0);
        await expect(page.getByTestId('paper-w4-upload-hint')).toHaveCount(0);
      });
    }

    for (const role of ['staff', 'client'] as const) {
      test(`a 2019 W-4 reads as that form does for ${role === 'staff' ? 'firm staff' : 'a client manager'}`, async ({ page }) => {
        await mockPaperW4App(page, { role, digital: false, legacy: true });
        await page.goto(`/companies/${companyId}/employees/1/edit`);
        const card = page.locator('#employee-tax');
        await expect(card.getByText('Line 3: Single or married')).toBeVisible();
        expect(await card.innerText()).not.toMatch(/Step 1\(c\)|Step 5|line 4\(c\)|4\(c\)|2020\+/);
        const filing = card.getByLabel(/^Filing Status/);
        await expect(filing.locator('option')).toHaveText(['Single, or married but withhold at the higher single rate', 'Married']);
        // The stored choice stays as it was.
        await expect(filing).toHaveValue('married');
        await expect(card.getByLabel('Line 6: Additional amount withheld from each paycheck ($)')).toBeVisible();
        // The card's own lines in view, clear of the sticky header.
        await card.getByText('Line 3: Single or married').scrollIntoViewIfNeeded();
        await page.evaluate(() => window.scrollBy(0, -160));
        await shot(page, `${role === 'staff' ? '11-staff' : '12-client'}-pre-2020-w4`, width);
        if (width === 390) {
          // A phone shows the rest of the card, line 6 and its help, on a second screen.
          await card.getByText('Line 6: Additional amount (optional)').scrollIntoViewIfNeeded();
          await page.evaluate(() => window.scrollBy(0, 160));
          await shot(page, `${role === 'staff' ? '11b-staff' : '12b-client'}-pre-2020-w4-line-6`, width);
        }
      });
    }

    test('a view-only manager sees no paper W-4 entry or row Invite', async ({ page }) => {
      await mockPaperW4App(page, { role: 'viewer' });
      await page.goto(`/companies/${companyId}/employees/1/overview`);
      await expect(page.getByRole('heading', { name: 'Avery Synthetic' })).toBeVisible();
      await expect(page.getByRole('link', { name: /They gave me a paper W-4/ })).toHaveCount(0);
      await expect(page.getByText(/Take a photo or scan it/)).toHaveCount(0);
      await page.goto(`/companies/${companyId}/employees/forms`);
      await expect(page.getByText('Avery Synthetic')).toBeVisible();
      await expect(page.getByRole('link', { name: /They gave me a paper W-4/ })).toHaveCount(0);
      await page.goto(`/companies/${companyId}/employee-app/rollout`);
      await expect(page.getByText('Avery Synthetic').first()).toBeVisible();
      await expect(page.getByRole('button', { name: /^Invite (Avery|Blake)/ })).toHaveCount(0);
    });

    test('Invite on one person’s row says queued until it is sent', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'client' });
      await page.goto(`/companies/${companyId}/employee-app/rollout`);
      const invite = page.getByRole('button', { name: 'Invite Avery Synthetic' });
      await expect(invite).toBeVisible();
      for (const name of ['Casey Synthetic', 'Devon Synthetic', 'Emery Synthetic', 'Former Synthetic']) {
        await expect(page.getByRole('button', { name: `Invite ${name}` })).toHaveCount(0);
      }
      await shot(page, '07-rollout-row-invite', width, true);
      await invite.dblclick();
      await expect(page.getByText('Sending the invite to Avery Synthetic. The email goes out in a minute or so.')).toBeVisible();
      await page.getByText('Sending the invite to Avery Synthetic').scrollIntoViewIfNeeded();
      await shot(page, '08-rollout-row-invite-queued', width);
      expect(calls.invites).toHaveLength(1);
      expect(calls.invites[0].body).toMatchObject({ employee_ids: [1], delivery: 'email' });
      await page.clock.runFor(3_500);
      await expect(page.getByRole('list', { name: 'Employees' }).getByRole('status')).toHaveText('Invite email sent.', { timeout: 10_000 });

      await page.getByRole('checkbox', { name: 'Select Blake Synthetic' }).check();
      const bar = page.getByTestId('invite-selected-bar');
      await expect(bar).toBeInViewport();
      await shot(page, '09-rollout-selected-bar', width);
    });

    test('the sign-ups page offers Invite where an invite would go out', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'client' });
      await page.goto(`/companies/${companyId}/employee-app/status`);
      await expect(page.getByRole('heading', { name: 'Who has signed up for the employee app' })).toBeVisible();
      const invite = page.getByRole('button', { name: 'Invite Avery Synthetic' }).filter({ visible: true });
      await expect(invite).toHaveCount(1);
      await expect(page.getByRole('button', { name: /^Invite (Casey|Emery)/ }).filter({ visible: true })).toHaveCount(0);
      await shot(page, '10-status-row-invite', width);
      await invite.click();
      await expect(page.getByText('Sending the invite to Avery Synthetic. The email goes out in a minute or so.').filter({ visible: true })).toBeVisible();
      expect(calls.invites).toHaveLength(1);
    });

    test('the sign-ups page waits on a group already going out, then brings Invite back', async ({ page }) => {
      const calls = await mockPaperW4App(page, { role: 'client', runningGroup: true });
      await page.goto(`/companies/${companyId}/employee-app/status`);
      const invite = page.getByRole('button', { name: 'Invite Avery Synthetic' }).filter({ visible: true });
      await expect(invite).toBeDisabled();
      await expect(page.getByText('Invites are going out now. Invite comes back on each row when they finish.')).toBeVisible();
      await invite.scrollIntoViewIfNeeded();
      await shot(page, '13-status-group-running', width);
      await page.clock.runFor(3_500);
      await expect(invite).toBeEnabled({ timeout: 10_000 });
      await expect(page.getByText(/Invites are going out now/)).toHaveCount(0);
      expect(calls.groupPolls).toBeGreaterThanOrEqual(1);
    });
  });
}

// When the group can't be read for about 2 minutes, the row stops saying
// "Sending" and offers a check (Date.now moves with the clock here).
for (const width of [390, 1280]) {
  test(`a row invite whose status can't be read says so after about 2 minutes, at ${width}px`, async ({ page }) => {
    await page.clock.install({ time: new Date('2026-12-21T02:00:00Z') });
    await page.setViewportSize({ width, height: 844 });
    await mockPaperW4App(page, { role: 'client' });
    let failing = true;
    await page.route(`**/api/v1/client/employee_app_rollout/${companyId}/batches/70`, (route) => (failing
      ? route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: 'Unavailable' }) })
      : route.fallback()));
    await page.goto(`/companies/${companyId}/employee-app/rollout`);
    await page.getByRole('button', { name: 'Invite Avery Synthetic' }).click();
    const sending = page.getByText('Sending the invite to Avery Synthetic. The email goes out in a minute or so.');
    await expect(sending).toBeVisible();
    await page.clock.runFor(100_000);
    await expect(sending).toBeVisible();
    await page.clock.runFor(25_000);
    await expect(sending).toHaveCount(0);
    const unconfirmed = page.getByText('We couldn’t confirm this was sent. Refresh the page to check.');
    await expect(unconfirmed).toBeVisible();
    // Nothing else on the page still says the invites are going out.
    await expect(page.getByText('These buttons stay off until we can confirm the invites above.')).toBeVisible();
    await expect(page.getByText(/Invites are going out now/)).toHaveCount(0);
    await shot(page, '14b-rollout-unconfirmed-page', width, true);
    const check = page.getByRole('button', { name: 'Check again whether the invite to Avery Synthetic was sent' });
    await check.scrollIntoViewIfNeeded();
    await shot(page, '14-rollout-row-invite-unconfirmed', width);
    failing = false;
    await check.click();
    await expect(page.getByRole('list', { name: 'Employees' }).getByRole('status')).toHaveText('Invite email sent.', { timeout: 10_000 });
  });
}
