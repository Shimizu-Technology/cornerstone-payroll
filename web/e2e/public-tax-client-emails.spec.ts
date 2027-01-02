import { expect, test, type Page } from '@playwright/test';
import { unfold } from './helpers/tax-return-page-mock';

// Automatic client status emails on the return page, against a mocked API,
// at a phone and a desktop width: the move confirmation says what the client
// will be emailed (with a way to skip it), and the Client emails panel shows
// the history and stops an email still waiting. Every person and number here
// is fictional. Set E2E_EVIDENCE_DIR to save screenshots.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

type Json = Record<string, unknown>;

const stage = (id: number, name: string, slug: string, position: number, extra: Json = {}) => ({
  id, name, slug, description: null, color: '#3B82F6', position, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none',
  platform_default_key: slug, ...extra,
});

const STAGES = [
  stage(1, 'In Preparation', 'in_preparation', 0),
  stage(2, 'Documents Pending', 'documents_pending', 5, { notify_client: true, portal_action_kind: 'documents_needed' }),
  stage(3, 'In Review', 'in_review', 10),
  stage(4, 'Ready to Sign', 'ready_to_sign', 20, { notify_client: true, portal_action_kind: 'ready_to_sign', requests_signature_on_entry: true }),
];

const taxReturn: Json = {
  id: 71, tax_client_id: 11, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
  jurisdiction: 'guam', source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
  stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: '#3B82F6', is_terminal: false, portal_action_kind: 'none' },
  assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: null, filing_status: 'not_filed', filed_at: null,
  signature_status: 'not_needed', tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, payment_status: 'unpaid',
  final_fee_cents: 25000, balance_due_cents: 25000, portal_visible: false, documents_enabled: true, notice_category: null,
  received_at: '2026-12-01T00:00:00Z', completed_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
  drt_confirmation: null, irs_confirmation: null, signature_requested_at: null, signed_at: null, tax_outcome_notes: null,
  base_fee_cents: 25000, fee_line_items: [], fee_line_items_total_cents: 0, gross_fee_cents: 25000, discount_amount_cents: 0,
  discount_reason: null, amount_paid_cents: 0, credit_cents: 0, paid_at: null, payment_notes: null, linked_invoice_id: null, notes: null,
  notice_number: null, notice_received_on: null, payroll_notice_reference: null, related_tax_return_id: null, income_sources: [], events: [],
};

const email = (id: number, overrides: Json): Json => ({
  id, status: 'sent', subject: 'We received your documents', skip_reason: null, skip_label: null, failure_reason: null, attempts: 0,
  stage_id: 2, sent_to_portal: false, created_by_id: 3, deliver_after: '2026-12-20T01:05:00Z', sent_at: '2026-12-20T01:05:12Z',
  skipped_at: null, created_at: '2026-12-20T01:00:00Z', ...overrides,
});

async function mockApi(page: Page): Promise<{ transitions: Json[]; skipped: number[] }> {
  const state = {
    record: { ...taxReturn },
    emails: [
      email(13, { status: 'pending', subject: 'We need more information for your tax return', sent_at: null, deliver_after: '2026-12-22T01:05:00Z', created_at: '2026-12-22T01:00:00Z' }),
      email(12, { status: 'skipped', subject: 'We need more information for your tax return', sent_at: null, skip_reason: 'replaced_by_later_move', skip_label: 'The return moved again, so only the latest email goes', skipped_at: '2026-12-21T01:02:00Z' }),
      email(11, {}),
    ],
    transitions: [] as Json[],
    skipped: [] as number[],
  };

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = (): Json => (request.postData() ? JSON.parse(request.postData() as string) as Json : {});
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });

    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'preparer@example.test', name: 'Example Preparer', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Trading Payroll', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' });
    }
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: STAGES });
    if (path === '/tax_practice/returns/71' && method === 'GET') return json({ return: state.record });
    if (path === '/tax_practice/returns/71/events') return json({ events: [] });
    if (path === '/tax_practice/returns/71/transition') {
      const input = body();
      state.transitions.push(input);
      const target = STAGES.find((item) => item.id === input.tax_workflow_stage_id) as Json;
      state.record = { ...state.record, stage: { id: target.id, name: target.name, slug: target.slug, color: target.color, is_terminal: false, portal_action_kind: target.portal_action_kind }, updated_at: '2026-12-22T02:00:00Z' };
      return json({ return: state.record, previous_stage_id: 1, client_email: target.notify_client ? email(20, { stage_id: target.id, ...(input.skip_client_email
        ? { status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client' } : { status: 'pending' }), sent_at: null }) : null });
    }
    if (path === '/tax_practice/returns/71/client_emails/preview') {
      const stageId = Number(url.searchParams.get('tax_workflow_stage_id'));
      const subject = stageId === 4 ? 'Your tax return is ready for your review and signature' : 'We need more information for your tax return';
      return json({ preview: { will_email: true, subject, skip_reason: null, skip_label: null, hold_minutes: 5 } });
    }
    if (path === '/tax_practice/returns/71/client_emails') {
      return json({ client_emails: state.emails, client_emails_off: false, client_wants_email: true, client_has_email: true });
    }
    const skipMatch = path.match(/^\/tax_practice\/returns\/71\/client_emails\/(\d+)\/skip$/);
    if (skipMatch) {
      const id = Number(skipMatch[1]);
      state.skipped.push(id);
      const updated = { ...(state.emails.find((item) => item.id === id) as Json), status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client', skipped_at: '2026-12-22T01:01:00Z' };
      state.emails = state.emails.map((item) => (item.id === id ? updated : item));
      return json({ email: updated });
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

async function evidence(page: Page, name: string): Promise<void> {
  const dir = process.env.E2E_EVIDENCE_DIR;
  if (dir) await page.screenshot({ path: `${dir}/${name}.png` });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Tax client status emails at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width: viewport.width, height: viewport.height });
    });

    test('the move says what the client will be emailed, and unticking skips that one email', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns/71');
      const select = page.getByRole('combobox', { name: /^Status for/ });
      await expect(select.locator('option', { hasText: 'Ready to Sign' })).toHaveCount(1);
      await select.selectOption('4');
      const notice = page.getByTestId('client-email-notice');
      await expect(notice).toContainText('The client will be emailed: ‘Your tax return is ready for your review and signature’');
      const box = notice.getByRole('checkbox', { name: /Email the client/ });
      await expect(box).toBeChecked();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await notice.scrollIntoViewIfNeeded();
      await evidence(page, `client-email-move-${viewport.width}`);

      await box.uncheck();
      await page.getByRole('button', { name: 'Move to Ready to Sign' }).click();
      await expect(page.getByText('Moved to Ready to Sign. The client wasn’t emailed.')).toBeVisible();
      expect(state.transitions).toEqual([{ tax_workflow_stage_id: 4, skip_client_email: true, real_skip_reason: true }]);
    });

    test('the Client emails panel shows the history and stops an email still waiting', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns/71');
      // They load on the way down the page, not with it.
      await unfold(page, 'What Sample Taxpayer can see');
      await page.getByRole('heading', { name: 'What Sample Taxpayer can see' }).scrollIntoViewIfNeeded();
      const list = page.getByRole('list', { name: 'Client emails' });
      await expect(list.getByText('We received your documents')).toBeVisible();
      await expect(list.getByText('The return moved again, so only the latest email goes')).toBeVisible();
      await list.scrollIntoViewIfNeeded();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await evidence(page, `client-emails-panel-${viewport.width}`);

      await list.getByRole('button', { name: 'Don’t send' }).click();
      await expect(list.getByText('Staff chose not to email the client')).toBeVisible();
      await expect(list.getByRole('button', { name: 'Don’t send' })).toHaveCount(0);
      expect(state.skipped).toEqual([13]);
    });
  });
}
