import { expect, test } from '@playwright/test';
import type { BridgeOverlap, BridgeOverlapDecision, BridgeOverlapDecisionInput } from '../src/lib/year-end';

for (const width of [390, 1280]) {
  test(`records and supersedes an opening balance decision at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 900 });
    const history: BridgeOverlapDecision[] = [];
    let posted: BridgeOverlapDecisionInput | undefined;
    const overlap: BridgeOverlap = {
      employee_name: 'Demo Papertrail', historical_import_batch_id: 6, historical_ytd_bridge_id: 70,
      bridge_revision: 1, through_pay_date: '2026-01-16', evidence_digest: 'synthetic-digest',
      current_decision_id: null, blocks_w2: true, suggestion: 'duplicate', suggested_historical_paycheck_id: 90,
      payroll_item: { id: 42, pay_period_id: 81, paid_on: '2026-01-16', period_pay_date: '2026-01-16',
        check_number: null, gross_pay: '1000.00', net_pay: '812.00' },
      imported_paychecks: [{ id: 90, source_row_number: 2, pay_date: '2026-01-16', check_number: '9001',
        gross_pay: '1000.00', net_pay: '812.00', eligible_target: true, already_claimed: false }],
      history,
    };
    await page.route('**/api/v1/**', (route) => route.fulfill({ json: { data: [] } }));
    await page.route('**/auth/me', (route) => route.fulfill({ json: { user: {
      id: 1, name: 'Demo Reviewer', company_id: 7, role: 'admin', capabilities: ['manage_filing_review'],
    } } }));
    await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
      companies: [{ id: 7, name: 'Demo Payroll Co', active: true }], current_company_id: 7,
    } }));
    await page.route('**/year_end/checklist?*', (route) => {
      const pending = history[0]?.disposition !== 'duplicate';
      return route.fulfill({ json: { data: {
        tax_year: 2026, company: { id: 7, name: 'Demo Payroll Co', active: true }, files_w2: false, files_1099: false,
        status: 'needs_action', next_step: 'mark_ready', issue_count: 1, filing_progress: [],
        permissions: { can_record_decision: true, can_mark_ready: true },
        steps: [{ key: 'mark_ready', title: 'Mark W-2s ready', number: 1, status: 'action_needed',
          summary: 'This records your sign-off on the current numbers.', issues: [], data: {
            filing: null, remaining_before_ready: 0, can_mark_ready: !pending,
            bridge_overlaps: [{ ...overlap, current_decision_id: history[0]?.id ?? null }], pending_bridge_overlaps: Number(pending),
          } }],
      } } });
    });
    await page.route('**/year_end/bridge_overlap_decisions', async (route) => {
      const input = route.request().postDataJSON().decision as BridgeOverlapDecisionInput;
      posted = input;
      const record: BridgeOverlapDecision = {
        id: history.length + 1, disposition: input.disposition, historical_paycheck_id: input.historical_paycheck_id ?? null,
        reviewed_paycheck_ids: input.reviewed_paycheck_ids, bridge_revision: input.bridge_revision, reason: input.reason,
        recorded_by_name: 'Demo Reviewer', created_at: '2026-12-03T08:00:00Z', supersedes_id: input.supersedes_id,
      };
      history.unshift(record);
      await route.fulfill({ status: 201, json: { data: record } });
    });

    await page.goto('/companies/7/year-end?year=2026');
    await expect(page.getByText('W-2GU filing is blocked', { exact: false })).toBeVisible();
    await expect(page.getByText('Cornerstone paycheck #42')).toBeVisible();
    await expect(page.getByLabel('Decision', { exact: true })).toHaveValue('90');
    await expect(page.getByRole('button', { name: 'Save decision', exact: true })).toBeDisabled();
    await page.getByLabel('Reason').fill('Synthetic check register confirmed a match.');
    await page.getByRole('button', { name: 'Save decision', exact: true }).click();
    await expect(page.getByText('Decision history (1)')).toBeVisible();
    await expect(page.getByText('W-2GU filing is blocked', { exact: false })).toHaveCount(0);
    expect(posted).toMatchObject({ disposition: 'duplicate', historical_paycheck_id: 90, supersedes_id: null, bridge_revision: 1 });
    await expect(page.getByRole('button', { name: 'Mark 2026 W-2s ready' })).toBeVisible();

    await page.getByLabel('New decision').selectOption('pending');
    await page.getByLabel('Reason').fill('Request the synthetic deposit receipt.');
    await page.getByRole('button', { name: 'Save new decision' }).click();
    await expect(page.getByText('W-2GU filing is blocked', { exact: false })).toBeVisible();
    const historyToggle = page.getByText('Decision history (2)');
    await historyToggle.click();
    await expect(page.getByText('Replaces decision #1')).toBeVisible();
    await expect(page.getByText(/Demo Reviewer ·/)).toHaveCount(2);
    expect(posted).toMatchObject({ disposition: 'pending', supersedes_id: 1 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  });
}
