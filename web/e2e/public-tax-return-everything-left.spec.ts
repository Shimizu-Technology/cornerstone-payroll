import { expect, test, type Page } from '@playwright/test';
import { SampleFirm } from './helpers/tax-document-requests-mock';

// One return with a document still needed, a signature asked for and an unpaid
// bill, at 390px and 1280px: staff show the return and its bill, and the client
// is told all three things, and never that they are finished before they are.
// Every person, firm, file and amount is made up. E2E_SCREENSHOT_DIR saves pictures.

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 900 }, mobile: false },
] as const;
const NOTHING = /Nothing for you to do right now\.$/;

async function checkPage(page: Page, name: string): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
  const dir = process.env.E2E_SCREENSHOT_DIR;
  if (!dir) return;
  await page.waitForTimeout(350);
  await page.screenshot({ path: `${dir}/after-${widths.inner}-${name}.png`, fullPage: true, animations: 'disabled' });
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`A return with a document, a signature and a bill left, at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('staff show it, and the client sees all three until each is done', async ({ page, context }) => {
      const firm = new SampleFirm();
      Object.assign(firm, { returnShown: false, billShown: false, signature: 'requested', fee: 15_000 });
      firm.add('1099-INT', '1099_int', { note: 'The one from Sample Bank' });

      // The list first: showing the return says it doesn't show the bill.
      await firm.openStaff(page, '/tax/returns/71/documents');
      await expect(page.getByText('Waiting for 1 of 1 document.')).toBeVisible();
      await expect(page.getByText(/The client can’t see this list yet\..*It doesn’t show a bill\./)).toBeVisible();
      await checkPage(page, 'all-left-staff-documents');
      await page.getByRole('button', { name: 'Show this return to the client' }).click();
      await expect(page.getByRole('button', { name: 'Show this return to the client' })).toHaveCount(0);
      expect([firm.returnShown, firm.billShown]).toEqual([true, false]);

      const client = await context.newPage();
      await firm.openPortal(client, '/returns/71?profile=11');
      await expect(client.getByRole('heading', { level: 1, name: 'We need one paper from you' })).toBeVisible();
      await expect(client.getByText('We can start once it’s here. We also need your signature.')).toBeVisible();
      await expect(client.getByRole('heading', { name: 'Your bill' })).toHaveCount(0);

      // Then the bill, from the same kind of box.
      await page.goto('/tax/returns/71/fees');
      const sharing = page.getByRole('region', { name: 'What the client sees' });
      await expect(sharing.getByText(/The client can’t see this bill yet\./)).toBeVisible();
      await checkPage(page, 'all-left-staff-bill');
      await sharing.getByRole('button', { name: 'Show this bill to the client' }).click();
      await expect(sharing.getByText('The client sees “Your bill” on this return in their portal.')).toBeVisible();
      await page.goto('/tax/returns/71');
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await checkPage(page, 'all-left-staff-overview');

      await firm.openPortal(client, '/returns?all=1');
      await expect(client.getByRole('link', { name: /We need one paper from you/ })).toBeVisible();
      await expect(client.getByText('You owe Sample Tax Firm $150.00')).toBeVisible();
      await expect(client.getByText(NOTHING)).toHaveCount(0);
      await checkPage(client, 'all-left-client-returns');
      await client.getByRole('link', { name: /2026 tax return/ }).click();
      await expect(client.getByRole('heading', { level: 1, name: 'We need one paper from you' })).toBeVisible();
      await expect(client.getByText('We can start once it’s here. We also need your signature.')).toBeVisible();
      await expect(client.getByRole('region', { name: 'Your bill' }).getByText('$150.00', { exact: true })).toBeVisible();
      await expect(client.getByText(NOTHING)).toHaveCount(0);
      await checkPage(client, 'all-left-client-return');

      // The paper in: that part is done, and the page still says what is left.
      const form = client.getByRole('form', { name: 'Send 1099-INT' });
      await form.locator('input[type=file]').setInputFiles({ name: 'interest-form.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 sample') });
      await form.getByRole('button', { name: 'Send it' }).click();
      await expect(client.getByRole('heading', { level: 1, name: 'We need your signature' })).toBeVisible();
      await expect(client.getByRole('region', { name: 'Your bill' }).getByText('$150.00', { exact: true })).toBeVisible();
      await expect(client.getByText(NOTHING)).toHaveCount(0);
      await checkPage(client, 'all-left-client-document-sent');

      // Signed: the bill is all that is left, and the page says so.
      Object.assign(firm, { signature: 'signed' });
      await client.reload();
      await expect(client.getByText(/Your bill is below\. Nothing else for you to do right now\.$/)).toBeVisible();

      // Paid too: only now is there nothing to do.
      Object.assign(firm, { paid: 15_000 });
      await client.reload();
      await expect(client.getByText(NOTHING)).toBeVisible();
      await expect(client.getByText(/You owe|need your signature/)).toHaveCount(0);
    });
  });
}
