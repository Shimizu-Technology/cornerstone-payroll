import { expect, test, type Page } from '@playwright/test';

// A restaurant manager invites all their staff at once and watches it go
// out, and the owner's login status. Fictional people only.
const companyId = 5;
const total = 46;
const person = (id: number, state = 'not_invited') => ({
  id, name: `Employee ${String(id).padStart(2, '0')}`, email: `employee${id}@example.test`, contact_revision: '2026-12-01T00:00:00Z',
  state, access_id: null, email_problem: null, email_review_required: false, invite_expires_at: null, invite_expired: false,
  invite_delivery: null, reset_pending: false, can_invite: state === 'not_invited', can_resend: false, needs_attention: false, own_record: false,
});

async function mockApi(page: Page, role: 'client' | 'org_admin') {
  // 46 employees have an email and one doesn't. The group goes out in the
  // background: each progress check finds 20 more done.
  const starts: { employee_ids: number[]; request_key: string }[] = [];
  let done = 0;
  const group = () => ({
    id: 70, operation: 'invite', state: done >= total ? 'finished' : 'running', total, done, sent: done, problems: 0,
    started_at: '2026-12-12T01:00:00Z', finished_at: done >= total ? '2026-12-12T01:02:00Z' : null, started_by: 'Restaurant Owner',
    results: Array.from({ length: done }, (_, index) => ({ id: index + 1, name: person(index + 1).name, outcome: 'sent' })),
  });
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    let status = 200;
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
      starts.push(request.postDataJSON());
      body = { data: group() };
      status = 202;
    } else if (path.endsWith(`/employee_app_rollout/${companyId}/batches/70`)) {
      done = Math.min(total, done + 20);
      body = { data: group() };
    } else if (path.endsWith(`/employee_app_rollout/${companyId}`)) {
      const started = starts.length > 0;
      const people = [
        ...Array.from({ length: total }, (_, index) => person(index + 1, started && index < done ? 'invited' : 'not_invited')),
        { ...person(47, 'missing_email'), email: null, email_problem: 'missing', can_invite: false, needs_attention: true },
      ];
      body = { data: {
        enabled: true, can_manage_invites: true, can_print_codes: false, max_wave_size: 25, max_batch_size: 5000,
        counts: { ready_to_invite: total, invited: 0, active: 0, needs_contact_details: 1, locked: 0, former: 0 },
        candidates: [], todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null,
        people, invite_batch: started ? group() : null,
      } };
    } else if (path.endsWith('/admin/users')) {
      body = { data: [
        { id: 2, name: 'Payroll Admin', email: 'payroll.admin@example.test', role: 'admin', active: true, invitation_pending: false },
        { id: 7, name: 'Restaurant Owner', email: 'owner@example.test', role: 'client', client_access_level: 'manager', active: true,
          invitation_pending: true, invite_email_status: 'sent', assigned_company_ids: [companyId] },
        { id: 8, name: 'Former Manager', email: 'former@example.test', role: 'client', client_access_level: 'manager', active: false,
          invitation_pending: true, invite_email_status: 'sent', assigned_company_ids: [companyId] },
      ] };
    }
    await route.fulfill({ status, json: body });
  });
  return starts;
}

for (const width of [390, 1280]) {
  test(`a client manager invites all 46 employees at once and watches them go out at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const starts = await mockApi(page, 'client');
    await page.goto(`/companies/${companyId}/employee-app/rollout`);

    await expect(page.getByRole('group', { name: 'Show only' }).getByRole('button', { name: 'Needs attention 1' })).toBeVisible();
    await page.getByRole('button', { name: `Invite everyone not yet invited (${total})` }).click();
    const dialog = page.getByRole('dialog', { name: `Invite ${total} people?` });
    await expect(dialog.getByText('1 person doesn’t have a usable email. Ask your payroll firm for printed sign-up codes, or add or fix their email first.')).toBeVisible();
    if (process.env.E2E_SCREENSHOT_DIR) {
      await page.waitForTimeout(500); // let the dialog finish sliding in
      await page.screenshot({ path: `${process.env.E2E_SCREENSHOT_DIR}/${width}-invite-everyone-confirm.png` });
    }
    await dialog.getByRole('button', { name: `Send ${total} invites` }).click();

    const progress = page.getByRole('region', { name: 'Invite progress' });
    await expect(progress.getByRole('heading', { name: 'Sending invites' })).toBeVisible();
    await expect(progress.getByRole('heading', { name: 'Invites finished' })).toBeVisible({ timeout: 15_000 });
    await expect(progress.getByRole('status')).toHaveText(`${total} of ${total} done · ${total} sent`);
    expect(starts).toHaveLength(1);
    expect(starts[0].employee_ids).toHaveLength(total);
    expect(starts[0].request_key).toMatch(/^[0-9a-f-]{32,36}$/);
    await expect(page.getByRole('group', { name: 'Show only' }).getByRole('button', { name: `Invited, waiting ${total}` })).toBeVisible();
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
    // A turned-off login that never accepted shows no Resend.
    await expect(page.getByRole('button', { name: 'Resend' }).filter({ visible: true })).toHaveCount(1);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  });
}
