import { expect, test } from '@playwright/test';
import type { FederalDepositDetermination } from '../src/services/api';

for (const width of [390, 1280]) {
  test(`reviews and reopens synthetic filed evidence at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 880 });
    let determination: FederalDepositDetermination | null = null;
    let loadError = true;
    await page.route('**/admin/reports/federal_deposit_schedule_determination*', async (route) => {
      const request = route.request();
      expect(request.headers()['x-company-id']).toBe('103');
      if (request.method() === 'PUT') {
        const payload = request.postDataJSON();
        expect(payload.year).toBe(2026);
        if (payload.confirm && Object.keys(payload.determination.lookback_quarters).length !== 4) {
          await route.fulfill({ status: 422, json: { error: 'Complete the lookback evidence before confirming the schedule' } });
          return;
        }
        determination = {
          ...payload.determination,
          schedule: payload.confirm ? 'monthly' : null,
          confirmed: payload.confirm,
          reviewed_at: '2026-11-30T09:00:00Z',
          reviewed_by: 'Synthetic Reviewer',
        };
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
    await page.getByRole('button', { name: 'Confirm reviewed schedule' }).click();
    await expect(page.getByRole('alert')).toContainText('Complete the lookback evidence');
    for (const quarter of ['Q3 2024', 'Q4 2024', 'Q1 2025', 'Q2 2025']) {
      await page.getByRole('textbox', { name: `${quarter} filed line 12` }).fill('12500.00');
      await page.getByRole('textbox', { name: `${quarter} source reference` }).fill(`Synthetic filed return ${quarter}`);
    }
    await page.getByText('Next-day trigger and prior-quarter overrides').click();
    await page.getByRole('textbox', { name: 'Q3 2026 filed line 12' }).fill('2499.99');
    await page.getByRole('textbox', { name: 'Q3 2026 source reference' }).fill('Synthetic reviewed override');
    await page.getByRole('button', { name: 'Confirm reviewed schedule' }).click();
    await expect(page.getByText('Determination confirmed.')).toBeVisible();

    await mount();
    await expect(page.getByText(/Confirmed · monthly · Synthetic Reviewer/)).toBeVisible();
    await expect(page.getByRole('textbox', { name: 'Q3 2024 filed line 12' })).toHaveValue('12500.00');
    await page.getByText('Next-day trigger and prior-quarter overrides').click();
    await expect(page.getByRole('textbox', { name: 'Q3 2026 filed line 12' })).toHaveValue('2499.99');
    const fits = await page.getByRole('heading', { name: 'Federal deposit determination · 2026' }).evaluate((heading) => {
      const card = heading.closest('[data-slot="card"]') ?? heading.parentElement!.parentElement!;
      return card.scrollWidth <= card.clientWidth;
    });
    expect(fits).toBe(true);
  });
}
