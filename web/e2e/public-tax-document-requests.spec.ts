import { expect, test, type Locator, type Page } from '@playwright/test';
import { SampleFirm } from './helpers/tax-document-requests-mock';

// Asking a tax client for a document, end to end against one mocked server,
// at a phone and a desktop width: staff ask from the client's page, the client
// sees exactly what is needed, sends it from the page, and is told when nothing
// else is needed; staff see it land, ask again, and the client is asked again.
// Every person, firm and file is fictional. Set E2E_EVIDENCE_DIR to save screenshots.

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;

const ALL_DONE = 'You’ve sent everything we asked for. Nothing else is needed from you right now.';

async function checkPage(page: Page, name?: string, fullPage = true): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
  const dir = process.env.E2E_EVIDENCE_DIR;
  if (dir && name) await page.screenshot({ path: `${dir}/${widths.inner}-${name}.png`, fullPage, animations: 'disabled' });
}

async function expectTouchTarget(locator: Locator): Promise<void> {
  expect((await locator.boundingBox())?.height ?? 0).toBeGreaterThanOrEqual(44);
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Asking a tax client for a document at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('staff ask, the client sends it and knows they are finished, and staff can ask again', async ({ page, context }) => {
      const firm = new SampleFirm();
      await firm.openStaff(page, '/tax/clients/11');
      await page.getByRole('link', { name: 'Ask for a document' }).click();
      const dialog = page.getByRole('dialog', { name: 'Ask for a document' });
      await expect(dialog).toBeVisible();
      await dialog.getByRole('button', { name: '1099-INT', exact: true }).click();
      await dialog.getByLabel('Note to the client (optional)').fill('The one from Sample Bank');
      await dialog.getByLabel('Needed by (optional)').fill('2027-01-31');
      await dialog.getByRole('button', { name: 'Photo ID' }).click();
      await expect(dialog.getByText(/The client will be emailed in about 5 minutes/)).toBeVisible();
      await checkPage(page, '1-staff-asking', false);
      await dialog.getByRole('button', { name: 'Ask for 2 documents' }).click();
      await expect(page.getByText(/^You asked for 2 documents\./)).toBeVisible();
      await expect(page).toHaveURL(/\/tax\/returns\/71\/documents$/);
      expect(firm.asks).toEqual([
        { label: '1099-INT', category: '1099_int', note: 'The one from Sample Bank', needed_by: '2027-01-31' },
        { label: 'Photo ID', category: 'id', needed_by: '2027-01-31' },
      ]);

      // The client's side of the same return.
      const client = await context.newPage();
      await firm.openPortal(client, '/returns');
      await expect(client.getByText('2 things are waiting for you to send.')).toBeVisible();
      await checkPage(client, '3-client-returns');
      await client.getByRole('link', { name: /2026 Individual return/ }).click();
      const list = client.getByRole('list', { name: 'Documents we asked for' });
      await expect(list.getByRole('listitem')).toHaveCount(2);
      await expect(list.getByText('The one from Sample Bank')).toBeVisible();
      await expect(client.getByText('Documents Pending')).toHaveCount(2);
      await expect(client.getByText('We’re waiting for your documents.')).toBeVisible();
      await checkPage(client, '4-client-what-is-needed');

      const send = list.getByRole('button', { name: 'Send this: 1099-INT' });
      if (mobile) await expectTouchTarget(send);
      await send.click();
      const form = client.getByRole('form', { name: 'Send “1099-INT”' });
      await form.locator('input[type=file]').first().setInputFiles({ name: 'interest-form.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') });
      await checkPage(client, '5-client-sending');
      await form.getByRole('button', { name: 'Send document' }).click();
      await expect(client.getByText('Thanks, we got “1099-INT”. We’re checking the file for viruses now.')).toBeVisible();
      await expect(client.getByText('1 thing is waiting for you to send.')).toBeVisible();
      await expect(list.getByText(/^Thanks, we got it ·/)).toHaveCount(1);
      expect(firm.uploads[0]).toContain('name="ask_round"');
      await checkPage(client, '6-client-after-sending');

      await list.getByRole('button', { name: 'Send this: Photo ID' }).click();
      const second = client.getByRole('form', { name: 'Send “Photo ID”' });
      await second.locator('input[type=file]').last().setInputFiles({ name: 'photo-id.jpg', mimeType: 'image/jpeg', buffer: Buffer.from('sample') });
      await second.getByRole('button', { name: 'Send document' }).click();
      await expect(client.getByText(ALL_DONE)).toBeVisible();
      // Nothing else on the page says otherwise.
      await expect(client.getByText(/Documents Pending|Waiting for the client/)).toHaveCount(0);
      await expect(client.getByText('We’re looking over what you sent.')).toBeVisible();
      await expect(client.getByRole('form', { name: 'Send a document' })).toBeVisible();
      await checkPage(client, '7-client-all-done');

      // Staff see both land, and ask for one again.
      await page.reload();
      await expect(page.getByText('Everything you asked for is in.')).toBeVisible();
      await expect(page.getByText(/The client sent interest-form\.pdf on/)).toBeVisible();
      await page.getByRole('button', { name: 'Ask again: Photo ID' }).click();
      const again = page.getByRole('dialog', { name: 'Ask again for “Photo ID”' });
      await again.getByLabel('Why do you need it again?').fill('the picture was blurry');
      await checkPage(page, '8-staff-asking-again', false);
      await again.getByRole('button', { name: 'Ask again' }).click();
      await expect(page.getByText('Waiting for 1 of 2 documents.')).toBeVisible();
      await client.reload();
      await expect(client.getByText('We need this again: the picture was blurry')).toBeVisible();
      await expect(client.getByText(ALL_DONE)).toHaveCount(0);
      await checkPage(client, '9-client-asked-again');
    });

    test('staff mark one in on paper and take one off, by keyboard', async ({ page }) => {
      const firm = new SampleFirm();
      firm.add('1099-INT', '1099_int', { needed_by: '2027-01-31', note: 'The one from Sample Bank' });
      firm.add('Letter from a tax agency', 'tax_notice', { needed_by: '2027-01-08' });
      firm.add('Photo ID', 'id', { status: 'received', via: 'portal', file: 'photo-id.jpg' });
      firm.add('W-2', 'w2', { status: 'received', via: 'paper' });
      firm.add('Property tax bill', 'other', { status: 'cancelled' });
      await firm.openStaff(page, '/tax/returns/71/documents');
      await expect(page.getByText('Waiting for 2 of 4 documents.')).toBeVisible();
      await expect(page.getByText('Late', { exact: true })).toBeVisible();
      await checkPage(page, '2-staff-list');

      const mark = page.getByRole('button', { name: 'Mark received: 1099-INT' });
      if (mobile) await expectTouchTarget(mark);
      await mark.focus();
      await page.keyboard.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Mark “1099-INT” received' });
      await expect(dialog.getByRole('radio', { name: 'It came in on paper' })).toBeChecked();
      await dialog.getByRole('button', { name: 'Mark received' }).focus();
      await page.keyboard.press('Enter');
      await expect(page.getByText('“1099-INT” is marked received.')).toBeVisible();
      await expect(page.locator('#tax-request-301')).toBeFocused();

      await page.getByRole('button', { name: 'Not needed: Letter from a tax agency' }).press('Enter');
      await page.getByRole('dialog').getByRole('button', { name: 'Take it off the list' }).press('Enter');
      await expect(page.getByText('Everything you asked for is in.')).toBeVisible();
    });

    test('staff delete a duplicate and put the other copy on the request', async ({ page }) => {
      const firm = new SampleFirm();
      const first = firm.addFile('w2.pdf', 'w2');
      firm.addFile('w2-again.pdf', 'w2');
      firm.add('W-2', 'w2', { status: 'received', via: 'portal', file: 'w2.pdf', file_id: first });
      await firm.openStaff(page, '/tax/returns/71/documents');
      await expect(page.getByText('Everything you asked for is in.')).toBeVisible();
      await page.getByRole('button', { name: 'Delete w2.pdf', exact: true }).click();
      const confirm = page.getByRole('dialog', { name: 'Delete w2.pdf?' });
      await expect(confirm.getByText('This is the file for “W-2”. Deleting it asks the client for it again.')).toBeVisible();
      await checkPage(page, '13-staff-deleting-a-copy', false);
      await confirm.getByRole('button', { name: 'Delete file' }).click();
      // The page behind can't be used until the confirmation has finished closing.
      await expect(page.locator('#root')).not.toHaveAttribute('inert');
      const another = page.getByRole('button', { name: 'We have it in another file' });
      await expect(another).toBeVisible();
      await expect(page.getByText('Waiting for 1 of 1 document.')).toBeVisible();
      if (mobile) await expectTouchTarget(another);
      await another.scrollIntoViewIfNeeded();
      await checkPage(page, '14-staff-deleted-a-copy', false);
      await another.press('Enter');
      const mark = page.getByRole('dialog', { name: 'Mark “W-2” received' });
      await expect(mark.getByLabel('Which file?').locator('option:checked')).toHaveText(/^w2-again\.pdf/);
      await mark.getByRole('button', { name: 'Mark received' }).press('Enter');
      const done = page.getByText('“W-2” is marked received.');
      await expect(done).toBeInViewport();
      await expect(page.locator('#tax-request-301')).toBeFocused();
      await expect(page.getByText('Everything you asked for is in.')).toBeVisible();
      await expect(page.getByText(/is back on the client’s list/)).toHaveCount(0);
    });

    test('a file with a virus puts the request back, in plain words', async ({ page }) => {
      const firm = new SampleFirm();
      firm.verdict = 'infected';
      firm.add('1099-INT', '1099_int');
      await firm.openPortal(page, '/returns/71?profile=11');
      await page.getByRole('button', { name: 'Send this: 1099-INT' }).press('Enter');
      const form = page.getByRole('form', { name: 'Send “1099-INT”' });
      await expect(form.getByRole('button', { name: 'Choose a file' }).first()).toBeFocused();
      await form.locator('input[type=file]').first().setInputFiles({ name: 'interest-form.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') });
      await form.getByRole('button', { name: 'Send document' }).press('Enter');
      await expect(page.getByText(ALL_DONE)).toBeVisible();
      await expect(page.getByText('The file you sent has a virus in it, so we can’t open it. Please send a clean copy.')).toBeVisible({ timeout: 20_000 });
      await expect(page.getByText(ALL_DONE)).toHaveCount(0);
      await expect(page.getByText(/^Thanks, we got/)).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Send this: 1099-INT' })).toBeVisible();
      await checkPage(page, '10-client-file-refused');
    });

    test('staff take the last thing off while the client is sending it', async ({ page }) => {
      const firm = new SampleFirm();
      const item = firm.add('1099-INT', '1099_int');
      firm.duringUpload = () => { item.status = 'cancelled'; };
      await firm.openPortal(page, '/returns/71?profile=11');
      await page.getByRole('button', { name: 'Send this: 1099-INT' }).click();
      const form = page.getByRole('form', { name: 'Send “1099-INT”' });
      await form.locator('input[type=file]').first().setInputFiles({ name: 'interest-form.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') });
      await form.getByRole('button', { name: 'Send document' }).click();
      const explained = page.getByText('Your file was sent. Your tax preparer no longer needs “1099-INT”, so there’s nothing more to do for it.');
      await expect(page.getByRole('list', { name: 'Documents we asked for' })).toHaveCount(0);
      await expect(explained).toBeVisible();
      await expect(page.locator('#portal-request-message')).toBeFocused();
      await expect(page.getByText('interest-form.pdf')).toBeVisible();
      await expect(page.getByText(/Upload the documents your tax preparer asked for/)).toHaveCount(0);
      await checkPage(page, '12-client-cancelled-while-sending');
    });

    test('a view-only link sees the list but can’t send, and a client can choose fewer emails', async ({ page, context }) => {
      const firm = new SampleFirm();
      firm.add('1099-INT', '1099_int');
      const settings = await context.newPage();
      await firm.openPortal(settings, '/settings');
      await settings.getByRole('radio', { name: /Only when I need to do something/ }).check();
      await checkPage(settings, '11-client-email-choice');
      await settings.getByRole('button', { name: 'Save' }).click();
      await expect(settings.getByText('Saved.')).toBeVisible();
      expect(firm.preference).toBe('action_needed');

      firm.viewOnly = true;
      await firm.openPortal(page, '/returns/71?profile=11');
      await expect(page.getByText('1 thing is still needed from the taxpayer.')).toBeVisible();
      await expect(page.getByRole('list', { name: 'Documents we asked for' }).getByText('1099-INT')).toBeVisible();
      await expect(page.getByRole('button', { name: /^Send/ })).toHaveCount(0);
      await checkPage(page);
    });
  });
}
