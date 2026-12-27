import { expect, test, type Page, type Route } from '@playwright/test';

// Lane 2, client files (issue #1578), at 390 and 1280 px, every API call
// mocked with a made-up firm and restaurant. Replays what round-0 testers
// hit: "did they get it?" (A1, A2), fixing a wrong file (A1, B1), last
// period's hours report (B1) and the changes question (B2).
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/client-files/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/client-files';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png` });
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const doc = (id: number, name: string) => ({
  id, title: name, file_name: name, content_type: name.endsWith('.pdf') ? 'application/pdf' : 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  file_size: 20480, category: 'payroll_source', created_at: '2026-12-14T00:10:00Z', visible_to_client: true, shared_by_staff: false,
  uploaded_by_id: 41, preview_status: 'not_required', preview_available: false, scan_status: 'clean',
});
const sent = (id: number, at: string, current: boolean) => ({
  id, revision: id, current, superseded: !current, submitted_at: at, submitted_by_name: 'Wren Example',
  acknowledged_at: null, acknowledged_by_name: null, no_changes: true, notes: null, changes_link_url: null, workbook_choice: 'attach', changes: [],
  documents: [
    { role: 'revel_payroll', file_name: `hours-report-${id}.pdf`, file_size: 20480, document: doc(100 + id, `hours-report-${id}.pdf`) },
    { role: 'changes_workbook', file_name: `tips-and-loans-${id}.xlsx`, file_size: 20480, document: doc(200 + id, `tips-and-loans-${id}.xlsx`) },
  ],
});
const base = {
  label: '', accepts_files: true, opens_on: '2026-12-13', status_changed_at: null, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], drafts: [], history: [], standing_changes: [], pay_date_expected: false, client_payroll_status: 'preparing',
};
// Sent twice, nobody at the firm has confirmed yet.
const sentPeriod = {
  ...base, ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18',
  status: 'submitted', status_label: 'Sent to Cornerstone', client_state: 'files_sent', open_for_files: true,
  current_revision: 2, last_submitted_at: '2026-12-14T00:33:00Z',
  submissions: [sent(2, '2026-12-14T00:33:00Z', true), sent(1, '2026-12-13T23:10:00Z', false)],
};
// Open for files, nothing sent yet.
const openPeriod = {
  ...base, ref: '10', id: 10, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-02', opens_on: '2026-12-27',
  status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', open_for_files: true,
  current_revision: null, last_submitted_at: null, submissions: [],
};

async function mockClient(page: Page, checks: string[]): Promise<void> {
  // Anything else the screens load (reports, documents, counts) answers empty.
  // Registered first, so the routes below take precedence.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/employees**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 100 } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: sentPeriod }));
  await page.route('**/api/v1/client/payroll_submission_periods/10', route => json(route, { data: openPeriod }));
  // The report the client chose prints last period's dates.
  await page.route('**/api/v1/client/payroll_submission_periods/10/check_hours_report', route => {
    checks.push(route.request().url());
    return json(route, { data: { start_date: '2026-11-30', end_date: '2026-12-13', matches: false } });
  });
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: {
    enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: true,
    next_action: {
      kind: 'waiting_on_cornerstone', status: 'files_sent', status_label: 'Files sent', can_act: false, period_ref: '9',
      start_date: sentPeriod.start_date, end_date: sentPeriod.end_date, pay_date: sentPeriod.pay_date, opens_on: sentPeriod.opens_on,
      last_submitted_at: sentPeriod.last_submitted_at, client_state: 'files_sent', pay_date_expected: false, pay_period_id: null,
    },
  } }));
}

const lastPeriodsReport = { name: 'payroll_2026-12-14_00-00_to_2026-12-27_23-59.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') };

for (const viewport of VIEWPORTS) {
  test.describe(`Client files at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('one status, Replace right there, a dates warning and a plain question', async ({ page }) => {
      const checks: string[] = [];
      await mockClient(page, checks);

      // Home: did they get it? Only what the app knows.
      await page.goto('/app');
      const next = page.getByRole('region', { name: after ? `Waiting on ${FIRM}` : /Waiting on/ });
      await expect(next).toBeVisible();
      const sentence = `Sent Dec 14, 10:33 AM ChST. Waiting for ${FIRM} to confirm they have your files.`;
      if (after) await expect(next).toContainText(sentence);
      await expect(page.locator('[data-feedback-portal] [role="alert"]')).toHaveCount(0);
      await next.scrollIntoViewIfNeeded();
      await shot(page, 'home', viewport.width);

      // The payday page says the same.
      await page.goto('/payroll-files/9');
      const current = page.getByRole('region', { name: after ? 'What you sent on Dec 14, 10:33 AM ChST' : 'Revision 2' });
      await expect(current).toBeVisible();
      if (after) {
        // The Status box says it in the home page's words.
        await expect(page.getByRole('region', { name: 'Status' })).toContainText(sentence);
        await expect(current).toContainText(`Waiting for ${FIRM} to confirm they have your files`);
        await expect(current).not.toContainText(/[Rr]evision|[Ss]uperseded|opened|Cornerstone/);
      }
      await current.scrollIntoViewIfNeeded();
      await shot(page, 'payday', viewport.width);

      // Fix a wrong file: Replace opens the form right there, on that file.
      if (after) {
        await current.getByRole('button', { name: 'Replace hours-report-2.pdf' }).click();
        const form = page.getByRole('form', { name: 'Replace hours-report-2.pdf' });
        await expect(form).toBeVisible();
        await expect(form.getByLabel('Revel hours report (PDF)')).toBeFocused();
        await expect(form).toContainText('hours-report-2.pdf won’t be used once you send this.');
        await expect(form).toBeInViewport();
      } else {
        await page.getByRole('button', { name: 'Send an update or replace a file' }).click();
      }
      await shot(page, 'replace', viewport.width);

      // First send: last period's report, renamed with this period's dates.
      await page.goto('/payroll-files/10');
      const input = page.getByLabel('Revel hours report (PDF)', { exact: true });
      await input.setInputFiles(lastPeriodsReport);
      if (after) {
        const warning = page.getByText(/^This report is for Nov 30 – Dec 13, 2026/);
        await expect(warning).toBeVisible();
        await expect(warning).toContainText('You can still send it.');
        expect(checks).toHaveLength(1);
        await warning.scrollIntoViewIfNeeded();
      } else {
        await input.scrollIntoViewIfNeeded();
      }
      await shot(page, 'hours-warning', viewport.width);

      // B2: files attached, Send pressed before answering about other changes.
      await page.getByLabel('No tips or loans this period').check();
      await page.getByRole('button', { name: after ? `Send to ${FIRM}` : 'Send to Cornerstone' }).click();
      if (after) {
        await expect(page.getByText('Answer this, then press Send again.')).toBeVisible();
        await expect(page.getByLabel('No, nothing else changed')).toBeFocused();
        await expect(page.locator('[data-field-error]')).toHaveCount(0);
        await expect(page.locator('[data-feedback-portal]')).not.toContainText('were not sent');
      }
      await shot(page, 'question', viewport.width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });

    test('Replace two files, one after the other, and send exactly those', async ({ page }) => {
      test.skip(!after, 'Replace on each file is new in this change.');
      await mockClient(page, []);
      // The update the client sends, and the payday as it stands after it.
      let body = '';
      await page.route('**/api/v1/client/payroll_submission_periods/9/submissions', route => {
        body = route.request().postDataBuffer()?.toString('latin1') ?? '';
        return json(route, { outcome: 'created', data: {
          ...sentPeriod, current_revision: 3, last_submitted_at: '2026-12-14T01:05:00Z',
          submissions: [sent(3, '2026-12-14T01:05:00Z', true), sent(2, '2026-12-14T00:33:00Z', false), sent(1, '2026-12-13T23:10:00Z', false)],
        } });
      });
      await page.goto('/payroll-files/9');
      const current = page.getByRole('region', { name: 'What you sent on Dec 14, 10:33 AM ChST' });
      await current.getByRole('button', { name: 'Replace hours-report-2.pdf' }).click();
      const first = page.getByRole('form', { name: 'Replace hours-report-2.pdf' });
      await first.getByLabel('Revel hours report (PDF)', { exact: true })
        .setInputFiles({ name: 'hours-report-dec.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') });

      // A second Replace adds to the same form; the report chosen above stays.
      await current.getByRole('button', { name: 'Replace tips-and-loans-2.xlsx' }).click();
      const both = page.getByRole('form', { name: 'Replace files' });
      await expect(both).toBeVisible();
      await expect(both.getByRole('list', { name: 'Revel hours report (PDF): chosen file' })).toContainText('hours-report-dec.pdf');
      const workbook = both.getByLabel('Tips & loans workbook (Excel)', { exact: true });
      await expect(workbook).toBeFocused();
      await expect(both).toContainText('tips-and-loans-2.xlsx won’t be used once you send this. Choose the file to use instead.');
      await workbook.setInputFiles({ name: 'tips-and-loans-dec.xlsx', mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', buffer: Buffer.from('PK synthetic') });
      await expect(both).not.toContainText('won’t be used');
      await both.scrollIntoViewIfNeeded();
      await shot(page, 'replace-two', viewport.width);

      await both.getByRole('button', { name: 'Send update' }).click();
      await expect(page.getByText(`${FIRM} will confirm here when they have your files.`, { exact: false })).toBeVisible();
      expect(body).toContain('name="revel_payroll"; filename="hours-report-dec.pdf"');
      expect(body).toContain('name="changes_workbook"; filename="tips-and-loans-dec.xlsx"');
      expect(body).not.toContain('name="keep_document_ids[]"');
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    });
  });
}
