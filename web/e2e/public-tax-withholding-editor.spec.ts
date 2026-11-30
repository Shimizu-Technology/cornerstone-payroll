import { expect, test } from '@playwright/test';
import type { TaxConfig, TaxConfigBracket } from '../src/services/api';

for (const width of [390, 1440]) {
  test(`reviews and saves both withholding schedules at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const row: TaxConfigBracket = {
      id: 1, bracket_order: 1, min_income: 0, max_income: null, rate: 0.10, rate_percent: 10, base_tax: 0, excess_threshold: 0,
    };
    const timestamp = '2026-11-30T00:00:00Z';
    const config: TaxConfig = {
      id: 7, tax_year: 2027, ss_wage_base: 192300, ss_rate: 0.062, medicare_rate: 0.0145,
      additional_medicare_rate: 0.009, additional_medicare_threshold: 200000, is_active: false,
      created_at: timestamp, updated_at: timestamp, review_digest: 'synthetic-draft',
      verified_at: null, verified_by: null, verification_status: 'draft', source_references: 'Synthetic fixture',
      verification_hold_message: '2027 withholding is held pending the final IRS schedules.',
      filing_statuses: ['single', 'married', 'head_of_household'].map((filing_status, index) => ({
        id: index + 1, filing_status, standard_deduction: 0, brackets: [row], step2_brackets: [{ ...row, rate: 0.12 }],
      })),
    };
    await page.route('**/api/v1/**', async route => {
      const path = new URL(route.request().url()).pathname;
      let body: unknown = { data: [] };
      if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'reviewer@example.test', name: 'Test Reviewer', role: 'super_admin', organization_id: 1, company_id: 1 } };
      else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Payroll', active: true, pay_frequency: 'biweekly' }], current_company_id: 1, can_switch_company: false };
      else if (path.endsWith('/admin/tax_configs')) body = { tax_configs: [config] };
      else if (path.endsWith('/admin/tax_configs/7')) body = { tax_config: config, previous_year: null };
      else if (path.endsWith('/admin/tax_configs/7/replace_withholding')) {
        const input = route.request().postDataJSON();
        const single = input.filing_statuses.find((filing: { filing_status: string }) => filing.filing_status === 'single');
        expect(single.brackets[0].base_tax).toBe(0);
        expect(single.step2_brackets[0].base_tax).toBe(21.09);
        config.filing_statuses[0].step2_brackets![0].base_tax = single.step2_brackets[0].base_tax;
        body = { tax_config: config, message: 'Draft withholding tables saved' };
      }
      await route.fulfill({ json: body });
    });

    await page.goto('/settings/tax-config');
    const details = width < 640
      ? page.getByRole('button', { name: 'View details', exact: true })
      : page.getByRole('cell', { name: '2027', exact: true });
    await details.click();
    await expect(page.getByRole('heading', { name: '2027 · Withholding unavailable' })).toBeVisible();
    await page.getByRole('button', { name: 'Enter withholding tables' }).click();
    const grid = page.getByRole('region', { name: 'single Step 2(c) checkbox schedule' });
    const baseTax = grid.getByRole('textbox', { name: /Base tax/ });
    await baseTax.fill('21.09');
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
    await page.getByRole('button', { name: 'Save draft tables' }).click();
    await expect(grid).toHaveCount(0);
    await page.getByText('single withholding comparison', { exact: true }).click();
    await expect(page.getByText('$0.00–No limit · $21.09 plus 12.00% over $0.00')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Verify 2027 tax tables' })).toHaveCount(0);

    const close = page.getByRole('button', { name: 'Close tax configuration' });
    const editRates = page.getByRole('button', { name: 'Edit', exact: true });
    await editRates.click();
    await expect(page.getByRole('button', { name: 'Save', exact: true })).toBeVisible();
    await close.click();
    await details.click();
    await expect(editRates).toBeVisible();

    config.withholding_source = {
      url: 'https://www.irs.gov/pub/irs-prior/p15t--2027.pdf', revision: '2027 Publication 15-T', pages: [10],
      sha256: 'pdf-hash', manifest_sha256: 'manifest-hash', dataset_sha256: 'dataset-hash',
    };
    await close.click();
    await details.click();
    await expect(page.getByText('To change imported rules, re-import a reviewed manifest.')).toBeVisible();
    await expect(editRates).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Enter withholding tables' })).toHaveCount(0);
    await page.getByText('single withholding comparison', { exact: true }).click();
    await expect(page.getByText('$0.00–No limit · $21.09 plus 12.00% over $0.00')).toBeVisible();
  });
}
