import { expect, test, type Page } from '@playwright/test';

// "Invite someone" on the client overview and the plainer menu words (#1577),
// at 390 and 1280 px, every API call mocked with made-up people. The server's
// own rules (client role, the one client, who may invite, email clashes) are
// proven in api/spec/requests/api/v1/admin/client_invites_spec.rb.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/client-invite-and-menu/
// (CAPTURE_PREFIX=before- with E2E_BASE_URL on a main build names a capture of the old screens).
const EVIDENCE_DIR = '../docs/evidence/client-invite-and-menu';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const NEUTRAL = 'This email can’t be invited right now. Try another email or contact support.';

async function shot(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage });
}

const CAPABILITIES = [
  'payroll_operations', 'manage_payroll_fields', 'manage_organization', 'manage_organization_modules', 'manage_client_administration',
  'manage_client_configuration', 'view_audit_history',
];

interface InviteCall { company_id: number; invite: { name: string; email: string; access: string } }

async function mockApi(page: Page, invites: InviteCall[]): Promise<void> {
  const companies = ['Harbor Finch Kitchen', 'Coral Path Bakery', 'Latte Stone Coffee'].map((name, index) => ({
    id: 14 + index, organization_id: 1, organization_name: 'Tasa Bookkeeping', name, active: true, demo: false,
    pay_frequency: 'biweekly', active_employees: 6 + index, total_employees: 6 + index, payroll_environment: 'live',
    client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
    // Harbor Finch doesn't ask its clients to approve payroll, like the first real client to get an invite.
    client_payroll_approval_required: index !== 0,
  }));
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let status = 200;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 1, email: 'ana@tasa.example', name: 'Ana Reyes', role: 'org_admin', organization_id: 1, company_id: 14,
        client_access_level: null, capabilities: CAPABILITIES, assigned_company_ids: companies.map((company) => company.id) } };
    } else if (path.endsWith('/companies')) {
      body = { companies, current_company_id: 14, can_manage_clients: true, can_switch_company: true };
    } else if (path.endsWith('/remittance_queue/availability')) {
      body = { available: false };
    } else if (path.endsWith('/admin/users') && request.method() === 'POST') {
      status = 422;
      // main's server answered a taken address with the bare validation message.
      body = PREFIX === 'before-' ? { error: ['Email has already been taken'] }
        : { error: 'Noah Santos already has a login with this email.', code: 'email_in_use',
          field_errors: { email: 'Noah Santos already has a login with this email.' },
          existing_user: { id: 41, name: 'Noah Santos', email: 'noah@harborfinch.example' } };
    } else if (path.endsWith('/client_inbox/counts')) {
      body = { data: { unread_count: 0, waiting_count: 2, unread_messages: 0, unread_documents: 0, pending_changes: 0 } };
    } else if (path.endsWith('/reports/dashboard')) {
      body = { stats: { active_employees: 6, total_employees: 6, current_pay_period: null, recent_payrolls: [],
        ytd_totals: { year: 2026, gross_pay: 0, net_pay: 0, payroll_count: 0, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0 } } };
    } else if (path.endsWith('/admin/client_invites') && request.method() === 'POST') {
      const call = request.postDataJSON() as InviteCall;
      invites.push(call);
      if (call.invite.email === 'noah@harborfinch.example') {
        status = 422;
        body = { error: 'Noah Santos already has a login with this email.', code: 'email_in_use',
          field_errors: { email: 'Noah Santos already has a login with this email.' },
          existing_user: { id: 41, name: 'Noah Santos', email: 'noah@harborfinch.example' } };
      } else if (call.invite.email === 'elsewhere@example.test') {
        status = 422;
        body = { error: NEUTRAL, code: 'email_unavailable', field_errors: { email: NEUTRAL } };
      } else {
        status = 201;
        body = { data: { id: 52, name: call.invite.name, email: call.invite.email, role: 'client' },
          invitation_delivery_status: 'queued', invitation_sent: false, invitation_error: null };
      }
    }
    await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Invite someone at ${viewport.width} px`, () => {
    test.use({ viewport });

    test('a firm admin invites the office manager from the client overview', async ({ page }) => {
      const invites: InviteCall[] = [];
      await mockApi(page, invites);
      await page.goto('/app');

      const card = page.getByRole('region', { name: 'Who can sign in for Harbor Finch Kitchen' });
      await expect(card).toBeVisible();
      await card.scrollIntoViewIfNeeded();
      await shot(page, 'overview-invite-card', viewport.width);

      await card.getByRole('button', { name: 'Invite someone' }).click();
      await expect(card.getByLabel('Their name')).toBeFocused();

      // Nothing filled in: each problem beside its field, focus on the first.
      await card.getByRole('button', { name: 'Send invitation' }).click();
      await expect(card.getByText('Enter their name.')).toBeVisible();
      await expect(card.getByText('Enter their email address.')).toBeVisible();
      await expect(card.getByText('Choose what they can do.')).toBeVisible();
      await expect(card.getByLabel('Their name')).toBeFocused();
      expect(invites).toHaveLength(0);

      // An address someone in this firm already has: named, with a link to them.
      await card.getByLabel('Their name').fill('Noah Santos');
      await card.getByLabel('Their email').fill('noah@harborfinch.example');
      // This client doesn't approve payroll, so approving isn't offered.
      await expect(card.getByText(/approve/i)).toHaveCount(0);
      await card.getByRole('radio', { name: /^Can send files/ }).check();
      await card.getByRole('button', { name: 'Send invitation' }).click();
      await expect(card.getByText('Noah Santos already has a login with this email.')).toBeVisible();
      await expect(card.getByLabel('Their email')).toBeFocused();
      await expect(card.getByRole('link', { name: 'See Noah Santos in Users & access' })).toHaveAttribute('href', '/settings/users?person=41');
      await shot(page, 'invite-email-in-use', viewport.width);

      // An address used somewhere else: the neutral answer, no link.
      await card.getByLabel('Their email').fill('elsewhere@example.test');
      await card.getByRole('button', { name: 'Send invitation' }).click();
      await expect(card.getByText(NEUTRAL)).toBeVisible();
      await expect(card.getByRole('link', { name: /Users & access/ })).toHaveCount(0);

      // Keyboard only from the email field: fix the address, pick "Can only look", send.
      await card.getByLabel('Their email').fill('mina@harborfinch.example');
      await card.getByLabel('Their name').fill('Mina Cruz');
      await card.getByRole('radio', { name: /^Can only look/ }).focus();
      await page.keyboard.press('Space');
      await expect(card.getByRole('radio', { name: /^Can only look/ })).toBeChecked();
      await page.keyboard.press('Enter');

      await expect(card.getByRole('status')).toHaveText('Invitation queued for mina@harborfinch.example.');
      await expect(card.getByRole('status')).toBeFocused();
      expect(invites.at(-1)).toEqual({ company_id: 14, invite: { name: 'Mina Cruz', email: 'mina@harborfinch.example', access: 'viewer' } });
      await expect(card.getByRole('button', { name: 'Invite someone else' })).toBeVisible();
      await shot(page, 'invite-sent', viewport.width);

      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      expect(overflow).toBe(0);
    });
  });
}

test.describe('Menu words on a computer', () => {
  test.use({ viewport: { width: 1280, height: 900 } });

  test('names this client’s setup, one All clients, and the plainer firm pages', async ({ page }) => {
    await mockApi(page, []);
    await page.goto('/app');
    const nav = page.getByRole('navigation', { name: 'Main menu' });
    await expect(nav.getByRole('link', { name: 'Inbox' })).toBeVisible();

    await nav.getByRole('button', { name: /^This client's setup/ }).click();
    await expect(nav.getByRole('link', { name: 'Payday checklist (this client)' })).toBeVisible();
    await nav.getByRole('button', { name: /^Your firm \(all clients\)/ }).click();
    await expect(nav.getByRole('link', { name: 'Client list' })).toBeVisible();
    await expect(nav.getByRole('link', { name: 'Payday checklist (all clients)' })).toBeVisible();
    await expect(nav.getByRole('link', { name: 'Tax agency letters' })).toBeVisible();
    await expect(nav.getByRole('link', { name: 'All clients', exact: true })).toHaveCount(0);
    await expect(nav.getByRole('link', { name: /Pay-run checklist|Agency notices/ })).toHaveCount(0);
    await shot(page, 'menu', 1280);
  });
});

// Screens for the PR only (CAPTURE_EVIDENCE=1); they assert nothing new, so the
// same run works against main for the before pictures.
test.describe('Menu and Users & access captures', () => {
  test.skip(process.env.CAPTURE_EVIDENCE !== '1', 'evidence capture only');

  for (const viewport of VIEWPORTS) {
    test(`menu and the Users invite form at ${viewport.width} px`, async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockApi(page, []);
      await page.goto('/app');
      if (viewport.width < 1024) await page.getByRole('button', { name: /^Open navigation/ }).click();
      const nav = page.getByRole('navigation', { name: 'Main menu' });
      await expect(nav.getByRole('link', { name: 'Inbox' })).toBeVisible();
      for (const group of await nav.getByRole('button', { name: /setup|Your firm/ }).all()) {
        if ((await group.getAttribute('aria-expanded')) === 'false') await group.click();
      }
      await shot(page, 'menu-open', viewport.width);
      await page.goto('/app');
      await page.waitForLoadState('networkidle');
      await shot(page, 'overview-top', viewport.width, true);

      await page.goto('/settings/users');
      await page.getByRole('button', { name: 'Invite user' }).click();
      await page.getByLabel('Email address').fill('noah@harborfinch.example');
      await page.getByRole('button', { name: /Send invitation/ }).click();
      await page.waitForTimeout(500);
      await shot(page, 'users-invite-taken', viewport.width);
    });
  }
});
