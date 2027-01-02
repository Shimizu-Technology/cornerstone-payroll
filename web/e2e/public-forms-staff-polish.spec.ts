import { deflateSync } from 'node:zlib';
import { expect, test, type Page } from '@playwright/test';

// Forms walkthrough fixes (Dec 21): the tracker's Open request count, a signed W-4 or W-9
// opened in its review screen, contractor wording on the staff profile, and the paper W-9
// upload and apply confirmations. Mocked API, fictional people only. Set E2E_SCREENSHOT_DIR
// to save the 390px and 1280px evidence.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 97;
const contractorId = 32;

const company = {
  id: companyId, name: 'Harbor Synthetic Co', active: true, payroll_environment: 'live', organization_id: 1,
  organization_name: 'Synthetic Payroll Partners', workspace_can_write: true, w9_digital_enabled: true, w4_digital_enabled: true,
  client_capabilities: ['manage_client_configuration'],
};

const base = {
  form: 'w4', due_on: null, next_action: null, request_line: null, has_email: true, masked_email: 'w••••@example.test',
  app_state: 'not_invited', no_email: false, never_received: false, redo_needed: false, send_block: null, open_request_on: null,
  awaiting_worker: false, review_id: null, default_selected: false, wording: 'optional_update', search: null,
};
const trackerRows = [
  { ...base, employee_id: 1, name: 'Avery Synthetic', status: 'missing', status_label: 'Missing', wording: 'please_complete',
    next_action: 'Send W-4 invite, print a code, sign in person, or upload paper', request_line: 'Sent Dec 18',
    open_request_on: '2026-12-18', awaiting_worker: true },
  { ...base, employee_id: 2, name: 'Blake Synthetic', status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper',
    next_action: 'Review the signed W-4', request_line: 'Signed, ready to review', send_block: 'Signed, ready to review',
    open_request_on: '2026-12-18', review_id: 41 },
  { ...base, employee_id: 3, name: 'Casey Synthetic', status: 'paper_on_file', status_label: 'Paper on file', request_line: 'Paper received' },
  { ...base, employee_id: 4, name: 'Devon Synthetic', status: 'on_file_elsewhere', status_label: 'On file elsewhere — find or upload the paper',
    next_action: 'Upload the paper, or say you can’t find it' },
  { ...base, employee_id: contractorId, name: 'Contractor Synthetic', form: 'w9', status: 'ready_to_review', status_label: 'Ready to review',
    next_action: 'Review', request_line: 'Signed, ready to review', review_id: 52, wording: null,
    send_block: 'W-9 requests are sent from the employee page' },
  { ...base, employee_id: 33, name: 'Emery Synthetic Contractor', form: 'w9', status: 'missing_tin_on_file', status_label: 'Missing — TIN on file',
    next_action: 'Upload a paper W-9', request_line: 'W-9 link sent Dec 19', awaiting_worker: true, wording: null,
    send_block: 'W-9 requests are sent from the employee page' },
];

const contractor = {
  id: contractorId, company_id: companyId, first_name: 'Contractor', middle_name: null, last_name: 'Synthetic',
  employment_type: 'contractor', tax_classification: '1099', contractor_type: 'individual', contractor_pay_type: 'flat_fee',
  status: 'active', pay_rate: 500, pay_frequency: 'biweekly', hire_date: '2026-12-14', email: 'contractor@example.test',
  phone: null, address_line1: null, city: null, state: 'GU', zip: null, contact_revision: 'rev-1', wage_rates: [], deductions: [],
  contact_details_status: { needs_contact_details: false, missing_fields: [], email_issue: 'shared_with_coworker', shared_email_count: 1 },
  configuration_review_items: [], configuration_review_resolutions: [], payment_delivery_method: 'paper_check',
  created_at: '2026-12-14T00:00:00Z', updated_at: '2026-12-14T00:00:00Z',
};

const w9Overview = {
  employee_id: contractorId, w9_on_file: false, recipient_email_default: 'contractor@example.test', delivery_blocked: false,
  delivery_blocked_status: null, delivery_blocked_at: null, paper_uploads_enabled: true, can_invite: true, ceremony_gate_blocked: false,
  can_upload_paper: true, can_download_paper: true,
  paper_retention_notice: 'Uploaded scans are supplemental copies. Keep the signed paper form on file.', invites: [], submissions: [],
};

const paperReview = {
  id: 52, employee_id: contractorId, employee_name: 'Contractor Synthetic', company_name: company.name, status: 'pending',
  source: 'paper_upload', form_revision: '2024-03', received_on: '2026-12-20', tin_type: null, masked_tin: null,
  backup_withholding_item2_struck: false, applied_for: false, tin_follow_up_due_on: null, follow_up_overdue: false, flags: [],
  created_at: '2026-12-20T01:00:00Z', proposed_name: null, can_review: true, can_apply: true, apply_blocked_reason: null,
  can_download_agency_copy: false, can_download_scan: true, signed_form_upload_id: 91, typed_name: null, signer_title: null,
  signed_at: null, auth_method: null, verified_at: null, payload_sha256: 'x', ceremony_digest: null, access_events_count: 0,
  reviewed_by_name: null, reviewed_at: null, applied_at: null, review_reason_code: null, review_reason_label: null, review_notes: null,
  form: null, comparison: [{ label: 'W-9 on file', before: 'No', after: 'Yes (paper scan)' }],
  paper_profile: { name: 'Contractor Synthetic', masked_tin: '***-**-0000', address: '1 Example Way\nHagatna, GU 96910', version: 'v1' },
};

// A tall, plainly fake "scan": a light page with ruled lines, so the page scrolls beside the profile card.
function fakeScan(width = 850, height = 2200): Buffer {
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc = (buf: Buffer) => {
    let c = 0xffffffff;
    for (const byte of buf) c = crcTable[(c ^ byte) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
  const chunk = (type: string, data: Buffer) => {
    const length = Buffer.alloc(4); length.writeUInt32BE(data.length);
    const body = Buffer.concat([Buffer.from(type), data]);
    const sum = Buffer.alloc(4); sum.writeUInt32BE(crc(body));
    return Buffer.concat([length, body, sum]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0); header.writeUInt32BE(height, 4);
  header[8] = 8; header[9] = 0; // 8-bit grayscale
  const raw = Buffer.alloc((width + 1) * height);
  for (let y = 0; y < height; y += 1) {
    const ruled = y % 80 < 2 || (y > 40 && y < 140);
    raw.fill(ruled ? 170 : 246, y * (width + 1) + 1, (y + 1) * (width + 1));
  }
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', header), chunk('IDAT', deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
}

async function mockApi(page: Page) {
  const calls = { apply: 0, upload: 0 };
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname;
    const method = route.request().method();
    const respond = (json: unknown) => route.fulfill({ json });
    if (path.endsWith('/auth/me')) return respond({ user: {
      id: 1, role: 'manager', name: 'Staff Synthetic', email: 'staff@example.test', company_id: companyId, home_company_id: companyId,
      assigned_company_ids: [companyId], organization_id: 1, capabilities: ['payroll_operations', 'manage_client_configuration'],
    } });
    if (path.endsWith('/companies')) return respond({ companies: [company], current_company_id: companyId });
    if (path.endsWith(`/forms_tracker/${companyId}`)) return respond({ data: {
      company_id: companyId, rows: trackerRows,
      counts: { w4: 4, w9: 2, missing: 2, no_email: 0, never_received: 0, redo_needed: 0, open_request: 2, by_status: {} },
      setting: { redo_all: false, redo_all_since: null }, batch: null, app_enabled: true, online_w4_open: true, w4_form_year: 2027,
      max_batch_size: 50, daily_remaining: 200,
      permissions: { view_only: false, can_send: true, can_record_search: true, can_change_setting: true, can_print_codes: true, staff: true,
        can_review_w4: true, can_review_w9: true },
    } });
    if (path === `/api/v1/admin/employees/${contractorId}`) return respond({ data: contractor });
    if (path === `/api/v1/admin/employees/${contractorId}/w9` && method === 'GET') return respond({ data: w9Overview });
    if (path === `/api/v1/admin/employees/${contractorId}/w9/paper_upload`) {
      calls.upload += 1;
      return respond({ data: { upload_id: 91, review_request_id: 52, submission: {} } });
    }
    if (path === '/api/v1/admin/w9_reviews/52') return respond({ data: paperReview });
    if (path === '/api/v1/admin/w9_reviews/52/apply') {
      calls.apply += 1;
      return respond({ data: { ...paperReview, status: 'applied', can_review: false, applied_at: '2026-12-21T02:00:00Z' } });
    }
    if (path.includes('/signed_form_uploads/91/download')) {
      return route.fulfill({ contentType: 'image/png', body: fakeScan(),
        headers: { 'Access-Control-Expose-Headers': 'Content-Disposition', 'Content-Disposition': 'attachment; filename="paper-w9.png"' } });
    }
    if (path.endsWith('/cable_ticket')) return route.fulfill({ status: 204 });
    return respond({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 }, pay_stubs: [], report: { history: [], summary: {} } });
  });
  return calls;
}

async function shot(page: Page, name: string, width: number, fullPage = true) {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png`, fullPage });
}

for (const width of [390, 1280]) {
  test.describe(`forms walkthrough fixes at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize({ width, height: 844 }); });

    test('the tracker counts only open requests and opens signed forms for review', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/forms`);
      const list = page.getByRole('list', { name: 'Workers and their forms' });
      await expect(list.getByText('Blake Synthetic')).toBeVisible();
      const chips = page.getByTestId('forms-filter-chips');
      await expect(chips.getByRole('button', { name: /Open request\s*2/ })).toBeVisible();
      await expect(chips.getByRole('button', { name: /Done\s*1/ })).toBeVisible();

      const blake = list.getByTestId('forms-row').filter({ hasText: 'Blake Synthetic' });
      await expect(blake.getByText('Signed, needs your review')).toHaveCount(1);
      await expect(blake.getByText('On file elsewhere — find or upload the paper')).toHaveCount(0);
      await expect(blake.getByRole('button', { name: 'I looked and can’t find it' })).toHaveCount(0);
      await expect(blake.getByRole('link', { name: 'Upload paper' })).toHaveCount(0);
      await expect(blake.getByRole('link', { name: 'Review W-4' })).toHaveAttribute('href', `/companies/${companyId}/employees/w4-reviews/41`);
      const contractorRow = list.getByTestId('forms-row').filter({ hasText: 'Contractor Synthetic' });
      await expect(contractorRow.getByRole('link', { name: 'Review W-9' })).toHaveAttribute('href', `/companies/${companyId}/employees/w9-reviews/52`);
      await expect(list.getByRole('checkbox')).toHaveCount(4); // W-4 rows only
      await shot(page, '01-tracker', width);

      await chips.getByRole('button', { name: /Open request/ }).click();
      await expect(list.getByTestId('forms-row')).toHaveCount(2);
      await expect(list.getByText('Avery Synthetic')).toBeVisible();
      await expect(list.getByText('Emery Synthetic Contractor')).toBeVisible();
      await shot(page, '02-open-requests', width);
    });

    test('a contractor profile uses contractor wording and shows the Employee app card, like an employee', async ({ page }) => {
      await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/${contractorId}/overview`);
      await expect(page.getByRole('link', { name: 'Edit contractor' })).toBeVisible();
      await expect(page.getByText('Another worker at this company uses this email.')).toBeVisible();
      await expect(page.getByText('Contractor #32')).toBeVisible();
      await expect(page.locator('main').getByText('Employee app', { exact: true }).first()).toBeVisible();
      await shot(page, '03-contractor-profile', width, false);
    });

    test('uploading a paper W-9 says it is waiting for review', async ({ page }) => {
      const calls = await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/${contractorId}/pay-setup`);
      await page.getByLabel(/Signed Form W-9 scan/).setInputFiles({ name: 'paper-w9.png', mimeType: 'image/png', buffer: fakeScan(200, 260) });
      await page.getByLabel('Date received').fill('2026-12-20');
      await page.getByRole('checkbox', { name: /complete and legible/ }).check();
      const button = page.getByRole('button', { name: 'Upload signed paper W-9' });
      await button.click();
      await expect.poll(() => calls.upload).toBe(1);
      const message = 'Signed paper W-9 uploaded. It is waiting in the W-9 review queue.';
      await expect(page.getByText(message)).toHaveCount(2); // the inline note and the toast
      await button.scrollIntoViewIfNeeded();
      await shot(page, '04-paper-w9-uploaded', width, false);
    });

    test('the paper W-9 review keeps the profile in view and confirms Apply', async ({ page }) => {
      const calls = await mockApi(page);
      await page.goto(`/companies/${companyId}/employees/w9-reviews/52`);
      await page.getByRole('button', { name: 'Open signed paper W-9 scan' }).click();
      const scan = page.getByRole('img', { name: 'Signed paper W-9 scan' });
      await expect(scan).toBeVisible();
      const profile = page.getByTestId('w9-paper-profile');
      if (width >= 1024) {
        // Scroll well into the scan: the profile card stays on screen.
        // On desktop the layout's <main> is the scroll container.
        await page.locator('main').evaluate((main) => {
          const image = main.querySelector('img[alt="Signed paper W-9 scan"]')!;
          main.scrollTop += image.getBoundingClientRect().top - main.getBoundingClientRect().top + 900;
        });
        // Below the sticky page header, with the masked TIN readable.
        const header = await page.locator('[data-page-header]').boundingBox();
        const box = await profile.boundingBox();
        expect(box && header && box.y >= header.y + header.height && box.y < header.y + header.height + 40).toBe(true);
        await expect(profile.getByText('***-**-0000')).toBeInViewport();
        await shot(page, '05-paper-w9-review-scrolled', width, false);
      } else {
        await profile.scrollIntoViewIfNeeded();
        await shot(page, '05-paper-w9-review-scrolled', width, false);
      }

      await page.getByRole('checkbox', { name: /confirmed it matches the contractor profile/ }).check();
      await page.getByRole('button', { name: 'Apply W-9 to contractor' }).click();
      await expect.poll(() => calls.apply).toBe(1);
      const message = "W-9 applied to Contractor Synthetic's record.";
      const inline = page.getByTestId('w9-applied');
      await expect(inline).toHaveText(message);
      await expect(page.getByText(message)).toHaveCount(2); // inline and the toast
      // The inline note sits where Apply was and is scrolled into view.
      await expect(inline).toBeInViewport();
      await page.waitForTimeout(900); // let the toast finish sliding in and the scroll settle
      await expect(inline).toBeInViewport();
      await shot(page, '06-paper-w9-applied', width, false);
    });
  });
}
