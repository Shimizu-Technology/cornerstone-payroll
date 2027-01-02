import { expect, test, type Page, type Route } from '@playwright/test';

// Lane 5, the client looks over a payroll (issue #1581), at 390 and 1280 px,
// every API call mocked with a made-up firm and restaurant. Replays what
// round-0 testers hit: checking a draft before saying yes (D1, D2), a
// question before approving (E1), and looking back at a finished payroll
// (G1, G2).
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/client-review/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/client-review';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 6, total_employees: 6, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  client_payroll_approval_required: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const acknowledgement = 'I approve this exact payroll review revision for processing.';

// Six people, every kind of line a client meets. The totals are what the
// server's PayrollRunTotals gives for them; the page only shows them.
const line = (id: number, name: string, type: string, method: string, money: Record<string, number | string>) => ({
  id, employee_id: id, employee_name: name, employment_type: type, payment_method: method,
  salary_type: type === 'salary' ? 'annual' : null, contractor_pay_type: type === 'contractor' ? 'flat_fee' : null,
  total_hours: '0.0', hours_worked: '0.0', overtime_hours: '0.0', additional_withholding: '0.00', additional_medicare_tax: '0.00', state_withheld: 0,
  retirement_payment: '0.00', roth_retirement_payment: '0.00', retirement_total: '0.00', loan_payment: '0.00', loan_deduction: '0.00',
  insurance_payment: '0.00', non_taxable_additions_total: '0.00', reported_tips: '0.0', tips_paid_in_cash: '0.0', tips_in_check: '0.0',
  other_deductions: '0.00', pay_stub_available: false, effective_check_date: '2026-12-31', ...money,
});
const items = [
  line(801, 'Rosa Taitano', 'hourly', 'paper_check', { total_hours: '80.0', hours_worked: '80.0', pay_rate: '14.00', gross_pay: '1120.00',
    withholding_tax: '62.00', social_security_tax: '69.44', medicare_tax: '16.24', taxes_total: '147.68', other_deductions: '25.00', total_deductions: '172.68', net_pay: '947.32' }),
  line(802, 'Ken Mesa', 'salary', 'direct_deposit', { pay_rate: '52000.00', gross_pay: '2000.00',
    withholding_tax: '189.00', social_security_tax: '124.00', medicare_tax: '29.00', taxes_total: '342.00', total_deductions: '342.00', net_pay: '1658.00' }),
  line(803, 'Ivy Cruz', 'contractor', 'direct_deposit', { pay_rate: '900.00', gross_pay: '900.00',
    withholding_tax: '0.00', social_security_tax: '0.00', medicare_tax: '0.00', taxes_total: '0.00', total_deductions: '0.00', net_pay: '900.00' }),
  line(804, 'Mia Santos', 'hourly', 'paper_check', { total_hours: '60.0', hours_worked: '60.0', pay_rate: '12.00', gross_pay: '1060.00',
    reported_tips: '340.0', tips_in_check: '340.0', withholding_tax: '48.00', social_security_tax: '65.72', medicare_tax: '15.37', taxes_total: '129.09',
    total_deductions: '129.09', net_pay: '930.91' }),
  line(805, 'Leo Perez', 'hourly', 'direct_deposit', { total_hours: '60.0', hours_worked: '60.0', pay_rate: '12.00', gross_pay: '1130.00',
    reported_tips: '410.0', tips_paid_in_cash: '410.0', withholding_tax: '55.00', social_security_tax: '70.06', medicare_tax: '16.39', taxes_total: '141.45',
    total_deductions: '551.45', net_pay: '578.55' }),
  line(806, 'Noa Reyes', 'hourly', 'none', { pay_rate: '15.00', gross_pay: '0.00',
    withholding_tax: '0.00', social_security_tax: '0.00', medicare_tax: '0.00', taxes_total: '0.00', total_deductions: '0.00', net_pay: '0.00' }),
];
const totals = {
  paycheck_count: 6, gross_pay: '6210.00', non_taxable_pay: '0.00', employee_taxes: '760.22', other_employee_deductions: '25.00',
  loan_repayments: '0.00', tips_paid_out: '410.00', net_pay: '5014.78', check_count: 2, check_disbursement_total: '1878.23',
  direct_deposit_count: 3, direct_deposit_disbursement_total: '3136.55', non_disbursed_adjustment: '0.00', employer_taxes: '406.22',
  employer_contributions: '240.00', total_payroll_cost: '6856.22', no_pay_count: 1, reported_tips: '750.00', tips_in_checks: '340.00',
};

type Stage = 'draft' | 'changed' | 'final';
function review(stage: Stage) {
  return {
    id: 91, revision: 2, status: stage === 'final' ? 'approved' : stage === 'changed' ? 'changes_requested' : 'pending',
    published_at: '2026-12-29T01:30:00Z', checksum_short: 'aaaaaaaaaaaa', acknowledgement,
    changes_requested_at: stage === 'changed' ? '2026-12-29T03:10:00Z' : null,
    changes_requested_by_name: stage === 'changed' ? 'Wren Example' : null,
    change_request_note: stage === 'changed' ? 'Mia worked a double on Saturday. Please add 6 hours.' : null,
    approved_at: stage === 'final' ? '2026-12-29T04:00:00Z' : null, approved_by_name: stage === 'final' ? 'Wren Example' : null,
    approval_method: stage === 'final' ? 'client_portal' : null, notification_status: 'sent',
  };
}
function payPeriod(stage: Stage) {
  return {
    id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31',
    status: stage === 'final' ? 'committed' : 'approved', run_purpose: 'regular', includes_base_salary: true,
    employee_count: 6, total_gross: '6210.00', total_net: '5014.78', client_payroll_approval_required: true,
    payroll_review: review(stage), payroll_review_history: [review(stage)], can_decide_payroll_review: stage === 'draft',
    totals, can_download_payroll: stage === 'final', payroll_items: items,
  };
}
const listRow = (stage: Stage) => ({
  key: 'native:702', record_type: 'native', id: 702, company_id: 97, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31',
  status: stage === 'final' ? 'committed' : 'approved', client_review_status: stage === 'final' ? 'approved' : 'pending',
  can_decide_payroll_review: stage === 'draft', run_purpose: 'regular', employee_count: 6, total_gross: '6210.00', total_net: '5014.78',
  source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone payroll', locked: true },
});
const olderRow = {
  ...listRow('final'), key: 'native:690', id: 690, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18',
  total_gross: '5890.40', total_net: '4788.12', can_decide_payroll_review: false,
};
// A one-page PDF: enough for the viewer to open.
const PDF = Buffer.from('JVBERi0xLjMKJf////8KMSAwIG9iago8PCAvQ3JlYXRvciA8ZmVmZjAwNTAwMDcyMDA2MTAwNzcwMDZlPgovUHJvZHVjZXIgPGZlZmYwMDUwMDA3MjAwNjEwMDc3MDA2ZT4KPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL0NhdGFsb2cKL1BhZ2VzIDMgMCBSCj4+CmVuZG9iagozIDAgb2JqCjw8IC9UeXBlIC9QYWdlcwovQ291bnQgMQovS2lkcyBbNSAwIFJdCj4+CmVuZG9iago0IDAgb2JqCjw8IC9MZW5ndGggOTAKPj4Kc3RyZWFtCnEKCkJUCjM2LjAgNzQ3LjM4NCBUZAovRjEuMCAxMiBUZgpbPDUzNzk2ZTc0Njg2NTc0Njk2MzIwNzA2MT4gMzAgPDc5MjA3Mzc0NzU2Mj5dIFRKCkVUCgpRCgplbmRzdHJlYW0KZW5kb2JqCjUgMCBvYmoKPDwgL1R5cGUgL1BhZ2UKL1BhcmVudCAzIDAgUgovTWVkaWFCb3ggWzAgMCA2MTIgNzkyXQovQ3JvcEJveCBbMCAwIDYxMiA3OTJdCi9CbGVlZEJveCBbMCAwIDYxMiA3OTJdCi9UcmltQm94IFswIDAgNjEyIDc5Ml0KL0FydEJveCBbMCAwIDYxMiA3OTJdCi9Db250ZW50cyA0IDAgUgovUmVzb3VyY2VzIDw8IC9Qcm9jU2V0IFsvUERGIC9UZXh0IC9JbWFnZUIgL0ltYWdlQyAvSW1hZ2VJXQovRm9udCA8PCAvRjEuMCA2IDAgUgo+Pgo+Pgo+PgplbmRvYmoKNiAwIG9iago8PCAvVHlwZSAvRm9udAovU3VidHlwZSAvVHlwZTEKL0Jhc2VGb250IC9IZWx2ZXRpY2EKL0VuY29kaW5nIC9XaW5BbnNpRW5jb2RpbmcKPj4KZW5kb2JqCnhyZWYKMCA3CjAwMDAwMDAwMDAgNjU1MzUgZiAKMDAwMDAwMDAxNSAwMDAwMCBuIAowMDAwMDAwMTA5IDAwMDAwIG4gCjAwMDAwMDAxNTggMDAwMDAgbiAKMDAwMDAwMDIxNSAwMDAwMCBuIAowMDAwMDAwMzU1IDAwMDAwIG4gCjAwMDAwMDA2MjEgMDAwMDAgbiAKdHJhaWxlcgo8PCAvU2l6ZSA3Ci9Sb290IDIgMCBSCi9JbmZvIDEgMCBSCj4+CnN0YXJ0eHJlZgo3MTgKJSVFT0YK', 'base64');

async function mockClient(page: Page, stage: Stage, { firmOps = true, downloads = [] as string[] } = {}): Promise<void> {
  // Anything else the screens load (reports, documents, counts) answers empty.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/pay_periods**', route => {
    const url = new URL(route.request().url());
    if (url.pathname.endsWith('/client/pay_periods')) {
      return json(route, {
        pay_periods: [listRow(stage), olderRow],
        meta: { current_page: 1, per_page: 100, total_count: 2, total_pages: 1, statuses: {}, sources: {}, years: [2026] },
        open_period: { ref: '9', start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', review_pay_period_id: 702,
          client_payroll_status: stage === 'changed' ? 'changes_requested' : 'pending', client_state: stage === 'changed' ? 'changes_requested' : 'pending' },
      });
    }
    if (url.pathname.endsWith('/client/pay_periods/702/preview_pdf')) {
      return route.fulfill({ contentType: 'application/pdf', headers: { 'Content-Disposition': 'attachment; filename="Payroll_PREVIEW_2026-12-31_rev2.pdf"' }, body: PDF });
    }
    if (url.pathname.endsWith('/client/pay_periods/702/receipt')) return json(route, { error: 'Not found' }, 404);
    if (url.pathname.endsWith('/client/pay_periods/702')) return json(route, { pay_period: payPeriod(stage) });
    return json(route, { error: 'Not found' }, 404);
  });
  await page.route('**/api/v1/client/reports/payroll_register_pdf**', route => {
    downloads.push(route.request().url());
    return route.fulfill({ contentType: 'application/pdf', headers: { 'Content-Disposition': 'attachment; filename="Payroll_Register.pdf"' }, body: PDF });
  });
  const filesPeriod = {
    ref: '9', id: 9, start_date: '2026-12-14', end_date: '2026-12-27', label: '', pay_date: '2026-12-31', accepts_files: true, opens_on: '2026-12-27',
    status: stage === 'changed' ? 'changes_requested' : 'draft_ready', status_label: 'Changes requested', open_for_files: true, current_revision: 1,
    last_submitted_at: '2026-12-28T00:33:00Z', status_changed_at: null, review_pay_period_id: 702, client_payroll_status: stage === 'changed' ? 'changes_requested' : 'pending',
    client_state: stage === 'changed' ? 'changes_requested' : 'pending', pay_date_expected: false, thread_id: 55, schedule_note: '', allowed_actions: ['submit', 'message'],
    drafts: [], history: [], standing_changes: [], submissions: [],
  };
  await page.route('**/api/v1/client/payroll_submission_periods', route => json(route, { data: [filesPeriod], meta: { derives_from_schedule: true } }));
  await page.route('**/api/v1/client/payroll_submission_periods/*', route => json(route, { data: filesPeriod }));
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: firmOps ? {
    enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: true,
    next_action: {
      kind: 'waiting_on_cornerstone', status: 'changes_requested', status_label: 'Changes requested', can_act: false, period_ref: '9',
      start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31', opens_on: '2026-12-27', client_state: 'changes_requested',
      pay_date_expected: false, pay_period_id: 702,
    },
  } : { enabled: false } }));
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
}

for (const viewport of VIEWPORTS) {
  test.describe(`Client looks over a payroll at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });
    const phone = viewport.width < 1024;

    test('checks a draft before saying yes: totals, how people are paid, tips, the draft, a question', async ({ page }) => {
      await mockClient(page, 'draft');

      // Pay periods: the whole row opens the payroll, View is in view, no Source.
      await page.goto('/companies/97/pay-runs');
      await expect(page.getByText('Dec 14 – 27, 2026').filter({ visible: true }).first()).toBeVisible();
      if (after && !phone) {
        await expect(page.getByRole('columnheader', { name: 'Source' })).toHaveCount(0);
        const view = page.getByRole('row').filter({ hasText: 'Nov 30 – Dec 13, 2026' }).getByRole('button', { name: 'View' });
        const box = await view.boundingBox();
        expect(box && box.x + box.width).toBeLessThanOrEqual(viewport.width);
      }
      if (after) await expect(page.getByText('Source')).toHaveCount(0);
      await shot(page, 'pay-periods', viewport.width);
      if (after && !phone) await page.getByRole('row').filter({ hasText: 'Dec 14 – 27, 2026' }).getByText('$5,014.78').click();
      else await page.getByRole('button', { name: /Review & (A|a)pprove/ }).first().click();
      await expect(page).toHaveURL(/\/companies\/97\/pay-runs\/702/);

      // The totals, from the server.
      if (after) {
        const cost = page.getByRole('region', { name: 'What this payroll costs' });
        for (const text of ['$6,210.00', 'Includes $750.00 in tips', '$406.22', '$240.00', '$6,856.22']) await expect(cost).toContainText(text);
        const staff = page.getByRole('region', { name: 'What goes to staff' });
        for (const text of ['$1,878.23', '2 people', '$3,136.55', '3 people', 'Noa Reyes', '$5,014.78', 'Tips already paid in cash', '$410.00']) await expect(staff).toContainText(text);
        await expect(page.getByText(/due date|deposit due/i)).toHaveCount(0);
      }
      await shot(page, 'draft-totals', viewport.width);

      // Each person: how they're paid and their tips. Phones: a short row that opens on a tap.
      if (after) {
        if (phone) {
          const people = page.locator('[aria-label="Employee payroll details"]');
          const leo = people.locator('details').filter({ hasText: 'Leo Perez' });
          await expect(leo).toContainText('Hourly · Bank deposit');
          await leo.locator('summary').click();
          await expect(leo.getByText('Tips paid in cash')).toBeVisible();
          await leo.scrollIntoViewIfNeeded();
        } else {
          await page.getByLabel('Sort people').selectOption('net_desc');
          const rows = page.getByRole('table').getByRole('row');
          await expect(rows.nth(1)).toContainText('Ken Mesa');
          await expect(page.getByRole('row').filter({ hasText: 'Mia Santos' })).toContainText('Hourly · Paper check');
          await expect(page.getByRole('row').filter({ hasText: 'Leo Perez' })).toContainText('$410.00');
          await page.getByRole('table').scrollIntoViewIfNeeded();
        }
      } else {
        await page.getByRole('heading', { name: 'Employee payroll' }).scrollIntoViewIfNeeded();
      }
      await shot(page, 'draft-people', viewport.width);

      // Approve, ask for a change, or just ask a question.
      if (after) {
        const question = page.getByText('Just have a question?');
        await expect(question).toContainText('Just have a question? Send a message. You can still approve.');
        await expect(page.getByRole('link', { name: 'Send a message' })).toHaveAttribute('href', '/messages?thread_id=55&compose=1');
        await page.getByRole('button', { name: 'Approve this payroll' }).scrollIntoViewIfNeeded();
      } else {
        await page.getByRole('button', { name: 'Request changes' }).scrollIntoViewIfNeeded();
      }
      await shot(page, 'draft-approve', viewport.width);

      // The draft opens usably on a phone.
      await page.getByRole('button', { name: after ? 'View draft' : 'View preview' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByLabel('Page 1 preview')).toBeVisible();
      await shot(page, 'draft-pdf', viewport.width);
      if (after) {
        const canvas = await dialog.getByLabel('Page 1 preview').boundingBox();
        expect(canvas && canvas.width).toBeGreaterThan(viewport.width * 0.8);
        expect(canvas && canvas.x).toBeGreaterThanOrEqual(0);
      }
      await noSidewaysScroll(page);
    });

    test('after asking for a change: the firm is working on it, and nothing asks for files again', async ({ page }) => {
      await mockClient(page, 'changed');
      await page.goto('/companies/97/pay-runs/702/overview');
      const status = page.getByRole('status').filter({ hasText: after ? 'You asked for a change' : 'Changes requested' });
      await expect(status).toBeVisible();
      if (after) {
        await expect(status).toContainText(`You asked for a change. ${FIRM} is working on it. This payroll isn’t approved yet.`);
        await expect(status).toContainText('You don’t need to send your files again.');
      }
      await status.scrollIntoViewIfNeeded();
      await shot(page, 'changed', viewport.width);

      await page.goto('/app');
      const next = page.getByRole('region', { name: `Waiting on ${FIRM}` });
      await expect(next).toBeVisible();
      if (after) {
        await expect(next).toContainText(`You asked for a change. ${FIRM} is working on it. This payroll isn’t approved yet.`);
        await expect(page.getByText(/send (updated|payroll) files/i)).toHaveCount(0);
      }
      await shot(page, 'home-changed', viewport.width);
      await noSidewaysScroll(page);
    });

    test('with firm tools off, the home page also says the firm is working on the change', async ({ page }) => {
      await mockClient(page, 'changed', { firmOps: false });
      await page.goto('/app');
      await expect(page.getByRole('heading', { name: after ? 'Next payroll' : 'Needs your attention' })).toBeVisible();
      await expect(page.getByText(after ? 'Dec 14 – 27, 2026' : 'Next payroll · Dec 14 – 27, 2026', { exact: true }).first()).toBeVisible();
      if (after) {
        await expect(page.getByText(`You asked for a change. ${FIRM} is working on it. This payroll isn’t approved yet.`).first()).toBeVisible();
        await expect(page.getByText('No payroll needs your approval right now.')).toHaveCount(0);
        await expect(page.getByText(/send (updated )?payroll files/i)).toHaveCount(0);
      }
      await shot(page, 'home-changed-firm-tools-off', viewport.width);
    });

    test('looks back at a finished payroll and downloads it', async ({ page }) => {
      const downloads: string[] = [];
      await mockClient(page, 'final', { downloads });
      await page.goto('/companies/97/pay-runs/702/overview');
      await expect(page.getByRole('heading', { name: after ? 'Dec 31, 2026 payday' : 'Pay period: Dec 14 – 27, 2026' })).toBeVisible();
      if (after) {
        const button = page.getByRole('button', { name: 'Download this payroll' });
        await button.scrollIntoViewIfNeeded();
        await shot(page, 'final', viewport.width);
        await button.click();
        await expect.poll(() => downloads.length).toBe(1);
        expect(downloads[0]).toContain('pay_period_id=702');
      } else {
        await shot(page, 'final', viewport.width);
      }
      await noSidewaysScroll(page);
    });
  });
}
