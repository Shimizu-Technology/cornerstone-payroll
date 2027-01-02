import { expect, test, type Page, type Route } from '@playwright/test';
import { unfold } from './helpers/tax-return-page-mock';
import type { TaxBillDelivery, TaxBillPreview } from '../src/services/tax-practice';
import { BILL_BELOW, NOTHING_TO_DO, quietReturn } from '../src/test-support/tax-client-return';
import type { TaxPortalBill } from '../src/services/tax-portal';

// Tax bills, payments, the client's bill, sharing and paper consents, at 390px
// and 1280px. The first journey is the whole path a preparer takes: make the
// draft from the return, open it, send it, record a payment, see it on the
// return. The API is a stateful mock; every person, firm and amount is made up.
// E2E_SCREENSHOT_DIR saves pictures.

type Json = Record<string, unknown>;

const PORTAL_HOST = 'sample-firm.portal.example.test';
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 900 }, mobile: false },
] as const;
const PAY_AT_OFFICE = 'Make checks payable to Sample Tax Firm.\n100 Example Road, Monday to Friday, 8am to 5pm.';
const CONSENT_TEXT = 'Federal law requires this consent form be provided to you. Unless authorized by law, we cannot disclose your tax return information to third parties without your consent.\n\nIf you agree, Sample Tax Firm may let the person you name see your tax return information in this portal.';

async function noSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll).toBeLessThanOrEqual(widths.inner);
}

async function shot(page: Page, name: string, width: number, target?: ReturnType<Page['locator']>): Promise<void> {
  if (!screenshotDir) return;
  await page.waitForTimeout(350);
  if (target) await target.scrollIntoViewIfNeeded();
  await page.screenshot({ path: `${screenshotDir}/after-${width}-${name}.png`, animations: 'disabled' });
}

const client = {
  id: 11, client_type: 'individual', display_name: 'Rosa Sample', first_name: 'Rosa', last_name: 'Sample', business_name: null,
  email: 'rosa.sample@example.test', phone: null, filing_status: 'single', system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z', date_of_birth: null, has_date_of_birth: false, spouse_name: null, spouse_dob: null,
  has_spouse_dob: false, mailing_address: null, notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true,
  changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null, comments: null,
  wants_direct_deposit: false, bank_account_type: null, bank_routing_number: null, bank_account_number: null, has_bank_details: false, legacy_source_id: null,
  contacts: [], dependents: [], service_types: [],
};

const stage = (id: number, name: string, extra: Json = {}) => ({
  id, name, slug: name.toLowerCase().replaceAll(' ', '_'), description: null, color: '#3B82F6', position: id * 10, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null, ...extra,
});

const SHARE_REQUEST = {
  id: 81, tax_client_id: 11, client_name: 'Rosa Sample', person_name: 'Tomas Sample', email: 'tomas.sample@example.test', relationship: 'child',
  link_relationship: 'authorized_representative', tax_return_consent_id: 44, tax_year: null, consent_expires_at: '2027-12-10T00:00:00Z', requested_at: '2026-12-10T00:00:00Z',
};

async function mockStaff(page: Page) {
  const record: Json = {
    id: 71, tax_client_id: 11, client_display_name: 'Rosa Sample', tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'both',
    source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
    stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: '#3B82F6', is_terminal: false, portal_action_kind: 'none' },
    assigned_to: { id: 3, name: 'Lani Example' }, reviewed_by: null, filing_status: 'not_filed', filed_at: null, signature_status: 'requested',
    tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, payment_status: 'unpaid', final_fee_cents: 40000, balance_due_cents: 40000, portal_visible: false,
    bill_shared: false, bill_due_on: null, documents_enabled: true, notice_category: null, received_at: '2026-12-01T00:00:00Z', completed_at: null,
    created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z', drt_confirmation: null, irs_confirmation: null, signature_requested_at: '2026-12-02T00:00:00Z',
    signed_at: null, tax_outcome_notes: null, base_fee_cents: 40000, fee_line_items: [], fee_line_items_total_cents: 0, gross_fee_cents: 40000,
    discount_amount_cents: 0, discount_reason: null, amount_paid_cents: 0, credit_cents: 0, paid_at: null, payment_notes: null, linked_invoice_id: null, notes: null,
    notice_number: null, notice_received_on: null, payroll_notice_reference: null, related_tax_return_id: null, income_sources: [], events: [],
  };
  const state = {
    record, invoice: null as Json | null, payments: [] as Json[], consents: [] as Json[], requests: [] as Json[], invitations: [] as Json[], documents: [] as Json[],
    billMode: 'portal' as TaxBillPreview['method'], billSkip: null as string | null, billSkipLabel: null as string | null,
    billTestCapture: false, billArchived: false, billWaiting: false,
    billSends: new Map<string, NonNullable<TaxBillDelivery['last']>>(), billRequests: [] as string[],
    confirmedBill: null as { fee: number; due: unknown } | null, loseNextBillAnswer: false, paymentReads: 0,
    settings: { transmittal_prefix: 'T', number_format: 'T-{year}-{number}', saved: true, payment_instructions: null } as Json,
  };
  const pay = (cents: number) => {
    const balance = Number(record.final_fee_cents) - cents;
    Object.assign(record, { amount_paid_cents: cents, balance_due_cents: Math.max(balance, 0), payment_status: cents === 0 ? 'unpaid' : balance > 0 ? 'partially_paid' : 'paid' });
  };
  // An issued invoice is the bill; a draft isn't yet, so the return's own amounts are.
  const billed = (): Json => {
    const invoice = state.invoice;
    const voided = invoice?.status === 'voided';
    const issued = invoice && invoice.status !== 'draft' && !voided;
    const paid = issued ? Number(invoice.amount_paid) * 100 : Number(record.amount_paid_cents);
    return {
      source: voided ? 'voided_invoice' : issued ? 'invoice' : 'return', fee_cents: record.final_fee_cents, paid_cents: paid, credit_cents: 0, overpaid_cents: 0,
      balance_cents: record.payment_status === 'waived' ? 0 : Number(record.final_fee_cents) - paid, due_on: issued ? invoice.due_date : record.bill_due_on,
    };
  };
  const delivery = (): TaxBillDelivery => {
    const last = Array.from(state.billSends.values()).at(-1);
    const changed = Boolean(state.confirmedBill && (state.confirmedBill.fee !== record.final_fee_cents || state.confirmedBill.due !== record.bill_due_on));
    return { portal_shown: Boolean(record.bill_shared && record.portal_visible), test_capture: state.billTestCapture,
      last: last ? { ...last, changed } : null };
  };
  const shown = (): Json => ({ ...record, bill: billed(), bill_delivery: delivery() });
  const clientEmail = (notice: NonNullable<TaxBillDelivery['last']>) => ({
    id: notice.id, subject: 'Your bill is ready', status: notice.status, skip_label: notice.skip_label,
    deliver_after: notice.deliver_after, test_capture: notice.test_capture,
  });
  const plan = (): TaxBillPreview => ({
    method: state.billMode, show_return: state.billMode === 'portal' && !record.portal_visible,
    skip_reason: state.billSkip, skip_label: state.billSkipLabel, test_capture: state.billTestCapture, balance_cents: Number(billed().balance_cents),
    recipient_email: state.billMode === 'print' ? null : client.email, confirmation_digest: 'example-confirmation',
  });
  const link = () => (state.invoice ? {
    tax_return_id: 71, linked: true, invoice_id: 401, invoice_number: state.invoice.invoice_number, status: state.invoice.status, total: '400.0',
    amount_paid: String(state.invoice.amount_paid), balance_due: String(state.invoice.balance_due), paid: state.invoice.balance_due === 0, invoice_recipient_id: 501,
    recipient_tax_practice_origin: true, finance_book_id: 9, sent: (state.invoice.deliveries as Json[]).length > 0, due_date: state.invoice.due_date,
  } : { tax_return_id: 71, linked: false });
  const paymentsPayload = () => {
    const recorded = state.payments.reduce((sum, item) => sum + (item.removed_at ? 0 : Number(item.amount_cents)), 0);
    return {
      payments: state.payments, recorded_cents: recorded, paid_before_cents: Number(record.amount_paid_cents) - recorded, amount_paid_cents: record.amount_paid_cents,
      final_fee_cents: record.final_fee_cents, balance_due_cents: record.balance_due_cents, credit_cents: 0, payment_status: record.payment_status, payment_notes: null, bill: billed(),
      recorded_on: state.invoice ? 'invoice' : 'return', payment_instructions_set: Boolean(state.settings.payment_instructions),
    };
  };

  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = (): Json => (request.postDataJSON() ?? {}) as Json;
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });

    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'lani@example.test', name: 'Lani Example', role: 'org_admin', organization_id: 1, organization_name: 'Sample Tax Firm', company_id: 7,
          company_name: 'Sample Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice', 'org.firm_ops'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Sample Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true, billing_company_ids: [7] });

    // Invoices: tax bills never come back in the ordinary list.
    if (path === '/admin/finance_books') return json({ finance_books: [{ id: 8, organization_id: 1, name: 'Payroll billing', kind: 'organization', is_default: true }, { id: 9, organization_id: 1, name: 'Tax billing', kind: 'organization', is_default: false }], effective_finance_book_id: 8 });
    if (path === '/admin/invoices') return json({ invoices: [] });
    if (path === '/admin/invoice_recipients') return json({ invoice_recipients: [] });
    if (path === '/admin/invoice_billing_profiles') return json({ invoice_billing_profiles: [] });
    if (path === '/admin/invoice_receivables') return json({ totals: {}, aging: {}, by_recipient: [] });
    if (path === '/admin/invoice_recurrences') return json({ invoice_recurrences: [] });
    if (path === '/admin/invoice_send_schedules') return json({ invoice_send_schedules: [] });
    if (path.startsWith('/admin/invoices/401')) {
      if (!state.invoice || request.headers()['x-finance-book-id'] !== '9') return json({ error: 'Invoice not found' }, 404);
      if (path.endsWith('/issue')) Object.assign(state.invoice, { status: 'open', base_status: 'open', invoice_number: 'INV-0042', has_artifact: true });
      if (path.endsWith('/record_delivery')) (state.invoice.deliveries as Json[]).push({ id: 1, channel: 'hand_delivery', recipient: 'Rosa Sample', delivered_at: '2026-12-10T00:00:00Z', created_at: '2026-12-10T00:00:00Z', correctable: false });
      if (path.endsWith('/payments')) {
        const amount = Number(body().amount);
        const paid = Number(state.invoice.amount_paid) + amount;
        (state.invoice.payments as Json[]).push({ id: 1, amount, received_on: '2026-12-10', payment_method: 'cash', created_at: '2026-12-10T00:00:00Z', reversed_at: null });
        Object.assign(state.invoice, { amount_paid: paid, balance_due: 400 - paid, status: paid >= 400 ? 'paid' : 'partially_paid' });
      }
      return json({ invoice: state.invoice, payment_id: 1, repeated: false });
    }

    if (path === '/admin/agency_notices') {
      return json({
        data: [], summary: { overdue: 0, open: 0, due_soon: 0 },
        meta: { total_count: 0, page: 1, per_page: 50, total_pages: 1, as_of_chst: '2026-12-10', timezone: 'Pacific/Guam', scope_cue: 'Log employer payroll notices here.', eastern_time_cutoff_message: '', eligible_companies: [], filter_companies: [], filter_assignees: [] },
      });
    }

    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Sample Tax Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin', client_portal_active: true });
    if (path === '/tax_practice/settings') {
      if (method === 'PATCH') Object.assign(state.settings, body().settings as Json);
      return json({ settings: state.settings });
    }
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: [stage(1, 'In Preparation'), stage(2, 'Filing', { requires_signature_before_entry: true })] });
    if (path === '/tax_practice/staff_members') return json({ staff_members: [{ id: 3, name: 'Lani Example', tax_role: 'admin' }] });
    if (path === '/tax_practice/clients') return json({ clients: [client], meta: { page: 1, per_page: 50, total: 1 } });
    if (path === '/tax_practice/clients/11') return json({ client });
    if (path === '/tax_practice/bills') {
      return json({
        bills: state.invoice ? [{ ...link(), finance_book_name: 'Tax billing', recipient_name: 'Rosa Sample', invoice_date: '2026-12-10',
          tax_return: { id: 71, tax_client_id: 11, client_name: 'Rosa Sample', tax_year: 2026, return_type: 'individual', form_type: '1040', bill_shared: record.bill_shared, portal_visible: record.portal_visible } }] : [],
        truncated: false,
      });
    }
    if (path === '/tax_practice/home') return json({ today: '2026-12-10', counts: { total: 1, open: 1, late: 0, mine: 1, waiting_for_my_review: 0, due_soon: 0, nobody: 0, unpaid: 1 }, stages: [], next_up: { total: 0, skipped: 0, items: [] }, tasks: [] });
    if (path === '/tax_practice/returns') return json({ returns: [record], meta: { page: 1, per_page: 100, total: 1 } });
    if (path === '/tax_practice/returns/71') {
      if (method === 'PATCH') {
        const input = body().tax_return as Json;
        Object.assign(record, input);
        if (typeof input.base_fee_cents === 'number') {
          record.final_fee_cents = input.base_fee_cents;
          record.balance_due_cents = input.base_fee_cents - Number(record.amount_paid_cents);
        }
      }
      return json({ return: shown() });
    }
    if (path === '/tax_practice/returns/71/bill') {
      if (state.billArchived) return json({ code: 'bill_client_archived', error: 'Bring the client back from the archive before sending a bill.' }, 422);
      if (method === 'GET') return json({ preview: plan() });
      const input = body();
      const key = String(input.request_key);
      state.billRequests.push(key);
      if (!state.billSends.has(key)) {
        const { method: billMethod, skip_label: skipLabel } = plan();
        record.bill_due_on = input.due_on;
        if (billMethod === 'portal') Object.assign(record, { bill_shared: true, portal_visible: true });
        const status = billMethod === 'print' ? 'printed' : skipLabel ? 'skipped' : state.billTestCapture || state.billWaiting ? 'pending' : 'sent';
        state.billSends.set(key, { id: state.billSends.size + 1, method: billMethod, status, at: '2027-01-02T00:00:00Z',
          deliver_after: status === 'pending' ? '2027-01-02T00:05:00Z' : null, skip_label: skipLabel, changed: false, test_capture: state.billTestCapture });
        state.confirmedBill = { fee: Number(record.final_fee_cents), due: record.bill_due_on };
      }
      if (state.loseNextBillAnswer) {
        state.loseNextBillAnswer = false;
        return route.abort('internetdisconnected');
      }
      return json({ bill: billed(), bill_due_on: record.bill_due_on, bill_shared: record.bill_shared,
        portal_visible: record.portal_visible, bill_delivery: delivery(),
        ...(state.billMode === 'print' ? { pdf_base64: Buffer.from('%PDF-1.4').toString('base64') } : {}) });
    }
    if (path === '/tax_practice/returns/71/bill/pdf') {
      return route.fulfill({ contentType: 'application/pdf', body: '%PDF-1.4' });
    }
    if (path === '/tax_practice/returns/71/client_emails') {
      return json({ client_emails: Array.from(state.billSends.values()).filter((notice) => notice.method !== 'print').map(clientEmail) });
    }
    if (path === '/tax_practice/returns/71/client_emails/1/skip') {
      const notice = Array.from(state.billSends.values()).find(({ id }) => id === 1)!;
      Object.assign(notice, { status: 'skipped', skip_label: 'Stopped by staff' });
      return json({ email: clientEmail(notice) });
    }
    if (path === '/tax_practice/returns/71/document_requests') {
      return json({
        document_requests: [], email: { will_email: true, subject: null, skip_reason: null, skip_label: null, hold_minutes: 5 },
        portal: { portal_on: true, return_shown: Boolean(record.portal_visible), uploads_on: true, client_has_login: true, shows_bill: Boolean(record.bill_shared) },
      });
    }
    if (path === '/tax_practice/returns/71/transition') {
      const facts = (body().tax_return ?? {}) as Json;
      if ((facts.signature_status ?? record.signature_status) !== 'signed') return json({ error: 'The return needs a signed or waived signature', code: 'signature_required_before_filing' }, 422);
      Object.assign(record, facts);
      record.stage = { id: 2, name: 'Filing', slug: 'filing', color: null, is_terminal: false, portal_action_kind: 'none' };
      return json({ return: record, previous_stage_id: 1 });
    }
    if (path === '/tax_practice/returns/71/payments') {
      if (method === 'POST') {
        const input = body().payment as Json;
        state.payments.push({ ...input, id: 300 + state.payments.length + 1, recorded_by: 'Lani Example', recorded_at: '2026-12-10T02:00:00Z', removed_at: null, removed_by: null, removal_reason: null });
        pay(Number(record.amount_paid_cents) + Number(input.amount_cents));
        return json({ ...paymentsPayload(), payment: state.payments.at(-1) }, 201);
      }
      state.paymentReads++;
      return json(paymentsPayload());
    }
    if (path === '/tax_practice/returns/71/documents') {
      if (method === 'POST') {
        const document = {
          id: 91, tax_return_id: 71, tax_client_id: 11, category: 'other', filename: 'signed-8879.pdf', content_type: 'application/pdf', byte_size: 2048, checksum_sha256: null,
          description: 'Signed signature form (Form 8879)', client_visible: false, scan_status: 'pending', scanned_at: null, downloadable: false, upload_source: 'staff',
          uploaded_by: { id: 3, name: 'Lani Example' }, created_at: '2026-12-10T00:00:00Z', updated_at: '2026-12-10T00:00:00Z',
        };
        state.documents = [document];
        return json({ document }, 201);
      }
      return json({ documents: state.documents, meta: { per_page: 50, next_after_id: null } });
    }
    if (path === '/tax_practice/returns/71/invoice_link') {
      if (method === 'DELETE') {
        state.invoice = null;
        record.linked_invoice_id = null;
      }
      if (method === 'POST') {
        state.invoice = {
          id: 401, finance_book_id: 9, organization_id: 1, invoice_recipient_id: 501, invoice_billing_profile_id: 21, recipient_name: 'Rosa Sample', invoice_number: 'DRAFT-example',
          invoice_date: '2026-12-10', due_date: '2027-01-15', origin: 'native', status: 'draft', base_status: 'draft', currency: 'USD', discount_type: 'none', subtotal_amount: 400,
          discount_amount: 0, total_amount: 400, amount_paid: 0, balance_due: 400, credit_total: 0, archived: false, has_artifact: false, artifacts: [], line_items: [], payments: [],
          credit_notes: [], events: [], deliveries: [], manual_delivery_only: true, created_at: '2026-12-10T00:00:00Z', updated_at: '2026-12-10T00:00:00Z',
        };
        record.linked_invoice_id = 401;
        return json({ invoice_link: { ...link(), invoice_number: 'Draft' } }, 201);
      }
      return json({ invoice_link: link() });
    }
    if (path === '/tax_practice/returns/71/invoice_link/sync_payment') {
      pay(Number(state.invoice?.amount_paid) * 100);
      return json({ return: record, invoice_link: link() });
    }
    if (path === '/tax_practice/clients/11/consents') {
      if (method === 'POST') {
        const input = body().consent as Json;
        state.consents.push({
          ...input, id: 60, tax_client_id: 11, signature_method: 'staff_offline', granted_at: '2026-12-10T00:00:00Z', expires_at: '2027-12-10T00:00:00Z', status: 'active', active: true,
          revoked_at: null, revocation_reason: null, signature_evidence_document_id: null,
        });
        return json({ consent: state.consents[0] }, 201);
      }
      const signed = { id: 44, tax_client_id: 11, tax_return_id: null, tax_year: null, consent_kind: 'disclosure', purpose_key: 'portal_third_party_access', recipient_name: 'Tomas Sample', signature_method: 'portal_esign', signer_name: 'Rosa Sample', granted_at: '2026-12-10T00:00:00Z', expires_at: '2027-12-10T00:00:00Z', status: 'active', active: true, revoked_at: null, revocation_reason: null };
      return json({
        consents: [...state.consents, ...(state.requests.length || state.invitations.length ? [signed] : [])], meta: { per_page: 100, next_after_id: null },
        firm_forms: [
          { id: '31', purpose_key: 'advisory_cross_service', version: '2026.1', title: 'Consent to use tax information for bookkeeping', expiry_days: 365, in_use_from: '2026-06-01T00:00:00Z', in_use_until: null, builtin: false, body_text: 'I let [firm name] use my tax return information to keep my books for the coming year.' },
          { id: 'builtin', purpose_key: 'advisory_cross_service', version: '2026.1', title: 'Consent to use tax information for bookkeeping', expiry_days: 365, in_use_from: null, in_use_until: '2026-06-01T00:00:00Z', builtin: true, body_text: 'I consent to [firm name] using my tax return information for bookkeeping services.' },
        ],
      });
    }
    if (path === '/tax_practice/portal_share_requests') return json({ share_requests: state.requests, can_invite: true });
    if (path === '/tax_practice/clients/11/portal_access') {
      return json({ links: state.invitations.map((item, index) => ({ ...item, id: 20 + index, tax_client_id: 11, status: 'invited', notification_preference: 'email', authority_document_id: null, authorization_notes: null, user_id: null, invited_by_id: 3, invited_at: '2026-12-10T00:00:00Z', invite_expires_at: '2026-12-24T00:00:00Z', invite_expired: false, accepted_at: null, revoked_at: null, revoked_by_id: null, revocation_reason: null })), email_hold: { held: false, released: true, reason: 'released' } });
    }
    if (path === '/tax_practice/clients/11/portal_access/invitations') {
      const invitation = body().invitation as Json;
      state.invitations.push(invitation);
      state.requests = [];
      return json({ link: { ...invitation, id: 20, tax_client_id: 11, status: 'invited', invited_at: '2026-12-10T00:00:00Z' }, invite_token: 'f'.repeat(64), invite_url: `https://${PORTAL_HOST}/invite#token=${'f'.repeat(64)}`, email_hold: { held: false, released: true, reason: 'released' } }, 201);
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

async function mockPortal(page: Page, bill: TaxPortalBill | null) {
  const link = { id: 11, organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`, tax_client_id: 11, relationship: 'self', authorization_basis: 'self', notification_preference: 'email', accepted_at: '2026-12-10T00:00:00Z' };
  const state = { bill, signed: null as Json | null };
  const taxReturn = () => {
    const owed = state.bill && state.bill.status !== 'waived' && state.bill.balance_cents > 0;
    return quietReturn({ documents_enabled: false, bill: state.bill, action_needed: Boolean(owed), line: owed ? BILL_BELOW : NOTHING_TO_DO });
  };
  const consent = () => ({
    id: 32, consent_kind: 'disclosure', purpose_key: 'portal_third_party_access', tax_year: null, tax_return_id: null, recipient_name: state.signed?.recipient_name, disclosure_version: '2026.1',
    disclosure_text_sha256: 'b'.repeat(64), disclosure_text: CONSENT_TEXT, disclosure_text_verified: true, signature_method: 'portal_esign', signer_name: 'Rosa Sample', signed_by_you: true,
    granted_at: '2026-12-10T00:00:00Z', expires_at: '2027-12-10T00:00:00Z', copy_delivered_at: '2026-12-10T00:00:00Z', copy_delivery_channel: 'portal', status: 'active', revoked_at: null, can_sign: false, can_revoke: true,
  });
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });
    if (path === '/public/tax_portal_branding') return json({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' });
    if (path === '/auth/me') return json({ user: { id: 5, email: 'rosa.sample@example.test', name: 'Rosa Sample', role: 'tax_client' }, roles: { tax_client: true, tax_client_links_count: 1 }, tax_portal_workspaces: [] });
    if (path === '/tax_portal/context') return json({ user: { id: 5, email: 'rosa.sample@example.test', name: 'Rosa Sample', role: 'tax_client' }, organization: { id: 1, name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}` }, active_link: link, links: [link] });
    if (path === '/tax_portal/returns') return json({ returns: [taxReturn()] });
    if (path === '/tax_portal/returns/71') return json({ return: taxReturn() });
    if (path === '/tax_portal/returns/71/documents') return json({ documents: [], meta: { truncated: false } });
    if (path === '/tax_portal/consents') {
      return json({
        consents: state.signed ? [consent()] : [],
        consent_forms: [{ id: 'portal_third_party_access', purpose_key: 'portal_third_party_access', consent_kind: 'disclosure', title: 'Consent to share', disclosure_version: '2026.1', template_sha256: 'a'.repeat(64), default_expiry_days: 365, scope: 'client', recipient_required: true, preview_text: CONSENT_TEXT, can_sign: true }],
      });
    }
    if (path === '/tax_portal/consents/portal_third_party_access/sign' || (path.startsWith('/tax_portal/consents') && request.method() === 'POST')) {
      state.signed = request.postDataJSON() as Json;
      return json({ consent: consent() }, 201);
    }
    if (path === '/tax_portal/consents/32') return json({ consent: consent() });
    if (path === '/tax_portal/account_links') {
      return json({
        can_manage_links: true,
        links: [{ id: 11, relationship: 'self', authorization_basis: 'self', status: 'active', email: 'r***a@example.test', current: true, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-01T00:00:00Z', revoked_at: null, can_revoke: false }],
        share_requests: state.signed ? [{ id: 81, person_name: state.signed.recipient_name, email: state.signed.recipient_email, relationship: state.signed.recipient_relationship, status: 'waiting', consent_id: 32, requested_at: '2026-12-10T00:00:00Z' }] : [],
      });
    }
    return json({ error: 'Not mocked' }, 404);
  });
  return state;
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Tax billing and sharing at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });
    const width = viewport.width;

    test('captures the $150 money card before and after', async ({ page }) => {
      test.skip(!screenshotDir, 'Set E2E_SCREENSHOT_DIR to capture evidence');
      const state = await mockStaff(page);
      Object.assign(state.record, { base_fee_cents: 15_000, final_fee_cents: 15_000, balance_due_cents: 15_000 });
      await page.goto('/tax/returns/71/fees');
      const card = page.getByRole('region', { name: 'Our fee' });
      const before = process.env.E2E_SEND_BILL_BASELINE === '1';
      if (!before) await expect(card.getByRole('button', { name: 'Send the bill' })).toBeVisible();
      else await expect(card.getByRole('button', { name: /Bill: the client can’t see it/ })).toBeVisible();
      await expect(card.getByText('Owes $150.00')).toBeVisible();
      await card.getByRole('heading', { name: 'Our fee' }).evaluate((heading) => heading.scrollIntoView({ block: 'start' }));
      if (!before) {
        await expect.poll(() => state.paymentReads).toBeGreaterThan(0);
        await expect(card.getByText('Loading payments', { exact: true })).toHaveCount(0);
      }
      await page.screenshot({ path: `${screenshotDir}/send-bill-${before ? 'before' : 'after'}-${width}.png`, animations: 'disabled' });
      if (!before) {
        await card.getByRole('button', { name: 'Send the bill' }).click();
        const dialog = page.getByRole('dialog', { name: 'Send Rosa Sample the bill' });
        await expect(dialog.getByText(/They’ll get an email/)).toBeVisible();
        await expect(dialog.getByText(client.email, { exact: false })).toBeVisible();
        await page.screenshot({ path: `${screenshotDir}/send-bill-dialog-${width}.png`, animations: 'disabled' });
        const bounds = await dialog.getByRole('button', { name: 'Send the bill' }).evaluate((button) => {
          const rect = button.getBoundingClientRect();
          return { overflow: document.documentElement.scrollWidth - innerWidth, top: rect.top, height: rect.height, viewport: innerHeight,
            navToggles: Array.from(document.querySelectorAll('button[aria-label^="Open navigation"],button[aria-label^="Close navigation"]')).filter((node) => node.getClientRects().length).length };
        });
        expect(bounds.overflow).toBe(0);
        expect(bounds.top + bounds.height).toBeLessThanOrEqual(bounds.viewport);
        if (mobile) expect(bounds.height).toBeGreaterThanOrEqual(44);
        console.log(`Send bill ${width}px ${JSON.stringify(bounds)}`);
        await dialog.getByRole('button', { name: 'Send the bill' }).click();
        await expect(card.getByText(/Bill sent to Rosa Sample/)).toBeVisible();
        await expect(page.getByText(/What you asked the client for couldn’t be loaded/)).toHaveCount(0);
        await shot(page, 'send-bill-portal-confirmed', width, card);
        await mockPortal(page, {
          status: 'due', fee_cents: 15_000, paid_cents: 0, credit_cents: 0, overpaid_cents: 0, balance_cents: 15_000,
          due_on: typeof state.record.bill_due_on === 'string' ? state.record.bill_due_on : null, how_to_pay: PAY_AT_OFFICE,
        });
        await page.goto(`/returns/71?profile=11&portalHost=${PORTAL_HOST}`);
        const portalBill = page.getByRole('region', { name: 'Your bill' });
        await expect(portalBill.getByText('$150.00', { exact: true }).first()).toBeVisible();
        await shot(page, 'send-bill-portal', width, portalBill.getByRole('heading', { name: 'Your bill' }));
      }
    });

    for (const scenario of [
      { method: 'portal', reason: null, label: null, cue: /This also shows them the return’s progress/, action: 'Send the bill', result: /Bill sent to Rosa Sample on Jan 2/ },
      { method: 'pdf', reason: null, label: null, cue: /by email as a PDF/, action: 'Send the bill', result: /Bill sent to Rosa Sample on Jan 2/ },
      { method: 'print', reason: 'no_email_on_file', label: 'The client has no email address on file', cue: /Rosa Sample has no email, so this bill can’t be emailed/, action: 'Print the bill', result: /Printed on Jan 2/ },
      { method: 'portal', reason: 'client_portal_emails_off', label: 'The client turned off emails in their portal', cue: /No email will go out.*turned off emails/, action: 'Show without email', result: /Shown to Rosa Sample, no email sent.*turned off emails/ },
      { method: 'portal', reason: 'email_on_hold', label: 'Client emails are on hold for this practice', cue: /No email will go out.*on hold/, action: 'Show without email', result: /Shown to Rosa Sample, no email sent.*on hold/ },
      { method: 'pdf', reason: 'email_not_set_up', label: 'Email sending isn’t set up', cue: /No email will go out.*isn’t set up/, action: 'Save without email', result: /No bill email sent.*isn’t set up/ },
    ] as const) {
      test(`sends the $150 bill by ${scenario.method} with ${scenario.reason ?? 'email available'}`, async ({ page }) => {
        await page.clock.setFixedTime(new Date('2027-01-01T16:00:00Z'));
        const state = await mockStaff(page);
        state.billMode = scenario.method;
        state.billSkip = scenario.reason;
        state.billSkipLabel = scenario.label;
        Object.assign(state.record, { base_fee_cents: 15_000, final_fee_cents: 15_000, balance_due_cents: 15_000,
          next_step: { key: 'pickup_owing', text: 'Ready for pickup. Rosa Sample owes $150.00', waiting_on: 'client', detail: null } });
        await page.goto('/tax/returns/71');
        const next = page.getByRole('region', { name: 'Next step' });
        await expect(next.getByRole('button').first()).toHaveText('Record a payment');
        await next.getByRole('button', { name: 'Send the bill' }).click();
        const dialog = page.getByRole('dialog');
        await expect(dialog.getByText(scenario.cue)).toBeVisible();
        await expect(dialog.getByText('$150.00')).toBeVisible();
        await expect(dialog.getByLabel('Pay by (optional)')).toHaveValue('2027-01-23');
        if (scenario.method === 'print') await expect(dialog.getByRole('link', { name: 'Or add an email first.' })).toHaveAttribute('href', '/tax/clients/11?edit=1');
        await dialog.getByRole('button', { name: scenario.action }).click();
        const card = page.getByRole('region', { name: 'Our fee' });
        await expect(card.getByText(scenario.result)).toBeVisible();
        await expect(card.getByText('Pay by Jan 23, 2027.')).toBeVisible();
        if (scenario.method === 'print') {
          await expect(page.locator('iframe[title=Print]')).toHaveCount(1);
          await expect(card.getByRole('button', { name: 'Print it again' })).toBeVisible();
        }
        if (scenario.method === 'pdf' && !scenario.reason) await shot(page, 'send-bill-pdf-confirmed', width, card);
        expect(state.record.bill_shared).toBe(scenario.method === 'portal');
        expect(state.billSends.size).toBe(1);
        await noSidewaysScroll(page);
      });
    }

    test('a changed fee and pay-by date update what the client sees and can be sent again', async ({ page }) => {
      const state = await mockStaff(page);
      Object.assign(state.record, { bill_due_on: '2027-02-10' });
      await page.goto('/tax/returns/71/fees');
      const card = page.getByRole('region', { name: 'Our fee' });
      await card.getByRole('button', { name: 'Send the bill' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByLabel('Pay by (optional)')).toHaveValue('2027-02-10');
      await dialog.getByRole('button', { name: 'Send the bill' }).click();
      await expect(card.getByText(/Bill sent to Rosa Sample/)).toBeVisible();
      await card.getByRole('button', { name: 'Change the fee' }).click();
      const fee = page.getByRole('dialog', { name: 'Our fee' });
      await fee.getByLabel('Base fee ($)').fill('175');
      await fee.getByRole('button', { name: 'Save fees' }).click();
      await expect(card.getByText('Owes $175.00')).toBeVisible();
      await expect(card.getByText(/The client can see the updated bill/)).toBeVisible();
      await card.getByRole('button', { name: 'Change pay-by date' }).click();
      await card.getByLabel('Pay by (optional)').fill('2027-03-04');
      await card.getByRole('button', { name: 'Save date' }).click();
      await expect(card.getByText('Pay by Mar 4, 2027.')).toBeVisible();
      await card.getByRole('button', { name: 'Send it again' }).click();
      await expect(dialog.getByText('$175.00')).toBeVisible();
      await dialog.getByRole('button', { name: 'Send the bill' }).click();
      await expect.poll(() => state.billSends.size).toBe(2);
      await expect(card.getByText(/The client can see the updated bill/)).toHaveCount(0);
      await card.getByRole('button', { name: 'Stop showing the bill' }).click();
      await expect(card.getByText('The client can’t see this bill online.')).toBeVisible();
      expect(state.record.portal_visible).toBe(true);
    });

    for (const status of ['paid', 'waived']) {
      test(`offers nothing to send if the bill is ${status}`, async ({ page }) => {
        const state = await mockStaff(page);
        Object.assign(state.record, { amount_paid_cents: status === 'paid' ? 40_000 : 0, payment_status: status, balance_due_cents: 0, bill_due_on: '2027-02-01' });
        await page.goto('/tax/returns/71/fees');
        const card = page.getByRole('region', { name: 'Our fee' });
        await expect(card.getByText(status === 'paid' ? 'Paid' : 'Fee waived', { exact: true }).first()).toBeVisible();
        await expect(card.getByRole('button', { name: /Send the bill|Send it again/ })).toHaveCount(0);
        await expect(card.getByText(/Pay by Feb/)).toHaveCount(0);
      });
    }

    test('one click opens the linked draft or issued invoice and a void must be unlinked before billing again', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/returns/71/fees');
      const card = page.getByRole('region', { name: 'Our fee' });
      await expect(page.getByRole('region', { name: 'Invoice', exact: true })).toHaveCount(0);
      await card.getByRole('button', { name: 'Bill through Invoices instead' }).click();
      await card.getByRole('button', { name: 'Make the draft invoice' }).click();
      await expect(card.getByText(/has a draft in Invoices/)).toBeVisible();
      await card.getByRole('button', { name: 'Open the invoice' }).click();
      const invoice = page.getByRole('dialog', { name: /Rosa Sample/ });
      await expect(invoice.getByText('Next: issue this bill')).toBeVisible();
      await invoice.getByRole('button', { name: 'Issue invoice' }).click();
      await expect(invoice.getByText('Next: send this bill')).toBeVisible();
      await page.goto('/tax/returns/71/fees');
      await expect(card.getByText(/This return is billed through Invoices/)).toBeVisible();
      await card.getByRole('button', { name: 'Open the invoice' }).click();
      await expect(invoice.getByText('Next: send this bill')).toBeVisible();
      Object.assign(state.invoice!, { status: 'voided', base_status: 'voided' });
      await page.goto('/tax/returns/71/fees');
      await expect(card.getByText('The invoice was voided. Unlink it before sending a new bill.')).toBeVisible();
      await expect(card.getByRole('button', { name: 'Send the bill' })).toHaveCount(0);
      await card.getByRole('button', { name: 'Unlink invoice' }).click();
      await page.getByRole('dialog').getByRole('button', { name: 'Unlink invoice' }).click();
      await expect(card.getByRole('button', { name: 'Send the bill' })).toBeVisible();
      expect(state.billRequests).toEqual([]);
    });

    test('double press and a lost reply reuse the one send request', async ({ page }) => {
      const state = await mockStaff(page);
      state.loseNextBillAnswer = true;
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('region', { name: 'Our fee' }).getByRole('button', { name: 'Send the bill' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(/They’ll get an email/)).toBeVisible();
      const confirm = dialog.getByRole('button', { name: 'Send the bill' });
      await confirm.evaluate((button: HTMLButtonElement) => { button.click(); button.click(); });
      await expect(dialog.getByText(/couldn’t confirm what happened/)).toBeVisible();
      expect(state.billRequests).toHaveLength(1);
      await expect(dialog.getByLabel('Pay by (optional)')).toBeDisabled();
      await dialog.getByRole('button', { name: 'Cancel' }).click();
      await page.getByRole('region', { name: 'Our fee' }).getByRole('button', { name: 'Send the bill' }).click();
      await expect(dialog.getByLabel('Pay by (optional)')).toBeDisabled();
      await dialog.getByRole('button', { name: 'Check the bill' }).click();
      await expect(dialog).toHaveCount(0);
      await expect(page.getByRole('region', { name: 'Our fee' }).getByText(/Bill sent to Rosa Sample/)).toBeVisible();
      expect(state.billRequests).toEqual([state.billRequests[0], state.billRequests[0]]);
      expect(state.billSends.size).toBe(1);
    });

    test('test capture offers a test bill and labels the waiting email', async ({ page }) => {
      const state = await mockStaff(page);
      state.billTestCapture = true;
      await page.goto('/tax/returns/71/fees');
      const card = page.getByRole('region', { name: 'Our fee' });
      await card.getByRole('button', { name: 'Prepare the test bill' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(/No email goes to the client/)).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Send the bill' })).toHaveCount(0);
      await dialog.getByRole('button', { name: 'Save test bill' }).click();
      await expect(card.getByText(/Test email queued/)).toBeVisible();
    });

    test('an archived client sees the archive message instead of a print button', async ({ page }) => {
      const state = await mockStaff(page);
      state.billArchived = true;
      state.billMode = 'print';
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('region', { name: 'Our fee' }).getByRole('button', { name: 'Send the bill' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(/Bring the client back from the archive/)).toBeVisible();
      await expect(dialog.getByRole('button', { name: /Print the bill|Send the bill/ })).toHaveCount(0);
    });

    test('the fee card and client emails stay current after saving and stopping the bill email', async ({ page }) => {
      const state = await mockStaff(page);
      state.billWaiting = true;
      await page.goto('/tax/returns/71/fees');
      const clientCard = page.getByRole('region', { name: 'What Rosa Sample can see' });
      await unfold(page, 'What Rosa Sample can see');
      await clientCard.scrollIntoViewIfNeeded();
      const emails = page.getByRole('region', { name: 'Client emails' });
      await expect(emails.getByText('No client emails yet.')).toBeVisible();
      const card = page.getByRole('region', { name: 'Our fee' });
      await card.getByRole('button', { name: 'Send the bill' }).click();
      await page.getByRole('dialog').getByRole('button', { name: 'Send the bill' }).click();
      await expect(card.getByText(/Email queued/)).toBeVisible();
      await expect(emails.getByText('Waiting to send')).toBeVisible();
      await emails.getByRole('button', { name: 'Don’t send' }).click();
      await expect(card.getByText(/no email sent.*Stopped by staff/)).toBeVisible();
      await expect(emails.getByText('Stopped by staff')).toBeVisible();
    });

    test('the draft made on a return opens, is sent, takes a payment, and the return shows it', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('button', { name: 'Bill through Invoices instead' }).click();
      const panel = page.getByRole('region', { name: 'Invoice', exact: true });
      await panel.getByRole('button', { name: 'Make the draft invoice' }).click();
      await expect(panel.getByText(/The draft invoice is made. Nothing has been sent yet/)).toBeVisible();
      await page.getByRole('heading', { name: 'Our fee' }).evaluate((heading) => heading.scrollIntoView({ block: 'center' }));
      await expect(page.getByText(/its payments are recorded on the invoice, in one place/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'Record a payment' })).toHaveCount(0);
      await shot(page, 'draft-made', width, panel);
      await noSidewaysScroll(page);

      await panel.getByRole('link', { name: 'Open the bill to send it' }).click();
      const bill = page.getByRole('dialog', { name: /Rosa Sample/ });
      await expect(bill.getByText('Next: issue this bill')).toBeVisible();
      await expect(page.getByText('Invoice not found')).toHaveCount(0);
      await shot(page, 'bill-draft', width);
      await bill.getByRole('button', { name: 'Issue invoice' }).click();
      await expect(bill.getByText('Next: send this bill')).toBeVisible();
      await bill.getByRole('button', { name: 'Mark as sent (by my own email)' }).first().click();
      await bill.getByLabel('Channel').selectOption('hand_delivery');
      await bill.locator('form').getByRole('button', { name: 'Mark as sent (by my own email)' }).click();
      await expect(bill.getByText('This bill is sent')).toBeVisible();
      await expect(bill.getByRole('button', { name: 'Mark as sent (by my own email)' })).toHaveCount(0);
      await expect(bill.getByRole('button', { name: 'Record another send' })).toBeVisible();
      // Sending is when showing it in the portal is offered; nothing shows until someone chooses it.
      expect(state.record.bill_shared).toBe(false);
      await expect(bill.getByRole('button', { name: 'Show this bill to the client' })).toBeVisible();

      await bill.getByRole('button', { name: 'Record payment' }).click();
      await bill.getByLabel('Amount', { exact: true }).fill('150');
      await bill.getByLabel('Method').selectOption('cash');
      await bill.getByRole('button', { name: 'Save payment' }).click();
      await expect(page.getByText('$150.00 recorded. The tax return is updated too.').first()).toBeVisible();
      // A notification waits while the mouse is over it, and they open where Save payment was.
      await page.mouse.move(0, 0);
      await expect(page.getByRole('button', { name: 'Dismiss notification' })).toHaveCount(0, { timeout: 15_000 });
      await shot(page, 'bill-sent-and-part-paid', width, bill.getByText('This bill is sent'));

      await bill.getByRole('link', { name: 'Back to Rosa Sample’s 2026 return' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71\/fees$/);
      await expect(page.getByText(/The invoice shows \$150.00 paid and \$250.00 still owed/)).toBeVisible();
      await expect(page.getByRole('region', { name: 'Invoice', exact: true }).getByText('$250.00')).toBeVisible();
      await expect(page.getByRole('region', { name: 'Invoice', exact: true }).getByText('$150.00')).toBeVisible();
      // The invoice's own amounts are the bill everywhere on the return.
      await expect(page.getByRole('region', { name: 'Bill', exact: true })).toContainText('Pay by Jan 15, 2027.');
      await page.getByRole('button', { name: 'Change the fee' }).click();
      await expect(page.getByRole('dialog').getByText(/Changing the fee here doesn’t change that invoice/)).toBeVisible();
      await page.getByRole('dialog').getByRole('button', { name: 'Cancel' }).click();
      expect(state.payments).toHaveLength(0);
      await noSidewaysScroll(page);
    });

    test('Invoices lists tax bills apart and says so, instead of “no invoices”', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('button', { name: 'Bill through Invoices instead' }).click();
      await page.getByRole('button', { name: 'Make the draft invoice' }).click();
      await expect.poll(() => state.invoice).not.toBeNull();
      await page.goto('/tools/invoices');
      await expect(page.getByRole('link', { name: 'Tax bills are in their own list above.' })).toBeVisible();
      const list = page.getByRole('list', { name: 'Tax bills' });
      await expect(list.getByText('Draft, not sent')).toBeVisible();
      await shot(page, 'invoices-tax-bills', width, list);
      await noSidewaysScroll(page);
      // It lives in another financial book, so opening it switches books first.
      await list.getByRole('button', { name: /Rosa Sample/ }).click();
      await expect(page.getByRole('dialog', { name: /Rosa Sample/ }).getByText('Next: issue this bill')).toBeVisible();
    });

    test('records cash with its receipt number, and shows the bill to the client only when chosen', async ({ page }) => {
      const state = await mockStaff(page);
      Object.assign(state.record, { amount_paid_cents: 5000, balance_due_cents: 35000, payment_status: 'partially_paid' });
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('button', { name: 'Record a payment' }).click();
      const dialog = page.getByRole('dialog', { name: 'Record a payment' });
      await dialog.getByLabel('Amount received ($)').fill('250');
      await dialog.getByLabel('Receipt number (optional)').fill('1042');
      await shot(page, 'record-payment', width);
      await dialog.getByRole('button', { name: 'Record payment' }).click();
      // $400 fee, $50 paid before and $250 now.
      await expect(page.getByText('$250.00 recorded. $100.00 still owed.')).toBeVisible();
      expect(state.payments[0]).toMatchObject({ amount_cents: 25000, payment_method: 'cash', reference: '1042' });
      const list = page.getByRole('list', { name: 'Payments' });
      await expect(list.getByText(/receipt 1042/)).toBeVisible();
      await expect(list.getByText('Paid before')).toBeVisible();
      await shot(page, 'payments', width, list);

      const sharing = page.getByRole('region', { name: 'Bill', exact: true });
      await expect(sharing.getByText('The client can’t see this bill online.')).toBeVisible();
      await page.getByRole('button', { name: 'Send the bill' }).click();
      const bill = page.getByRole('dialog', { name: 'Send Rosa Sample the bill' });
      await bill.getByLabel('Pay by (optional)').fill('2027-01-31');
      await shot(page, 'client-sees', width);
      await bill.getByRole('button', { name: 'Send the bill' }).click();
      await expect(sharing.getByText('The client can see this bill online.')).toBeVisible();
      expect(state.record).toMatchObject({ bill_shared: true, portal_visible: true, bill_due_on: '2027-01-31' });
      await noSidewaysScroll(page);

      // How to pay is written once, in Tax settings.
      await page.goto('/tax/settings');
      await page.getByLabel('Shown on every bill in the client portal').fill(PAY_AT_OFFICE);
      await shot(page, 'how-to-pay', width, page.getByLabel('Shown on every bill in the client portal'));
      await page.getByRole('button', { name: 'Save settings' }).click();
      await expect.poll(() => state.settings.payment_instructions).toBe(PAY_AT_OFFICE);
    });

    test('the client finds what they owe and how to pay', async ({ page }) => {
      const state = await mockPortal(page, null);
      await page.goto(`/returns/71?profile=11&portalHost=${PORTAL_HOST}`);
      await expect(page.getByText('2026 tax return')).toBeVisible();
      await expect(page.getByText(NOTHING_TO_DO)).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Your bill' })).toHaveCount(0);

      state.bill = { status: 'partially_paid', fee_cents: 40000, paid_cents: 25000, credit_cents: 0, overpaid_cents: 0, balance_cents: 15000, due_on: '2027-01-31', how_to_pay: PAY_AT_OFFICE };
      await page.goto('/returns?profile=11&all=1');
      await expect(page.getByText('You owe Sample Tax Firm $150.00')).toBeVisible();
      await shot(page, 'client-returns', width);
      await page.getByRole('link', { name: /2026 tax return/ }).click();
      await expect(page.getByText(BILL_BELOW)).toBeVisible();
      const bill = page.getByRole('region', { name: 'Your bill' });
      await expect(bill.getByText('You owe Sample Tax Firm')).toBeVisible();
      await expect(bill.getByText('$150.00', { exact: true })).toBeVisible();
      await expect(bill.getByText(/This is our fee for preparing your return\. It isn’t your tax\. Please pay by Jan 31(, 2027)?\./)).toBeVisible();
      await expect(bill.getByText('The fee is $400.00, and you’ve paid $250.00.')).toBeVisible();
      await expect(bill.getByText(/Make checks payable to Sample Tax Firm/)).toBeVisible();
      await shot(page, 'client-bill', width, bill);
      await noSidewaysScroll(page);

      state.bill = { status: 'partially_paid', fee_cents: 40000, paid_cents: 25000, credit_cents: 5000, overpaid_cents: 0, balance_cents: 10000, due_on: null, how_to_pay: PAY_AT_OFFICE };
      await page.reload();
      await expect(bill.getByText('The fee is $400.00, and you’ve paid $250.00 and we took off $50.00.')).toBeVisible();

      state.bill = { status: 'waived' };
      await page.reload();
      await expect(bill.getByText('You don’t owe Sample Tax Firm anything.')).toBeVisible();
      await expect(page.getByText(NOTHING_TO_DO)).toBeVisible();
    });

    test('the client shares with someone, and sees that the firm still has to invite them', async ({ page }) => {
      const state = await mockPortal(page, null);
      await page.goto(`/consents?profile=11&portalHost=${PORTAL_HOST}`);
      await page.getByRole('link', { name: 'Share with someone' }).click();
      await page.getByLabel('Their full name').fill('Tomas Sample');
      await page.getByLabel('Their email').fill('tomas.sample@example');
      await page.getByLabel('Type your full name to sign').fill('Rosa Sample');
      await page.getByRole('checkbox', { name: /I have read this consent/ }).check();
      await page.getByRole('button', { name: 'Sign consent' }).click();
      await expect(page.getByText('Enter their email, for example name@example.com.')).toBeVisible();
      await expect(page.getByText('Choose how they’re related to you.')).toBeVisible();
      expect(state.signed).toBeNull();
      await page.getByLabel('Their email').fill('tomas.sample@example.test');
      await page.getByLabel('How are they related to you?').selectOption({ label: 'Son or daughter' });
      await expect(page.getByText('Choose how they’re related to you.')).toHaveCount(0);
      await shot(page, 'client-shares', width, page.getByRole('button', { name: 'Sign consent' }));
      await noSidewaysScroll(page);
      await page.getByRole('button', { name: 'Sign consent' }).click();
      await expect(page.getByText(/Sample Tax Firm will invite the person you named/)).toBeVisible();
      expect(state.signed).toMatchObject({ recipient_name: 'Tomas Sample', recipient_email: 'tomas.sample@example.test', recipient_relationship: 'child' });
      // The text they signed is shown exactly as it was, without the email.
      await expect(page.getByTestId('consent-text')).toHaveText(CONSENT_TEXT);

      await page.getByRole('link', { name: 'Sharing' }).first().click();
      // Not among the people who can see the taxes: under a heading that says they can't yet.
      const waiting = page.getByRole('region', { name: 'Waiting. They can’t see anything yet' }).getByRole('listitem');
      await expect(waiting).toContainText('Tomas Sample');
      await expect(waiting).toContainText('Waiting for Sample Tax Firm to invite them.');
      await expect(page.getByRole('region', { name: 'Who can see your taxes' }).getByRole('listitem')).toHaveCount(1);
      await shot(page, 'client-waiting', width, waiting);
      await noSidewaysScroll(page);
    });

    test('staff see who to invite, with the invitation filled in from the signed form', async ({ page }) => {
      const state = await mockStaff(page);
      state.requests = [SHARE_REQUEST];
      await page.goto('/tax');
      await expect(page.getByText('Rosa Sample wants to share with Tomas Sample')).toBeVisible();
      await shot(page, 'home-people-to-invite', width, page.getByRole('list', { name: 'People to invite' }));
      await noSidewaysScroll(page);
      await page.getByRole('link', { name: 'Invite Tomas Sample' }).click();
      await expect(page.getByRole('heading', { name: 'Waiting for you to invite' })).toBeVisible();
      await shot(page, 'access-waiting', width);
      await page.getByRole('button', { name: 'Invite Tomas' }).click();
      const dialog = page.getByRole('dialog', { name: 'Invite to the tax portal' });
      // The address the client gave is shown, not typed again.
      await expect(dialog.getByText('tomas.sample@example.test')).toBeVisible();
      await expect(dialog.getByLabel('Their email')).toHaveCount(0);
      await expect(dialog.getByText('All of Rosa Sample’s returns')).toBeVisible();
      await expect(dialog.getByLabel('Client’s signed consent to share access')).toHaveValue('44');
      await shot(page, 'invite-filled-in', width, dialog.getByText('All of Rosa Sample’s returns'));
      expect(state.invitations).toHaveLength(0);
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      await expect.poll(() => state.invitations).toEqual([{ relationship: 'authorized_representative', invited_email: 'tomas.sample@example.test', authorization_basis: 'sec_7216_disclosure_consent', tax_return_consent_id: 44 }]);
      await page.getByRole('dialog', { name: 'Invitation ready' }).getByRole('button', { name: 'Done' }).click();
      await expect(page.getByRole('heading', { name: 'Waiting for you to invite' })).toHaveCount(0);
    });

    test('a paper consent on the firm’s own form needs no wording typed', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/clients/11/consents');
      await page.getByRole('button', { name: 'Record a signed paper consent' }).click();
      const dialog = page.getByRole('dialog', { name: 'Record a signed paper consent' });
      await expect(dialog.getByLabel('They agreed to')).toHaveValue('advisory_cross_service');
      await dialog.getByLabel('Client who signed').fill('Rosa Sample');
      await dialog.getByRole('radio', { name: 'In our paper file' }).click();
      await expect(dialog.getByText(/This is your firm’s own form/)).toBeVisible();
      await expect(dialog.getByLabel('The wording they signed')).toHaveCount(0);
      await shot(page, 'paper-consent', width, dialog.getByText(/This is your firm’s own form/));
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(page.getByText(/consent is recorded/)).toBeVisible();
      expect(state.consents[0]).toMatchObject({ purpose_key: 'advisory_cross_service', firm_form_id: '31', paper_on_file: true, signer_name: 'Rosa Sample' });
      expect(state.consents[0]).not.toHaveProperty('disclosure_text_sha256');
      await noSidewaysScroll(page);
    });

    test('a paper consent signed the day the form changed asks which form it was', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/clients/11/consents');
      await page.getByRole('button', { name: 'Record a signed paper consent' }).click();
      const dialog = page.getByRole('dialog', { name: 'Record a signed paper consent' });
      await dialog.getByLabel('Client who signed').fill('Rosa Sample');
      await dialog.getByLabel('Day signed').fill('2026-06-01');
      await dialog.getByRole('radio', { name: 'In our paper file' }).click();
      const which = dialog.getByLabel('Which form did they sign?');
      await expect(which).toHaveValue('');
      await dialog.getByText(/^Read .*built-in/).click();
      await expect(dialog.getByText('I consent to [firm name] using my tax return information for bookkeeping services.')).toBeVisible();
      await shot(page, 'which-form', width, dialog.getByText(/^Read .*built-in/));
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(dialog.getByText('Choose the form they signed.')).toBeVisible();
      expect(state.consents).toHaveLength(0);
      await which.selectOption('builtin');
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(page.getByText(/consent is recorded/)).toBeVisible();
      expect(state.consents[0]).toMatchObject({ firm_form_id: 'builtin', firm_form_chosen: true });
      await noSidewaysScroll(page);
    });

    test('a move refused for its signature is finished by adding the signed form', async ({ page }) => {
      const state = await mockStaff(page);
      await page.goto('/tax/returns/71');
      await page.getByRole('combobox', { name: /^Status for/ }).selectOption({ label: 'Filing' });
      await expect(page.getByText(/It stayed where it was\./)).toBeVisible();
      await shot(page, 'move-refused', width, page.getByText(/It stayed where it was\./));
      await page.getByRole('button', { name: 'Signature not needed' }).click();
      await page.getByRole('dialog', { name: 'Signature not needed?' }).getByRole('button', { name: 'Cancel' }).click();

      // From the refusal straight to the form: the file, the day and the move are one save.
      await page.getByRole('button', { name: 'Add the signed form' }).click();
      const form = page.getByRole('dialog', { name: 'Add the signed form' });
      await form.getByLabel('Choose the file').setInputFiles({ name: 'signed-8879.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF synthetic') });
      await form.getByLabel('Day they signed').fill('2026-12-05');
      await shot(page, 'signed-8879', width);
      await form.getByRole('button', { name: 'Save and move to Filing' }).click();
      await expect(page.getByText('Signed form saved, signed Dec 5, 2026. Moved to Filing.')).toBeVisible();
      expect(state.record.signature_status).toBe('signed');
      expect((state.record.stage as Json).name).toBe('Filing');
      await noSidewaysScroll(page);
    });

    test('the menu groups Tax separately, and Payroll letters point to Tax letters', async ({ page }) => {
      await mockStaff(page);
      await page.goto('/app/agency-notices');
      await expect(page.getByRole('heading', { name: 'Tax agency letters' })).toBeVisible();
      const pointer = page.getByText(/See tax and payroll letters together in/);
      await expect(pointer.getByRole('link', { name: 'Letters' })).toHaveAttribute('href', '/tax/letters');
      await shot(page, 'tax-agency-letters', width);
      if (mobile) await page.getByRole('button', { name: 'Open navigation' }).or(page.getByRole('button', { name: 'Open menu' })).first().click();
      const menu = page.getByRole('navigation').filter({ has: page.getByRole('link', { name: 'Inbox' }) }).first();
      const tax = menu.getByRole('group', { name: 'Tax', exact: true });
      await expect(tax.getByRole('link', { name: 'Letters' })).toHaveAttribute('href', '/tax/letters');
      await expect(menu.getByRole('link', { name: 'Year-end filing' })).toBeVisible();
      await shot(page, 'menu', width);
    });

    test('says once where a Social Security number belongs, and saving a birth date says so', async ({ page }) => {
      await mockStaff(page);
      await page.goto('/tax/clients');
      await page.getByRole('button', { name: 'Add client' }).first().click();
      await expect(page.getByRole('dialog').getByText(/Don’t type Social Security numbers here/)).toBeVisible();
      await shot(page, 'new-client-ssn', width, page.getByRole('dialog').getByText(/Don’t type Social Security numbers here/));

      await page.goto('/tax/clients/11');
      const details = page.getByRole('region', { name: 'Private details' });
      await expect(details.getByText(/Don’t type Social Security numbers here/)).toBeVisible();
      await details.getByRole('button', { name: 'Add birth date' }).click();
      const dates = page.getByRole('dialog');
      await dates.getByLabel('Birth date', { exact: true }).fill('1960-05-04');
      await dates.getByRole('button', { name: 'Save dates' }).click();
      await expect(details.getByRole('status')).toHaveText('Saved. The birth date is updated.');
      await shot(page, 'birth-date-saved', width, details.getByRole('status'));
      await noSidewaysScroll(page);
    });
  });
}
