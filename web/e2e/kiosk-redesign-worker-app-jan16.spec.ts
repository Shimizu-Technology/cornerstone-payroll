// The time clock for Jan 16 (round 1, N1 and N2): "Email it to me" says what is sent, where and
// when without ever showing an address on the shared screen; a half-typed PIN that clears itself
// says so; and Undo stays as long as the tablet offers it. Every name here is made up
// (kiosk-redesign-fixtures.ts). Set E2E_SCREENSHOT_DIR to save screenshots.
import { expect, test, type Page } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, signIn, step, tap, useKioskContext } from './kiosk-redesign-fixtures';

const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
// E2E_BEFORE=1 only takes the screenshots, for the screens as they were on main.
const before = process.env.E2E_BEFORE === '1';
const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1280x720', width: 1280, height: 720, tag: '@kiosk-tablet' },
] as const;

async function shot(page: Page, size: string, name: string, { wait = true } = {}): Promise<void> {
  // settle() moves the fake clock on: skip it where the next tap must land at this moment.
  if (wait) await settle(page);
  if (!screenshotDir) return;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-kiosk-${size}-${name}.png` });
}

for (const size of SIZES) {
  test.describe(`Time clock for Jan 16 at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    test('"Email it to me" says what is sent, where and when, and never shows an address', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page);
      state.worker = { ...state.worker, pay_stub_requests: true } as typeof state.worker;
      let requests = 0;
      await page.route('**/api/v1/kiosk/statement_requests', (route) => {
        requests += 1;
        return route.fulfill({ status: 201, contentType: 'application/json', body: JSON.stringify({ status: 'requested', message: 'Your request was sent to the office.' }) });
      });
      await signIn(page);
      await screenIs(page, 'worker');
      const button = page.locator('[data-kiosk-action="payStub"]');
      await expect(button).toContainText('Email it to me');
      await step(page, '[data-kiosk-action="payStub"]');
      const notice = page.locator('[data-kiosk-notice]');
      await expect(notice).toContainText('Your request was sent to the office.');
      if (before) return shot(page, size.name, 'jan16-01-pay-stub-sent');
      await expect(notice).toContainText('a link to your latest pay stub');
      await expect(notice).toContainText('the email they have for you');
      await expect(notice).toContainText('not right away');
      await expect(notice).toContainText('No email? Ask the office.');
      await expect(page.locator('main')).not.toContainText('@');
      expect(requests).toBe(1);
      await shot(page, size.name, 'jan16-01-pay-stub-sent');
      expect(errors).toEqual([]);
    });

    test('says a half-typed PIN was cleared, and why', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page);
      await screenIs(page, 'idle');
      await advance(page, 1_100);
      await page.keyboard.type('24');
      await expect(page.locator('[data-dot="on"]')).toHaveCount(2);
      await advance(page, 10_500);
      await expect(page.locator('[data-dot="on"]')).toHaveCount(0);
      if (before) return shot(page, size.name, 'jan16-02-partial-cleared');
      await expect(page.locator('main')).toContainText('Your number was cleared.');
      await expect(page.locator('main')).toContainText('so no one else sees it. Type it again.');
      await shot(page, size.name, 'jan16-02-partial-cleared');
      expect(errors).toEqual([]);
    });

    test('keeps the success screen and Undo up together, and an Undo near the end still lands', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'working' });
      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, '[data-kiosk-action="clockOut"]');
      await page.getByRole('button', { name: 'Undo' }).waitFor();
      // Past the old 10 s close: still on the success screen, Undo still there, 12 s from the recorded punch.
      await advance(page, 10_500);
      if (before) return shot(page, size.name, 'jan16-03-undo-still-offered', { wait: false });
      await expect(page.getByRole('button', { name: 'Undo' })).toBeVisible();
      await shot(page, size.name, 'jan16-03-undo-still-offered', { wait: false });
      await tap(page, '[data-kiosk-undo]');
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-notice]')).toContainText('Undone. Your clock-out was taken back.');
      expect(errors).toEqual([]);
    });
  });
}
