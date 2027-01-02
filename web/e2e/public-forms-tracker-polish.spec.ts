import { expect, test, type Page } from '@playwright/test';

// The forms tracker rows QA flagged in the forms videos (Dec 23): a W-4 or W-9 link that is still
// open names Send again, and a signed W-4 waiting for review no longer reads "No W-4 ever received".
// Every call is mocked with fictional people. Set CAPTURE_EVIDENCE=1 to write
// docs/evidence/forms-tracker-polish-20261223/.
const EVIDENCE_DIR = '../docs/evidence/forms-tracker-polish-20261223';
const companyId = 7;
// OnboardingForms::Tracker::W4_OPEN_ACTION and W9_OPEN_ACTION.
const W4_OPEN = 'Waiting on them. Send again if they need a new link; the old one stops working.';
const W9_OPEN = 'Waiting on them. Send again from their employee page if they need a new link; the old one stops working. Or upload a paper W-9.';

const base = {
  form: 'w4', due_on: null, next_action: null, request_line: null, has_email: true, app_state: 'not_invited', no_email: false,
  never_received: false, redo_needed: false, send_block: null, open_request_on: null, default_selected: false,
  wording: 'please_complete', search: null, w4_route: 'link', awaiting_worker: false, review_id: null,
};
const rows = [
  { ...base, employee_id: 1, name: 'Avery Synthetic', status: 'missing', status_label: 'Missing', masked_email: 'a••••@example.test',
    never_received: true, next_action: W4_OPEN, request_line: 'W-4 link sent Dec 21', open_request_on: '2026-12-21', awaiting_worker: true },
  { ...base, employee_id: 2, name: 'Blake Synthetic', status: 'missing', status_label: 'Missing', masked_email: 'b••••@example.test',
    next_action: 'Review the signed W-4', request_line: 'Signed, ready to review', send_block: 'Signed, ready to review', review_id: 41 },
  { ...base, employee_id: 5, name: 'Emery Synthetic Contractor', form: 'w9', status: 'missing_no_tin', status_label: 'Missing — no TIN',
    masked_email: 'e••••@example.test', wording: 'w9_required', w4_route: null, next_action: W9_OPEN, request_line: 'W-9 link sent Dec 21',
    open_request_on: '2026-12-21', awaiting_worker: true },
];

async function mockApi(page: Page) {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 9, role: 'client', client_access_level: 'manager', name: 'Restaurant Owner', company_id: companyId,
        organization_id: 1, organization_name: 'Synthetic Payroll Partners', assigned_company_ids: [companyId], capabilities: [] } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', organization_id: 1,
        organization_name: 'Synthetic Payroll Partners' }], current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith(`/forms_tracker/${companyId}`)) {
      body = { data: {
        company_id: companyId, rows,
        counts: { w4: 2, w9: 1, missing: 3, no_email: 0, never_received: 1, never_received_searched: 0, redo_needed: 0, open_request: 2,
          by_status: {} },
        setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: false, online_w4_open: true, w4_link_enabled: true,
        w4_form_year: 2027, max_batch_size: 50, daily_remaining: 200, daily_remaining_w9: 200, w9_unavailable: null,
        permissions: { view_only: false, can_send: true, can_send_w9: true, can_record_search: true, can_change_setting: true,
          can_print_codes: false, staff: false },
      } };
    }
    await route.fulfill({ json: body });
  });
}

for (const width of [390, 1280]) {
  test(`the forms tracker names Send again for an open link and an honest status for a signed W-4 at ${width}px`, async ({ page }) => {
    // Tall enough that the sticky send bar sits below the rows in the capture.
    await page.setViewportSize({ width, height: width < 600 ? 1500 : 1100 });
    await mockApi(page);
    await page.goto(`/companies/${companyId}/employees/forms`);
    await expect(page.getByRole('heading', { name: 'W-4 and W-9 tracker' })).toBeVisible();

    const list = page.getByTestId('forms-row');
    await expect(list).toHaveCount(3);
    const avery = list.filter({ hasText: 'Avery Synthetic' });
    await expect(avery.getByText(W4_OPEN)).toBeVisible();
    await expect(avery.getByRole('button', { name: 'Send again' })).toBeVisible();
    await expect(avery).not.toContainText('print a code');

    const blake = list.filter({ hasText: 'Blake Synthetic' });
    // A client manager who can't open the review reads that staff have it.
    await expect(blake.getByText('Signed, waiting for review')).toBeVisible();
    await expect(blake).not.toContainText('Signed, ready to review');
    await expect(blake).not.toContainText('No W-4 ever received');

    const emery = list.filter({ hasText: 'Emery Synthetic Contractor' });
    await expect(emery.getByText(W9_OPEN)).toBeVisible();

    if (process.env.CAPTURE_EVIDENCE === '1') {
      await list.first().scrollIntoViewIfNeeded();
      await page.waitForTimeout(400);
      await page.locator('ul:has([data-testid="forms-row"])').screenshot({ path: `${EVIDENCE_DIR}/${width}-tracker-rows.png` });
    }

    // A selection hidden by the current tab: the bar says so and offers Show all.
    await page.getByLabel('Select Avery Synthetic for a W-4 invite').check();
    await page.getByTestId('forms-filter-chips').getByRole('button', { name: /^Ready to review/ }).click();
    await expect(list).toHaveCount(1);
    const hidden = page.getByTestId('hidden-selected-count');
    await expect(hidden).toContainText('It isn’t shown in this view.');
    if (process.env.CAPTURE_EVIDENCE === '1') {
      await page.waitForTimeout(400);
      await page.locator('div.sticky:has([data-testid="hidden-selected-count"])').screenshot({ path: `${EVIDENCE_DIR}/${width}-tracker-hidden-selection.png` });
    }
    await hidden.getByRole('button', { name: 'Show all' }).click();
    await expect(list).toHaveCount(3);
    await expect(hidden).toHaveCount(0);
  });
}
