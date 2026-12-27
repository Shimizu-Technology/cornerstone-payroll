import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, job, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// A 1099 contractor signed in to the employee app (Leon, Dec 22 2026): Home,
// a pay stub and Tax forms say they're a contractor, that no taxes are
// withheld, and where their 1099-NEC appears; once it's posted, Tax forms
// lists it to download. Fictional data only.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl });

const NO_TAX = 'No taxes are withheld from contractor payments.';

const contractStub = {
  id: 701,
  pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
  check_date: '2026-11-20',
  gross_pay: '500.00',
  net_pay: '500.00',
  total_hours: null,
  payment: { method: 'direct_deposit', status: 'pending', issued_on: null, check_number_last4: null },
  pdf_available: true,
};

// What PayStubGenerator gives a contractor: a Contract Fee line and no tax rows.
const contractDetail = {
  ...contractStub,
  earnings: [{ label: 'Contract Fee', hours: null, rate: '500.00', pay_basis: 'contractor', amount: '500.00', ytd: '6000.00', kind: 'regular' }],
  taxes: [],
  deductions: [],
  other_pay: [],
  ytd: { gross: '6000.00', net: '6000.00' },
  earlier_versions: [],
};

async function asContractor(page: Page, taxForms: unknown[] = []): Promise<void> {
  await signIn(page);
  await mockEmployeeApi(page, {
    context: { ...context, first_name: 'Casey', worker_type: '1099' },
    job: { ...job, role: 'Graphic design', department: null, worker_type: '1099', pay: { type: 'flat_fee', per_period: '500.00', change: null } },
    statements: () => [contractStub],
    taxForms,
  });
  // Registered after the shared mock, so it answers first.
  await page.route('**/api/v1/employee/statements/701', (route) => json(route, contractDetail));
}

async function shot(page: Page, name: string, width: number): Promise<void> {
  expect(await page.evaluate(() => {
    const main = document.getElementById('emp-main');
    return document.documentElement.scrollWidth <= window.innerWidth && (!main || main.scrollWidth <= main.clientWidth);
  })).toBe(true);
  if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-${name}.png` });
}

for (const width of [390, 1280]) {
  test.describe(`a contractor in the employee app at ${width}px`, () => {
    test.use({ viewport: { width, height: 844 } });

    test('Home says they are a contractor and that nothing is withheld', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/?${tenantQuery}`);
      await expect(page.getByText('Graphic design · Contractor (1099)')).toBeVisible();
      const latest = page.getByRole('region', { name: 'Latest pay' });
      await expect(latest).toContainText(NO_TAX);
      // One year total, named as the PDF names it (round 1, I1 and I2).
      await expect(page.getByRole('region', { name: 'This year so far' })).toContainText('Paid this year');
      await expect(page.getByText(/Pay before taxes/)).toHaveCount(0);
      await shot(page, 'contractor-01-home', width);
    });

    test('a pay stub shows the contract fee, no taxes and the no-tax note', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/pay/701?${tenantQuery}`);
      const stub = page.getByRole('article');
      await expect(stub).toContainText('Contract Fee');
      await expect(stub).toContainText(NO_TAX);
      await expect(stub.getByRole('table').first()).toContainText('Total pay');
      await expect(stub.getByText('Taxes', { exact: true })).toHaveCount(0);
      await expect(stub.getByText(/Pay before taxes/)).toHaveCount(0);
      await shot(page, 'contractor-02-pay-stub', width);
    });

    test('Tax forms says the 1099-NEC will appear there, with no W-2GU or W-4', async ({ page }) => {
      await asContractor(page);
      await page.goto(`/taxes?${tenantQuery}`);
      await expect(page.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeVisible();
      await expect(page.getByText("Your 1099-NEC will appear here after it's issued")).toBeVisible();
      await expect(page.getByText(/W-2GU|W-4/)).toHaveCount(0);
      await shot(page, 'contractor-03-tax-forms', width);
    });

    test('Tax forms lists a posted 1099-NEC and downloads it, with a withdrawn one shown as being corrected', async ({ page }) => {
      await asContractor(page, [
        { id: '91', tax_year: 2026, kind: 'form_1099_nec', status: 'posted', corrected: false, pdf_available: true },
        { id: '90', tax_year: 2025, kind: 'form_1099_nec', status: 'withdrawn', corrected: false, pdf_available: false },
      ]);
      await page.goto(`/taxes?${tenantQuery}`);
      const current = page.getByRole('region', { name: '2026 1099-NEC' });
      await expect(current).toContainText('Your 2026 Form 1099-NEC. It shows what you were paid as a contractor.');
      await expect(current).toContainText("You'll also get a paper copy.");
      await expect(page.getByRole('region', { name: '2025 1099-NEC' })).toContainText('A corrected form is being prepared');
      await expect(page.getByText("Your 1099-NEC will appear here after it's issued")).toHaveCount(0);
      await expect(page.getByText(/W-2GU|W-4/)).toHaveCount(0);
      await shot(page, 'contractor-04-tax-forms-1099-nec', width);

      const download = page.waitForEvent('download');
      await current.getByRole('button', { name: /Download 1099-NEC/ }).click();
      expect((await download).suggestedFilename()).toBe('1099-nec-2026.pdf');
    });
  });
}
