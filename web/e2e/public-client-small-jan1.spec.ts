import { expect, test, type Page, type Route } from '@playwright/test';
import { DEFAULT_MOSA_DESCRIPTOR } from '../src/lib/importSources';

// Places client managers slowed down on the send page, at phone and computer
// widths, every API call mocked with made-up people and pay: a pay typed into
// the raises search, a problem that stayed after it was fixed, the Excel file
// button under "No tips or loans", and the Send bar when the hours report is
// for other dates.
// EVIDENCE_DIR=<folder> also saves a picture of each there.
const FIRM = 'Tasa Bookkeeping';
const people = [['Ana', 'Reyes'], ['Ben', 'Cruz'], ['Cai', 'Torres'], ['Dee', 'Santos']].map(([first_name, last_name], index) => ({
  id: 11 + index, first_name, last_name, employment_type: 'hourly', pay_rate: '15.0', raise_pay_now: { amount: '15.00', unit: 'hourly', per: 'hour' }, regular_extra_hours_rate: '15.0', wage_rates: [], status: 'active',
}));
const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true, active_employees: 4, total_employees: 4,
  pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'], portal_payroll_files_enabled: true, historical_payroll_enabled: false,
  client_capabilities: [], client_management: true, payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};
const period = {
  ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: '2026-12-18',
  status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', open_for_files: true, opens_on: '2026-12-13', accepts_files: true,
  current_revision: null as number | null, last_submitted_at: null, status_changed_at: null, schedule_note: '', thread_id: null, allowed_actions: ['submit', 'message'],
  submissions: [] as unknown[], drafts: [], history: [], standing_changes: [], intake_descriptor: DEFAULT_MOSA_DESCRIPTOR,
  extra_hours_config: { mode: 'split', overtime_mode: 'source_reports', overtime_past_40_only: true, workweeks: [] }, still_needed: [],
};
const sentOnce = { ...period, status: 'submitted', status_label: 'Sent', client_state: 'files_sent', current_revision: 1, submissions: [{
  id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-12-14T01:00:00Z', submitted_by_name: 'Wren Example', acknowledged_at: null, acknowledged_by_name: null,
  no_changes: false, notes: null, changes_link_url: null, workbook_choice: 'none',
  changes: [
    { kind: 'wage_change', label: 'Raise', employee_id: 13, employee_name: 'Cai Torres', new_wage: '17.00', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-11-30' },
    { kind: 'paid_leave', label: 'Vacation or time off', employee_id: 11, employee_name: 'Ana Reyes', hours: '8' },
  ],
  documents: [{ role: 'revel_payroll', file_name: 'hours.pdf', file_size: 2048, document: { id: 501, title: 'hours.pdf', file_name: 'hours.pdf', content_type: 'application/pdf', file_size: 2048, category: 'payroll_source',
    created_at: '2026-12-14T01:00:00Z', visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41, preview_status: 'not_required', preview_available: false, scan_status: 'clean' } }],
}] };
const report = { name: 'hours-nov.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') };

const json = (route: Route, body: unknown, status = 200): Promise<void> => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });

async function open(page: Page, payday: unknown): Promise<void> {
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: { id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97] } }));
  await page.route('**/api/v1/companies', route => json(route, { companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97 }));
  await page.route('**/api/v1/client/employees**', route => json(route, { data: people, meta: { current_page: 1, total_pages: 1, total_count: people.length, per_page: 100 } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: payday }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/check_hours_report', route => json(route, { data: { start_date: '2026-11-16', end_date: '2026-11-29', matches: false } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/submissions', route => json(route, {
    error: 'Your files were not sent.', details: { 'changes.2': ['Vacation or time off: enter hours greater than zero'] } }, 422));
  await page.goto('/payroll-files/9');
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.use({ viewport: size, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });

    const shot = async (page: Page, name: string): Promise<void> => {
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
      if (!process.env.EVIDENCE_DIR) return;
      await page.evaluate(() => document.fonts.ready);
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-${name}.png`, animations: 'disabled' });
    };

    test('a name chosen in the raises list, by Enter, Tab or a press, goes to that person’s pay box', async ({ page }) => {
      await open(page, period);
      await page.getByLabel('Yes, add what changed').check();
      const card = page.getByRole('region', { name: 'Raises' });
      await card.getByRole('button', { name: 'Add raises' }).click();
      const search = card.getByRole('searchbox', { name: 'Search people' });
      const box = (name: string) => card.getByRole('textbox', { name: `New hourly pay for ${name} ($)` });
      await expect(search).toBeFocused();

      // The pay typed on after the name, with Enter forgotten.
      await page.keyboard.type('Ben18.50');
      await expect(box('Ben Cruz')).toBeVisible();
      await expect(card.getByText('Type the new pay in the box beside their name.')).toBeVisible();
      await shot(page, 'raises-pay-in-search');
      await page.keyboard.press('Enter');
      await expect(box('Ben Cruz')).toBeFocused();
      await expect(search).toHaveValue('Ben');
      await page.keyboard.type('18.50');
      await page.keyboard.press('Enter');
      await expect(search).toBeFocused();

      await page.keyboard.type('Zed');
      await page.keyboard.press('Enter');
      await expect(search).toBeFocused();
      // The next name takes the place of one nobody has.
      await page.keyboard.type('dee');
      await expect(search).toHaveValue('dee');
      await page.keyboard.press('Tab');
      await expect(box('Dee Santos')).toBeFocused();
      await page.keyboard.type('19');
      await page.keyboard.press('Enter');

      await card.locator('[data-person="13"]').getByText('Cai Torres').click();
      await expect(box('Cai Torres')).toBeFocused();
      await card.locator('[data-person="11"]').getByText('$15.00 an hour').click({ force: true });
      await expect(box('Ana Reyes')).toBeFocused();
      await expect(card.getByText('2 raises', { exact: true })).toBeVisible();
    });

    test('Edit beside one raise opens the list at that person', async ({ page }) => {
      await open(page, sentOnce);
      await page.getByRole('button', { name: 'Edit Raise for Cai Torres' }).click();
      const box = page.getByRole('textbox', { name: 'New hourly pay for Cai Torres ($)' });
      await expect(box).toBeFocused();
      await expect(box).toBeInViewport({ ratio: 1 });
      await shot(page, 'edit-one-raise');
    });

    test('a change’s problem goes once that change is edited', async ({ page }) => {
      await open(page, sentOnce);
      await page.getByRole('button', { name: 'Edit Vacation or time off for Ana Reyes' }).click();
      const hours = page.locator('[data-change-row]').getByLabel('Hours', { exact: true });
      await expect(hours).toHaveValue('8');
      await hours.fill('');
      await page.getByRole('button', { name: 'Send update' }).click();
      const problem = page.locator('[data-field-error]').filter({ hasText: 'Vacation or time off: enter hours greater than zero' });
      await expect(problem).toBeVisible();
      await hours.click();
      await page.keyboard.type('16');
      await expect(problem).toHaveCount(0);
      await expect(hours).toBeFocused();
      await expect(hours).toHaveValue('16');
    });

    test('the Excel file button has its own named box', async ({ page }) => {
      await open(page, period);
      const box = page.getByRole('group', { name: 'Tips & loans Excel file to attach' });
      await expect(box.getByLabel('Tips & loans Excel file', { exact: true })).toBeVisible();
      await page.getByLabel('No tips or loans this period').evaluate(element => element.scrollIntoView({ block: 'center' }));
      await shot(page, 'excel-file-box');
      await page.getByLabel('No tips or loans this period').check();
      await expect(box).toHaveCount(0);
    });

    for (const text of ['normal', 'larger'] as const) test(`Send stays at the bottom of the screen when the hours report has other dates, with ${text} text`, async ({ page }) => {
      await open(page, sentOnce);
      // A browser set to larger text: everything in the bar grows, and at 390 its buttons wrap.
      if (text === 'larger') await page.addStyleTag({ content: 'html { font-size: 24px }' });
      const picture = async (name: string): Promise<void> => { if (text === 'normal') await shot(page, name); };
      await page.getByRole('button', { name: 'Send an update' }).click();
      await page.getByLabel('Revel hours report (PDF)', { exact: true }).setInputFiles(report);
      const bar = page.locator('[data-send-bar]');
      const look = bar.getByRole('button', { name: 'Check the dates on your hours report' });
      await expect(look).toBeInViewport({ ratio: 1 });
      await expect(bar.getByRole('button', { name: 'Send update' })).toBeInViewport({ ratio: 1 });
      await picture('send-bar-dates');
      // The words stay inside their own line, above Send.
      expect(await look.evaluate(element => element.scrollHeight <= element.clientHeight)).toBe(true);
      // Nothing being typed in is under the bar, the last field included.
      const clearOfBar = async (field: ReturnType<Page['locator']>): Promise<void> => {
        await field.focus();
        await expect(field).toBeInViewport();
        expect(await field.evaluate(element => element.getBoundingClientRect().bottom <= document.querySelector('[data-send-bar]')!.getBoundingClientRect().top)).toBe(true);
      };
      await clearOfBar(page.getByLabel(`Notes for ${FIRM} (optional)`));
      await picture('send-bar-last-field');
      // The list of raises keeps its own bar above this one.
      const card = page.getByRole('region', { name: 'Raises' });
      await card.getByRole('button', { name: 'Change the raise for Cai Torres' }).click();
      await clearOfBar(card.getByRole('textbox', { name: 'New hourly pay for Cai Torres ($)' }));
      expect(await card.getByRole('button', { name: 'Done with raises' }).evaluate(element => element.getBoundingClientRect().bottom <= document.querySelector('[data-send-bar]')!.getBoundingClientRect().top)).toBe(true);

      await look.click();
      const warning = page.getByText(/^The hours report you chose \(hours-nov\.pdf\) is for Nov 16 – 29, 2026/);
      await expect(warning).toBeFocused();
      await clearOfBar(warning);
      await picture('send-bar-warning');
    });
  });
}
