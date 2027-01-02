import { expect, test, type Locator, type Page } from '@playwright/test';
import { ReturnDesk } from './helpers/tax-return-page-mock';
import { PORTAL_HOST, TaxPages } from './helpers/tax-pages-mock';

// The Tax pages made easier (p2.107), on a phone and on a laptop. Every person,
// firm and amount is made up. E2E_EVIDENCE_DIR saves pictures; E2E_PICTURE
// names them (before or after).

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'laptop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;
const online = (path: string) => `${path}?profile=11&portalHost=${PORTAL_HOST}`;

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Pictures, ${name}`, () => {
    test.skip(!process.env.E2E_EVIDENCE_DIR, 'Only when making pictures for a pull request');
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });

    const shot = async (page: Page, title: string, whole = true) => {
      await page.waitForTimeout(500);
      if (whole && !mobile) {
        await page.setViewportSize({ width: viewport.width, height: 1400 });
        await page.waitForTimeout(500);
      }
      await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/${process.env.E2E_PICTURE ?? 'after'}-${viewport.width}-${title}.png`, fullPage: whole, animations: 'disabled' });
    };
    const PAGES: [string, string, RegExp?][] = [
      ['client-sharing', online('/consents')], ['client-share-form', online('/consents/sign/portal_third_party_access')], ['client-return', online('/returns/71')],
      ['client-email-settings', online('/settings')], ['tax-client', '/tax/clients/1'], ['tax-client-returns', '/tax/clients/1/returns'], ['tax-client-access', '/tax/clients/1/portal'],
      ['tax-clients', '/tax/clients'], ['tax-home', '/tax'], ['tax-returns', '/tax/returns'], ['tax-letters', '/tax/letters'], ['tax-letters-answered', '/tax/letters?tab=answered'],
      ['payroll-letters', '/app/agency-notices'],
    ];
    for (const [title, path] of PAGES) {
      test(title, async ({ page }) => {
        await new TaxPages().open(page, path);
        await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
        await shot(page, title);
      });
    }
    for (const [title, path] of [['new-client', '/tax/clients?new=1'], ['new-return', '/tax/returns?new=return'], ['new-letter', '/tax/letters?new=1']]) {
      test(title, async ({ page }) => {
        await new TaxPages().open(page, path);
        await expect(page.getByRole('dialog')).toBeVisible();
        await shot(page, title, false);
      });
    }
    test('return pages', async ({ page }) => {
      const review = new ReturnDesk({ me: 'tina', stageId: 4, reviewer: 'tina' });
      await review.open(page);
      await expect(page.getByRole('heading', { name: 'Ready for your review' })).toBeVisible();
      await shot(page, 'return-in-review');
      await page.setViewportSize(viewport);
      const filed = new ReturnDesk({ stageId: 7, approvedBy: 'Tina Flores', signature: 'signed', filing: 'filed_drt', filedAt: '2027-02-03T01:00:00Z', due: '2027-02-10' });
      filed.addFile('sample-w2.pdf', 'w2');
      await filed.open(page);
      await expect(page.getByRole('heading', { name: /Ready for pickup/ })).toBeVisible();
      await shot(page, 'return-filed');
    });
    test('letter page', async ({ page }) => {
      const letter = new ReturnDesk({ letter: true, due: null, fee: 0 });
      letter.addFile('sample-letter.pdf', 'tax_notice');
      await letter.open(page);
      await expect(page.getByRole('heading', { name: 'Answer the letter' })).toBeVisible();
      await shot(page, 'letter-page');
    });
  });

  test.describe(`The boxes of a form stay where they are, ${name}`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });
    const top = async (box: Locator) => Math.round((await box.boundingBox())?.y ?? -1);

    test('choosing the client in the letter form moves nothing below it', async ({ page }) => {
      await new TaxPages().open(page, '/tax/letters?new=1');
      const form = page.getByRole('dialog', { name: 'Log a letter' });
      const below = form.getByLabel('What the letter is about');
      await form.getByLabel('Client', { exact: true }).click();
      const choice = form.getByRole('button', { name: /Mina Example/ });
      await expect(choice).toBeVisible();
      const before = await top(below);
      await choice.click();
      await expect(choice).toBeHidden();
      expect(await top(below)).toBe(before);
    });
  });
}
