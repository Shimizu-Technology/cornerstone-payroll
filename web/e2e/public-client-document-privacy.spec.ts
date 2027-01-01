import { expect, test, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';

// Staff can't share Identity files with a client, and the form says why.
// Fictional data only. Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 3;
const file = (id: number, title: string, category: string, client_visibility: string) => ({
  id, title, category, client_visibility, visible_to_client: client_visibility !== 'staff_only', shared_by_staff: client_visibility !== 'uploader_only',
  file_name: `${title.toLowerCase().replaceAll(' ', '-')}.pdf`, file_size: 2048, content_type: 'application/pdf', notes: null,
  employee_id: null, employee_name: null, uploaded_by_id: 2, uploaded_by_name: 'Example Administrator', created_at: '2026-12-10T01:00:00Z',
});
const documents = [
  file(1, 'Payroll schedule', 'misc', 'shared'),
  file(2, 'Signed W-4', 'employee_onboarding', 'staff_only'),
  file(3, 'Work permit', 'identity', 'uploader_only'),
];

// The wording comes from OperatingProfileCatalog; a server spec holds it.
const sensitiveSetting = {
  id: 'client_portal.sensitive_documents_visible', label: 'Sensitive documents visible to client users', section: 'client_portal', storage: 'option',
  type: 'boolean', default: false, allowed: [true, false], requires: [],
  what: "Controls whether client users see Onboarding (W-4, W-9) and Direct Deposit files in the portal's documents, messages and checklists. Identity files stay private, on or off: the only client user who can see one is the person who uploaded it.",
  example: 'Off for most clients. Turn it on only if the employer needs these files in the portal.',
  effect: "When off, client users don't see these files, except ones they uploaded themselves. It goes by the category chosen at upload, so a file saved under another category, such as Miscellaneous, isn't hidden. Signed paper W-4 and W-9 scans have their own section and access rules.",
};

async function mockApi(page: Page, sensitiveVisible: boolean): Promise<string[]> {
  const uploads: string[] = [];
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: {
        id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'org_admin', organization_id: 1, company_id: companyId,
        capabilities: ['payroll_operations', 'manage_organization'],
        company_capabilities: { [companyId]: ['manage_client_configuration', 'manage_client_administration'] },
      } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Starfruit Lane Kitchen', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith('/portal_notification_recipients')) {
      body = { data: { recipient_count: 1, lead_user_id: 2, backup_user_id: null, needs_lead: false, extra_emails: [], max_extra_emails: 10,
        ineligible_listed_users: [], unnotified_event_count: 0, email_delivery_enabled: true, company_id: companyId,
        eligible_users: [{ id: 2, name: 'Example Administrator', email: 'staff@example.test', role: 'org_admin', selected: true, team_role: 'lead' }] } };
    } else if (path.endsWith('/operating_profile')) {
      const version = { id: 1, version: 1, effective_on: '2026-11-22', ends_on: null, persisted: true, reason: null, offering: 'payroll_service',
        hours_source: 'manual', intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: false, options: {} };
      body = { client_name: 'Starfruit Lane Kitchen', as_of: '2026-12-12', lock_version: 1, effective: version, history: [version], catalog: [sensitiveSetting],
        editable_keys: [sensitiveSetting.id], locked_keys: [], available_effective_dates: [], offering_presets: {}, connected_source_active: false };
    } else if (path.endsWith('/module_switches')) {
      body = { guam_today: '2026-12-12', practice_copy: false, modules: [] };
    } else if (path.endsWith('/admin/portal_file_requests')) {
      body = { data: [], meta: { total_count: 0, total_pages: 1, current_page: 1, per_page: 50 } };
    } else if (path.endsWith('/admin/client_documents')) {
      const sentBy = new URL(request.url()).searchParams.get('sent_by');
      const listed = documents.filter((document) => !sentBy || (document.shared_by_staff ? 'firm' : 'client') === sentBy);
      if (request.method() === 'POST') uploads.push(request.postData() ?? '');
      body = request.method() === 'POST'
        ? { data: [file(4, 'Passport', 'identity', 'staff_only')] }
        : { data: listed, meta: { total_count: listed.length, total_pages: 1, current_page: 1, per_page: 50, employee_linked_count: 0,
          from_client_count: 1, from_firm_count: 2,
          unique_uploaders_count: 1, sensitive_documents_visible: sensitiveVisible } };
    }
    await route.fulfill({ json: body });
  });
  return uploads;
}

for (const width of [390, 1280]) {
  test(`staff can't share private files with a client at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const uploads = await mockApi(page, false);
    await page.goto(`/companies/${companyId}/client-documents`);

    await expect(page.getByText('Only the client user who uploaded it can see it').filter({ visible: true })).toBeVisible();
    await page.getByRole('button', { name: /^From our team/ }).click();
    await expect(page.getByText('Signed W-4').filter({ visible: true })).toBeVisible();
    await expect(page.getByText('Action needs attention')).toHaveCount(0);
    await expect(page.getByText('Nothing. There is no open request for a file.')).toBeVisible();
    await expect(page.getByRole('heading', { name: /^What we still need/ })).toHaveCount(1);

    await page.getByRole('button', { name: 'Add a file' }).click();
    const visible = page.getByRole('radio', { name: 'Starfruit Lane Kitchen and our team' });
    const teamOnly = page.getByRole('radio', { name: 'Only our team' });
    const form = page.locator('form').filter({ has: visible });
    // Nobody is picked for you: sharing with the client is always someone's choice.
    await expect(visible).not.toBeChecked();
    await expect(teamOnly).not.toBeChecked();

    await form.getByLabel('Kind of file').selectOption('employee_onboarding');
    await expect(visible).toBeDisabled();
    await expect(teamOnly).toBeChecked();
    await expect(form.getByText(/operating profile hides onboarding and direct deposit files/)).toBeVisible();

    await form.getByLabel('Kind of file').selectOption('identity');
    await expect(visible).toBeDisabled();
    await expect(form.getByText('Identity and I-9 files can’t be shared with client users.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
    if (screenshotDir) {
      await visible.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${screenshotDir}/${width}-identity-upload.png` });
    }

    await form.locator('input[type="file"]').setInputFiles({ name: 'passport.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF-1.4') });
    await form.getByRole('button', { name: 'Save for our team only' }).click();
    await expect(page.getByText('Document saved. Client users can’t see it.')).toBeVisible();
    expect(uploads).toHaveLength(1);
    expect(uploads[0]).toMatch(/name="visible_to_client"\s+false/);
  });

  test(`onboarding files start unshared but can be shared when the setting is on at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, true);
    await page.goto(`/companies/${companyId}/client-documents`);

    await page.getByRole('button', { name: 'Add a file' }).click();
    const visible = page.getByRole('radio', { name: 'Starfruit Lane Kitchen and our team' });
    const form = page.locator('form').filter({ has: visible });
    await form.getByLabel('Kind of file').selectOption('direct_deposit');
    await expect(visible).toBeEnabled();
    await expect(visible).not.toBeChecked();
    await visible.check();
    await expect(visible).toBeChecked();
    if (screenshotDir) await visible.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-direct-deposit-upload.png` });
  });

  test(`the setting's help fits and can be closed at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, false);
    await page.goto(`/companies/${companyId}/operating-profile`);
    await openPart(page, 'Client portal', { edit: true });
    await page.getByRole('button', { name: `Help for ${sensitiveSetting.label}` }).click();
    const help = page.getByRole('dialog', { name: sensitiveSetting.label });
    await expect(help.getByText(sensitiveSetting.effect)).toBeVisible();
    const close = help.getByRole('button', { name: 'Close help' });
    await expect(close).toBeInViewport();
    expect(await help.evaluate((element) => element.scrollWidth - element.clientWidth)).toBeLessThanOrEqual(0);
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-setting-help.png` });
    await close.click();
    await expect(help).toBeHidden();
  });
}
