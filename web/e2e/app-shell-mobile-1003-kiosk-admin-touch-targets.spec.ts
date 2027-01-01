import { expect, test, type Locator, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// Issue #1003: the time clock admin page's secondary actions (Update PIN, Disable,
// Revoke kiosk, Create pairing code) are at least 44px tall at phone (390) and
// desktop (1280) widths. Every API call is mocked with made-up demo data.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under docs/evidence/1003-kiosk-touch-targets/.

// 1280 runs as a desktop with a mouse: the shared Button grows to 44px on touch screens
// by itself (pointer-coarse), so only a fine pointer shows the desktop height.
const VIEWPORTS = [
  { viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true },
  { viewport: { width: 1280, height: 720 }, hasTouch: false, isMobile: false },
];
const EVIDENCE_DIR = '../docs/evidence/1003-kiosk-touch-targets';
const MIN_TAP = 44;

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.waitForTimeout(500);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectTall(button: Locator): Promise<void> {
  await button.scrollIntoViewIfNeeded();
  await expect(button).toBeVisible();
  const height = await button.evaluate((el) => el.getBoundingClientRect().height);
  expect(height, `${await button.textContent()} height`).toBeGreaterThanOrEqual(MIN_TAP);
}

async function mockKioskAdmin(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/admin/timekeeping_kiosk_pins', (route) =>
    route.fulfill({ contentType: 'application/json', body: JSON.stringify({
      scope: 'company', module_open: true, can_reset: true, identification_mode: 'worker_code_and_pin', locked_count: 0,
      kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false }, workers: [],
    }) }));
  await page.route('**/api/v1/admin/timekeeping_kiosks/unsaved_actions**', (route) =>
    route.fulfill({ contentType: 'application/json', body: JSON.stringify({ actions: [], open_count: 0, next_cursor: null }) }));
  await page.route('**/api/v1/companies', (route) =>
    route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({
        companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 2,
          payroll_environment: 'live', manage_client_timekeeping: false,
          client_capabilities: ['manage_client_configuration', 'manage_client_administration', 'manage_employee_status'] }],
        current_company_id: 1, can_switch_company: false, can_manage_clients: true,
      }),
    }));
  await page.route('**/api/v1/admin/timekeeping_kiosks', (route) =>
    route.fulfill({
      contentType: 'application/json',
      body: JSON.stringify({
        company_id: 1, module_open: true,
        sites: [{ id: '5', name: 'Main Kitchen', code: 'MAIN', timezone: 'Pacific/Guam', status: 'active' }],
        devices: [{
          id: '10', name: 'Front Tablet', site_id: '5', site_name: 'Main Kitchen', status: 'paired', expired: false,
          pairing_expired: false, pairing_expires_at: null, paired_at: '2026-11-27T09:00:00+10:00', expires_at: '2027-02-25T09:00:00+10:00',
          last_seen_at: new Date().toISOString(), revoked_at: null, revocation_reason: null, pin_locked_until: null, re_pair_required: false,
          active_session_present: false, lock: { state: 'open' }, pause_count_24h: 0,
        }, {
          id: '11', name: 'Back Tablet', site_id: '5', site_name: 'Main Kitchen', status: 'pending_pairing', expired: false,
          pairing_expired: true, pairing_expires_at: '2026-12-28T09:00:00+10:00', paired_at: null, expires_at: null,
          last_seen_at: null, revoked_at: null, revocation_reason: null, pin_locked_until: null, re_pair_required: false,
          active_session_present: false, lock: { state: 'open' }, pause_count_24h: 0,
        }],
        workers: [{
          employee_id: '21', full_name: 'Employee 01', status: 'active', assigned_sites: [{ id: '5', name: 'Main Kitchen' }],
          credential: {
            id: '31', employee_id: '21', worker_code: '1001', status: 'active', configured_at: '2026-11-27T09:00:00+10:00',
            disabled_at: null, locked_until: null,
          },
        }],
        settings: { identification_mode: 'worker_code_and_pin', pin_length: 6, break_types: ['paid_rest', 'unpaid_meal'], pairing_duration_days: 90, configured: true },
        pin_only_limit: 100, pin_only_warning_at: 90, active_credential_count: 1,
        company_lock: { state: 'open' }, unsaved_open_count: 0,
      }),
    }));
}

for (const device of VIEWPORTS) {
  const { viewport } = device;
  test.describe(`kiosk admin touch targets at ${viewport.width}px`, () => {
    test.use(device);

    test('Create pairing code and Revoke kiosk are at least 44px tall', async ({ page }) => {
      await mockKioskAdmin(page);
      await page.goto('/companies/1/timekeeping-kiosks');
      const devices = page.locator('#kiosk-panel-devices');
      await expectTall(devices.getByRole('button', { name: 'Create pairing code' }));
      await expectTall(devices.getByRole('button', { name: 'Revoke kiosk' }).first());
      await capture(page, '01-devices', viewport.width);
    });

    test('P273 Renew and New code fit without scrolling sideways', async ({ page }) => {
      await mockKioskAdmin(page);
      await page.goto('/companies/1/timekeeping-kiosks');
      const renew = page.getByRole('button', { name: 'Renew' });
      const newCode = page.getByRole('button', { name: 'New code' });
      await expect(renew).toBeVisible();
      await expect(newCode).toBeVisible();
      await page.getByTestId('device-row-10').evaluate((node) => node.scrollIntoView({ block: 'start', inline: 'start' }));
      if (process.env.P273_EVIDENCE_DIR) {
        await page.screenshot({ path: `${process.env.P273_EVIDENCE_DIR}/${viewport.width}-tablets.png`, animations: 'disabled' });
      }
      for (const action of [renew, newCode]) {
        const bounds = await action.boundingBox();
        expect(bounds).not.toBeNull();
        expect(bounds!.x).toBeGreaterThanOrEqual(0);
        expect(bounds!.x + bounds!.width).toBeLessThanOrEqual(viewport.width);
        expect(bounds!.height).toBeGreaterThanOrEqual(MIN_TAP);
        await action.focus();
        await expect(action).toBeFocused();
      }
    });

    test('Update PIN and Disable are at least 44px tall', async ({ page }) => {
      await mockKioskAdmin(page);
      await page.goto('/companies/1/timekeeping-kiosks?tab=workers');
      const workers = page.locator('#kiosk-panel-workers');
      await expectTall(workers.getByRole('button', { name: 'Update PIN' }).first());
      await expectTall(workers.getByRole('button', { name: 'Disable', exact: true }).first());
      await capture(page, '02-workers', viewport.width);
    });
  });
}
