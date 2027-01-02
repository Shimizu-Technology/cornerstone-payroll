import { expect, test, type Page, type Route } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, statements2026, tenantQuery } from './employee-fixtures';

// The worker app for Jan 16 (round 1, M1, M2, N2, I1, I2, I4, R1) at 390px and 1280px: Clock in
// first on Home, "View time history" opens the history, a contractor reads one "Paid this year"
// and no manager, the pay stub PDF opens full width on a phone, and the time-off confirmation is
// never under the tab bar. Every call is mocked with fictional data. Set E2E_SCREENSHOT_DIR to save
// screenshots; set E2E_BEFORE=1 to only take them (for the screens as they were on main).
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, deviceScaleFactor: 2, timezoneId: 'Pacific/Guam' });

async function snap(page: Page, name: string, fullPage = false): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 390;
  await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-${name}.png`, fullPage });
}

/** Skipped when only taking "before" screenshots. */
async function check(fn: () => Promise<void>): Promise<void> {
  if (!before) await fn();
}

// A one-page PDF pdf.js can draw, with made-up text.
const ONE_PAGE_PDF = (() => {
  const stream = 'BT /F1 18 Tf 40 720 Td (Harbor Finch Kitchen - Earnings statement) Tj ET';
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>',
    `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`,
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  let body = '%PDF-1.4\n';
  const offsets: number[] = [];
  objects.forEach((object, i) => {
    offsets.push(body.length);
    body += `${i + 1} 0 obj\n${object}\nendobj\n`;
  });
  const xref = body.length;
  body += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${offsets.map((o) => `${String(o).padStart(10, '0')} 00000 n \n`).join('')}`;
  body += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return body;
})();

const site = { id: '102', name: 'Main Line', code: 'ML', timezone: 'Pacific/Guam', is_primary: true };
const category = { id: '201', name: 'Prep line', code: 'PL' };
const NOW = '2026-12-07T07:55:00+10:00';
const finished = {
  id: '790', status: 'completed', timezone: 'Pacific/Guam',
  clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T16:00:00+10:00',
  clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', workweek_started_on: '2026-12-06',
  crosses_midnight: false, worked_seconds: 28800, paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null,
  work_choice: null, work_category_switches: [], breaks: [], exceptions: [], recoveries: [],
  punches: [
    { id: '9701', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
    { id: '9702', punch_type: 'clock_out', capture_channel: 'phone', occurred_at: '2026-12-06T16:00:00+10:00', work_date: '2026-12-06', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' },
  ],
};

async function mockClock(page: Page, features: Record<string, unknown> = {}): Promise<void> {
  await page.clock.setFixedTime(new Date(NOW));
  await mockEmployeeApi(page, { context: { ...context, next_payday: '2026-12-11', features: { ...context.features, phone_clock: true, ...features } } });
  await page.route('**/api/v1/employee/clock**', async (route: Route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path !== '/employee/clock') return route.fulfill({ status: 404 });
    return json(route, {
      can_clock: true, timezone: 'Pacific/Guam', server_now: NOW, local_date: '2026-12-07',
      break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, meal_relief_question: true,
      work_choices: { assignment_version: 3, allowed_sites: [site], allowed_work_categories: [category] },
      status: 'clocked_out', active_shift: null, recent_shifts: [finished],
    });
  });
}

// A flat-fee 1099 contractor: the server sends no phone clock for them (ContextController#clocks_in?).
const fee = { ...statements2026[0], id: 701, gross_pay: '1500.00', net_pay: '1500.00', total_hours: null };
const feeDetail = {
  ...fee,
  earnings: [{ label: 'Contract Fee', hours: null, rate: '1500.00', pay_basis: 'contractor', amount: '1500.00', ytd: '18000.00', kind: 'regular' }],
  taxes: [], deductions: [], other_pay: [], ytd: { gross: '18000.00', net: '18000.00' }, note: null, earlier_versions: [],
};

async function mockContractor(page: Page): Promise<void> {
  await page.addInitScript(() => localStorage.setItem('employee-app:hide-amounts', 'false'));
  await mockEmployeeApi(page, {
    context: { ...context, worker_type: '1099', features: { ...context.features, phone_clock: false } },
    statements: () => [fee],
    job: { employer_name: 'Harbor Finch Kitchen', role: 'Graphic design', department: null, worker_type: '1099', pay_frequency: 'biweekly', start_date: '2026-01-05', payment_method: 'direct_deposit', pay: null, employee_id: 'HF-0417' },
  });
  await page.route('**/api/v1/employee/statements/701', (route) => json(route, feeDetail));
  await page.route('**/api/v1/employee/statements/701/pdf', (route) => route.fulfill({ status: 200, contentType: 'application/pdf', body: ONE_PAGE_PDF }));
}

for (const width of [390, 1280]) {
  test.describe(`Worker app for Jan 16 at ${width}px`, () => {
    const height = width === 390 ? 844 : 900;
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height });
      await signIn(page);
    });

    test('someone who clocks in finds Clock in first on Home, and "View time history" opens the history', async ({ page }) => {
      await mockClock(page);
      await page.goto(`/?${tenantQuery}`);
      const clockIn = page.getByRole('button', { name: 'Clock in' });
      await clockIn.waitFor();
      await snap(page, 'home-clock-in');
      await check(async () => {
        const box = (await clockIn.boundingBox())!;
        // Above the phone's tab bar, with no scrolling.
        const bar = width === 390 ? 56 : 0;
        expect(box.y + box.height).toBeLessThanOrEqual(height - bar);
        const headings = await page.locator('main h2').allTextContents();
        expect(headings[0]).toBe('Time clock');
      });
      await page.getByRole('link', { name: 'View time history' }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'Time clock' })).toBeVisible();
      await check(async () => {
        await expect(page).toHaveURL(/\/clock#recent-shifts$/);
        await expect(page.getByRole('heading', { level: 2, name: 'Recent shifts' })).toBeInViewport();
        await expect(page.getByRole('heading', { level: 2, name: 'Recent shifts' })).toBeFocused();
      });
      await snap(page, 'time-history');
    });

    test('a contractor sees no clock, one "Paid this year", and contractor wording', async ({ page }) => {
      await mockContractor(page);
      await page.goto(`/?${tenantQuery}`);
      await expect(page.getByText('Graphic design · Contractor (1099)')).toBeVisible();
      await expect(page.getByRole('region', { name: 'Latest pay' })).toBeVisible();
      await snap(page, 'contractor-home', true);
      await check(async () => {
        await expect(page.getByRole('heading', { name: 'Time clock' })).toHaveCount(0);
        await expect(page.getByTestId('paid-this-year')).toHaveText('Paid this year$18,000.00');
        await expect(page.locator('main')).not.toContainText(/manager|Employee\b/);
        // One year total: no take-home or pay-before-taxes figure for the year.
        await expect(page.getByRole('region', { name: 'This year so far' })).not.toContainText(/Take-home|before taxes/);
      });
      await page.goto(`/pay/701?${tenantQuery}`);
      const stub = page.getByRole('article');
      await expect(stub.getByText('Contract Fee')).toBeVisible();
      await snap(page, 'contractor-stub', true);
      await check(async () => {
        await expect(stub.getByTestId('paid-this-year')).toHaveText('Paid this year$18,000.00');
        // Contact job titles belong to the company. Check the app's own wording
        // after those contacts load, as on Help below.
        await expect(stub.getByTestId('stub-something-wrong').getByText('General manager', { exact: true })).toBeVisible();
        await expect(page.locator('main')).not.toContainText(/\b(?:your|a) manager\b|\bEmployee\b/);
      });
      await page.goto(`/help?${tenantQuery}`);
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await check(async () => {
        // The app's own words; a help contact's job title ("General manager") is the company's.
        await expect(page.getByRole('region', { name: 'Common questions' })).not.toContainText(/your manager|a manager/i);
        await expect(page.getByRole('region', { name: 'Common questions' })).toContainText('Under Something looks wrong? it shows who to call, text or email');
      });
      await snap(page, 'contractor-help');
    });

    test('the pay stub PDF opens full width on a phone, with a way back', async ({ page }) => {
      test.skip(width !== 390, 'A computer keeps the download');
      await mockContractor(page);
      await page.goto(`/pay/701?${tenantQuery}`);
      await expect(page.getByRole('article').getByText('Contract Fee')).toBeVisible();
      if (before) {
        await snap(page, 'stub-pdf-button');
        return;
      }
      await page.getByRole('link', { name: /Open PDF/ }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'Pay stub PDF' })).toBeVisible();
      const pageCanvas = page.getByTestId('stub-pdf-view').locator('canvas').first();
      await expect(pageCanvas).toBeVisible({ timeout: 15_000 });
      // The whole page's width on screen: as wide as the phone, never wider (a cut-off page can't be read).
      const box = (await pageCanvas.boundingBox())!;
      expect(box.width).toBeGreaterThanOrEqual(width - 16);
      expect(box.x).toBeGreaterThanOrEqual(0);
      expect(box.x + box.width).toBeLessThanOrEqual(width);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      await expect(page.getByRole('button', { name: /Download PDF/ })).toBeVisible();
      await snap(page, 'stub-pdf-open');
      // Zoom in goes up by steps, to scroll across.
      const zoomIn = page.getByRole('button', { name: 'Zoom in' });
      // The viewer's toolbar buttons are full tap targets on a phone.
      expect((await zoomIn.boundingBox())!.height).toBeGreaterThanOrEqual(44);
      await zoomIn.click();
      await zoomIn.click();
      expect((await pageCanvas.boundingBox())!.width).toBeGreaterThan(width * 1.8);
      // The zoomed page really scrolls sideways inside its own box, and the screen doesn't.
      const scroller = page.getByTestId('stub-pdf-view').locator('canvas').locator('xpath=..');
      const sizes = await scroller.evaluate((el) => ({ scroll: el.scrollWidth, client: el.clientWidth, overflow: getComputedStyle(el).overflowX }));
      expect(sizes.overflow).toBe('auto');
      expect(sizes.scroll).toBeGreaterThan(sizes.client);
      await scroller.evaluate((el) => { el.scrollLeft = 200; });
      expect(await scroller.evaluate((el) => el.scrollLeft)).toBeGreaterThan(100);
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
      await scroller.evaluate((el) => { el.scrollLeft = 0; });
      await snap(page, 'stub-pdf-zoomed');
      const zoomOut = page.getByRole('button', { name: 'Zoom out' });
      await zoomOut.click();
      await zoomOut.click();
      expect((await pageCanvas.boundingBox())!.width).toBeLessThanOrEqual(width);
      await page.getByRole('link', { name: 'Back to pay stub' }).click();
      await expect(page.getByRole('article').getByText('Contract Fee')).toBeVisible();
    });

    test('a contractor\'s header and My info say Contractor and Company, never Employee or Employer (review 1, point 5)', async ({ page }) => {
      await mockContractor(page);
      await page.goto(`/my-info?${tenantQuery}`);
      const job = page.getByRole('region', { name: 'My job' });
      await expect(job.getByText('Graphic design')).toBeVisible();
      await check(async () => {
        await expect(job.getByText('Company', { exact: true })).toBeVisible();
        await expect(job.getByText('Contractor ID')).toBeVisible();
        await expect(job).not.toContainText(/Employer|Employee ID/);
        await expect(page.locator('header')).not.toContainText(/Employee/);
        // The line under the company name shows from 600 px.
        if (width >= 600) await expect(page.locator('.emp-brand-sub')).toHaveText('Contractor pay');
      });
      await snap(page, 'contractor-my-info', true);
    });

    test('a phone stub lists this year line by line, closed under the current amounts (review 1, point 7)', async ({ page }) => {
      await mockEmployeeApi(page);
      await page.goto(`/pay/906?${tenantQuery}`);
      const stub = page.getByRole('article');
      await expect(stub.getByText('Regular', { exact: true })).toBeVisible();
      const section = page.getByTestId('ytd-by-line');
      if (width >= 600) {
        // The wide table already has the This year column.
        await check(async () => {
          await expect(section).toBeHidden();
          await expect(stub.getByRole('columnheader', { name: 'This year' }).first()).toBeVisible();
        });
        return;
      }
      if (before) {
        await snap(page, 'stub-ytd', true);
        return;
      }
      // Amounts are hidden by default: the PDF link warns that the PDF shows them.
      await expect(stub.getByRole('link', { name: 'Open PDF (shows amounts)' })).toBeVisible();
      await expect(section).toBeVisible();
      expect(await section.evaluate((el) => (el as HTMLDetailsElement).open)).toBe(false);
      await section.getByText('This year, line by line').click();
      const earnings = section.getByRole('region', { name: 'Pay before taxes this year' });
      await expect(earnings).toBeVisible();
      await expect(earnings).toContainText('$•••');
      await expect(section).not.toContainText('24,300');
      await page.getByRole('button', { name: 'Show amounts' }).first().click();
      await expect(earnings).toContainText('Regular$24,300.00');
      await expect(section.getByRole('region', { name: 'Taxes this year', exact: true })).toContainText('Social Security$1,580.00');
      await expect(section.getByRole('region', { name: 'Deductions this year' })).toContainText('Uniform$120.00');
      await section.scrollIntoViewIfNeeded();
      await snap(page, 'stub-ytd-by-line');
    });

    test('the time-off confirmation is never under the tab bar', async ({ page }) => {
      await mockClock(page, { leave_requests: true });
      const state = {
        today: '2026-12-07', limits: { max_span_days: 31, cancellation_undo_minutes: 15 },
        leave_types: [{ key: 'vacation', label: 'Vacation', requires_description: false }], requests: [] as unknown[],
      };
      const created = {
        id: 72, version: 1, leave_type: 'vacation', leave_type_label: 'Vacation', start_date: '2026-12-21', end_date: '2026-12-21',
        partial_day: false, starts_at: '2026-12-21T00:00:00+10:00', ends_at: '2026-12-22T00:00:00+10:00', day_count: 1,
        status: 'pending', status_label: 'Waiting for review', decided_by_name: null, can_cancel: true,
        history: [{ version: 0, event_type: 'submitted', label: 'Requested', to_status: 'pending', actor_label: 'You', at: '2026-12-07T07:55:00+10:00' }],
      };
      await page.route('**/api/v1/employee/leave_requests', (route) => {
        if (route.request().method() === 'POST') {
          state.requests = [created];
          return json(route, { leave_request: created }, 201);
        }
        return json(route, state);
      });
      await page.goto(`/leave?${tenantQuery}`);
      await page.getByLabel('Type of leave').selectOption('vacation');
      await page.getByLabel('First day').fill('2026-12-21');
      await page.getByRole('button', { name: 'Send request' }).click();
      const sent = page.getByText(before ? /is waiting for review/ : /^Sent: Vacation/);
      await expect(sent).toBeVisible();
      await snap(page, 'time-off-sent');
      await check(async () => {
        const box = (await sent.boundingBox())!;
        const bar = width === 390 ? 56 : 0;
        expect(box.y + box.height).toBeLessThanOrEqual(height - bar);
      });
    });
  });
}
