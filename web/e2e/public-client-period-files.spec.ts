import { expect, test, type Page, type Route } from '@playwright/test';

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: 'Cornerstone', name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};

const period = {
  ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
  status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: true, opens_on: '2026-12-13', accepts_files: true,
  current_revision: null, last_submitted_at: null, status_changed_at: null, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], submissions: [], drafts: [], history: [], standing_changes: [],
};

async function mockClient(page: Page, submissions: unknown[] = []): Promise<void> {
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Client Manager', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: 'Cornerstone', company_id: 97, company_name: company.name,
    home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [company], can_manage_clients: false, can_view_client_management: false,
    can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/employees**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 100 } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: period }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/submissions', route => {
    submissions.push(route.request().postData());
    return json(route, {
      error: 'notes.txt: must be one of: pdf, png, jpg, jpeg, webp, txt, csv, doc, xls, docx, xlsx. Macro-enabled files and programs are not supported.',
      details: { attachment: ['notes.txt: must be one of: pdf, png, jpg, jpeg, webp, txt, csv, doc, xls, docx, xlsx. Macro-enabled files and programs are not supported.'] },
    }, 422);
  });
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: {
    enabled: true, can_act: true, pending_changes: 0, attention_items: [], accepts_files: true, next_action: { kind: 'none' },
  } }));
}

const pdf = { name: 'revel.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') };
const markdown = { name: 'AGENTS.md', mimeType: 'text/markdown', buffer: Buffer.from('# synthetic notes') };
const text = { name: 'notes.txt', mimeType: 'text/plain', buffer: Buffer.from('synthetic notes') };

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`period files can be removed before sending and each problem shows once at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    const submissions: unknown[] = [];
    await mockClient(page, submissions);
    await page.goto('/payroll-files/9');
    await expect(page.getByRole('heading', { name: 'Send this period’s payroll files' })).toBeVisible();

    // The hours file: choose it, then remove it without refreshing.
    await page.getByLabel('Revel hours report (PDF)').setInputFiles(pdf);
    await page.getByRole('button', { name: 'Remove revel.pdf' }).click();
    await expect(page.getByRole('button', { name: 'Remove revel.pdf' })).toHaveCount(0);
    await page.getByLabel('Revel hours report (PDF)').setInputFiles(pdf);

    // An unsupported other file says so once, in plain words, before sending.
    await page.getByLabel('Other files').setInputFiles([markdown, text]);
    const refusal = "AGENTS.md can't be sent. Use a PDF, a photo, Word, Excel or a text file.";
    await expect(page.getByText(refusal, { exact: true })).toHaveCount(1);
    await page.getByLabel('No tips or loans this period').check();
    await page.getByLabel('No changes this period').check();
    await page.getByRole('button', { name: 'Send to Cornerstone' }).click();
    await expect(page.locator('[data-feedback-portal] [role="alert"]')).toContainText(`${refusal} Remove it or choose another file`);
    expect(submissions).toHaveLength(0);
    await page.getByRole('button', { name: 'Remove AGENTS.md' }).click();
    await expect(page.getByText(refusal, { exact: true })).toHaveCount(0);

    // A server refusal is one plain line under that file plus a short summary toast.
    await page.getByRole('button', { name: 'Send to Cornerstone' }).click();
    const plain = "notes.txt can't be sent. Use a PDF, a photo, Word, Excel or a text file.";
    await expect(page.getByText(plain, { exact: true })).toHaveCount(1);
    await expect(page.locator('[data-feedback-portal]')).toContainText('Your files were not sent. Fix the items marked in the form, then send again.');
    await expect(page.locator('body')).not.toContainText(/; attachment:|must be one of/i);
    await page.getByRole('button', { name: 'Remove notes.txt' }).click();
    await expect(page.getByText(plain, { exact: true })).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });
}

test('the attention badge keeps the space between the count and its words', async ({ page }) => {
  await mockClient(page);
  await page.goto('/app');
  const card = page.getByRole('region', { name: 'Needs your attention' });
  await expect(card).toBeVisible();
  // innerText follows the rendered layout, where a flex badge used to drop the space.
  expect(await card.getByText('pending items').evaluate(node => (node.closest('span:not(.tabular-nums)') as HTMLElement).innerText)).toBe('0 pending items');
});
