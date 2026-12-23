import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type { CopelandDeductionType, CopelandDeductionsResponse } from '../src/services/certified-payroll';

// CP-1.4b: the one-time Copeland Act classification screen for certified
// payroll, on a demo company (the module is dark for real companies). Phone
// (390px) and desktop (1280px), every API call mocked with made-up people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp14b-copeland-deductions/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp14b-copeland-deductions';

const company = {
  id: 1, name: 'Sample Builders Demo', active: true, demo: true, test_workspace: false, pay_frequency: 'weekly', active_employees: 3,
  total_employees: 3, payroll_environment: 'live', workspace_can_write: true,
  client_capabilities: ['manage_client_configuration', 'payroll_operations'],
};

const type = (overrides: Partial<CopelandDeductionType>): CopelandDeductionType => ({
  id: 1, name: 'Deduction', category: 'post_tax', sub_category: 'other', active: true, copeland_category: 'unclassified',
  written_authorization_required: false, dol_approval_reference: null, dol_approval_expires_on: null, suggestion: null,
  employee_deductions: [], ...overrides,
});

const body: CopelandDeductionsResponse = {
  can_manage: true,
  categories: ['statutory', 'permitted_3_5', 'dol_approved_3_6', 'restricted', 'unclassified'],
  deduction_types: [
    type({
      id: 11, name: 'Medical premium', sub_category: 'insurance', copeland_category: 'permitted_3_5', written_authorization_required: true,
      employee_deductions: [
        { id: 51, employee_name: 'Ana Sample', active: true, written_authorization_on_file_on: '2026-05-04' },
        { id: 52, employee_name: 'Alexandrina Featherstonehaugh-Montgomery', active: true, written_authorization_on_file_on: null },
      ],
    }),
    type({
      id: 12, name: 'Pay advance', sub_category: 'loan',
      suggestion: { category: 'permitted_3_5', reason: 'Loan repayments are allowed when they carry no interest or fees (29 CFR 3.5(b)).' },
    }),
    type({
      id: 13, name: 'Tool purchase',
      suggestion: { category: 'restricted', reason: 'Tools, uniforms, equipment and job-site housing mainly benefit the employer (29 CFR 3.5, 531.35).' },
    }),
    type({ id: 14, name: 'Wage garnishment', sub_category: 'garnishment', copeland_category: 'statutory' }),
  ],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function mockScreen(page: Page): Promise<unknown[]> {
  const writes: unknown[] = [];
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route('**/api/v1/admin/certified_payroll/deductions/13', (route) => {
    writes.push(route.request().postDataJSON());
    return route.fulfill({ json: { deduction_type: { ...body.deduction_types[2], copeland_category: 'restricted', dol_approval_reference: 'WHD-3.6-0002' } } });
  });
  await page.route('**/api/v1/admin/certified_payroll/deductions', (route) => route.fulfill({ json: body }));
  return writes;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-1.4b deduction classification at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('lists each deduction with a suggested class and saves one', async ({ page }) => {
      const writes = await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/deductions');
      await expect(page.getByRole('heading', { name: 'Deductions on certified pay' })).toBeVisible();
      await expect(page.getByText('2 of 4 deductions still need a class.', { exact: false })).toBeVisible();
      await expect(page.getByText('Not on file')).toBeVisible();
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);
      await capture(page, '01-classification-screen', viewport.width);

      await page.getByRole('button', { name: 'Use the suggestion for Tool purchase' }).click();
      const form = page.getByRole('form', { name: 'Classify Tool purchase' });
      await form.getByLabel('DOL approval reference').fill('WHD-3.6-0002');
      await form.getByRole('button', { name: 'Save class' }).click();
      await expect.poll(() => writes.length).toBe(1);
      expect(writes[0]).toEqual({
        copeland_category: 'restricted', written_authorization_required: false, dol_approval_reference: 'WHD-3.6-0002', dol_approval_expires_on: null,
      });
    });
  });
}
