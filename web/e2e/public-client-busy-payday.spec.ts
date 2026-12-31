import { expect, test, type Locator, type Page, type Route } from '@playwright/test';
import { DEFAULT_MOSA_DESCRIPTOR } from '../src/lib/importSources';

// A client's busy payday on the send page, at phone and computer widths, every
// API call mocked with made-up people and pay: hours they'll send later, eleven
// raises, a vacation, a deduction to stop and two people going to direct deposit,
// then the late hours and one line fixed after sending.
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
  extra_hours_config: { mode: 'split', overtime_mode: 'source_reports', overtime_past_40_only: true, workweeks: [] },
  still_needed: [] as unknown[],
};
type Sent = Record<string, unknown> & { kind: string; employee_id: number };
const LABELS: Record<string, string> = { extra_hours: 'Hours not in the Revel report', paid_leave: 'Vacation or time off', wage_change: 'Raise', deduction: 'Deduction or insurance', direct_deposit_addition: 'Switch to direct deposit' };

const json = (route: Route, body: unknown, status = 200): Promise<void> => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });

/** The payday as the server has it after what the client sent. */
function answered(changes: Sent[], revision: number): typeof period {
  const doc = (id: number, role: string, file_name: string) => ({ role, file_name, file_size: 2048, document: {
    id, title: file_name, file_name, content_type: 'application/pdf', file_size: 2048, category: 'payroll_source', created_at: '2026-12-14T02:00:00Z',
    visible_to_client: true, shared_by_staff: false, uploaded_by_id: 41, preview_status: 'not_required', preview_available: false, scan_status: 'clean' } });
  return { ...period, status: 'submitted', status_label: 'Sent', client_state: 'files_sent', current_revision: revision,
    still_needed: changes.some(row => row.standing_change_id === 5 && row.later) ? [{ standing_change_id: 5, kind: 'extra_hours', employee_name: 'Nia Salas', text: 'hours for Nia Salas' }] : [], last_submitted_at: `2026-12-14T0${revision}:00:00Z`,
    submissions: [{ id: revision, revision, current: true, superseded: false, submitted_at: `2026-12-14T0${revision}:00:00Z`, submitted_by_name: 'Wren Example', acknowledged_at: null, acknowledged_by_name: null,
      no_changes: false, notes: null, changes_link_url: null, workbook_choice: 'attach',
      changes: changes.map(row => ({ ...row, label: LABELS[row.kind], employee_name: names[row.employee_id - 11] })),
      documents: [doc(501, 'revel_payroll', 'hours.pdf'), doc(502, 'changes_workbook', 'tips.xlsx')] }] };
}

/** The client's side of the server, for made-up people. */
async function mockPayday(page: Page): Promise<{ sent: Sent[][]; later: Record<string, unknown>[]; lists: { release: () => void; hold: () => void } }> {
  const sent: Sent[][] = [];
  // The people and their loans arrive when a test lets them.
  const lists = { release: (): void => {}, held: Promise.resolve(), hold: (): void => { lists.held = new Promise<void>(resolve => { lists.release = resolve; }); } };
  lists.hold();
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: { id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager',
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97] } }));
  await page.route('**/api/v1/companies', route => json(route, { companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97 }));
  await page.route('**/api/v1/client/employees**', async route => { await lists.held; await json(route, { data: people, meta: { current_page: 1, total_pages: 1, total_count: people.length, per_page: 100 } }); });
  await page.route('**/api/v1/client/employee_loans', async route => { await lists.held; await json(route, { data: [{ employee_id: 12, employee_name: 'Ben Cruz', amount: '50.00', schedule: 'every_payday', left: '350.00' }] }); });
  await page.route('**/api/v1/client/payroll_submission_periods/9', route => json(route, { data: sent.length ? answered(sent.at(-1)!, sent.length) : period }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/check_hours_report', route => json(route, { data: { matches: true } }));
  await page.route('**/api/v1/client/payroll_submission_periods/9/submissions', route => {
    const body = route.request().postDataBuffer()!.toString('utf8');
    sent.push(JSON.parse(/name="changes"\r\n\r\n([^\r]*)\r\n/.exec(body)![1]) as Sent[]);
    return json(route, { outcome: 'created', data: answered(sent.at(-1)!, sent.length) });
  });
  const later: Record<string, unknown>[] = [];
  await page.route('**/api/v1/client/payroll_submission_periods/9/answer_later', route => {
    later.push(route.request().postDataJSON() as Record<string, unknown>);
    const answer = later.at(-1)!.answer as Sent;
    sent.push(sent.at(-1)!.map(row => row.standing_change_id === answer.standing_change_id ? answer : row));
    return json(route, { outcome: 'created', data: answered(sent.at(-1)!, sent.length) });
  });
  await page.route('**/api/v1/client/payroll_submission_periods/9/template**', route => route.fulfill({ contentType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    headers: { 'Content-Disposition': 'attachment; filename="other-name.xlsx"' }, body: Buffer.from('PK synthetic') }));
  return { sent, later, lists };
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.use({ viewport: size, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a busy payday: hours later, eleven raises, time off and a deduction, then one line fixed', async ({ page }) => {
      const { sent, later, lists } = await mockPayday(page);

      const shot = async (name: string, target?: Locator): Promise<void> => {
        expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
        if (!process.env.EVIDENCE_DIR) return;
        await target?.evaluate(element => element.scrollIntoView({ block: 'center' }));
        await page.waitForTimeout(150);
        await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-${name}.png`, animations: 'disabled' });
      };
      // How far down the form a control is, wherever the page is scrolled to, in the page's own fonts.
      const top = (control: Locator): Promise<number> => control.evaluate(async element => { await document.fonts.ready; return Math.round(element.getBoundingClientRect().top - document.querySelector('#send-files-title')!.getBoundingClientRect().top); });

      // The page stays put under a tap, and when the lists arrive late.
      await page.goto('/payroll-files/9');
      const yes = page.getByLabel('Yes, add what changed');
      await expect(yes).toBeVisible();
      const yesAt = await top(yes);
      await page.getByLabel('I’ll send this later: Nia Salas · Hours').check();
      expect(await top(yes)).toBe(yesAt);
      await yes.check();
      expect(await top(yes)).toBe(yesAt);
      // Not to be opened before the people are there; the same button either way.
      const addRaises = page.getByRole('region', { name: 'Raises' }).getByRole('button', { name: /^(Loading people…|Add raises)$/ });
      await expect(addRaises).toBeDisabled();
      const vacation = page.getByRole('button', { name: 'Vacation or time off' });
      const before = [await top(addRaises), await top(vacation)];
      lists.release();
      await expect(page.getByText('Loans taken out of pay (1)')).toBeVisible();
      expect([await top(addRaises), await top(vacation)]).toEqual(before);
      await expect(addRaises).toBeEnabled();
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
      await expect(card.getByRole('status').filter({ hasText: '11 raises (11 not shown by this search)' })).toBeVisible();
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
      for (const name of ['Ben Cruz', 'Kai Aguon']) {
        await page.getByRole('button', { name: 'Switch to direct deposit', exact: true }).click();
        const deposit = page.locator('[data-change-row]').last().getByLabel('Employee', { exact: true });
        await expect(deposit).toBeFocused();
        await deposit.selectOption({ label: name });
      }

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
      for (const name of ['Ben Cruz', 'Kai Aguon']) await expect(page.getByRole('listitem').filter({ hasText: `Switch to direct deposit: ${name}` })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Download a blank tips & loans Excel file' })).toBeVisible();
      await shot('sent-edit', line);

      // The late hours go on their own, once they're known.
      await page.getByRole('button', { name: 'Dismiss notification' }).click();
      await page.getByRole('button', { name: 'Add hours for Nia Salas' }).click();
      const late = page.getByRole('form', { name: 'Add hours for Nia Salas' });
      await late.getByLabel('Regular hours: Nia Salas · Hours').fill('12');
      await shot('late-hours', late);
      await late.getByRole('button', { name: `Send to ${FIRM}` }).click();
      await expect(page.getByText(/^Still needed/)).toHaveCount(0);
      expect(later).toHaveLength(1);
      expect(later[0]).toMatchObject({ based_on_revision: 1, answer: { kind: 'extra_hours', standing_change_id: 5, employee_id: idOf('Nia Salas'), regular_hours: '12' } });

      // Fix one line: the form opens on that row, stays there when the lists arrive, and nothing else changes.
      await page.getByRole('button', { name: 'Dismiss notification' }).click();
      lists.hold();
      await page.getByRole('button', { name: 'Edit Vacation or time off for Hana Lujan' }).click();
      const row = page.locator('[data-change-row]').filter({ has: page.getByLabel('Hours', { exact: true }) });
      await expect(row).toBeInViewport();
      expect(await row.evaluate(element => element.contains(document.activeElement))).toBe(true);
      const rowAt = await top(row);
      lists.release();
      await expect(folded.getByText('$15.00 → $17.00 an hour')).toHaveCount(11);
      expect(await top(row)).toBe(rowAt);
      // Send and Cancel stay at the bottom of the screen, over none of the row being fixed.
      const bar = page.locator('[data-send-bar]');
      const box = async (target: Locator): Promise<{ y: number; bottom: number }> => { const { y, height } = (await target.boundingBox())!; return { y, bottom: y + height }; };
      await expect(bar.getByRole('button', { name: 'Send update' })).toBeInViewport({ ratio: 1 });
      await expect(bar.getByRole('button', { name: 'Cancel' })).toBeInViewport({ ratio: 1 });
      expect((await box(row.getByLabel('Hours', { exact: true }))).bottom).toBeLessThan((await box(bar)).y);
      await shot('edit-one-line');
      const notes = page.getByLabel(`Notes for ${FIRM} (optional)`);
      await notes.focus();
      expect((await box(notes)).bottom).toBeLessThan((await box(bar)).y);
      await row.getByLabel('Hours', { exact: true }).fill('24');
      await page.getByRole('button', { name: 'Send update' }).click();
      await expect.poll(() => sent.length).toBe(3);
      // Only the vacation is different: the late hours, every raise, the deduction and both deposits go again as they were.
      expect(sent[2].map(change => change.kind).sort()).toEqual([...Array(11).fill('wage_change'), 'deduction', 'direct_deposit_addition', 'direct_deposit_addition', 'extra_hours', 'paid_leave'].sort());
      const inOrder = (changes: Sent[]): Sent[] => [...changes].sort((a, b) => `${a.kind} ${a.employee_id}`.localeCompare(`${b.kind} ${b.employee_id}`));
      expect(inOrder(sent[2])).toEqual(inOrder(sent[1]).map(change => change.kind === 'paid_leave' ? { ...change, hours: '24' } : change));

      // Edit on a raise opens the list on that box, with the list's own bar above Send.
      await page.getByRole('button', { name: 'Edit Raise for Cai Torres' }).click();
      const cai = card.locator(`[data-person="${idOf('Cai Torres')}"] input`);
      await expect(cai).toBeFocused();
      const done = card.getByRole('button', { name: 'Done with raises' });
      await expect(done).toBeInViewport({ ratio: 1 });
      await expect(bar.getByRole('button', { name: 'Send update' })).toBeInViewport({ ratio: 1 });
      expect((await box(done)).bottom).toBeLessThanOrEqual((await box(bar)).y);
      expect((await box(cai)).bottom).toBeLessThan((await box(done)).y);
      await shot('edit-a-raise');
    });

    test('Enter in a dropdown or a box never sends the payday', async ({ page }) => {
      const { lists } = await mockPayday(page);
      lists.release();
      await page.goto('/payroll-files/9');
      await page.getByLabel('Yes, add what changed').check();
      await page.getByRole('button', { name: 'Vacation or time off' }).click();
      const line = page.getByRole('listitem').filter({ hasText: 'Vacation or time off' }).first();
      const person = line.getByLabel('Employee');
      await person.selectOption({ index: 1 });
      for (const field of [person, line.getByLabel('Hours', { exact: true }), page.getByLabel('Yes, add what changed')]) {
        await field.focus();
        await page.keyboard.press('Enter');
        await expect(field).toBeFocused();
        await expect(page.getByRole('alert').filter({ hasText: /not sent|Fix/ })).toHaveCount(0);
      }
    });

    test('eleven raises from a list of names, by search, with only the keyboard', async ({ page }) => {
      const { lists } = await mockPayday(page);
      lists.release();
      await page.goto('/payroll-files/9');
      await page.getByLabel('Yes, add what changed').check();
      const card = page.getByRole('region', { name: 'Raises' });
      const add = card.getByRole('button', { name: 'Add raises' });
      await expect(add).toBeEnabled();
      await add.focus();
      let actions = 0;
      const press = async (): Promise<void> => { actions += 1; await page.keyboard.press('Enter'); };
      const typed = async (text: string): Promise<void> => { actions += 1; await page.keyboard.type(text); };
      const search = card.getByRole('searchbox', { name: 'Search people' });
      await press();
      for (const name of [...raised].reverse()) {
        await expect(search).toBeFocused();
        await typed(name.split(' ')[0].toLowerCase());
        // "ana" is also in Hana; the person with that first name comes first.
        await expect(card.locator('[data-person]').first().locator('strong')).toHaveText(name.split(' ')[0]);
        if (name === 'Ana Reyes' && process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-raises-search.png`, animations: 'disabled' });
        await press();
        await expect(card.locator(`[data-person="${idOf(name)}"] input`)).toBeFocused();
        await typed('17');
        await press();
      }
      await expect(search).toBeFocused();
      await expect(search).toHaveValue('');
      expect(actions).toBeLessThanOrEqual(45);
      test.info().annotations.push({ type: 'raise actions by search', description: String(actions) });
      await expect(card.getByText('11 raises', { exact: true })).toBeVisible();
      await card.getByRole('button', { name: 'Show them' }).click();
      await expect(card.locator('[data-person]')).toHaveCount(11);
      await expect(card.locator('[data-person]').first()).toBeInViewport();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0);
      if (process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-raises-show-them.png`, animations: 'disabled' });

      // A pay that isn't a number is said beside the person without moving the next box.
      const [ana, ben] = ['Ana Reyes', 'Ben Cruz'].map(name => card.locator(`[data-person="${idOf(name)}"]`));
      const gap = async (): Promise<number> => (await ben.boundingBox())!.y - (await ana.boundingBox())!.y;
      const was = await gap();
      await ana.locator('input').fill('“17”');
      await ben.locator('input').click();
      await expect(ana.getByRole('alert')).toHaveText('Not a number');
      expect(await gap()).toBe(was);
      if (process.env.EVIDENCE_DIR) await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${size.width}-raises-not-a-number.png`, animations: 'disabled' });
    });
  });
}
