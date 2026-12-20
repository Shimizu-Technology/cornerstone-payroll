import { expect, test } from '@playwright/test';
import { employeeBaseUrl } from './employee-fixtures';

// Employee-app buttons (timekeeping UX plan, W-A): md is 52px, sm (and the older
// .emp-btn-small) 44px, short labels stay on one line, long ones wrap instead of clipping, and a two-line detail
// button keeps at least 12px between its text and the outline. Real components with
// the real employee.css; no API calls.

test.use({ baseURL: employeeBaseUrl, viewport: { width: 390, height: 844 } });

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


  // A short label stays on one line: the button is exactly its minimum height.
  expect(await height('button', 'Clock in')).toBeLessThan(53);

  // A label too long for the screen wraps inside the button instead of clipping or spilling out.
  const long = root.getByRole('button', { name: /^View withholding/ });
  const fit = await long.evaluate((el) => {
    const row = el.parentElement!.getBoundingClientRect();
    const box = el.getBoundingClientRect();
    const range = document.createRange();
    range.selectNodeContents(el);
    const lines = new Set([...range.getClientRects()].map((rect) => Math.round(rect.top))).size;
    return { overflow: el.scrollWidth - el.clientWidth, right: box.right - row.right, lines };
  });
  expect(fit.overflow).toBeLessThanOrEqual(0);
  expect(fit.right).toBeLessThanOrEqual(0.5);
  expect(fit.lines).toBeGreaterThan(1);
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);

  // The older .emp-btn-small alias gets the small detail shape too.
  const smallDetail = await root.getByRole('button', { name: /Short break · paid/ }).evaluate((el) => parseFloat(getComputedStyle(el).borderTopLeftRadius));
  expect(smallDetail).toBe(14);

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
