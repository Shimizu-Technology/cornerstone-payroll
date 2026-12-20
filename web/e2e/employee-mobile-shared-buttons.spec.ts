import { expect, test } from '@playwright/test';
import { employeeBaseUrl } from './employee-fixtures';

// Employee-app buttons (timekeeping UX plan, W-A): md is 52px, sm (and the older
// .emp-btn-small) 44px, single-line labels stay on one line, and a two-line detail
// button keeps at least 12px between its text and the outline. Real components with
// the real employee.css; no API calls.

test.use({ baseURL: employeeBaseUrl });

test('employee buttons keep their sizes and padding', async ({ page }) => {
  await page.goto('/');
  // A string, so Playwright's transpiler leaves the browser-side import alone.
  await page.evaluate("import('/e2e/helpers/shared-buttons-harness.tsx').then((m) => m.mountEmployeeButtons())");
  const root = page.locator('#shared-buttons-harness');
  const height = async (role: 'button' | 'link', name: string) => (await root.getByRole(role, { name }).boundingBox())?.height ?? 0;

  expect(await height('button', 'Clock in')).toBeGreaterThanOrEqual(52);
  for (const [role, name] of [['button', 'Try again'], ['button', 'Older small button'], ['link', 'View pay stubs']] as const) {
    const h = await height(role, name);
    expect(h, name).toBeGreaterThanOrEqual(44);
    expect(h, name).toBeLessThan(52);
  }


  const single = await root.getByRole('button', { name: 'Clock in' }).evaluate((el) => getComputedStyle(el).whiteSpace);
  expect(single).toBe('nowrap');

  const detail = root.getByRole('button', { name: /Lunch · unpaid/ });
  const style = await detail.evaluate((el) => {
    const cs = getComputedStyle(el);
    const text = el.firstElementChild!.getBoundingClientRect();
    const outer = el.getBoundingClientRect();
    return {
      top: text.top - outer.top,
      bottom: outer.bottom - text.bottom,
      left: text.left - outer.left,
      radius: parseFloat(cs.borderTopLeftRadius),
      justify: cs.justifyContent,
    };
  });
  expect(style.top).toBeGreaterThanOrEqual(12);
  expect(style.bottom).toBeGreaterThanOrEqual(12);
  expect(style.left).toBeGreaterThanOrEqual(12);
  expect(style.radius).toBeGreaterThanOrEqual(14);
  expect(style.radius).toBeLessThanOrEqual(16);
  expect(style.justify).toBe('flex-start');
});
