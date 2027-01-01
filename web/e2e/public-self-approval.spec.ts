import { mkdirSync } from 'node:fs';
import { expect, test, type Locator, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import type { SelfApprovalGrant, SelfApprovalWorkspace } from '../src/services/timekeeping-self-approval';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// "Approvers can approve their own time" on How this client runs. Off by default, turned on per named
// approver with a reason. Every API call is mocked with made-up people and companies.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under evidence/self-approval/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../evidence/self-approval';
const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });

const ownerGrant: SelfApprovalGrant = {
  id: '4', status: 'active', in_effect: true, user: { id: '9', name: 'Demo Owner', email: 'owner@example.test' },
  reason: 'Owner rarely clocks in; nobody else approves their time', granted_by: 'Demo Admin', granted_at: '2026-12-22T10:00:00+10:00',
  revoked_by: null, revoked_at: null, revocation_reason: null,
};

async function capture(target: Locator, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await target.page().setViewportSize({ width, height: 1600 });
  await target.page().waitForTimeout(400);
  await target.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png` });
}

async function expectNoSideScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

async function expectTapTargets(target: Locator, width: number): Promise<void> {
  if (width >= 640) return;
  for (const button of await target.getByRole('button').all()) {
    const box = await button.boundingBox();
    expect(Math.round(box?.height ?? 0), await button.innerText()).toBeGreaterThanOrEqual(44);
  }
}

async function mockProfile(page: Page, capabilities: string[]): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-22T10:00:00+10:00'));
  await mockPhoneLayoutApi(page);
  const version = {
    id: 9, effective_on: '2026-01-01', ends_on: null, version: 1, persisted: true, reason: null, offering: 'payroll_service', hours_source: 'manual',
    intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: false, options: {},
  };
  await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
    user: {
      id: 3, email: 'admin@example.test', name: 'Demo Admin', role: 'manager', organization_id: 1, organization_name: 'Example Firm', company_id: 1,
      company_name: 'Demo Flight School', home_company_id: 1, assigned_company_ids: [1],
      capabilities, company_capabilities: { 1: capabilities },
    },
  })));
  await page.route('**/api/v1/**/operating_profile', (route) => route.fulfill(json({
    client_name: 'Demo Flight School', as_of: '2026-12-22', lock_version: 0, effective: version, history: [version], catalog: [], editable_keys: [],
    locked_keys: [], available_effective_dates: [], offering_presets: {}, connected_source_active: false,
  })));
}

for (const viewport of VIEWPORTS) {
  test.describe(`at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test('staff with Client management turns self-approval on for one named approver', async ({ page }) => {
      await mockProfile(page, ['manage_client_configuration', 'manage_client_administration']);
      let workspace: SelfApprovalWorkspace = {
        enabled: false, grants: [],
        candidates: [{ id: '9', name: 'Demo Owner', email: 'owner@example.test' }, { id: '10', name: 'Demo Head Instructor', email: 'cfi@example.test' }],
      };
      let sent: unknown = null;
      await page.route('**/api/v1/admin/timekeeping_self_approval_grants', async (route) => {
        if (route.request().method() !== 'POST') return route.fulfill(json(workspace));
        sent = route.request().postDataJSON();
        workspace = { enabled: true, grants: [ownerGrant], candidates: [workspace.candidates[1]] };
        return route.fulfill(json({ grant: ownerGrant }, 201));
      });

      await page.goto('/companies/1/operating-profile');
      const section = page.locator('#profile-self-approval');
      await openPart(page, 'Approvers can approve their own time');
      await expect(section.getByText(/^Off\. Every approver/)).toBeVisible();
      await expect(section.getByText(/nobody else checks that person’s hours before payroll/)).toBeVisible();
      await expect(section.getByText(/Nobody can approve their own time here/)).toBeVisible();
      await section.scrollIntoViewIfNeeded();
      await expectNoSideScroll(page);
      await expectTapTargets(section, viewport.width);
      await capture(section, 'off', viewport.width);

      await section.getByRole('button', { name: 'Add approver' }).click();
      const dialog = page.getByRole('dialog', { name: 'Let an approver approve their own time' });
      await dialog.getByLabel('Approver').selectOption('9');
      await dialog.getByLabel(/^Reason/).fill('Owner rarely clocks in; nobody else approves their time');
      await expectNoSideScroll(page);
      await capture(dialog, 'add-approver', viewport.width);
      await dialog.getByRole('button', { name: 'Turn on' }).click();

      await expect(section.getByText('Demo Owner can now approve their own time.')).toBeVisible();
      expect(sent).toEqual({ user_id: '9', reason: 'Owner rarely clocks in; nobody else approves their time' });
      await expect(section.getByText('On for some approvers.')).toBeVisible();
      await expect(section.getByRole('list', { name: 'Approvers who can approve their own time' }).getByText('Demo Owner')).toBeVisible();
      await expectNoSideScroll(page);
      await expectTapTargets(section, viewport.width);
      await capture(section, 'on', viewport.width);
    });

    test('staff without Client management never see the setting', async ({ page }) => {
      await mockProfile(page, ['manage_client_configuration']);
      let called = false;
      await page.route('**/api/v1/admin/timekeeping_self_approval_grants', (route) => { called = true; return route.fulfill(json({ error: 'Forbidden' }, 403)); });
      await page.goto('/companies/1/operating-profile');
      await expect(page.getByRole('heading', { name: /Demo Flight School|How this client runs/ }).first()).toBeVisible();
      await expect(page.locator('#profile-self-approval')).toHaveCount(0);
      expect(called).toBe(false);
    });
  });
}
