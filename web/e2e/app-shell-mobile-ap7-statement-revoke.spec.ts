import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type { StatementLinkSummary, StatementsHelp, WorkerStatements } from '../src/services/timekeeping-statements';

// AP-7: staff turn off an active emailed pay stub link from the worker's
// chooser, with a reason. Phone (390px) and desktop (1280px), every API call
// mocked with made-up people. The page stays blind: no pay, address, link or
// token anywhere on it.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/ap7-statement-revoke/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/ap7-statement-revoke';

const HELP: StatementsHelp = {
  scope: 'company',
  review_groups_assigned: true,
  open_request_count: 0,
  requests: [],
  workers: [
    { employee_id: '5', full_name: 'Ana Cruz', email_on_file: true, open_request_id: null },
    { employee_id: '7', full_name: 'Kai Reyes', email_on_file: true, open_request_id: null },
  ],
  limits: { link_hours: 72, uses_per_link: 3, sends_per_worker_per_day: 10, sends_per_statement_per_day: 3 },
};

const link = (id: string, payDate: string, state: StatementLinkSummary['state'], extra: Partial<StatementLinkSummary> = {}): StatementLinkSummary => ({
  id, statement_id: `50${id}`, pay_date: payDate, period_start: null, period_end: null, origin: 'staff',
  email_status: 'captured', state, sent_at: '2026-12-07T23:00:00Z', expires_at: '2026-12-10T23:00:00Z', max_uses: 3, uses_left: 3,
  ...extra,
});

const KAI: WorkerStatements = {
  worker: HELP.workers[1],
  sends_left_today: 9,
  statements: [
    { id: '501', pay_date: '2026-11-27', period_start: '2026-11-08', period_end: '2026-11-21', sent_today: 1, sent_total: 1, can_send: true },
    { id: '500', pay_date: '2026-11-13', period_start: '2026-10-25', period_end: '2026-11-07', sent_today: 0, sent_total: 0, can_send: true },
  ],
  recent_links: [
    link('88', '2026-11-27', 'active'),
    link('87', '2026-11-13', 'expired', { sent_at: '2026-11-15T01:00:00Z' }),
    link('86', '2026-11-13', 'used_up', { origin: 'self', uses_left: 0, sent_at: '2026-11-14T02:30:00Z' }),
  ],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

async function expectBlind(page: Page): Promise<void> {
  const text = await page.locator('body').innerText();
  expect(text).not.toMatch(/\$\s?\d|@|https?:|token|net pay|gross/i);
}

for (const viewport of VIEWPORTS) {
  test.describe(`AP-7 pay stub link revoke at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('turns off an active link with a reason and shows it as turned off at once', async ({ page }) => {
      const revokes: unknown[] = [];
      await mockPhoneLayoutApi(page);
      await page.route('**/api/v1/admin/timekeeping_statements', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify(HELP) }));
      await page.route('**/api/v1/admin/timekeeping_statements/workers/7', (route) =>
        route.fulfill({ contentType: 'application/json', body: JSON.stringify(KAI) }));
      await page.route('**/api/v1/admin/timekeeping_statements/links/88/revoke', (route) => {
        revokes.push(route.request().postDataJSON());
        return route.fulfill({ contentType: 'application/json', body: JSON.stringify({ link: { ...KAI.recent_links[0], state: 'revoked' } }) });
      });

      await page.goto('/companies/1/timekeeping-pay-stubs');
      await expect(page.getByRole('heading', { level: 1, name: 'Pay stub requests' })).toBeVisible();
      await page.getByRole('button', { name: 'Choose a pay stub for Kai Reyes' }).click();

      const dialog = page.getByRole('dialog');
      const links = dialog.getByRole('list', { name: 'Recent links' });
      await expect(links.getByText('Active')).toBeVisible();
      await expect(links.getByText('Expired')).toBeVisible();
      await expect(links.getByText('Used up')).toBeVisible();
      await expect(links.getByRole('button', { name: /Turn off this link for/ })).toHaveCount(1);
      const revokeButton = links.getByRole('button', { name: 'Turn off this link for Nov 27, 2026' });
      await revokeButton.scrollIntoViewIfNeeded();
      if (viewport.width === 390) expect((await revokeButton.boundingBox())?.height ?? 0).toBeGreaterThanOrEqual(44);
      await expectNoSidewaysScroll(page);
      await expectBlind(page);
      await capture(page, '01-recent-links-active', viewport.width);

      await revokeButton.click();
      const reason = dialog.getByLabel('Why turn it off?');
      await expect(reason).toBeVisible();
      await dialog.getByRole('button', { name: 'Turn off this link' }).click();
      await expect(dialog.getByText("Say why you're turning off this link.")).toBeVisible();
      expect(revokes).toHaveLength(0);
      await reason.fill('Sent to the wrong worker');
      if (viewport.width === 390) {
        for (const name of ['Keep link', 'Turn off this link']) {
          expect((await dialog.getByRole('button', { name }).boundingBox())?.height ?? 0).toBeGreaterThanOrEqual(44);
        }
      }
      await dialog.getByRole('button', { name: 'Turn off this link' }).scrollIntoViewIfNeeded();
      await expectNoSidewaysScroll(page);
      await capture(page, '02-revoke-reason-form', viewport.width);

      await dialog.getByRole('button', { name: 'Turn off this link' }).click();
      await expect(links.getByText('Turned off', { exact: true })).toBeVisible();
      expect(revokes).toEqual([{ reason: 'Sent to the wrong worker' }]);
      await expect(links.getByRole('button', { name: /Turn off this link/ })).toHaveCount(0);
      await expect(dialog.getByText('Turned off the Nov 27, 2026 link for Kai Reyes. It no longer opens.')).toBeVisible();
      await links.getByText('Turned off', { exact: true }).scrollIntoViewIfNeeded();
      await expectNoSidewaysScroll(page);
      await expectBlind(page);
      await capture(page, '03-link-revoked', viewport.width);
    });
  });
}
