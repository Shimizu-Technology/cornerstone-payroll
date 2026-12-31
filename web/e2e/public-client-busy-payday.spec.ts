import { expect, test, type Locator, type Page, type Route } from '@playwright/test';
import { DEFAULT_MOSA_DESCRIPTOR } from '../src/lib/importSources';

// A client's busy payday on the send page, at phone and computer widths, every
// API call mocked with made-up people and pay: hours they'll send later, eleven
// raises, a vacation and a deduction to stop, then one line fixed after sending.
// EVIDENCE_DIR=<folder> also saves a picture of each step there.
const FIRM = 'Tasa Bookkeeping';
const PAYDAY = '2026-12-18';
const names = ['Ana Reyes', 'Ben Cruz', 'Cai Torres', 'Dee Santos', 'Eli Perez', 'Fay Duenas', 'Gio Flores', 'Hana Lujan', 'Ira Blas', 'Jo Camacho', 'Kai Aguon', 'Lea Quinata', 'Max Taitano', 'Nia Salas'];
// The server sends people by last name; the page shows and sorts them first name first.
const people = names.map((name, index) => {
  const [first_name, last_name] = name.split(' ');
  return { id: 11 + index, first_name, last_name, employment_type: 'hourly', pay_rate: '15.0', raise_pay_now: { amount: '15.00', unit: 'hourly', per: 'hour' }, regular_extra_hours_rate: '15.0', wage_rates: [], status: 'active' };
}).sort((a, b) => a.last_name.localeCompare(b.last_name));
const raised = names.filter(name => !['Dee Santos', 'Hana Lujan', 'Nia Salas'].includes(name));
const idOf = (name: string): number => 11 + names.indexOf(name);

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true, active_employees: 14, total_employees: 14,
  pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'], portal_payroll_files_enabled: true, historical_payroll_enabled: false,
  client_capabilities: [], client_management: true, payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};
const standing = { kind: 'extra_hours', standing_change_id: 5, employee_id: idOf('Nia Salas'), employee_name: 'Nia Salas', rate_source: 'regular', wage_rate_label: 'Regular pay rate', wage_rate: '15.0', label: 'Nia Salas · Hours', required: true, allow_none: true };
const period = {
  ref: '9', id: 9, start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', pay_date: PAYDAY, pay_date_expected: false, client_payroll_status: 'preparing',
  status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', open_for_files: true, opens_on: '2026-12-13', accepts_files: true,
  current_revision: null as number | null, last_submitted_at: null as string | null, status_changed_at: null, schedule_note: '', thread_id: null, allowed_actions: ['submit', 'message'],
  submissions: [] as unknown[], drafts: [], history: [], standing_changes: [standing], intake_descriptor: DEFAULT_MOSA_DESCRIPTOR,
};
type Sent = Record<string, unknown> & { kind: string; employee_id: number };
const LABELS: Record<string, string> = { extra_hours: 'Hours not in the Revel report', paid_leave: 'Vacation or time off', wage_change: 'Raise', deduction: 'Deduction or insurance' };

const json = (route: Route, body: unknown, status = 200): Promise<void> => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });

/** The payday as the server has it after what the client sent. */
function answered(changes: Sent[], revision: number): typeof period {
  const doc = (id: number, role: string, file_name: string) => ({ role, file_name, file_size: 2048, document: {
    id, title: file_name, file_name, content_type: 'application/pdf', file_size: 2048, category: 'payroll_source', created_at: '2026-12-14T02:00:00Z',
    visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41, preview_status: 'not_required', preview_available: false, scan_status: 'clean' } });
  return { ...period, status: 'submitted', status_label: 'Sent', client_state: 'files_sent', current_revision: revision, last_submitted_at: `2026-12-14T0${revision}:00:00Z`,
    submissions: [{ id: revision, revision, current: true, superseded: false, submitted_at: `2026-12-14T0${revision}:00:00Z`, submitted_by_name: 'Wren Example', acknowledged_at: null, acknowledged_by_name: null,
      no_changes: false, notes: null, changes_link_url: null, workbook_choice: 'attach',
      changes: changes.map(row => ({ ...row, label: LABELS[row.kind], employee_name: names[row.employee_id - 11] })),
      documents: [doc(501, 'revel_payroll', 'hours.pdf'), doc(502, 'changes_workbook', 'tips.xlsx')] }] };
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.use({ viewport: size, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a busy payday: hours later, eleven raises, time off and a deduction, then one line fixed', async ({ page }) => {
      const sent: Sent[][] = [];
      let release = (): void => {};
      let held = new Promise<void>(resolve => { release = resolve; });
      await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
      await page.route('**/api/v1/auth/me', route => json(route, { user: { id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
        organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97] } }));
      await page.route('**/api/v1/companies', route => json(route, { companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97 }));
      await page.route('**/api/v1/client/employees**', async route => { await held; await json(route, { data: people, meta: { current_page: 1, total_pages: 1, total_count: people.length, per_page: 100 } }); });
      await page.route('**/api/v1/client/employee_loans', async route => { await held; await json(route, { data: [{ employee_id: 12, employee_name: 'Ben Cruz', amount: '50.00', schedule: 'every_payday', left: '350.00' }] }); });
      await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: sent.length ? answered(sent.at(-1)!, sent.length) : period }));
      await page.route('**/api/v1/client/payroll_submission_periods/9/check_hours_report', route => json(route, { data: { matches: true } }));
      await page.route('**/api/v1/client/payroll_submission_periods/9/submissions', route => {
        const body = route.request().postDataBuffer()!.toString('utf8');
        sent.push(JSON.parse(/name="changes"\r\n\r\n([^\r]*)\r\n/.exec(body)![1]) as Sent[]);
        return json(route, { outcome: 'created', data: answered(sent.at(-1)!, sent.length) });
      });
      await page.route('**/api/v1/client/payroll_submission_periods/9/template**', route => route.fulfill({ contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        headers: { 'Content-Disposition': 'attachment; filename="other-name.xlsx"' }, body: Buffer.from('PK synthetic') }));

      const shot = async (name: string, target?: Locator): Promise<void> => {
        expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
        if (!process.env.EVIDENCE_DIR) return;
        await target?.evaluate(element => element.scrollIntoView({ block: 'center' }));
        await page.waitForTimeout(150);
        await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-${name}.png`, animations: 'disabled' });
      };
      // How far down the form a control is, wherever the page is scrolled to.
      const top = (control: Locator): Promise<number> => control.evaluate(element => Math.round(element.getBoundingClientRect().top - document.querySelector('#send-files-title')!.getBoundingClientRect().top));

      // The page stays put under a tap, and when the lists arrive late.
      await page.goto('/payroll-files/9');
      const yes = page.getByLabel('Yes, add what changed');
      await expect(yes).toBeVisible();
      const yesAt = await top(yes);
      await page.getByLabel('I’ll send this later: Nia Salas · Hours').check();
      expect(await top(yes)).toBe(yesAt);
      await yes.check();
      expect(await top(yes)).toBe(yesAt);
      const addRaises = page.getByRole('button', { name: 'Add raises' });
      const vacation = page.getByRole('button', { name: 'Vacation or time off' });
      const before = [await top(addRaises), await top(vacation)];
      release();
      await expect(page.getByText('Loans taken out of pay (1)')).toBeVisible();
      expect([await top(addRaises), await top(vacation)]).toEqual(before);
      await expect(page.getByText('Count each week on its own. Only hours past 40 in one week are overtime.')).toBeVisible();
      await shot('add-buttons', page.getByRole('group', { name: 'Add something else' }));

      // The blank sheet is beside its file box, under the same name.
      const download = page.waitForEvent('download');
      await page.getByRole('button', { name: 'Download a blank tips & loans Excel file' }).click();
      expect((await download).suggestedFilename()).toBe(`Tips & loans Excel file ${PAYDAY}.xlsx`);
      await shot('blank-sheet', page.getByRole('button', { name: 'Download a blank tips & loans Excel file' }));

      // Eleven raises: every press and every amount typed is one action.
      let actions = 0;
      const act = async (step: () => Promise<unknown>): Promise<void> => { actions += 1; await step(); };
      const card = page.getByRole('region', { name: 'Raises' });
      await act(() => addRaises.click());
      await expect(card.getByRole('searchbox', { name: 'Search people' })).toBeFocused();
      await act(() => page.keyboard.press('Enter'));
      for (const name of names) {
        const line = card.locator(`[data-person="${idOf(name)}"]`);
        await expect(line.locator('input')).toBeFocused();
        if (raised.includes(name)) await act(() => page.keyboard.type('17'));
        if (name === 'Cai Torres') await shot('raises-open', line);
        await act(() => page.keyboard.press(name === 'Ben Cruz' ? 'Tab' : 'Enter'));
      }
      await expect(card.getByRole('button', { name: 'Done with raises' })).toBeFocused();
      await act(() => page.keyboard.press('Enter'));
      expect(actions).toBeLessThanOrEqual(30);
      test.info().annotations.push({ type: 'raise actions', description: String(actions) });
      const folded = card.getByRole('list', { name: 'Raises' });
      await expect(folded.getByRole('listitem')).toHaveCount(11);
      await shot('raises-done', card.getByRole('heading', { name: 'Raises' }));

      // A search never drops a raise that's typed.
      await card.getByRole('button', { name: 'Add more raises' }).click();
      await card.getByRole('searchbox').fill('dee');
      await expect(card.getByText('11 raises (11 not shown by this search)')).toBeVisible();
      await expect(card.locator('input[data-new-pay]')).toHaveCount(1);
      await card.getByRole('button', { name: 'Done with raises' }).click();
      await expect(folded.getByRole('listitem')).toHaveCount(11);
      await folded.getByRole('button', { name: 'Different start date for Max Taitano' }).click();
      await folded.getByLabel('Start date for Max Taitano').fill('2026-12-07');

      // One press opens a row on its first box, with people first name first.
      await vacation.click();
      const person = page.getByLabel('Employee', { exact: true });
      await expect(person).toBeFocused();
      expect((await person.locator('option').allTextContents()).filter(text => names.includes(text))).toEqual(names);
      await person.selectOption({ label: 'Hana Lujan' });
      await page.getByLabel('Hours', { exact: true }).fill('16');
      await page.getByRole('button', { name: 'Deduction or insurance' }).click();
      const deduction = page.locator('[data-change-row]').last();
      await expect(deduction.getByLabel('Employee', { exact: true })).toBeFocused();
      await deduction.getByLabel('Employee', { exact: true }).selectOption({ label: 'Dee Santos' });
      await expect(deduction.getByLabel('Start, keep going or stop?').locator('option')).toHaveText(['Choose', 'Start', 'Keep going', 'Stop']);
      await deduction.getByLabel('Start, keep going or stop?').selectOption('stop');
      await deduction.getByRole('textbox', { name: 'Deduction' }).fill('Auto insurance');
      await shot('added-rows', deduction);

      await page.getByLabel('Revel hours report (PDF)', { exact: true }).setInputFiles({ name: 'hours.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4 synthetic') });
      await page.getByLabel('Attach the Excel file').check();
      await page.getByLabel('Tips & loans Excel file', { exact: true }).setInputFiles({ name: 'tips.xlsx', mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', buffer: Buffer.from('PK synthetic') });
      await page.getByRole('button', { name: `Send to ${FIRM}` }).click();
      await expect.poll(() => sent.length).toBe(1);
      const raises = (): Sent[] => sent.at(-1)!.filter(row => row.kind === 'wage_change');
      expect(raises().map(row => row.employee_id).sort((a, b) => a - b)).toEqual(raised.map(idOf));
      expect(new Set(raises().map(row => `${row.new_wage} ${row.wage_unit} ${row.wage_per}`))).toEqual(new Set(['17 hourly hour']));
      expect(raises().filter(row => row.effective_date === '2026-11-30')).toHaveLength(10);
      expect(raises().find(row => row.employee_id === idOf('Max Taitano'))!.effective_date).toBe('2026-12-07');

      // The sent page says it in the same words, with Edit on each line and the blank sheet.
      const line = page.getByRole('listitem').filter({ hasText: 'Vacation or time off: Hana Lujan' });
      await expect(line).toBeVisible();
      await expect(page.getByRole('listitem').filter({ hasText: 'Deduction or insurance: Dee Santos' })).toContainText('Stop: Auto insurance');
      await expect(page.getByRole('button', { name: 'Download a blank tips & loans Excel file' })).toBeVisible();
      await shot('sent-edit', line);

      // Fix one line: the form opens on that row, stays there when the lists arrive, and nothing else changes.
      await page.getByRole('button', { name: 'Dismiss notification' }).click();
      held = new Promise<void>(resolve => { release = resolve; });
      await page.getByRole('button', { name: 'Edit Vacation or time off for Hana Lujan' }).click();
      const row = page.locator('[data-change-row]').filter({ has: page.getByLabel('Hours', { exact: true }) });
      await expect(row).toBeInViewport();
      expect(await row.evaluate(element => element.contains(document.activeElement))).toBe(true);
      const rowAt = await top(row);
      release();
      await expect(folded.getByText('$15.00 → $17.00 an hour')).toHaveCount(11);
      expect(await top(row)).toBe(rowAt);
      await shot('edit-one-line');
      await row.getByLabel('Hours', { exact: true }).fill('24');
      await page.getByRole('button', { name: 'Send update' }).click();
      await expect.poll(() => sent.length).toBe(2);
      expect(raises()).toHaveLength(11);
      expect(sent[1].find(change => change.kind === 'paid_leave')).toMatchObject({ employee_id: idOf('Hana Lujan'), hours: '24' });
      expect(sent[1].find(change => change.kind === 'deduction')).toMatchObject({ deduction_action: 'stop', description: 'Auto insurance' });
    });
  });
}
