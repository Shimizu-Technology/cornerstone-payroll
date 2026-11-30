import { expect, test } from '@playwright/test';
import type { FederalDepositDetermination } from '../src/services/api';

for (const width of [390, 1280]) {
  test(`saves and confirms evidence through the quarterly packet at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 880 });
    let determination: FederalDepositDetermination | null = null;
    let loadError = true;
    let reviewer = false;
    const filingGate = {
      filings: {}, blockers: [],
      source_coverage: { has_historical_payroll: false, historical_pay_period_count: 0, native_pay_period_count: 1 },
    };

    await page.route('**/auth/me', (route) => route.fulfill({ json: { user: {
      id: reviewer ? 2 : 1, name: reviewer ? 'Synthetic Reviewer' : 'Synthetic Editor', company_id: 103,
      role: reviewer ? 'manager' : 'accountant',
      capabilities: ['manage_filing_review', ...(reviewer ? ['manage_client_administration'] : [])],
    } } }));
    await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
      companies: [{ id: 103, name: 'Synthetic Company' }], current_company_id: 103,
    } }));
    await page.route('**/admin/payroll_filing_responsibilities?*', (route) => route.fulfill({
      json: { data: filingGate, permissions: { can_record: false } },
    }));
    await page.route('**/admin/reports/quarterly_compliance_packet?*', (route) => route.fulfill({ json: { report: {
      meta: { year: 2026, quarter: 4, company_name: 'Synthetic Company', quarter_label: 'Q4 2026', quarter_start: '2026-10-01', quarter_end: '2026-12-31' },
      official_form_template: { available: true },
      filing_gate: filingGate,
      review_checks: [],
      due_dates: { official_due_date: '2027-02-01', internal_target_date: '2027-01-07' },
      w1: { total_guam_withholding: 0, monthly_liabilities: [] },
      swica: { totals: { total_wages: 0, employee_count: 0 }, employees: [] },
      federal_941: {
        deposit_schedule: {
          confirmed: determination?.confirmed ?? false, line16_box: determination?.confirmed ? 2 : null,
          liability_ties_out: true, monthly_liabilities: [{ month: 'October 2026', total_liability: 3060.78 }],
          employer_rounding_residual: 0.78, employer_rounding_date: '2026-10-16',
        },
        report: { lines: { line12_total_after_credits: 3060.78, line5e_total_ss_medicare: 3060.78 } },
      },
    } } }));
    await page.route(/\/admin\/reports\/federal_deposit_schedule_determination(?:\/confirm|\?|$)/, async (route) => {
      const request = route.request();
      expect(request.headers()['x-company-id']).toBe('103');
      if (request.method() === 'PUT') {
        const payload = request.postDataJSON();
        expect(payload.year).toBe(2026);
        expect(payload.determination.lookback_quarters).toEqual({});
        expect(payload.determination.prior_year_no_trigger).toBe(true);
        determination = {
          ...payload.determination, schedule: 'monthly', confirmed: false, reviewed_at: null, reviewed_by: null, lock_version: 0,
        };
      } else if (request.method() === 'POST') {
        expect(new URL(request.url()).pathname).toMatch(/\/confirm$/);
        expect(request.postDataJSON()).toEqual({ year: 2026, lock_version: 0 });
        expect(reviewer).toBe(true);
        determination = { ...determination!, confirmed: true, reviewed_by: 'Synthetic Reviewer',
          reviewed_at: '2026-11-30T09:00:00Z', lock_version: 1 };
      } else if (loadError) {
        loadError = false;
        await route.fulfill({ status: 503, json: { error: 'Evidence temporarily unavailable' } });
        return;
      }
      await route.fulfill({ json: { determination } });
    });

    async function mount() {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: `
        import { mountFederalDepositDeterminationHarness } from '/e2e/fixtures/federal-deposit-determination-harness.tsx';
        mountFederalDepositDeterminationHarness();
      ` });
      await page.getByRole('button', { name: 'Open deposit evidence' }).click();
    }

    await mount();
    await expect(page.getByText('Evidence temporarily unavailable', { exact: true }).first()).toBeVisible();
    await page.getByRole('button', { name: 'Open deposit evidence' }).click();
    await expect(page.getByRole('button', { name: 'Confirm saved schedule' })).toHaveCount(0);
    await page.getByLabel('Lookback basis').selectOption('form_944');
    await page.getByRole('textbox', { name: 'Q1 2024 filed line 12' }).fill('12000.00');
    await page.getByRole('textbox', { name: 'Q1 2024 source reference' }).fill('Hidden after line 9 is entered');
    await page.getByLabel('2024 Form 944 line 9').fill('49999.99');
    await page.getByLabel('Basis source reference').fill('Synthetic filed Form 944');
    const canUnload = () => page.evaluate(() => window.dispatchEvent(new Event('beforeunload', { cancelable: true })));
    const reloadPrompt = page.waitForEvent('dialog').then(async (dialog) => {
      await dialog.dismiss();
      return dialog.type();
    });
    await page.evaluate(() => { window.location.reload(); });
    expect(await reloadPrompt).toBe('beforeunload');
    await expect(page.getByLabel('Basis source reference')).toHaveValue('Synthetic filed Form 944');
    const leavePrompt = page.waitForEvent('dialog').then(async (dialog) => {
      await dialog.dismiss();
      return dialog.message();
    });
    await page.getByRole('link', { name: 'Back to reports' }).click();
    expect(await leavePrompt).toContain('unsaved deposit evidence');
    await expect(page.getByLabel('Basis source reference')).toHaveValue('Synthetic filed Form 944');
    await page.getByRole('checkbox', { name: 'No next-day deposit obligation in 2025' }).check();
    await page.getByRole('textbox', { name: 'Prior-year source reference' }).fill('Synthetic 2025 deposit register');
    await page.getByText('Next-day trigger and prior-quarter overrides').click();
    await page.getByRole('textbox', { name: 'Q3 2026 filed line 12' }).fill('2499.99');
    await page.getByRole('textbox', { name: 'Q3 2026 source reference' }).fill('Synthetic reviewed override');
    await page.getByRole('button', { name: 'Save for review' }).click();
    await expect(page.getByText('Evidence saved for review.')).toBeVisible();
    expect(await canUnload()).toBe(true);
    await page.getByRole('link', { name: 'Back to reports' }).click();
    await expect(page.getByRole('heading', { name: 'Report list' })).toBeVisible();

    reviewer = true;
    await mount();
    await page.getByRole('button', { name: 'View Packet' }).click();
    await expect(page.getByText('Pending evidence', { exact: true })).toBeVisible();
    await expect(page.getByLabel('2024 Form 944 line 9')).toHaveValue('49999.99');
    await expect(page.getByRole('checkbox', { name: 'No next-day deposit obligation in 2025' })).toBeChecked();
    await page.getByRole('button', { name: 'Confirm saved schedule' }).click();
    await expect(page.getByText('Determination confirmed.')).toBeVisible();
    await expect(page.getByText('Box 2', { exact: true })).toBeVisible();
    await expect(page.getByText(/Employer fractions-of-cents adjustment of .*0.78/)).toBeVisible();
    await expect(page.getByRole('button', { name: 'Review Schedule B' })).toHaveCount(0);
    const fits = await page.getByRole('heading', { name: 'Quarterly Compliance Packet', exact: true }).evaluate((heading) => {
      const overlay = heading.closest('[style*="position: fixed"]')!;
      return overlay.scrollWidth <= overlay.clientWidth;
    });
    expect(fits).toBe(true);
  });
}
