import { expect, test, type Locator, type Page } from '@playwright/test';
import { ReturnDesk } from './helpers/tax-return-page-mock';
import { CONSENT_TEXT, PORTAL_HOST, TaxPages } from './helpers/tax-pages-mock';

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
    test('client-sharing-view-only', async ({ page }) => {
      const state = new TaxPages();
      state.relationship = 'authorized_representative';
      state.signed = { recipient_name: 'Tomas Demo' };
      await state.open(page, online('/consents'));
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await shot(page, 'client-sharing-view-only');
    });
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
      const choice = page.getByRole('option', { name: /Mina Example/ });
      await expect(choice).toBeVisible();
      const before = await top(below);
      await choice.click();
      await expect(choice).toBeHidden();
      expect(await top(below)).toBe(before);
    });

    test('choosing a client in the new return form moves nothing below it', async ({ page }) => {
      await new TaxPages().open(page, '/tax/returns?new=return');
      const form = page.getByRole('dialog', { name: 'New return' });
      await form.getByRole('radio', { name: 'A client we have' }).click();
      const below = form.getByLabel('Tax year');
      await form.getByLabel('Client', { exact: true }).click();
      const choice = page.getByRole('option', { name: /Peter Sample/ });
      await expect(choice).toBeVisible();
      const before = await top(below);
      await choice.click();
      await expect(choice).toBeHidden();
      expect(await top(below)).toBe(before);
    });
  });

  test.describe(`What the Tax pages say and do, ${name}`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });
    const fits = async (page: Page) => expect(await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)).toBe(0);
    const y = async (box: Locator) => (await box.boundingBox())?.y ?? -1;

    test('a client sees who can see their taxes first, and shares from one button with the signature right after the form', async ({ page }) => {
      const state = new TaxPages();
      await state.open(page, online('/consents'));
      await expect(page.getByRole('heading', { level: 1, name: 'Sharing' })).toBeVisible();
      await expect(page.getByText('You (you)')).toHaveCount(0);
      expect(await y(page.getByRole('heading', { name: 'Who can see your taxes' }))).toBeLessThan(await y(page.getByRole('heading', { name: 'What you’ve signed' })));
      // Only the people who can open them now are in the first list.
      const people = (name: string) => page.getByRole('region', { name }).getByRole('listitem');
      await expect(people('Who can see your taxes')).toHaveCount(2);
      for (const [name, email] of [['Waiting. They can’t see anything yet', 'n***w@'], ['Invitations that ran out', 'l***e@']]) {
        await expect(people(name)).toHaveCount(1);
        await expect(people(name)).toContainText(email);
      }
      await expect(people('Access that ended')).toHaveCount(2);
      await expect(page.getByText('undefined')).toHaveCount(0);
      await fits(page);

      await page.getByRole('link', { name: 'Share with someone' }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'Share with someone' })).toBeVisible();
      // The firm's own text, word for word.
      const text = page.getByTestId('consent-text');
      await expect(text).toBeVisible();
      expect(await text.evaluate((element) => element.textContent)).toBe(CONSENT_TEXT);
      const sign = page.getByLabel('Type your full name to sign');
      expect(await y(page.getByLabel('Their full name'))).toBeLessThan(await y(text));
      expect(await y(text)).toBeLessThan(await y(sign));
      await fits(page);
      await page.getByLabel('Their full name').fill('Tomas Demo');
      await page.getByLabel('Their email').fill('tomas.demo@example.test');
      await page.getByLabel('How are they related to you?').selectOption({ index: 1 });
      await sign.fill('Rosa Demo');
      await page.getByRole('checkbox').check();
      await page.getByRole('button', { name: 'Sign consent' }).click();
      await expect.poll(() => state.signed).toMatchObject({ recipient_name: 'Tomas Demo', template_sha256: 'a'.repeat(64) });
    });

    for (const relationship of ['spouse', 'authorized_representative']) {
      test(`a ${relationship.replace('_', ' ')} is told the list shows only them, and whose signatures they see`, async ({ page }) => {
        const state = new TaxPages();
        state.relationship = relationship;
        state.signed = { recipient_name: 'Tomas Demo' };
        await state.open(page, online('/consents'));
        await expect(page.getByText(/^This shows only you\. Other people may see these taxes too/)).toBeVisible();
        await expect(page.getByText(/Who can see (your|these) taxes/)).toHaveCount(0);
        await expect(page.getByText(/you’ve signed/i)).toHaveCount(0);
        await expect(page.getByRole('region', { name: 'What was signed for these taxes' }).getByRole('listitem')).toContainText('Signed by Rosa Demo');
        await fits(page);
      });
    }

    test('a client’s settings say when emails aren’t on, and only then', async ({ page }) => {
      const state = new TaxPages();
      await state.open(page, online('/settings'));
      await expect(page.getByText('Emails aren’t on yet.', { exact: false })).toBeVisible();
      state.emailsOnHold = false;
      await page.reload();
      await expect(page.getByRole('radio', { name: /^Email me/ })).toBeVisible();
      await expect(page.getByText('Emails aren’t on yet.', { exact: false })).toHaveCount(0);
    });

    test('Home leads to the returns due in 30 days, and a filed one shows the day it was filed', async ({ page }) => {
      await new TaxPages().open(page, '/tax');
      await page.getByRole('link', { name: '2 due in 30 days' }).click();
      await expect(page).toHaveURL(/due=month/);
      const chips = page.getByRole('group', { name: 'Which returns to show' });
      const chip = chips.getByRole('button', { name: 'Due in 30 days 2' });
      await expect(chip).toHaveAttribute('aria-pressed', 'true');
      // One line, whatever the width.
      expect(await chips.evaluate((row) => new Set(Array.from(row.children).map((child) => { const box = child.getBoundingClientRect(); return Math.round(box.top + box.height / 2); })).size)).toBe(1);
      const rows = mobile ? page.getByRole('list', { name: 'Returns' }).getByRole('listitem') : page.getByRole('table', { name: 'Returns' }).locator('tbody tr');
      await expect(rows).toHaveCount(2);
      await chips.getByRole('button', { name: /^All open/ }).click();
      await expect(rows.filter({ hasText: 'Mina Example' })).toContainText('Filed Feb 3, 2026');
      await expect(rows.filter({ hasText: 'Mina Example' })).not.toContainText('Late');
      await fits(page);
    });

    test('a letter with no date is saved without one, never with a date filled in', async ({ page }) => {
      const state = new TaxPages();
      await state.open(page, '/tax/letters?new=1');
      const form = page.getByRole('dialog', { name: 'Log a letter' });
      await form.getByLabel('Client', { exact: true }).click();
      await page.getByRole('option', { name: /Rosa Demo/ }).click();
      await form.getByLabel('What the letter is about').fill('A question about wages');
      await form.getByRole('button', { name: 'Log the letter' }).click();
      await expect(form.getByText('Choose who sent the letter.')).toBeVisible();
      const started = () => state.saved.filter((item) => item.path.endsWith('/returns/start'));
      expect(started()).toEqual([]);
      await form.getByLabel('Who sent it').selectOption({ label: 'IRS' });
      await form.getByRole('checkbox', { name: /No date on the letter/ }).check();
      await form.getByRole('button', { name: 'Log the letter' }).click();
      await expect.poll(() => started().length).toBe(1);
      expect(JSON.stringify(started()[0].body)).toContain('"due_on":null');
    });

    test('the two kinds of letters each lead to the other, only for someone who can open both', async ({ page }) => {
      const state = new TaxPages();
      await state.open(page, '/tax/letters');
      await expect(page.getByText('Find the answer-by date')).toBeVisible();
      await page.getByRole('main').getByRole('link', { name: 'Tax agency letters' }).click();
      await expect(page).toHaveURL(/\/app\/agency-notices/);
      await page.getByRole('main').getByRole('link', { name: /Letters/ }).first().click();
      await expect(page).toHaveURL(/\/tax\/letters/);

      state.payroll = false;
      await page.goto('/tax/letters');
      await expect(page.getByText('Find the answer-by date')).toBeVisible();
      await expect(page.getByRole('link', { name: 'Tax agency letters' })).toHaveCount(0);
    });

    test('a client’s record leads with the return to open', async ({ page }) => {
      await new TaxPages().open(page, '/tax/clients/1');
      await expect(page.getByText('Still missing:')).toBeVisible();
      const open = page.getByRole('link', { name: 'Open return' });
      await expect(open).toBeVisible();
      const more = page.getByRole('button', { name: 'More', exact: true });
      if (mobile) {
        // On a phone the other buttons wait under More, so the return is on the first screen.
        expect(await y(open)).toBeLessThan(viewport.height);
        await expect(page.getByRole('button', { name: 'Archive' })).toBeHidden();
        await more.click();
        for (const item of ['Hand over documents', 'Edit details', 'Archive']) await expect(page.getByRole('menuitem', { name: item })).toBeVisible();
        await page.keyboard.press('Escape');
      } else {
        await expect(more).toBeHidden();
      }
      await fits(page);
    });

    test('the bill says up front that there is no email, and that handing it over counts as giving it', async ({ page }) => {
      const desk = new ReturnDesk({ stageId: 7, approvedBy: 'Tina Flores', signature: 'signed', filing: 'filed_drt', filedAt: '2027-02-03T01:00:00Z', clientEmail: null });
      await desk.open(page);
      const line = page.getByText(/has no email, so a bill can’t be emailed\. Print it and hand it over, or add an email\./);
      await expect(line).toBeVisible();
      if (process.env.E2E_EVIDENCE_DIR) {
        await line.scrollIntoViewIfNeeded();
        await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/after-${viewport.width}-bill-no-email.png`, animations: 'disabled' });
      }
      await fits(page);
    });

    test('a return page on a phone folds the cards somebody seldom needs', async ({ page }) => {
      await new ReturnDesk({}).open(page);
      const history = page.getByRole('button', { name: /^(Show|Hide) History/i });
      if (mobile) {
        await expect(history).toHaveAttribute('aria-expanded', 'false');
        await expect(page.getByText(/^Moved to /)).toBeHidden();
        await history.click();
        await expect(page.getByText(/^Moved to /).first()).toBeVisible();
      } else {
        await expect(page.getByText(/^Moved to /).first()).toBeVisible();
      }
      await fits(page);
    });
  });
}
