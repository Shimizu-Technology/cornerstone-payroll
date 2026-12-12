import { expect, test, type Page } from '@playwright/test';

// Inviting a restaurant's staff in groups, and the owner's login status.
// Fictional people only.
const companyId = 5;
const cap = 25;
const person = (id: number) => ({
  id, name: `Employee ${String(id).padStart(2, '0')}`, email: `employee${id}@example.test`, email_ready: true, email_review_required: false,
});

async function mockApi(page: Page, role: 'client' | 'org_admin') {
  // 46 employees have an email; each wave invites up to 25, and invited people leave the list.
  let ready = Array.from({ length: 46 }, (_, index) => person(index + 1));
  const waves: number[][] = [];
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: role === 'client'
        ? { id: 9, role: 'client', client_access_level: 'manager', name: 'Restaurant Owner', company_id: companyId, organization_id: 1,
          assigned_company_ids: [companyId], capabilities: [] }
        : { id: 2, role: 'org_admin', name: 'Payroll Admin', email: 'payroll.admin@example.test', company_id: companyId, organization_id: 1,
          capabilities: ['payroll_operations', 'manage_organization', 'manage_users'] } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Starfruit Lane Kitchen', active: true, payroll_environment: 'live' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith(`/employee_app_rollout/${companyId}/invite`)) {
      const ids: number[] = request.postDataJSON().employee_ids;
      waves.push(ids);
      ready = ready.filter((candidate) => !ids.includes(candidate.id));
      body = { data: ids.map((id) => ({ id, email_status: 'sent' })) };
    } else if (path.endsWith(`/employee_app_rollout/${companyId}`)) {
      body = { data: {
        enabled: true, can_manage_invites: true, can_print_codes: false, max_wave_size: cap,
        counts: { ready_to_invite: ready.length, invited: 46 - ready.length, active: 0, needs_contact_details: 14, locked: 0, former: 0 },
        candidates: ready, todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null,
      } };
    } else if (path.endsWith('/admin/users')) {
      body = { data: [
        { id: 2, name: 'Payroll Admin', email: 'payroll.admin@example.test', role: 'admin', active: true, invitation_pending: false },
        { id: 7, name: 'Restaurant Owner', email: 'owner@example.test', role: 'client', client_access_level: 'manager', active: true,
          invitation_pending: true, invite_email_status: 'sent', assigned_company_ids: [companyId] },
      ] };
    }
    await route.fulfill({ json: body });
  });
  return waves;
}

for (const width of [390, 1280]) {
  test(`a client manager invites 46 employees in two groups at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const waves = await mockApi(page, 'client');
    await page.goto(`/companies/${companyId}/employee-app/rollout`);

    await expect(page.getByText(`46 employees are ready. Invites go out ${cap} at a time: send this group, then select the next.`)).toBeVisible();
    await page.getByRole('button', { name: `Select next ${cap} ready` }).click();
    await expect(page.getByText(`${cap} selected`)).toBeVisible();
    await page.getByRole('button', { name: 'Send email invites' }).click();
    await expect(page.getByRole('region', { name: 'Invite results' })).toBeVisible();

    // The second group is everyone left, in one click.
    await page.getByRole('button', { name: 'Select all ready (21)' }).click();
    await expect(page.getByText('21 selected')).toBeVisible();
    await page.getByRole('button', { name: 'Send email invites' }).click();
    await expect.poll(() => waves.map((wave) => wave.length)).toEqual([cap, 21]);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  });

  test(`an invited owner shows one status, Invited, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, 'org_admin');
    await page.goto('/settings/users');

    // The table (desktop) or the cards (phone): one badge each, Active for the admin, Invited for the owner.
    await expect(page.getByText('Invited', { exact: true }).filter({ visible: true })).toHaveCount(1);
    await expect(page.getByText('Active', { exact: true }).filter({ visible: true })).toHaveCount(1);
    await expect(page.getByText('Pending invite')).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  });
}
