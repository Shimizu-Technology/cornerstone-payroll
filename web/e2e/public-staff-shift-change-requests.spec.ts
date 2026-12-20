import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// AP-6: the reviewer's change-request panel in Shift Review at 390px and
// 1280px. Every call is mocked with fictional data. Set E2E_SCREENSHOT_DIR
// to save screenshots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

const request = {
  id: '55', shift_id: '1', employee_id: '21', worker_name: 'Ana Cruz', status: 'pending',
  reason: 'Clocked out late, left at 4:30',
  original: { clocked_in_at: '2026-12-04T23:00:00Z', clocked_out_at: '2026-12-05T07:00:00Z', unpaid_break_seconds: 1800 },
  requested_clocked_in_at: '2026-12-04T23:00:00Z', requested_clocked_out_at: '2026-12-05T06:30:00Z',
  requested_unpaid_break_seconds: 1800, requested_at: '2026-12-06T23:00:00Z',
  decided_at: null, decided_by_name: null, decision_reason: null,
  source_revision: { correction_revision: 0, decision_number: 0, revision_token: 'tok-1' },
};

async function mockChangeRequests(page: Page, canDecide: boolean): Promise<string[]> {
  const posts: string[] = [];
  await page.route(/\/api\/v1\/(admin|client)\/timekeeping_shift_change_requests/, async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (route.request().method() === 'POST') {
      posts.push(path);
      return route.fulfill({ contentType: 'application/json', body: JSON.stringify({ change_request: { ...request, status: 'rejected' } }) });
    }
    return route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({ status: 'pending', can_decide: canDecide, requests: posts.length > 0 ? [] : [request] }),
    });
  });
  return posts;
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const fits = await page.evaluate(() => {
    const main = document.querySelector('main');
    return document.documentElement.scrollWidth <= window.innerWidth && (!main || main.scrollWidth <= main.clientWidth);
  });
  expect(fits).toBe(true);
}

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`shift change requests at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('staff see the request, and rejecting needs a reason', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      const posts = await mockChangeRequests(page, true);
      await page.goto('/companies/1/timekeeping-review');
      const panel = page.getByRole('list', { name: 'Change requests from workers' });
      await expect(panel).toContainText('Clocked out late, left at 4:30');
      for (const name of ['Approve change', 'Reject']) {
        const box = await panel.getByRole('button', { name, exact: true }).boundingBox();
        expect(box?.height ?? 0, name).toBeGreaterThanOrEqual(viewport.width < 640 ? 44 : 36);
      }
      await expectNoSidewaysScroll(page);
      await panel.scrollIntoViewIfNeeded();
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${viewport.width}-review-01-change-request.png` });

      await panel.getByRole('button', { name: 'Reject', exact: true }).click();
      await panel.getByRole('textbox').fill('Door log shows 5:00 PM');
      await expectNoSidewaysScroll(page);
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${viewport.width}-review-02-reject-form.png` });
      await panel.getByRole('button', { name: 'Reject change' }).click();
      await expect(page.getByText('Change not approved. The shift stays as recorded.')).toBeVisible();
      expect(posts).toEqual(['/api/v1/admin/timekeeping_shift_change_requests/55/reject']);
    });

    test('a client viewer sees the request without decision buttons', async ({ page }) => {
      await mockPhoneLayoutApi(page, true);
      await mockChangeRequests(page, false);
      await page.goto('/companies/1/timekeeping-review');
      const panel = page.getByRole('list', { name: 'Change requests from workers' });
      await expect(panel).toContainText('Ana Cruz');
      await expect(panel.getByRole('button')).toHaveCount(0);
      await expectNoSidewaysScroll(page);
    });
  });
}
