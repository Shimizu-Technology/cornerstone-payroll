import { expect as baseExpect, request, test, type Browser, type Locator, type Page } from '@playwright/test';
import JSZip from 'jszip';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

// A restaurant sends its Revel report and the filled-in Excel, types hours for
// someone who isn't in Revel and vacation for someone who is, and both checks
// come out right without staff typing any hours. Real server, synthetic client
// (PayItemWorkflowQaFixture#client_hours).
const expect = baseExpect.configure({ timeout: 15_000 });

interface Person { id: number; name: string }
interface Fixture { accountant_email: string; client_hours: { company_id: number; client_email: string; period_ref: string; pay_period_id: number; in_report: Person; not_in_report: Person; revel_pdf: string } }
interface Item { employee_id: number; hours_worked: string; overtime_hours: string; pto_hours: string; gross_pay: string; loan_deduction: string | null }

if (process.env.E2E_PAY_ITEMS_LANE !== 'true') throw new Error('Client hours needs the isolated synthetic pay-items lane.');
const fixture = JSON.parse(readFileSync(process.env.E2E_FIXTURE_PATH || resolve('.e2e-fixtures/pay-items.json'), 'utf8')) as Fixture;
const cafe = fixture.client_hours;
const apiBase = process.env.E2E_API_URL || `http://127.0.0.1:${process.env.E2E_API_PORT || '4317'}/api/v1/`;
const jamie = cafe.in_report.name;
const rowan = cafe.not_in_report.name;

async function openAs(browser: Browser, email: string): Promise<Page> {
  const context = await browser.newContext({ viewport: { width: 1280, height: 900 }, acceptDownloads: true, extraHTTPHeaders: { 'X-E2E-User-Email': email } });
  return context.newPage();
}

/** Checks both widths; EVIDENCE_DIR also saves a picture of each. */
async function atBothWidths(page: Page, name: string, part: Locator, heights: [number, number]): Promise<void> {
  for (const [width, height] of [[390, heights[0]], [1280, heights[1]]]) {
    await page.setViewportSize({ width, height });
    await part.scrollIntoViewIfNeeded();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    if (process.env.EVIDENCE_DIR) await page.screenshot({ path: resolve(process.env.EVIDENCE_DIR, `${width}-${name}.png`) });
  }
}

/** Types into the downloaded template's cells, as a person would. */
async function fillCells(xlsx: Buffer, sheetName: string, cells: Record<string, string | number>): Promise<Buffer> {
  const zip = await JSZip.loadAsync(xlsx);
  const names = [...(await zip.file('xl/workbook.xml')!.async('string')).matchAll(/<sheet [^>]*name="([^"]+)"/g)].map(match => match[1].replace('&amp;', '&'));
  const path = `xl/worksheets/sheet${names.indexOf(sheetName) + 1}.xml`;
  let xml = await zip.file(path)!.async('string');
  for (const [address, value] of Object.entries(cells)) {
    const cell = new RegExp(`<c r="${address}"([^>]*?)(?:/>|>.*?</c>)`, 's');
    expect(xml).toMatch(cell);
    xml = xml.replace(cell, (_all, attributes: string) => `<c r="${address}"${attributes.replace(/ t="[^"]*"/, '')}${typeof value === 'string' ? ` t="inlineStr"><is><t>${value}</t></is>` : `><v>${value}</v>`}</c>`);
  }
  zip.file(path, xml);
  return zip.generateAsync({ type: 'nodebuffer' });
}

test('hours for someone not in Revel and vacation reach both checks without staff typing hours', async ({ browser }) => {
  test.setTimeout(150_000);
  const client = await openAs(browser, cafe.client_email);
  await client.goto(`/payroll-files/${cafe.period_ref}`);
  await expect(client.getByText(/Anything not in the Revel report: hours for someone who isn’t in Revel, vacation, a new hire, a raise/)).toBeVisible({ timeout: 25_000 });

  const download = client.waitForEvent('download');
  await client.getByRole('button', { name: 'Download Excel template (.xlsx)' }).click();
  const template = readFileSync(await (await download).path());
  if (process.env.EVIDENCE_DIR) writeFileSync(resolve(process.env.EVIDENCE_DIR, 'template.xlsx'), template);
  const loanWorkbook = await fillCells(template, 'DEDUCTIONS & LOANS', { A2: cafe.not_in_report.id, B2: rowan, G2: 'KEEP', H2: 25 });
  await client.getByLabel('Revel hours report (PDF)', { exact: true }).setInputFiles({ name: 'revel.pdf', mimeType: 'application/pdf', buffer: Buffer.from(cafe.revel_pdf, 'base64') });
  await client.getByLabel('Attach the Excel file').check();
  await client.locator('input[type="file"][accept*=".xlsx"]').first()
    .setInputFiles({ name: 'tips-and-loans.xlsx', mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', buffer: loanWorkbook });

  await client.getByLabel(`Regular hours: ${rowan} · Hours`).fill('10');
  await client.getByLabel(`Overtime hours: ${rowan} · Hours`).fill('0');
  await client.getByLabel('Yes, add what changed').check();
  await expect(client.getByLabel('Add a change').getByRole('option')).toContainText(['Hours not in the Revel report', 'Owner pay', 'Vacation or other paid time off']);
  await client.getByLabel('Add a change').selectOption('paid_leave');
  await client.getByRole('button', { name: 'Add change' }).click();
  await client.getByLabel('Employee', { exact: true }).selectOption({ label: jamie });
  await client.getByLabel('Hours', { exact: true }).fill('16');
  await atBothWidths(client, 'send-page', client.getByRole('button', { name: /^Send to / }), [2700, 2000]);
  await client.getByRole('button', { name: /^Send to / }).click();
  await expect(client.getByRole('listitem').filter({ hasText: `Vacation or other paid time off: ${jamie} · 16 hours` })).toBeVisible();
  await client.context().close();

  const staff = await openAs(browser, fixture.accountant_email);
  await staff.goto(`/companies/${cafe.company_id}/payroll-submissions/${cafe.period_ref}`);
  await staff.getByRole('button', { name: 'Use the client’s files' }).click();
  const review = staff.getByRole('dialog');
  const changes = review.getByRole('region', { name: 'From the client\'s changes' });
  await expect(changes.getByRole('heading', { name: `Vacation or other paid time off: ${jamie}` })).toBeVisible();
  await expect(changes.getByRole('region', { name: `Paid time off for ${jamie}` })).toContainText('16 hours × $15.00');
  await expect(changes.getByRole('region', { name: `Paid time off for ${jamie}` })).toContainText('$240.00');
  // Rowan's row in the review says whose hours it uses, and follows staff's choice.
  const usesClientHours = review.getByText('Not in the Revel report. Uses the client’s 10 hours above.').filter({ visible: true });
  const enterHours = review.getByText(/^No Revel hours\. Enter the hours from the client/).filter({ visible: true });
  await expect(usesClientHours).toHaveCount(1);
  await expect(enterHours).toHaveCount(0);
  const decline = changes.getByLabel(`Don’t apply this change for ${rowan}`);
  await decline.check();
  await expect(enterHours).toHaveCount(1);
  await expect(usesClientHours).toHaveCount(0);
  await decline.uncheck();
  await expect(usesClientHours).toHaveCount(1);
  const apply = review.getByRole('button', { name: /Apply Import/ });
  await expect(apply).toBeDisabled();
  await review.getByRole('button', { name: 'Hide', exact: true }).click();
  await atBothWidths(staff, 'staff-review', changes.getByRole('checkbox', { name: /^I checked the/ }), [1500, 1200]);
  await changes.getByLabel(/I checked the pay, hours and vacation/).check();
  await expect(apply).toBeEnabled();
  await apply.click();
  await expect(review.getByRole('button', { name: 'Close', exact: true })).toBeVisible();

  const api = await request.newContext({ baseURL: apiBase, extraHTTPHeaders: { 'X-E2E-User-Email': fixture.accountant_email, 'X-Company-Id': String(cafe.company_id) } });
  const calculated = await api.post(`admin/pay_periods/${cafe.pay_period_id}/run_payroll`);
  expect(calculated.ok(), await calculated.text()).toBeTruthy();
  // The server answers 200 even when somebody couldn't be calculated.
  const { results } = await calculated.json() as { results: { success: { employee_id: number }[]; errors: unknown[] } };
  expect(results.errors).toEqual([]);
  expect(results.success.map(row => row.employee_id).sort()).toEqual([cafe.in_report.id, cafe.not_in_report.id].sort());
  const items = (await (await api.get(`admin/pay_periods/${cafe.pay_period_id}`)).json()).pay_period.payroll_items as Item[];
  const check = (person: Person) => items.find(item => item.employee_id === person.id)!;
  expect(items).toHaveLength(2);
  // 64 worked hours and 16 hours of vacation at $15, no overtime.
  expect([check(cafe.in_report).hours_worked, check(cafe.in_report).overtime_hours, check(cafe.in_report).pto_hours, check(cafe.in_report).gross_pay].map(Number)).toEqual([64, 0, 16, 1200]);
  // 10 hours at $20, with the $25 loan payment once.
  expect([check(cafe.not_in_report).hours_worked, check(cafe.not_in_report).pto_hours, check(cafe.not_in_report).gross_pay, check(cafe.not_in_report).loan_deduction].map(Number)).toEqual([10, 0, 200, 25]);
  await api.dispose();
  await staff.context().close();
});
