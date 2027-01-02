import { expect, test, type Page } from '@playwright/test';

// A client manager selects contractors on the forms tracker and sends W-9 invites to all of them at
// once: the review lists masked addresses and who is left out and why, and nothing starts until the
// manager confirms the addresses. Every call is mocked with fictional people. Set CAPTURE_EVIDENCE=1
// to write docs/evidence/pr-bulk-w9-send/.
const EVIDENCE_DIR = '../docs/evidence/pr-bulk-w9-send';
const companyId = 7;

const base = {
  form: 'w9', due_on: null, request_line: null, has_email: true, app_state: 'not_invited', no_email: false,
  never_received: false, redo_needed: false, send_block: null, open_request_on: null, default_selected: true,
  wording: 'w9_required', search: null, awaiting_worker: false, review_id: null,
};
const rows = [
  { ...base, employee_id: 21, name: 'Emery Synthetic Contractor', status: 'missing_no_tin', status_label: 'Missing — no TIN',
    next_action: 'Send a W-9 invite, or upload a paper W-9. Blocks 1099s.', masked_email: 'e••••@example.test' },
  { ...base, employee_id: 22, name: 'Finley Synthetic Contractor', status: 'missing_tin_on_file', status_label: 'Missing — TIN on file',
    next_action: 'Send a W-9 invite, or upload a paper W-9.', masked_email: 'f••••@example.test' },
  { ...base, employee_id: 23, name: 'Harper Synthetic Contractor With A Long Business Name', status: 'out_of_date', status_label: 'Out of date',
    next_action: 'Send a W-9 invite, or upload a paper W-9.', masked_email: 'h••••@example.test' },
  { ...base, employee_id: 24, name: 'Indigo Synthetic Contractor', status: 'missing_no_tin', status_label: 'Missing — no TIN',
    next_action: 'Upload a paper W-9. Blocks 1099s.', has_email: false, masked_email: null, no_email: true,
    send_block: 'Add email first', default_selected: false },
  { ...base, employee_id: 25, name: 'Jules Synthetic Contractor', status: 'signed_electronically', status_label: 'Signed electronically',
    next_action: null, send_block: 'W-9 already on file', default_selected: false, masked_email: 'j••••@example.test' },
  { ...base, form: 'w4', employee_id: 1, name: 'Avery Synthetic', status: 'signed_in_app', status_label: 'Signed in the app',
    next_action: null, masked_email: 'a••••@example.test', wording: 'optional_update', default_selected: false },
];

async function mockApi(page: Page) {
  const calls: { previews: unknown[]; starts: unknown[] } = { previews: [], starts: [] };
  let started = false;
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    let status = 200;
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 9, role: 'client', client_access_level: 'manager', name: 'Synthetic Office Manager', company_id: companyId,
        organization_id: 1, organization_name: 'Synthetic Payroll Partners', assigned_company_ids: [companyId], capabilities: [] } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', organization_id: 1,
        organization_name: 'Synthetic Payroll Partners' }], current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith(`/forms_tracker/${companyId}/preview`)) {
      const json = request.postDataJSON() as { employee_ids: number[]; form_kind?: string };
      calls.previews.push(json);
      body = { data: {
        recipients: rows.filter((item) => json.employee_ids.includes(item.employee_id) && !item.send_block).map((item) => ({
          employee_id: item.employee_id, name: item.name, masked_email: item.masked_email, wording: 'w9_required', status_label: item.status_label,
        })),
        excluded: [{ employee_id: 26, name: 'Kai Synthetic Contractor', reason: 'W-9 link already sent Dec 20. Open request.' }],
        max_size: 50, daily_remaining: 200, form_kind: 'w9', email_confirmation_required: true, confirmation_key: 'c'.repeat(64),
      } };
    } else if (path.endsWith(`/forms_tracker/${companyId}/batches`) && request.method() === 'POST') {
      calls.starts.push(request.postDataJSON());
      started = true;
      status = 202;
      body = { data: { id: 5, form_kind: 'w9', status: 'running' } };
    } else if (path.endsWith(`/forms_tracker/${companyId}`)) {
      const shown = started
        ? rows.map((item) => (item.form === 'w9' && !item.send_block
          ? { ...item, request_line: 'Sending…', awaiting_worker: true, open_request_on: '2026-12-22', default_selected: false,
            next_action: 'Upload a paper W-9.' } : item))
        : rows;
      body = { data: {
        company_id: companyId, rows: shown,
        counts: { w4: 1, w9: 5, missing: 4, no_email: 1, never_received: 0, redo_needed: 0, open_request: started ? 3 : 0, by_status: {} },
        setting: { redo_all: false, redo_all_since: null },
        batch: started ? { id: 5, form_kind: 'w9', status: 'running', started_at: '2026-12-22T00:00:00Z', finished_at: null,
          started_by: 'Synthetic Office Manager', excluded: [], results: [],
          counts: { selected: 3, excluded: 1, sent: 1, queued: 2, skipped: 0, failed: 0, cancelled: 0, revoked: 0, revoke_failed: 0 } } : null,
        app_enabled: true, online_w4_open: true, w4_form_year: 2027, max_batch_size: 50, daily_remaining: 200,
        daily_remaining_w9: 200, w9_unavailable: null,
        permissions: { view_only: false, can_send: true, can_send_w9: true, can_record_search: true, can_change_setting: true,
          can_print_codes: false, staff: false, can_review_w4: false, can_review_w9: false },
      } };
    }
    await route.fulfill({ status, json: body });
  });
  return calls;
}

async function capture(page: Page, name: string, width: number) {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(600); // let dialogs finish sliding in
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: name === '01-tracker' && width > 600 });
}

for (const width of [390, 1280]) {
  test(`a client manager sends W-9 invites to selected contractors at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const calls = await mockApi(page);
    await page.goto(`/companies/${companyId}/employees/forms`);

    const list = page.getByRole('list', { name: 'Workers and their forms' });
    await expect(list.getByText('Emery Synthetic Contractor')).toBeVisible();
    await expect(list.getByText('Add email first')).toBeVisible();
    await expect(page.getByRole('checkbox', { name: 'Select Indigo Synthetic Contractor for a W-9 invite' })).toBeDisabled();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);

    await page.getByRole('button', { name: 'Pick missing W-9s (3)' }).click();
    await expect(page.getByTestId('w9-selected-count')).toContainText('3 picked for a W-9 invite');
    await capture(page, '01-tracker', width);

    const review = page.getByRole('button', { name: 'Review and send W-9 invites' });
    await review.scrollIntoViewIfNeeded();
    await expect(review).toBeInViewport();
    await review.click();

    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('heading', { name: 'Will be sent (3)' })).toBeVisible();
    await expect(dialog.getByText('e••••@example.test')).toBeVisible();
    await expect(dialog.getByRole('heading', { name: 'Left out (1)' })).toBeVisible();
    await expect(dialog.getByText('W-9 link already sent Dec 20. Open request.')).toBeVisible();
    expect(calls.previews[0]).toEqual({ employee_ids: [21, 22, 23], form_kind: 'w9' });
    const send = dialog.getByRole('button', { name: 'Send 3 W-9 invites' });
    await expect(send).toBeDisabled();
    const box = await dialog.boundingBox();
    expect(box && box.x >= 0 && box.x + box.width <= width).toBe(true);
    await capture(page, '02-review', width);

    await dialog.getByRole('checkbox', { name: /the email shown is theirs/ }).check();
    await expect(send).toBeEnabled();
    await capture(page, '03-confirmed', width);
    await send.click();

    await expect(page.getByText('Sending 3 W-9 invites. This page updates as they go out.')).toBeVisible();
    expect(calls.starts[0]).toMatchObject({ employee_ids: [21, 22, 23], form_kind: 'w9', email_binding_confirmed: true,
      confirmation_key: 'c'.repeat(64) });
    // While it runs, the batch reads W-9 and each row says it's going out.
    await expect(page.getByText('Sending W-9 invites')).toBeVisible();
    await expect(list.getByText('Sending…').first()).toBeVisible();
    // Nobody is ticked and nobody can be while it sends, so the send bar is away.
    await expect(page.getByRole('button', { name: 'Review and send W-9 invites' })).toHaveCount(0);
    await expect(page.getByRole('checkbox', { name: 'Select Emery Synthetic Contractor for a W-9 invite' })).toBeDisabled();
    await capture(page, '04-running', width);
  });
}
