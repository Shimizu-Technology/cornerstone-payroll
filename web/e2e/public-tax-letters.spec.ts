import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { expect, test, type Page, type Route } from '@playwright/test';
import type { TaxReturnDetail } from '@/services/tax-practice';

const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 800 }];
const TODAY = '2027-01-12';
const LONG_NAME = 'Example Longname Community Arts and Outdoor Education Cooperative of the Imaginary Northern Islands';
const CLIENT = { id: 12, client_type: 'business', display_name: LONG_NAME, business_name: LONG_NAME, phone: '671-555-0125', archived: false };
const TAX = {
  kind: 'tax', id: 71, client_name: LONG_NAME, agency: 'guam_drt', number: 'DEMO-172', subject: 'Review a missing form',
  due_on: null, assignee_name: null, assigned_to_id: null, answered: false,
};
const PAYROLL = {
  ...TAX, kind: 'payroll', id: 84, client_name: 'Imaginary Harbor Bakery', agency: 'irs',
  number: 'DEMO-941', subject: 'Verify a payroll record', due_on: '2027-01-10',
};
const PAYROLL_DETAIL = {
  id: PAYROLL.id, company_id: 2, company_name: PAYROLL.client_name, module_enabled: true, is_demo: false,
  agency: 'irs', agency_label: 'IRS', notice_code: PAYROLL.number, title: PAYROLL.subject,
  notice_date: '2027-01-08', received_on: '2027-01-09', response_due_on: PAYROLL.due_on, status: 'open',
  overdue: true, lock_version: 0, events: [], documents: [], proof_history_documents: [],
};
const PDF = { name: 'example-letter.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4\n% Fictional example\n%%EOF') };
const STAFF = [{ id: 3, name: 'Example Preparer' }, { id: 7, name: 'Example Reviewer' }];

type Row = Omit<typeof TAX, 'due_on' | 'assigned_to_id' | 'assignee_name'> & {
  due_on: string | null; assigned_to_id: number | null; assignee_name: string | null;
};
type Data = Record<string, unknown>;

function detail(row: Row): Pick<TaxReturnDetail,
  'id' | 'tax_client_id' | 'client_display_name' | 'tax_year' | 'return_type' | 'form_type' | 'jurisdiction' |
  'due_on' | 'notice_number' | 'assigned_to' | 'filing_status' | 'signature_status' | 'payment_status' |
  'notice_category' | 'notes' | 'income_sources' | 'events' | 'fee_line_items' | 'document_count'
> {
  return {
    id: row.id, tax_client_id: CLIENT.id, client_display_name: row.client_name, tax_year: 2027, return_type: 'notice',
    form_type: row.subject, jurisdiction: 'guam', due_on: row.due_on, notice_number: row.number,
    assigned_to: STAFF.find((staff) => staff.id === row.assigned_to_id) ?? null, filing_status: 'not_filed',
    signature_status: 'not_needed', payment_status: 'unpaid', notice_category: 'income_tax',
    notes: '', income_sources: [], events: [], fee_line_items: [], document_count: 0,
  };
}

class LettersFixture {
  tax: Row[];
  updates: Data[] = [];
  starts: Data[] = [];
  uploads = 0;
  failUpload = false;
  refuseUpdate = false;
  pageSize?: number;

  constructor(private payroll: boolean, empty = false) {
    this.tax = empty ? [] : [{ ...TAX }];
  }

  async open(page: Page, path: string): Promise<void> {
    await page.clock.setFixedTime(new Date(`${TODAY}T02:00:00Z`));
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace('/api/v1', '');
    const json = (body: unknown, status = 200): Promise<void> => route.fulfill({ json: body, status });
    if (path === '/auth/me') {
      return json({
        user: { id: 3, name: 'Example Preparer', email: 'preparer@example.test', role: this.payroll ? 'org_admin' : 'tax_only',
          organization_id: 1, organization_name: 'Example Tax Firm', company_id: this.payroll ? 2 : null,
          capabilities: this.payroll ? ['payroll_operations'] : [], company_capabilities: {}, assigned_company_ids: this.payroll ? [2] : [] },
        roles: { staff: true, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [], can_switch_company: false });
    if (path === '/admin/agency_notices') {
      const companies = [{ id: 2, name: PAYROLL.client_name }];
      return json({
        data: [PAYROLL_DETAIL], summary: { overdue_count: 1, due_soon_count: 0, open_count: 1, demo_open_count: 0 },
        meta: { eligible_companies: companies, filter_companies: companies, filter_assignees: [], total_count: 1, page: 1, per_page: 50 },
      });
    }
    if (path === '/admin/agency_notices/84') return json({ data: PAYROLL_DETAIL });
    if (path === '/admin/agency_notices/linkable_amendments') return json({ data: { w2c_batches: [], form_941x_corrections: [] } });
    if (path.startsWith('/admin/agency_notices/')) return json({ data: [] });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Example Tax Firm', user_id: 3, grant_id: 4, demo: true, tax_role: 'admin' });
    if (path === '/tax_practice/staff_members') return json({ staff_members: STAFF });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: [] });
    if (path === '/tax_practice/clients') return json({ clients: [CLIENT], meta: { page: 1, per_page: 8, total: 1 } });
    if (path === '/tax_practice/clients/12') return json({ client: CLIENT });
    if (path === '/tax_practice/letters') {
      const tab = url.searchParams.get('tab');
      const q = url.searchParams.get('q')?.toLowerCase();
      const rows = [...this.tax, ...(this.payroll && !url.searchParams.has('client') ? [PAYROLL] : [])].filter((row) =>
        !q || row.client_name.toLowerCase().includes(q) || row.number.toLowerCase().includes(q))
        .sort((left, right) => (left.due_on ?? '').localeCompare(right.due_on ?? '') || left.kind.localeCompare(right.kind) || left.id - right.id);
      const matching = tab === 'mine' ? rows.filter((row) => row.assigned_to_id === 3) : tab === 'answered' ? [] : rows;
      const after = Number(url.searchParams.get('after'));
      const next = after + (this.pageSize ?? matching.length);
      return json({
        letters: matching.slice(after, next),
        counts: { to_answer: rows.length, mine: rows.filter((row) => row.assigned_to_id === 3).length, answered: 0 },
        meta: { today: TODAY, after: next < matching.length ? String(next) : null, can_open_payroll: this.payroll, can_log_payroll: this.payroll },
      });
    }
    if (path === '/tax_practice/returns/start') {
      const input = request.postDataJSON() as { tax_return: Data; letter: Data };
      this.starts.push(input);
      const assigned = Number(input.tax_return.assigned_to_id) || null;
      const row: Row = {
        ...TAX, id: 72, number: String(input.tax_return.notice_number), subject: String(input.letter.subject),
        due_on: input.tax_return.due_on as string | null, assigned_to_id: assigned,
        assignee_name: STAFF.find((person) => person.id === assigned)?.name ?? null,
      };
      this.tax.unshift(row);
      return json({ return: detail(row), client: CLIENT, document_requests: [], repeated: false }, 201);
    }
    if (path === '/tax_practice/returns') {
      if (request.method() === 'POST') {
        const input = request.postDataJSON().tax_return;
        return json({ return: detail({ ...TAX, number: input.notice_number }) }, 201);
      }
      return json({ returns: this.tax.map(detail), meta: { page: 1, per_page: 50, total: this.tax.length } });
    }
    if (path === '/tax_practice/returns/72/documents' && request.method() === 'POST') {
      this.uploads += 1;
      expect(request.postData()).toContain('example-letter.pdf');
      expect(request.postData()).toContain('tax_notice');
      if (this.failUpload && this.uploads === 1) return json({ error: 'File storage is briefly unavailable.' }, 503);
      return json({ document: { id: 1, category: 'tax_notice', scan_status: 'pending' } }, 201);
    }
    const found = path.match(/^\/tax_practice\/returns\/(\d+)$/);
    if (found) {
      const row = this.tax.find((item) => item.id === Number(found[1]));
      if (!row) return json({ error: 'Not found' }, 404);
      if (request.method() === 'PATCH') {
        const update = request.postDataJSON().tax_return as Data;
        this.updates.push(update);
        if (this.refuseUpdate) return json({ error: 'That assignee is unavailable.' }, 422);
        if ('assigned_to_id' in update) {
          row.assigned_to_id = update.assigned_to_id as number | null;
          row.assignee_name = STAFF.find((person) => person.id === row.assigned_to_id)?.name ?? null;
        }
        if ('due_on' in update) row.due_on = update.due_on as string | null;
      }
      return json({ return: detail(row) });
    }
    if (path.endsWith('/documents')) return json({ documents: [], meta: {} });
    if (path.endsWith('/document_requests')) return json({ document_requests: [] });
    return json({});
  }
}

async function evidence(page: Page, name: string): Promise<void> {
  const dir = process.env.E2E_EVIDENCE_DIR;
  if (!dir) return;
  await mkdir(dir, { recursive: true });
  await page.screenshot({ path: join(dir, name), fullPage: true, animations: 'disabled' });
}

async function fits(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBe(0);
}

for (const viewport of VIEWPORTS) {
  test.describe(`Tax letters at ${viewport.width}`, () => {
    test.use({ viewport, hasTouch: viewport.width === 390 });

    test('old letter links keep the client, show long names, and support keyboard assignment and dates', async ({ page }) => {
      const firm = new LettersFixture(true);
      await firm.open(page, '/tax/returns?type=notice&client=12');
      await expect(page).toHaveURL(/\/tax\/letters\?client=12$/);
      const row = page.getByRole('list', { name: 'Letters' }).getByRole('listitem');
      await expect(row).toContainText(LONG_NAME);
      await expect(row).toContainText('No date yet');
      const select = row.getByRole('combobox');
      await row.getByRole('button', { name: /Change answer-by date/ }).press('Shift+Tab');
      await expect(select).toBeFocused();
      await select.selectOption('7');
      await expect.poll(() => firm.updates).toContainEqual({ assigned_to_id: 7 });
      await expect(select).toHaveValue('7');
      const date = row.getByRole('button', { name: /Change answer-by date/ });
      await expect(select).toBeFocused();
      await page.keyboard.press('Tab');
      await expect(date).toBeFocused();
      await page.keyboard.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Answer by' });
      await dialog.getByLabel('Answer by').fill('2027-01-15');
      await dialog.getByRole('button', { name: 'Save date' }).press('Enter');
      await expect(row).toContainText('3 days left');
      await fits(page);
      if (viewport.width === 390) {
        for (const target of await row.locator('a, select, button').all()) {
          expect((await target.boundingBox())?.height).toBeGreaterThanOrEqual(44);
        }
      }
    });

    test('one save logs the date and file, with a retry that uploads only the file', async ({ page }) => {
      const firm = new LettersFixture(true, true);
      firm.failUpload = true;
      await firm.open(page, '/tax/letters');
      await expect(page.getByRole('link', { name: /Imaginary Harbor Bakery/ })).toBeVisible();
      await expect(page.getByText('2 days late')).toBeVisible();
      await page.getByRole('button', { name: 'Log a letter' }).click();
      const dialog = page.getByRole('dialog', { name: 'Log a letter' });
      await expect(dialog.getByRole('radio', { name: 'Income tax or GRT' })).toHaveAttribute('aria-checked', 'true');
      await dialog.getByRole('searchbox', { name: 'Client' }).fill('555-0125');
      await dialog.getByRole('button', { name: new RegExp(LONG_NAME) }).click();
      await expect(dialog.getByRole('button', { name: 'Change' })).toBeFocused();
      expect(await dialog.getByText(LONG_NAME, { exact: true }).evaluate((name) => name.scrollWidth <= name.clientWidth)).toBe(true);
      await dialog.getByLabel('Letter number').fill('DEMO-TEST');
      await dialog.getByLabel('Who sent it').selectOption({ label: 'Guam DRT' });
      await dialog.getByRole('textbox', { name: 'What the letter is about' }).fill('Review a missing form');
      await dialog.getByRole('button', { name: 'Log the letter' }).click();
      await expect(dialog.getByLabel('Answer by')).toBeFocused();
      await expect(dialog.getByLabel('Answer by')).toBeInViewport({ ratio: 1 });
      await expect(dialog.getByLabel('Letter number')).toHaveValue('DEMO-TEST');
      await dialog.getByLabel('Answer by').fill('2027-01-15');
      await dialog.getByLabel('Date the letter was written').fill('0207-01-10');
      await dialog.getByRole('button', { name: 'Log the letter' }).click();
      await expect(dialog.getByLabel('Date the letter was written')).toBeFocused();
      await expect(dialog.getByLabel('Date the letter was written')).toHaveAccessibleDescription('Enter a date with a year from 1990 to 2100.');
      expect(firm.starts).toHaveLength(0);
      await dialog.getByLabel('Date the letter was written').fill('2027-01-10');
      await expect(dialog.getByRole('alert')).toHaveCount(0);
      await dialog.getByLabel('Who has it?').selectOption('7');
      await dialog.getByLabel('Scan or photo').setInputFiles(PDF);
      await dialog.getByRole('radio', { name: 'Income tax or GRT' }).scrollIntoViewIfNeeded();
      await evidence(page, `after-form-${viewport.width}.png`);
      await dialog.getByRole('button', { name: 'Log the letter' }).click();
      await expect(dialog.getByRole('alert')).toContainText('Letter saved. The file didn’t upload.');
      await expect(dialog.getByLabel('Scan or photo')).toHaveValue(/example-letter.pdf/);
      await dialog.getByRole('button', { name: 'Try again' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/72\/documents$/);
      expect(firm.starts).toHaveLength(1);
      expect(firm.starts[0]).toMatchObject({ tax_return: { due_on: '2027-01-15', assigned_to_id: 7 }, letter: { printed_on: '2027-01-10' } });
      expect(firm.uploads).toBe(2);
      if (viewport.width === 390) await page.getByRole('button', { name: /^Open navigation/ }).click();
      await expect(page.getByRole('link', { name: 'Letters', exact: true })).toHaveAttribute('aria-current', 'page');
      await page.getByRole('link', { name: 'Letters', exact: true }).click();
      await expect(page.getByRole('link', { name: /DEMO-TEST/ })).toBeVisible();
      await expect(page.getByText('3 days left')).toBeVisible();
      const tabs = await page.getByRole('button', { name: /^To answer/ }).boundingBox();
      const search = await page.getByRole('searchbox', { name: 'Search letters' }).boundingBox();
      expect(search).not.toBeNull();
      expect(tabs).not.toBeNull();
      if (search && tabs) {
        if (viewport.width === 390) expect(search.y).toBeGreaterThanOrEqual(tabs.y + tabs.height);
        else expect(search.y).toBeCloseTo(tabs.y, 0);
      }
      await evidence(page, `after-list-${viewport.width}.png`);
      await fits(page);
    });

    test('closing after a failed upload shows the already saved letter', async ({ page }) => {
      const firm = new LettersFixture(true, true);
      firm.failUpload = true;
      await firm.open(page, '/tax/letters?client=12&new=1');
      const dialog = page.getByRole('dialog', { name: 'Log a letter' });
      await dialog.getByLabel('Who sent it').selectOption({ label: 'Guam DRT' });
      await dialog.getByRole('textbox', { name: 'What the letter is about' }).fill('Already saved');
      await dialog.getByLabel('Letter number').fill('DEMO-SAVED');
      await dialog.getByRole('checkbox', { name: /No date on the letter/ }).check();
      await dialog.getByLabel('Scan or photo').setInputFiles(PDF);
      await dialog.getByRole('button', { name: 'Log the letter' }).click();
      await expect(dialog.getByRole('alert')).toContainText('Letter saved.');
      if (viewport.width === 390) await dialog.getByRole('button', { name: 'Close' }).click();
      else await page.keyboard.press('Escape');
      await expect(dialog).toHaveCount(0);
      await expect(page.getByRole('link', { name: /DEMO-SAVED/ })).toBeVisible();
      expect(firm.starts).toHaveLength(1);
      expect(firm.starts[0]).toMatchObject({ letter: { no_answer_by: true } });
    });

    test('keeps the second page and row focus after handing the letter over, then resets for a new filter', async ({ page }) => {
      const firm = new LettersFixture(true);
      firm.pageSize = 1;
      firm.tax.push({ ...TAX, id: 73, number: 'SECOND-PAGE' });
      await firm.open(page, '/tax/letters?client=12');
      await page.getByRole('button', { name: 'Next' }).click();
      const row = page.getByRole('listitem').filter({ hasText: 'SECOND-PAGE' });
      const owner = row.getByRole('combobox');
      await row.getByRole('button', { name: /Change answer-by date/ }).press('Shift+Tab');
      await expect(owner).toBeFocused();
      await owner.selectOption('7');
      await expect(owner).toHaveValue('7');
      await expect(owner).toBeFocused();
      await expect(page.getByRole('button', { name: 'Previous' })).toBeEnabled();
      if (viewport.width === 390) await page.getByRole('button', { name: /^Open navigation/ }).click();
      await page.getByRole('link', { name: 'Letters', exact: true }).click();
      await expect(page).toHaveURL(/\/tax\/letters$/);
      await expect(page.getByRole('link', { name: /DEMO-172/ })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Previous' })).toBeDisabled();
    });

    test('a refused assignment leaves the row and keyboard focus in place', async ({ page }) => {
      const firm = new LettersFixture(true);
      firm.refuseUpdate = true;
      await firm.open(page, '/tax/letters?client=12');
      const row = page.getByRole('list', { name: 'Letters' }).getByRole('listitem');
      const owner = row.getByRole('combobox');
      await row.getByRole('button', { name: /Change answer-by date/ }).press('Shift+Tab');
      await owner.selectOption('7');
      await expect(page.getByRole('alert').filter({ hasText: 'That assignee is unavailable.' })).toBeVisible();
      await expect(owner).toHaveValue('');
      await expect(owner).toBeFocused();
    });

    test('someone new can switch from a business to a person without carrying the hidden name', async ({ page }) => {
      const firm = new LettersFixture(true);
      await firm.open(page, '/tax/letters?new=1');
      const dialog = page.getByRole('dialog', { name: 'Log a letter' });
      await dialog.getByRole('button', { name: 'Someone new' }).click();
      await dialog.getByLabel('Client type').selectOption('business');
      await dialog.getByLabel('Business name').fill('Example Business');
      await dialog.getByLabel('Client type').selectOption('individual');
      await dialog.getByLabel('First name').fill('Demo');
      await dialog.getByLabel('Last name').fill('Person');
      await dialog.getByLabel('Who sent it').selectOption({ label: 'Guam DRT' });
      await dialog.getByRole('textbox', { name: 'What the letter is about' }).fill('Example follow-up');
      await dialog.getByRole('checkbox', { name: /No date on the letter/ }).check();
      await dialog.getByRole('button', { name: 'Log the letter' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/72$/);
      expect(firm.starts[0]).toMatchObject({ client: { first_name: 'Demo', last_name: 'Person', business_name: null } });
    });

    test('Tax-only staff see the empty state, and payroll routing gives them a person to ask', async ({ page }) => {
      await new LettersFixture(false, true).open(page, '/tax/letters');
      await expect(page.getByText('Letters from tax agencies appear here with who has them and when to answer.')).toBeVisible();
      await expect(page.getByRole('button', { name: 'To answer 0' })).toBeVisible();
      await expect(page.getByText('Imaginary Harbor Bakery')).toHaveCount(0);
      await page.getByRole('button', { name: 'Log a letter' }).last().click();
      await page.getByRole('radio', { name: 'Payroll' }).click();
      await expect(page.getByText(/Ask someone with payroll access to log it/)).toBeVisible();
      await expect(page.getByRole('link', { name: 'Open payroll letter form' })).toHaveCount(0);
    });

    test('opens existing payroll detail and creation URLs for dual-authorized staff', async ({ page }) => {
      await new LettersFixture(true).open(page, '/tax/letters');
      await page.getByRole('link', { name: /Imaginary Harbor Bakery/ }).click();
      await expect(page).toHaveURL(/\/app\/agency-notices\?notice=84$/);
      await expect(page.getByRole('dialog', { name: /IRS DEMO-941/ })).toBeVisible();
      await page.goBack();
      await page.getByRole('button', { name: 'Log a letter' }).click();
      await page.getByRole('radio', { name: 'Payroll' }).click();
      await page.getByRole('link', { name: 'Open payroll letter form' }).click();
      await expect(page.getByRole('dialog', { name: 'Log Agency Notice' })).toBeVisible();
    });
  });
}
