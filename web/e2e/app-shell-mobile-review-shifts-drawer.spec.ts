import { expect, test } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

const MOBILE_VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 320, height: 568 },
];

for (const viewport of MOBILE_VIEWPORTS) {
  test.describe(`Review shifts mobile layout and Fix drawer at ${viewport.width}x${viewport.height}`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockPhoneLayoutApi(page);
    });

    test('filter chips stay single-line, page has zero horizontal overflow, and Fix drawer inputs align cleanly', async ({ page }) => {
      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByRole('heading', { level: 1, name: 'Review shifts' })).toBeVisible();
      await expect(page.getByText('Ana Cruz').first()).toBeVisible();

      // Page-level horizontal overflow check
      const pageOverflow = await page.evaluate(() => ({
        scrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
      }));
      expect(pageOverflow.scrollWidth).toBeLessThanOrEqual(pageOverflow.innerWidth);

      // Single-line filter chip row with data-scroll-row
      const chipRow = page.getByTestId('review-filter-chips');
      await expect(chipRow).toBeVisible();
      const chipMetrics = await chipRow.evaluate((row) => {
        const buttons = Array.from(row.querySelectorAll('button'));
        const rects = buttons.map((btn) => {
          const r = btn.getBoundingClientRect();
          return { text: btn.textContent?.trim() ?? '', top: r.top, height: r.height };
        });
        return {
          hasDataScrollRow: row.hasAttribute('data-scroll-row'),
          tops: rects.map((r) => r.top),
          rects,
        };
      });
      expect(chipMetrics.hasDataScrollRow).toBe(true);
      expect(chipMetrics.tops.length).toBeGreaterThanOrEqual(5);
      const minTop = Math.min(...chipMetrics.tops);
      const maxTop = Math.max(...chipMetrics.tops);
      expect(maxTop - minTop, `filter chips wrapped: ${JSON.stringify(chipMetrics.rects)}`).toBeLessThanOrEqual(1.5);

      // Flagged waiting shift (Ana Cruz has OT/exceptions) must route to Review drawer, never one-click Approve
      await expect(page.getByRole('button', { name: "Approve Ana Cruz's shift" })).toHaveCount(0);
      await page.getByRole('button', { name: "Review Ana Cruz's shift" }).click();
      const drawer = page.getByTestId('shift-fix-drawer');
      await expect(drawer).toBeVisible();
      await expect(drawer.getByLabel('Clock in')).toBeVisible();

      const drawerMetrics = await page.evaluate(() => {
        const drawerEl = document.querySelector<HTMLElement>('[data-testid="shift-fix-drawer"]');
        const bodyEl = document.querySelector<HTMLElement>('[data-testid="shift-fix-drawer-body"]');
        if (!drawerEl || !bodyEl) throw new Error('Fix drawer not found');

        const findInput = (label: string) => {
          const input = drawerEl.querySelector<HTMLInputElement>(`input[aria-label="${label}"]`);
          if (!input) throw new Error(`Input "${label}" not found`);
          const rect = input.getBoundingClientRect();
          const containerRect = (input.parentElement ?? bodyEl).getBoundingClientRect();
          return {
            label,
            width: Number(rect.width.toFixed(2)),
            height: Number(rect.height.toFixed(2)),
            left: Number(rect.left.toFixed(2)),
            right: Number(rect.right.toFixed(2)),
            containerRight: Number(containerRect.right.toFixed(2)),
          };
        };

        const drawerRect = drawerEl.getBoundingClientRect();
        return {
          viewportWidth: window.innerWidth,
          docScrollWidth: document.documentElement.scrollWidth,
          drawerScrollWidth: drawerEl.scrollWidth,
          drawerClientWidth: drawerEl.clientWidth,
          drawerRight: Number(drawerRect.right.toFixed(2)),
          bodyScrollWidth: bodyEl.scrollWidth,
          bodyClientWidth: bodyEl.clientWidth,
          clockIn: findInput('Clock in'),
          clockOut: findInput('Clock out'),
          unpaidMeal: findInput('Lunch, unpaid (minutes)'),
          paidBreak: findInput('Short break, paid (minutes)'),
        };
      });

      if (process.env.PRINT_METRICS === '1') {
        console.log(
          `[METRICS ${viewport.width}x${viewport.height}]`,
          JSON.stringify({
            pageOverflow,
            chipTopSpread: Number((maxTop - minTop).toFixed(2)),
            drawerMetrics,
          }),
        );
      }

      // Zero horizontal overflow on page, drawer, and scrollable drawer body
      expect(drawerMetrics.docScrollWidth).toBeLessThanOrEqual(drawerMetrics.viewportWidth);
      expect(drawerMetrics.drawerScrollWidth).toBeLessThanOrEqual(drawerMetrics.drawerClientWidth);
      expect(drawerMetrics.bodyScrollWidth).toBeLessThanOrEqual(drawerMetrics.bodyClientWidth);

      // Zero right-edge overflow for every input
      for (const field of [
        drawerMetrics.clockIn,
        drawerMetrics.clockOut,
        drawerMetrics.unpaidMeal,
        drawerMetrics.paidBreak,
      ]) {
        expect(field.right, `${field.label} right edge vs container`).toBeLessThanOrEqual(field.containerRight + 0.5);
        expect(field.right, `${field.label} right edge vs drawer`).toBeLessThanOrEqual(drawerMetrics.drawerRight + 0.5);
      }

      // Matching rendered heights across Clock in, Clock out, and minute inputs
      expect(Math.abs(drawerMetrics.clockIn.height - drawerMetrics.clockOut.height)).toBeLessThanOrEqual(1);
      expect(Math.abs(drawerMetrics.clockIn.height - drawerMetrics.unpaidMeal.height)).toBeLessThanOrEqual(2);
      expect(Math.abs(drawerMetrics.clockOut.height - drawerMetrics.paidBreak.height)).toBeLessThanOrEqual(2);

      // Required note enforcement in Fix drawer before Save
      await drawer.getByRole('radio', { name: 'Needs a fix' }).click();
      await expect(drawer.getByRole('button', { name: 'Needs a fix' })).toBeDisabled();
      await drawer.getByLabel('Note for employee (required)').fill('Please confirm meal break time');
      await expect(drawer.getByRole('button', { name: 'Needs a fix' })).toBeEnabled();

      // Close drawer and verify one-click Approve works on a clean waiting shift without a modal
      await drawer.getByRole('button', { name: 'Close shift details' }).click();
      await expect(drawer).toBeHidden();

      await page.getByRole('button', { name: "Approve Ben Santos's shift" }).click();
      await expect(page.getByText(/Approved Ben Santos's shift/).first()).toBeVisible();

      // Two-tab switcher stays single-line with data-scroll-row and switches cleanly to ?tab=report with zero sideways overflow
      const tabRow = page.getByTestId('review-workspace-tabs');
      await expect(tabRow).toBeVisible();
      const tabMetrics = await tabRow.evaluate((row) => {
        const tabs = Array.from(row.querySelectorAll('[role="tab"]'));
        const tops = tabs.map((tab) => tab.getBoundingClientRect().top);
        return {
          hasDataScrollRow: row.hasAttribute('data-scroll-row'),
          count: tabs.length,
          spread: tops.length > 0 ? Math.max(...tops) - Math.min(...tops) : 0,
        };
      });
      expect(tabMetrics.hasDataScrollRow).toBe(true);
      expect(tabMetrics.count).toBe(2);
      expect(tabMetrics.spread).toBeLessThanOrEqual(1.5);

      await tabRow.getByRole('tab', { name: 'Hours report' }).click();
      await expect(page).toHaveURL(/\/companies\/1\/timekeeping-review\?tab=report$/);
      await expect(page.getByRole('heading', { level: 2, name: /Period hours & payroll readiness/ })).toBeVisible();
      await expect(page.getByRole('heading', { level: 1 })).toHaveCount(1);
      await expect(page.getByRole('cell', { name: /Ana Cruz/ })).toBeVisible();

      const reportOverflow = await page.evaluate(() => ({
        scrollWidth: document.documentElement.scrollWidth,
        innerWidth: window.innerWidth,
        mainScrollWidth: document.querySelector('main')?.scrollWidth ?? 0,
        mainClientWidth: document.querySelector('main')?.clientWidth ?? 0,
      }));
      expect(reportOverflow.scrollWidth).toBeLessThanOrEqual(reportOverflow.innerWidth);
      expect(reportOverflow.mainScrollWidth).toBeLessThanOrEqual(reportOverflow.mainClientWidth);

      await tabRow.getByRole('tab', { name: /Review shifts/ }).click();
      await expect(page).toHaveURL(/\/companies\/1\/timekeeping-review$/);
      await expect(page.getByTestId('shift-row-101')).toBeVisible();
    });
  });
}
