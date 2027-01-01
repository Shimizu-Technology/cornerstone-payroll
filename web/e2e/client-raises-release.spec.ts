import { expect as baseExpect, request, test, type Browser, type Locator, type Page } from '@playwright/test';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

// A busy payday: eleven raises, someone who isn't in the report and whose hours
// come later, vacation, two people starting direct deposit and an insurance to
// stop. Staff decide the raises once, before importing, and every check comes
// out at the new pay. Real server, synthetic client
// (PayItemWorkflowQaFixture#client_raises).
const expect = baseExpect.configure({ timeout: 15_000 });

interface Person { id: number; name: string }
interface Fixture { admin_email: string; client_raises: { company_id: number; client_email: string; period_ref: string; pay_period_id: number; raised: Person[]; away: Person; insurance_id: number; revel_pdf: string } }
interface Item { employee_id: number; hours_worked: string; overtime_hours: string; pto_hours: string; gross_pay: string; effective_payment_delivery_method: string }

if (process.env.E2E_PAY_ITEMS_LANE !== 'true') throw new Error('Client raises needs the isolated synthetic pay-items lane.');
const fixture = JSON.parse(readFileSync(process.env.E2E_FIXTURE_PATH || resolve('.e2e-fixtures/pay-items.json'), 'utf8')) as Fixture;
const bistro = fixture.client_raises;
const apiBase = process.env.E2E_API_URL || `http://127.0.0.1:${process.env.E2E_API_PORT || '4317'}/api/v1/`;
const { raised, away } = bistro;
const late = raised[raised.length - 1];
const depositors = [raised[2], raised[3]];
// Staff change this person's pay on their page, from another day, before opening the client's list.
const onTheirPage = raised[4];

async function openAs(browser: Browser, email: string): Promise<Page> {
  const context = await browser.newContext({ viewport: { width: 1280, height: 900 }, extraHTTPHeaders: { 'X-E2E-User-Email': email } });
  return context.newPage();
}

/** Checks both widths; EVIDENCE_DIR also saves a picture of the part at each. */
async function atBothWidths(page: Page, name: string, part: Locator): Promise<void> {
  for (const width of [390, 1280]) {
    await page.setViewportSize({ width, height: 900 });
    // Tall enough that nothing in the picture is under a bar that stays put.
    const box = await part.boundingBox();
    await page.setViewportSize({ width, height: Math.max(900, Math.ceil(box!.height) + 500) });
    await part.evaluate(element => element.scrollIntoView({ block: 'center' }));
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (process.env.EVIDENCE_DIR) await part.screenshot({ path: resolve(process.env.EVIDENCE_DIR, `${width}-${name}.png`) });
  }
  await page.setViewportSize({ width: 1280, height: 900 });
}

test('eleven raises, hours sent later and the rest of a busy payday reach the checks', async ({ browser }) => {
  test.setTimeout(240_000);
  const client = await openAs(browser, bistro.client_email);
  await client.goto(`/payroll-files/${bistro.period_ref}`);
  await client.getByLabel('Revel hours report (PDF)', { exact: true }).setInputFiles({ name: 'revel.pdf', mimeType: 'application/pdf', buffer: Buffer.from(bistro.revel_pdf, 'base64') });
  await client.getByLabel('No tips or loans this period').check();
  const later = client.getByLabel(`I’ll send this later: ${late.name} · Hours`);
  await later.check();
  await expect(client.getByLabel(`Regular hours: ${late.name} · Hours`)).toBeDisabled();
  await client.getByLabel('Yes, add what changed').check();

  // One list: a person, what they're paid now, the new pay, one start date.
  const card = client.getByRole('region', { name: 'Raises' });
  await card.getByRole('button', { name: 'Add raises' }).click();
  for (const person of raised) {
    const line = card.locator(`[data-person="${person.id}"]`);
    await expect(line).toContainText('$15.00 an hour');
    await line.locator('input').fill('17');
  }
  await card.getByRole('button', { name: 'Done with raises' }).click();
  await expect(card.getByLabel('Raises start on')).toHaveValue('2026-10-01');
  await expect(card.getByRole('listitem')).toHaveCount(11);

  const add = async (button: string, person: Person): Promise<Locator> => {
    await client.getByRole('button', { name: button, exact: true }).click();
    const row = client.getByRole('listitem').filter({ has: client.getByLabel('Employee', { exact: true }) }).last();
    await row.getByLabel('Employee', { exact: true }).selectOption({ label: person.name });
    return row;
  };
  await (await add('Vacation or time off', away)).getByLabel('Hours', { exact: true }).fill('24');
  for (const person of depositors) await add('Switch to direct deposit', person);
  const insurance = await add('Deduction or insurance', away);
  await insurance.getByLabel('Start, keep going or stop?').selectOption('stop');
  await insurance.getByRole('textbox', { name: 'Deduction' }).fill('Auto insurance');
  await atBothWidths(client, '1-client-raises', card);
  await atBothWidths(client, '2-send-later', client.getByRole('group', { name: 'Payroll entries this period' }));
  await client.getByRole('button', { name: /^Send to / }).click();
  const needed = client.getByRole('group', { name: 'Still needed' });
  await expect(needed).toContainText(`Still needed: hours for ${late.name}`);

  // Staff: every raise at once, and importing waits for them.
  const staff = await openAs(browser, fixture.admin_email);
  const files = `/companies/${bistro.company_id}/payroll-submissions/${bistro.period_ref}`;
  await staff.goto(files);
  const raises = staff.getByRole('region', { name: 'Raises the client asked for' });
  await expect(raises).toContainText('11 to decide');
  const first = raises.getByRole('listitem', { name: `Raise for ${raised[0].name}` });
  await expect(first).toContainText('$15.00 → $17.00 an hour');
  await expect(first).toContainText('Also goes up: Cashier ($15.00 now)');
  await expect(raises.getByRole('listitem', { name: `Raise for ${raised[1].name}` })).toContainText('Stays the same: Cashier ($18.00)');
  await atBothWidths(staff, '3-staff-raises', raises);

  // One was put on the person's page already, from another day, so it's ticked rather than approved again.
  const api = await request.newContext({ baseURL: apiBase, extraHTTPHeaders: { 'X-E2E-User-Email': fixture.admin_email, 'X-Company-Id': String(bistro.company_id) } });
  const { revision } = (await (await api.get(`admin/employees/${onTheirPage.id}`)).json()).data.compensation_history as { revision: string };
  const changed = await api.patch(`admin/employees/${onTheirPage.id}`, { data: { employee: { pay_rate: 17, compensation_effective_on: '2026-10-05',
    compensation_change_reason: 'Raise the client called about', compensation_revision: revision, compensation_acknowledged_payroll_ids: [bistro.pay_period_id] } } });
  expect(changed.ok(), await changed.text()).toBeTruthy();
  await staff.reload();
  const there = raises.getByRole('listitem', { name: `Raise for ${onTheirPage.name}` });
  await expect(there).toContainText('Needs a look');
  await atBothWidths(staff, '7-staff-already-set-up', there);
  await there.getByRole('button', { name: `Mark the raise for ${onTheirPage.name} as already set up on their page` }).click();
  await expect(there).toContainText('Set up on their page');
  await staff.getByRole('region', { name: 'Notifications' }).getByRole('button', { name: 'Dismiss notification' }).click();

  await raises.getByRole('button', { name: 'Approve 10 raises' }).click();
  await expect(raises).toContainText('All decided');
  await expect(raises.getByText(/^Approved, starting Oct 1, 2026/)).toHaveCount(10);
  await atBothWidths(staff, '4-staff-raises-approved', raises);

  // Deductions and direct deposit are set up on the person's page, then ticked.
  const hand = staff.getByRole('region', { name: 'Deductions and direct deposit to set up' });
  await expect(hand).toContainText('3 left');
  await atBothWidths(staff, '5-staff-set-up', hand);
  for (const person of depositors) {
    await hand.getByRole('link', { name: `Open payment method for ${person.name}` }).click();
    await staff.getByRole('button', { name: 'Change how they’re paid from now on' }).click();
    await staff.getByLabel('How they’re paid from now on').selectOption('direct_deposit');
    await staff.getByRole('button', { name: 'Save payment method' }).click();
    await expect(staff.getByText('How they’re paid from now on: Direct deposit')).toBeVisible();
    await staff.goto(files);
    await hand.getByLabel(new RegExp(`^Done: ${person.name}`)).check();
  }
  await hand.getByRole('link', { name: `Open deductions for ${away.name}` }).click();
  await staff.getByTestId(`pay-item-${bistro.insurance_id}`).getByRole('button', { name: 'Stop' }).click();
  await expect(staff.getByTestId(`pay-item-${bistro.insurance_id}`).getByRole('button', { name: 'Stop' })).toHaveCount(0);
  await expect(staff.getByTestId(`pay-item-${bistro.insurance_id}`)).toContainText('Stopped. Saved.');
  await staff.goto(files);
  await hand.getByLabel(new RegExp(`^Done: ${away.name}`)).check();
  await expect(hand).toContainText('All done');

  // The client's hours come in on their own; nobody is asked about the raises again.
  await needed.getByRole('button', { name: `Add hours for ${late.name}` }).click();
  await atBothWidths(client, '6-client-adds-later', needed);
  await client.getByLabel(`Regular hours: ${late.name} · Hours`).fill('40');
  await client.getByLabel(`Overtime hours: ${late.name} · Hours`).fill('0');
  // This page was open while the raise was approved, so it says the pay changed, then sends with the new pay.
  const laterForm = client.getByRole('form', { name: `Add hours for ${late.name}` });
  await laterForm.getByRole('button', { name: /^Send/ }).click();
  await expect(laterForm.getByRole('alert')).toContainText('rate is now $17.00, not $15.00');
  await expect(laterForm).toContainText('Cleaning · $17.00/hr');
  await laterForm.getByRole('button', { name: /^Send/ }).click();
  await expect(needed).toHaveCount(0);
  await client.context().close();
  await staff.goto(files);
  await expect(raises).toContainText('All decided');
  await expect(hand).toContainText('All done');

  await staff.getByRole('button', { name: 'Use the client’s files' }).click();
  const review = staff.getByRole('dialog');
  const changes = review.getByRole('region', { name: 'From the client\'s changes' });
  await expect(changes.getByRole('region', { name: `Paid time off for ${away.name}` })).toContainText('24 hours × $15.00');
  // Blake's two jobs pay differently, so staff say which one the report's hours are for.
  const job = review.getByLabel(`Job and rate for ${raised[1].name}`).filter({ visible: true });
  await job.selectOption({ label: (await job.locator('option', { hasText: 'Server' }).textContent())! });
  await changes.getByLabel(/I checked the pay, hours and vacation/).check();
  const apply = review.getByRole('button', { name: /Apply Import/ });
  await expect(apply).toBeEnabled();
  await apply.click();
  await expect(review.getByRole('button', { name: 'Close', exact: true })).toBeVisible();

  const calculated = await api.post(`admin/pay_periods/${bistro.pay_period_id}/run_payroll`);
  expect(calculated.ok(), await calculated.text()).toBeTruthy();
  // The server answers 200 even when somebody couldn't be calculated.
  const { results } = await calculated.json() as { results: { success: unknown[]; errors: unknown[] } };
  expect(results.errors).toEqual([]);
  const items = (await (await api.get(`admin/pay_periods/${bistro.pay_period_id}`)).json()).pay_period.payroll_items as Item[];
  const check = (person: Person): number[] => { const item = items.find(row => row.employee_id === person.id)!; return [item.hours_worked, item.overtime_hours, item.pto_hours, item.gross_pay].map(Number); };
  expect(items).toHaveLength(12);
  // 70 hours at the new $17, though Revel still had $15.
  for (const person of raised.slice(0, -1)) expect(check(person)).toEqual([70, 0, 0, 1190]);
  // The hours that came later, at the new pay too.
  expect(check(late)).toEqual([40, 0, 0, 680]);
  // 56 hours and 24 hours of vacation at $15.
  expect(check(away)).toEqual([56, 0, 24, 1200]);
  // Direct deposit for the two who asked, and nothing taken out for the insurance.
  expect(items.filter(item => item.effective_payment_delivery_method === 'direct_deposit').map(item => item.employee_id).sort()).toEqual(depositors.map(person => person.id).sort());
  expect(JSON.stringify(items.find(item => item.employee_id === away.id))).not.toContain('Auto insurance');
  await api.dispose();
  await staff.context().close();
});
