import { expect, test, type Page } from '@playwright/test';

// Tax returns, Notice Responses, workflow stages, the document vault, §7216
// consents and the Invoice Center link against a mocked API, at a phone and a
// desktop width (Phase 2 journeys J1 and J3). Every person, business and
// number here is fictional.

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

const individual = {
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample.taxpayer@example.com', phone: '671-555-0100', filing_status: 'single', system_kind: null, internal: false,
  archived: false, archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
};
const business = {
  ...individual, id: 12, client_type: 'business', display_name: 'Example Trading LLC', first_name: null, last_name: null,
  business_name: 'Example Trading LLC', email: 'office@example.com', filing_status: null,
};
const clientDetail = (summary: typeof individual) => ({
  ...summary, date_of_birth: null, has_date_of_birth: false, spouse_name: null, spouse_dob: null, has_spouse_dob: false,
  mailing_address: null, notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true,
  changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null,
  comments: null, wants_direct_deposit: false, bank_account_type: null, bank_routing_number: null, bank_account_number: null,
  has_bank_details: false, legacy_source_id: null, contacts: [], dependents: [], service_types: [],
});

const NOTICE_ROUTING = {
  handled_in_tax_practice: ['income_tax', 'guam_grt'], payroll_agency_notice_forms: ['941', 'W-1', 'SSA', 'W-2'],
  payroll_destination: 'Payroll Agency Notices', message: 'Employer payroll notices belong in Payroll Agency Notices.',
  cross_reference_fields: ['payroll_notice_reference', 'related_tax_return_id'],
};

function taxReturn(id: number, client: typeof individual, overrides: Json = {}): Json {
  return {
    id, tax_client_id: client.id, client_display_name: client.display_name, tax_year: 2026, return_type: 'individual', form_type: '1040',
    jurisdiction: 'guam', source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
    stage: { id: 1, name: 'In Preparation', slug: 'in_preparation', color: '#3B82F6', is_terminal: false, portal_action_kind: 'none' },
    assigned_to: { id: 3, name: 'Example Preparer' }, reviewed_by: null, filing_status: 'not_filed', filed_at: null,
    signature_status: 'requested', tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, payment_status: 'unpaid',
    final_fee_cents: 25000, balance_due_cents: 25000, portal_visible: false, documents_enabled: true, notice_category: null,
    received_at: '2026-12-01T00:00:00Z', completed_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
    drt_confirmation: null, irs_confirmation: null, signature_requested_at: '2026-12-02T00:00:00Z', signed_at: null,
    tax_outcome_notes: null, base_fee_cents: 25000, fee_line_items: [], fee_line_items_total_cents: 0, gross_fee_cents: 25000,
    discount_amount_cents: 0, discount_reason: null, amount_paid_cents: 0, credit_cents: 0, paid_at: null, payment_notes: null,
    linked_invoice_id: null, notes: null, notice_number: null, notice_received_on: null, payroll_notice_reference: null,
    related_tax_return_id: null, income_sources: [], events: [
      { id: 1, event_type: 'created', description: 'Return created', old_value: null, new_value: null, metadata: {}, actor_type: 'staff', actor_user_id: 3, actor_name: 'Example Preparer', occurred_at: '2026-12-01T00:00:00Z' },
    ],
    ...overrides,
  };
}

type ReviewViewer = { id: number; name: string; taxRole: 'admin' | 'employee' };

interface MockState {
  reviewViewer?: ReviewViewer;
  stages: Json[];
  returns: Json[];
  consents: Json[];
  linkedCompany: boolean;
  invoice: Json | null;
  requests: string[];
  payments: Json[];
  paymentsFor: (record: Json) => Json;
}

async function mockApi(page: Page, options: { firmOps?: boolean; reviewViewer?: ReviewViewer } = {}): Promise<MockState> {
  const state: MockState = {
    reviewViewer: options.reviewViewer,
    stages: [
      stage(1, 'In Preparation', 'in_preparation', 0),
      stage(2, 'Filing', 'filing', 10, { requires_signature_before_entry: true }),
      stage(3, 'Complete', 'complete', 20, { requires_signature_before_entry: true, is_terminal: true }),
    ],
    returns: [taxReturn(71, individual), taxReturn(72, business, { return_type: 'business', form_type: '1120', jurisdiction: 'federal', signature_status: 'not_needed' })],
    consents: [],
    linkedCompany: false,
    invoice: null,
    requests: [],
    payments: [],
    paymentsFor: (record) => {
      const mine = state.payments.filter((item) => item.return_id === record.id);
      const recorded = mine.reduce((sum, item) => sum + Number(item.amount_cents), 0);
      return {
        payments: mine, recorded_cents: recorded, paid_before_cents: Number(record.amount_paid_cents) - recorded, amount_paid_cents: record.amount_paid_cents,
        final_fee_cents: record.final_fee_cents, balance_due_cents: record.balance_due_cents, credit_cents: 0, payment_status: record.payment_status,
        payment_notes: null, recorded_on: state.invoice ? 'invoice' : 'return', payment_instructions_set: true,
      };
    },
  };
  const findReturn = (id: number) => state.returns.find((item) => item.id === id) as Json;

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = (): Json => (request.postData() ? JSON.parse(request.postData() as string) as Json : {});
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });
    if (path.startsWith('/tax_practice/')) state.requests.push(`${method} ${path}`);

    if (path === '/auth/me') {
      return json({
        user: {
          id: state.reviewViewer?.id ?? 3, email: 'preparer@example.test', name: state.reviewViewer?.name ?? 'Example Preparer',
          role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: options.firmOps ? ['org.tax_practice', 'org.firm_ops'] : ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Trading Payroll', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/admin/finance_books') return json({
      finance_books: [
        { id: 8, organization_id: 1, name: 'Payroll billing', legal_name: 'Example Firm', kind: 'organization', is_default: true },
        { id: 9, organization_id: 1, name: 'Tax billing', legal_name: 'Example Firm', kind: 'organization', is_default: false },
      ], effective_finance_book_id: 8,
    });
    if (path === '/admin/invoices') return json({ invoices: [] });
    if (path === '/admin/invoices/401' && request.headers()['x-finance-book-id'] === '9') return json({ invoice: {
      id: 401, finance_book_id: 9, organization_id: 1, invoice_recipient_id: 501, invoice_billing_profile_id: 21,
      recipient_name: 'Sample Taxpayer', invoice_number: 'DRAFT-example', invoice_date: '2026-12-01', due_date: '2027-01-01',
      origin: 'native', status: 'draft', base_status: 'draft', currency: 'USD', discount_type: 'none', total_amount: 250,
      amount_paid: 0, balance_due: 250, credit_total: 0, artifacts: [], line_items: [], payments: [],
      credit_notes: [], events: [], deliveries: [], manual_delivery_only: true,
    } });
    if (path === '/tax_practice/bills') return json({ bills: [], truncated: false });
    if (path === '/admin/invoice_recipients') return json({ invoice_recipients: [] });
    if (path === '/admin/invoice_billing_profiles') return json({ invoice_billing_profiles: [] });
    if (path === '/admin/invoice_receivables') return json({ totals: {}, aging: {}, by_recipient: [] });
    if (path === '/admin/invoice_recurrences') return json({ invoice_recurrences: [] });
    if (path === '/admin/invoice_send_schedules') return json({ invoice_send_schedules: [] });
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true,
        user_id: state.reviewViewer?.id ?? 3, grant_id: 4, tax_role: state.reviewViewer?.taxRole ?? 'admin' });
    }
    if (path === '/tax_practice/clients') {
      return json({ clients: [individual, business], meta: { page: 1, per_page: 50, total: 2 } });
    }
    if (path === '/tax_practice/clients/11') return json({ client: clientDetail(individual) });
    if (path === '/tax_practice/clients/12') return json({ client: clientDetail(business) });

    // Workflow stages.
    if (path === '/tax_practice/workflow_stages' && method === 'GET') return json({ workflow_stages: state.stages });
    const stageMatch = path.match(/^\/tax_practice\/workflow_stages\/(\d+)$/);
    if (stageMatch && method === 'PATCH') {
      const target = state.stages.find((item) => item.id === Number(stageMatch[1])) as Json;
      Object.assign(target, (body().workflow_stage as Json));
      return json({ workflow_stage: target });
    }

    // Returns.
    if (path === '/tax_practice/returns' && method === 'GET') {
      const type = url.searchParams.get('return_type');
      const clientId = Number(url.searchParams.get('tax_client_id'));
      const items = state.returns.filter((item) => (!type || item.return_type === type) && (!clientId || item.tax_client_id === clientId));
      return json({ returns: items, meta: { page: 1, per_page: 50, total: items.length } });
    }
    if (path === '/tax_practice/returns' && method === 'POST') {
      const input = body().tax_return as Json;
      const client = input.tax_client_id === 12 ? business : individual;
      const created = taxReturn(70 + state.returns.length + 1, client, {
        ...input, stage: null, signature_status: 'not_needed', notice_routing: input.return_type === 'notice' ? NOTICE_ROUTING : undefined,
      });
      state.returns.push(created);
      return json({ return: created }, 201);
    }
    if (path === '/tax_practice/home') {
      const late = taxReturn(71, individual, { due_on: '2026-11-15', late: true });
      return json({
        today: '2026-12-22', counts: { total: 1240, open: 1180, late: 37, mine: 140, waiting_for_my_review: 1, due_soon: 112, nobody: 20, unpaid: 305 },
        stages: [{ stage_id: 5, name: 'Ready for Pickup', kind: 'pickup', count: 21 }],
        next_up: { total: 140, skipped: 0, items: [{ reason: 'late', new_paper: false, return: late }] }, tasks: [],
      });
    }
    if (path === '/tax_practice/returns/bulk' && method === 'POST') {
      const input = body();
      const ids = (input.ids as number[] | undefined) ?? state.returns.map((item) => item.id as number);
      return json({
        run: {
          status: 'done', bulk_action: input.bulk_action, total: ids.length, processed: ids.length, changed: ids.length, unchanged: 0,
          failed: 0, results: ids.map((id) => ({ id, outcome: 'changed' })),
        },
      });
    }
    const returnMatch = path.match(/^\/tax_practice\/returns\/(\d+)(\/.*)?$/);
    if (returnMatch) {
      const record = findReturn(Number(returnMatch[1]));
      const rest = returnMatch[2] ?? '';
      if (!record) return json({ error: 'Not found' }, 404);
      if (rest === '' && method === 'GET') return json({ return: record });
      if (rest === '' && method === 'PATCH') {
        const input = body().tax_return as Json;
        if (typeof input.filing_status === 'string' && input.filing_status.startsWith('filed') && !['signed', 'waived'].includes(String(input.signature_status ?? record.signature_status))) {
          return json({ error: 'The return needs a signed or waived signature before it can be filed or enter this stage', code: 'signature_required_before_filing' }, 422);
        }
        Object.assign(record, input);
        if ('amount_paid_cents' in input) {
          const paid = Number(input.amount_paid_cents);
          record.balance_due_cents = Math.max(Number(record.final_fee_cents) - paid, 0);
          record.payment_status = paid === 0 ? 'unpaid' : paid < Number(record.final_fee_cents) ? 'partially_paid' : 'paid';
        }
        return json({ return: record });
      }
      if (rest === '/transition') {
        const target = state.stages.find((item) => item.id === body().tax_workflow_stage_id) as Json;
        const facts = (body().tax_return ?? {}) as Json;
        if (target.requires_signature_before_entry && !['signed', 'waived'].includes(String(facts.signature_status ?? record.signature_status))) {
          return json({ error: 'The return needs a signed or waived signature before it can be filed or enter this stage', code: 'signature_required_before_filing' }, 422);
        }
        Object.assign(record, facts);
        record.stage = { id: target.id, name: target.name, slug: target.slug, color: target.color, is_terminal: target.is_terminal, portal_action_kind: 'none' };
        return json({ return: record, previous_stage_id: 1 });
      }
      if (rest === '/payments' && method === 'GET') return json(state.paymentsFor(record));
      if (rest === '/payments' && method === 'POST') {
        const input = body().payment as Json;
        state.payments.push({
          id: 300 + state.payments.length + 1, return_id: record.id, amount_cents: input.amount_cents, received_on: input.received_on,
          payment_method: input.payment_method, reference: input.reference ?? null, note: input.note ?? null, recorded_by: 'Example Preparer',
          recorded_at: '2026-12-08T00:00:00Z', removed_at: null, removed_by: null, removal_reason: null,
        });
        const paid = Number(record.amount_paid_cents) + Number(input.amount_cents);
        const balance = Math.max(Number(record.final_fee_cents) - paid, 0);
        Object.assign(record, { amount_paid_cents: paid, balance_due_cents: balance, payment_status: balance === 0 ? 'paid' : 'partially_paid' });
        return json({ ...state.paymentsFor(record), payment: state.payments.at(-1) }, 201);
      }
      if (rest === '/document_requests' && method === 'GET') return json({
        document_requests: [],
        email: { will_email: false, subject: null, skip_reason: null, skip_label: null, hold_minutes: 5 },
        portal: { portal_on: true, return_shown: false, uploads_on: true, client_has_login: true },
      });
      if (rest === '/events') return json({ events: record.events });
      if (rest === '/documents' && method === 'GET') {
        return json({
          documents: [{
            id: 81, tax_return_id: record.id, tax_client_id: record.tax_client_id, category: 'other', filename: 'signed-consent-form.pdf',
            content_type: 'application/pdf', byte_size: 20480, checksum_sha256: 'a'.repeat(64), description: 'Signed consent', client_visible: false,
            scan_status: 'clean', scanned_at: '2026-12-02T00:00:00Z', downloadable: true, upload_source: 'staff',
            uploaded_by: { id: 3, name: 'Example Preparer' }, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z',
          }, {
            id: 82, tax_return_id: record.id, tax_client_id: record.tax_client_id, category: 'w2', filename: 'w2-still-scanning.pdf',
            content_type: 'application/pdf', byte_size: 10240, checksum_sha256: 'b'.repeat(64), description: null, client_visible: false,
            scan_status: 'pending', scanned_at: null, downloadable: false, upload_source: 'staff', uploaded_by: null,
            created_at: '2026-12-03T00:00:00Z', updated_at: '2026-12-03T00:00:00Z',
          }],
          meta: { per_page: 50, next_after_id: null },
        });
      }
      if (rest === '/documents/81' && method === 'DELETE') {
        return json({ error: 'This file is the signed copy of a §7216 consent and is kept.', code: 'tax_document_is_consent_evidence' }, 409);
      }
      if (rest === '/invoice_link' && method === 'GET') return json({ invoice_link: state.invoice ?? { tax_return_id: record.id, linked: false } });
      if (rest === '/invoice_link' && method === 'POST') {
        state.invoice = {
          tax_return_id: record.id, linked: true, invoice_id: 401, invoice_number: 'INV-0042', status: 'draft', total: '250.0',
          amount_paid: '0.0', balance_due: '250.0', paid: false, invoice_recipient_id: 501, recipient_tax_practice_origin: true, finance_book_id: 9,
        };
        record.linked_invoice_id = state.invoice.invoice_id;
        return json({ invoice_link: state.invoice }, 201);
      }
      if (rest === '/invoice_link/sync_payment') {
        state.invoice = { ...(state.invoice as Json), status: 'paid', amount_paid: '250.0', balance_due: '0.0', paid: true };
        Object.assign(record, { amount_paid_cents: 25000, payment_status: 'paid', balance_due_cents: 0, paid_at: '2026-12-08T00:00:00Z' });
        return json({ return: { ...record }, invoice_link: state.invoice });
      }
    }

    // §7216 consents and the Payroll company link.
    const consentMatch = path.match(/^\/tax_practice\/clients\/(\d+)\/consents(?:\/(\d+)\/revoke)?$/);
    if (consentMatch) {
      const clientId = Number(consentMatch[1]);
      if (consentMatch[2]) {
        const consent = state.consents.find((item) => item.id === Number(consentMatch[2])) as Json;
        Object.assign(consent, { status: 'revoked', active: false, revoked_at: '2026-12-08T00:00:00Z' });
        return json({ consent });
      }
      if (method === 'GET') {
        return json({ consents: state.consents.filter((item) => item.tax_client_id === clientId), meta: { per_page: 100, next_after_id: null } });
      }
      const input = body().consent as Json;
      const consent = {
        id: 60 + state.consents.length + 1, tax_client_id: clientId, tax_return_id: input.tax_return_id ?? null, tax_year: input.tax_year ?? null,
        consent_kind: input.consent_kind, purpose_key: input.purpose_key, recipient_name: input.recipient_name ?? null,
        signature_method: 'staff_offline', signer_name: input.signer_name, signature_evidence_document_id: input.signature_evidence_document_id,
        granted_at: '2026-12-08T00:00:00Z', expires_at: '2027-12-08T00:00:00Z', status: 'active', active: true, revoked_at: null, revocation_reason: null,
      };
      state.consents.push(consent);
      return json({ consent }, 201);
    }
    if (path === '/tax_practice/clients/12/payroll_link') {
      const active = state.consents.some((item) => item.purpose_key === 'payroll_entity_link' && item.active);
      if (method === 'PUT') {
        if (!active) return json({ error: 'Refused', code: 'tax_consent_required' }, 403);
        state.linkedCompany = true;
        return json({ payroll_link: { tax_client_id: 12, linked: true, company: { id: 7, name: 'Example Trading Payroll' } } });
      }
      if (!state.linkedCompany) return json({ error: 'Not linked', code: 'payroll_link_missing' }, 404);
      if (!active) return json({ error: 'Refused', code: 'tax_consent_required' }, 403);
      return json({
        payroll_link: {
          tax_client_id: 12, linked: true, display_name: 'Example Trading LLC', company: { id: 7, name: 'Example Trading Payroll' },
          consent: { id: 61, purpose_key: 'payroll_entity_link', consent_kind: 'use', granted_at: '2026-12-08T00:00:00Z', expires_at: '2027-12-08T00:00:00Z' },
          returns: [],
        },
      });
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  });
  return state;
}

const reviewVersion = '2026-12-02T00:00:00.000000Z';
const approvalStage = { id: 5, name: 'Ready to Sign', notify_client: true };
const signatureWaitMessage = 'Return approved. It will stay here until it’s signed or the signature is waived.';

async function reviewFixture(
  page: Page,
  reviewViewer: ReviewViewer = { id: 3, name: 'Demo Reviewer', taxRole: 'employee' },
): Promise<MockState> {
  const state = await mockApi(page, { reviewViewer });
  const reviewStage = stage(4, 'In Review', 'in_review', 4);
  const readyStage = stage(5, approvalStage.name, 'ready_to_sign', 5, { notify_client: true, requires_review_before_entry: true });
  state.stages.push(reviewStage, readyStage);
  await page.route('**/tax_practice/returns/71/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    const record = state.returns[0];
    const review = record.review as Json;
    const input = request.postDataJSON() as Json | null;
    if (path.endsWith('/client_emails')) return route.fulfill({ json: {
      client_emails: [], client_emails_off: false, client_wants_email: true, client_has_email: true,
    } });
    if (path.endsWith('/preview')) return route.fulfill({ json: { preview: { will_email: true, hold_minutes: 5, subject: 'Your return is ready to sign' } } });
    if (path.endsWith('/transition') && input?.tax_workflow_stage_id === readyStage.id) {
      return route.fulfill({ status: 422, json: { error: 'A reviewer needs to approve this first.', code: 'tax_review_required' } });
    }
    if (path.endsWith('/approve')) {
      if (review.signature_needed_to_move) {
        expect(input).toMatchObject({ expected_updated_at: reviewVersion, expected_next_stage_id: 5, skip_client_email: true });
        record.review = { ...review, can_approve: false, approved_by: 'Demo Reviewer', approved_at: reviewVersion };
        return route.fulfill({ json: { return: record, message: signatureWaitMessage } });
      }
      expect(input).toMatchObject({ expected_updated_at: reviewVersion, expected_next_stage_id: 5, skip_client_email: true,
        ...(review.requires_reason ? { review_reason: 'The other reviewer is away.' } : {}) });
      Object.assign(record, { stage: readyStage, review: { ...review, in_review: false, can_approve: false,
        approved_by: 'Demo Reviewer', approved_at: reviewVersion } });
      return route.fulfill({ json: { return: record } });
    }
    if (path.endsWith('/send_back')) {
      expect(input).toEqual({ expected_updated_at: reviewVersion, send_back_note: 'Check the year on the form.' });
      Object.assign(record, { stage: state.stages[0], review: { ...review, in_review: false, can_send_back: false } });
      (record.events as Json[]).push({ id: 2, event_type: 'sent_back', description: 'Sent back: Check the year on the form.',
        actor_type: 'staff', actor_name: 'Demo Reviewer', occurred_at: reviewVersion, metadata: {} });
      return route.fulfill({ json: { return: record } });
    }
    return route.fallback();
  });
  Object.assign(state.returns[0], {
    stage: reviewStage,
    assigned_to: { id: 10, name: 'Demo Preparer' },
    reviewed_by: { id: 3, name: 'Demo Reviewer' },
    next_step: { key: 'review', waiting_on: 'us', text: 'Ready for your review', detail: 'Prepared by Demo Preparer.' },
    review: { expected_updated_at: reviewVersion, approved_by: null, approved_at: null, before_rule: false,
      in_review: true, can_approve: true, can_send_back: true, next_stage: approvalStage },
  });
  return state;
}

async function reviewEvidence(page: Page, name: string, width: number): Promise<void> {
  if (process.env.E2E_EVIDENCE_DIR) {
    await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/${name}-${width}.png`, animations: 'disabled' });
  }
}

async function horizontalOverflow(page: Page): Promise<number> {
  return page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
}

/** Visible buttons, links and radios in main shorter than 44px (phone tap targets). */
async function smallTargets(page: Page, selector = 'main button, main [role="radio"], main a[href], nav[aria-label] a'): Promise<string[]> {
  return page.locator(selector).evaluateAll((elements) => elements
    .filter((element) => (element as HTMLElement).offsetParent !== null)
    .filter((element) => getComputedStyle(element).display !== 'inline')
    // Layout height, not the transformed box, so an opening dialog's scale-in doesn't count.
    .filter((element) => (element as HTMLElement).offsetHeight < 44)
    .map((element) => `${element.textContent?.trim() || element.getAttribute('aria-label')} (${(element as HTMLElement).offsetHeight}px)`));
}

async function expectFooterOnScreen(page: Page, dialogName: string, buttonName: string, viewportHeight: number): Promise<void> {
  const dialog = page.getByRole('dialog', { name: dialogName });
  await expect(dialog).toBeVisible();
  const box = await dialog.getByRole('button', { name: buttonName }).boundingBox();
  expect(box && box.y + box.height).toBeLessThanOrEqual(viewportHeight);
  const dialogBox = await dialog.boundingBox();
  expect(dialogBox && dialogBox.height).toBeLessThanOrEqual(viewportHeight - 32);
}

for (const viewport of VIEWPORTS) {
  const phone = viewport.width < 640;

  test.describe(`Tax returns at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width: viewport.width, height: viewport.height });
    });

    test('reviewer can approve with email off or send back with a staff note', async ({ page }) => {
      const state = await reviewFixture(page);
      await page.goto('/tax/returns/71');
      await expect(page.getByRole('heading', { name: 'Ready for your review' })).toBeVisible();
      await reviewEvidence(page, 'reviewer', viewport.width);
      await page.getByRole('button', { name: 'Send back', exact: true }).click();
      await page.getByLabel('What needs fixing?').fill('Check the year on the form.');
      await page.getByRole('dialog').getByRole('button', { name: 'Send back', exact: true }).click();
      await expect(page.getByText('Sent back to In Preparation.')).toBeVisible();
      await page.goto('/tax/returns/71/history');
      await expect(page.getByText('Sent back: Check the year on the form.')).toBeVisible();

      Object.assign(state.returns[0], { stage: state.stages[3], review: { ...(state.returns[0].review as Json),
        in_review: true, can_approve: true, can_send_back: true } });
      await page.goto('/tax/returns/71');
      await page.getByRole('button', { name: 'Approve', exact: true }).click();
      await page.getByRole('checkbox', { name: /Email the client/ }).uncheck();
      await page.getByRole('button', { name: 'Approve and move to Ready to Sign' }).click();
      await expect(page.getByRole('region', { name: 'Review, signature, filing' }).getByText(/^Demo Reviewer, Dec 2, 2026/)).toBeVisible();
      await expect(page.getByText('Return approved.')).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('preparer sees who is reviewing and cannot move around approval', async ({ page }) => {
      const state = await reviewFixture(page, { id: 10, name: 'Demo Preparer', taxRole: 'employee' });
      Object.assign(state.returns[0].review as Json, { can_approve: false, can_send_back: false, next_stage: null });
      state.returns[0].next_step = { key: 'with_reviewer', waiting_on: 'us', text: 'With Demo for review', detail: 'Demo Reviewer will approve it or send it back.' };
      await page.goto('/tax/returns/71');
      await expect(page.getByRole('heading', { name: 'With Demo for review' })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Approve', exact: true })).toHaveCount(0);
      await reviewEvidence(page, 'preparer', viewport.width);
      await page.getByRole('combobox', { name: /^Status for/ }).selectOption('5');
      await page.getByRole('checkbox', { name: /Email the client/ }).uncheck();
      await page.getByRole('button', { name: 'Move to Ready to Sign' }).click();
      await expect(page.getByText('A reviewer needs to approve this first. It stayed where it was.')).toBeVisible();
      await reviewEvidence(page, 'refused-move', viewport.width);
      await page.goto('/tax/returns?state=all');
      const status = page.getByLabel('Status for Sample Taxpayer, 2026 1040').filter({ visible: true });
      await status.selectOption('5');
      await page.getByRole('checkbox', { name: /Email the client/ }).uncheck();
      await page.getByRole('button', { name: 'Move to Ready to Sign' }).click();
      await expect(page.getByText(/A reviewer needs to approve this first/)).toBeVisible();
      await expect(status).toHaveValue('4');
    });

    test('an allowed self-approval asks for a reason', async ({ page }) => {
      const state = await reviewFixture(page, { id: 3, name: 'Demo Reviewer', taxRole: 'admin' });
      state.returns[0].assigned_to = state.returns[0].reviewed_by;
      Object.assign(state.returns[0].review as Json, { is_own_work: true, requires_reason: true });
      await page.goto('/tax/returns/71');
      await page.getByRole('button', { name: 'Approve', exact: true }).click();
      await expect(page.getByLabel('Why are you approving your own work?')).toBeVisible();
      const approve = page.getByRole('button', { name: 'Approve and move to Ready to Sign' });
      await approve.click();
      await expect(page.getByText('Enter a reason of at least 3 characters.')).toBeVisible();
      await page.getByLabel('Why are you approving your own work?').fill('The other reviewer is away.');
      await page.getByRole('checkbox', { name: /Email the client/ }).uncheck();
      await reviewEvidence(page, 'own-work-reason', viewport.width);
      await approve.click();
      await expect(page.getByRole('region', { name: 'Review, signature, filing' }).getByText(/^Demo Reviewer, Dec 2, 2026/)).toBeVisible();
    });

    test('approval can be saved while waiting for a signature', async ({ page }) => {
      const state = await reviewFixture(page);
      Object.assign(state.returns[0].review as Json, { next_stage: { ...approvalStage, name: 'Filing' }, signature_needed_to_move: true });
      await page.goto('/tax/returns/71');
      await page.getByRole('button', { name: 'Approve', exact: true }).click();
      const dialog = page.getByRole('dialog', { name: 'Approve return' });
      await expect(dialog.getByText('The return will stay here until it’s signed or the signature is waived.')).toBeVisible();
      await expect(dialog.getByRole('checkbox', { name: /Email the client/ })).toHaveCount(0);
      await reviewEvidence(page, 'signature-wait', viewport.width);
      await dialog.getByRole('button', { name: 'Approve return', exact: true }).click();
      await expect(page.getByText(signatureWaitMessage)).toBeVisible();
      await expect(page.getByRole('region', { name: 'Review, signature, filing' }).getByText(/^Demo Reviewer, Dec 2, 2026/)).toBeVisible();
    });

    test('letters never show a review or a signature', async ({ page }) => {
      const state = await reviewFixture(page, { id: 10, name: 'Demo Preparer', taxRole: 'employee' });
      state.returns[0].return_type = 'notice';
      Object.assign(state.returns[0].review as Json, { before_rule: true, in_review: false, can_approve: false, can_send_back: false });
      await page.goto('/tax/returns/71');
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Answer', exact: true })).toBeVisible();
      await expect(page.getByText(/^(Reviewed|Signed form)$/)).toHaveCount(0);
    });

    test('J1b: Tax Home shows the server counts past 1,000 returns', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax');
      const line = page.getByRole('group', { name: 'Jump to returns' });
      await expect(line.getByRole('link', { name: 'Late 37' })).toBeVisible();
      await expect(line.getByRole('link', { name: 'Mine 140' })).toBeVisible();
      await expect(page.getByRole('link', { name: '305 with an unpaid balance' })).toBeVisible();
      await expect(page.getByText('140 things to do')).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      await page.screenshot({ path: `test-results/tax-scale/tax-home-${viewport.width}.png`, fullPage: true });
    });

    test('J1c: select returns and change them together from the action bar', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns?state=all');
      await expect(page.getByRole('heading', { name: 'Returns', exact: true })).toBeVisible();
      const scope = phone ? page.getByRole('list', { name: 'Returns' }) : page.getByRole('table', { name: 'Returns' });
      await scope.getByLabel(/^Select Sample Taxpayer 2026/).check();
      await scope.getByLabel(/^Select Example Trading LLC 2026/).check();
      const bar = page.getByRole('region', { name: 'Change selected returns' });
      await expect(bar.getByText('Selected 2 of 2')).toBeVisible();
      await bar.getByLabel('Change').selectOption('set_priority');
      await bar.getByLabel('Priority').selectOption('high');
      expect(await horizontalOverflow(page)).toBe(0);
      const applyBox = await bar.getByRole('button', { name: 'Apply to 2' }).boundingBox();
      expect(applyBox && applyBox.height).toBeGreaterThanOrEqual(phone ? 44 : 36);
      expect(applyBox && applyBox.x + applyBox.width).toBeLessThanOrEqual(viewport.width);
      // The bar stays on screen while the list scrolls, so it's in reach on a phone.
      expect(applyBox && applyBox.y + applyBox.height).toBeLessThanOrEqual(viewport.height);
      await page.screenshot({ path: `test-results/tax-scale/returns-bulk-${viewport.width}.png`, fullPage: false });
      await bar.getByRole('button', { name: 'Apply to 2' }).click();
      await expect(page.getByText('Set priority to High: 2 changed.')).toBeVisible();
      expect(state.requests).toContain('POST /tax_practice/returns/bulk');
    });

    test('J1: the returns list keeps its filters, a header that stays in view and Guam due dates', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns');
      await expect(page.getByRole('heading', { name: 'Returns', exact: true })).toBeVisible();
      const menuToggle = page.getByRole('button', { name: /open navigation/i });
      await expect(menuToggle).toHaveCount(phone ? 1 : 0);
      if (phone) await menuToggle.click();
      await expect(page.getByRole('navigation', { name: 'Main menu' }).getByRole('link', { name: 'Returns', exact: true })).toHaveAttribute('aria-current', 'page');
      if (phone) {
        expect(await smallTargets(page, '[data-nav-group="tax"] a')).toEqual([]);
        await page.getByRole('button', { name: 'Close navigation' }).click();
        await expect(page.locator('[data-dialog-portal]')).toHaveCount(0);
      }
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) {
        await expect(page.getByRole('list', { name: 'Returns' }).getByText('Apr 15, 2027').first()).toBeVisible();
        expect(await smallTargets(page)).toEqual([]);
      } else {
        const table = page.getByRole('table', { name: 'Returns' });
        await expect(table.getByRole('columnheader', { name: 'Due', exact: true })).toBeVisible();
        const sticky = await table.evaluate((element) => ({
          head: getComputedStyle(element.querySelector('thead th') as Element).position,
        }));
        expect(sticky).toEqual({ head: 'sticky' });
      }

      await page.getByRole('button', { name: /More filters/ }).click();
      await page.getByLabel('Type', { exact: true }).selectOption('individual');
      await expect(page).toHaveURL(/type=individual/);
      await page.getByRole('link', { name: /Sample Taxpayer/ }).first().click();
      await expect(page.getByRole('heading', { level: 1, name: 'Sample Taxpayer' })).toBeVisible();
      await page.reload();
      await expect(page.getByRole('heading', { level: 1, name: 'Sample Taxpayer' })).toBeVisible();
      await page.getByRole('link', { name: 'Back to Returns' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\?type=individual$/);
      await expect(page.getByRole('button', { name: /More filters.*1 active/ })).toBeVisible();
      await page.getByRole('button', { name: /More filters/ }).click();
      await expect(page.getByLabel('Type', { exact: true })).toHaveValue('individual');
    });

    test('a saved letter keeps its subject, agency, routing cue, and due date link', async ({ page }) => {
      const state = await mockApi(page);
      const letter = { agency: 'ssa', subject: 'Review benefit statement', printed_on: '2026-12-01',
        received_on: '2026-12-02', number: 'EXAMPLE-2026', answer_by: null };
      Object.assign(state.returns[0], {
        return_type: 'notice', form_type: letter.subject, agency_name: 'Social Security', jurisdiction: 'federal',
        due_on: null, notice_received_on: letter.received_on, notice_number: letter.number,
        notice_routing: { ...NOTICE_ROUTING, letter },
      });
      await page.goto('/tax/returns/71/documents');
      await expect(page.getByText('2026 Notice response · Review benefit statement · EXAMPLE-2026')).toBeVisible();
      await expect(page.getByText('Social Security', { exact: true })).toBeVisible();
      await expect(page.getByText('Federal (IRS)', { exact: true })).toHaveCount(0);
      await page.getByRole('button', { name: 'Which letters go where' }).click();
      await expect(page.getByRole('main').getByRole('link', { name: 'Tax agency letters' })).toHaveAttribute('href', '/app/agency-notices');
      await expect(page.getByLabel('Answer by')).toBeVisible();
      await page.getByRole('button', { name: 'Details', exact: true }).click();
      await expect(page.getByText('Date on the letter', { exact: true })).toBeVisible();
      await reviewEvidence(page, 'letter-details', viewport.width);
      await page.goto('/tax/returns/71?edit=due-date');
      const dueDate = page.getByRole('dialog').getByLabel('Due date');
      await expect(dueDate).toBeFocused();
      await expect(dueDate).toBeInViewport({ ratio: 1 });
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('J1: a renamed filing stage still needs a signature; staff mark it signed, file, and record the fee payment', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/stages');
      await page.getByRole('button', { name: 'Edit Filing' }).click();
      await expectFooterOnScreen(page, 'Edit Filing', 'Save stage', viewport.height);
      const stageDialog = page.getByRole('dialog', { name: 'Edit Filing' });
      await stageDialog.getByLabel('Stage name').fill('Filing with Agency');
      await expect(stageDialog.getByRole('checkbox', { name: /Needs the taxpayer’s signature before a return can enter/ })).toBeChecked();
      await stageDialog.getByRole('button', { name: 'Save stage' }).click();
      await expect(page.getByText('Filing with Agency was saved.')).toBeVisible();
      expect(state.stages[1]).toMatchObject({ name: 'Filing with Agency', requires_signature_before_entry: true });
      if (phone) expect(await smallTargets(page)).toEqual([]);

      await page.goto('/tax/returns/71');
      await page.getByRole('combobox', { name: /^Status for/ }).selectOption({ label: 'Filing with Agency' });
      await expect(page.getByText(/signed or waived signature before it can be filed.*It stayed where it was\./)).toBeVisible();
      await page.getByRole('button', { name: 'Mark as signed' }).click();
      await expect(page.getByText('Moved to Filing with Agency. It’s marked signed.')).toBeVisible();

      await page.getByRole('button', { name: 'Change signature or filing' }).click();
      await page.getByLabel('Filing', { exact: true }).selectOption('filed_drt');
      await page.getByLabel('Guam DRT confirmation number').fill('DRT-2026-0001');
      await page.getByRole('button', { name: 'Save filing details' }).click();
      await expect(page.getByText('Signature and filing saved.')).toBeVisible();
      expect(state.returns[0]).toMatchObject({ drt_confirmation: 'DRT-2026-0001', filing_status: 'filed_drt' });

      await page.getByRole('button', { name: 'Record a payment' }).click();
      const payment = page.getByRole('dialog', { name: 'Record a payment' });
      await payment.getByLabel('Amount received ($)').fill('250');
      // It's filed, so the same form could close the return too.
      await expect(payment.getByRole('button', { name: /^Take payment and close/ })).toBeVisible();
      await payment.getByRole('button', { name: 'Record the payment only' }).click();
      await expect(page.getByText('$250.00 recorded. Nothing more is owed.')).toBeVisible();
      expect(state.returns[0]).toMatchObject({ amount_paid_cents: 25000, payment_status: 'paid' });
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);
    });

    test('J1: dual-authorized staff invoice a return through Invoice Center and copy its payment in one click', async ({ page }) => {
      const state = await mockApi(page, { firmOps: true });
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('button', { name: 'Bill through Invoices instead' }).click();
      const panel = page.getByRole('region', { name: 'Invoice', exact: true });
      await expect(panel.getByText(/a customer pays for several things on one invoice/)).toBeVisible();
      await panel.getByRole('button', { name: 'Make the draft invoice' }).click();
      await expect(panel.getByText(/Draft invoice INV-0042 is made. Nothing has been sent yet/)).toBeVisible();
      await expect(panel.getByRole('link', { name: 'Open the bill to send it' })).toHaveAttribute('href', '/tools/invoices?invoice=401&finance_book_id=9&organization_id=1');
      await panel.getByRole('button', { name: 'Update paid amount' }).click();
      await expect(panel.getByText('This return now shows $250.00 paid, the same as the invoice.')).toBeVisible();
      expect(state.requests).toContain('POST /tax_practice/returns/71/invoice_link/sync_payment');
      expect(await horizontalOverflow(page)).toBe(0);
    });

    test('linked tax invoice window uses a temporary book and sends fee changes back to the return', async ({ page }) => {
      await mockApi(page, { firmOps: true });
      await page.goto('/tax/returns/71/fees');
      await page.getByRole('button', { name: 'Bill through Invoices instead' }).click();
      await page.getByRole('button', { name: 'Make the draft invoice' }).click();
      await page.getByRole('link', { name: 'Open the bill to send it' }).click();
      const window = page.getByRole('dialog', { name: 'Draft · Sample Taxpayer' });
      await expect(window.getByRole('button', { name: 'Issue invoice' })).toBeVisible();
      const evidenceDir = process.env.TAX_INVOICE_EVIDENCE_DIR;
      const phase = process.env.TAX_INVOICE_EVIDENCE_PHASE ?? 'after';
      if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/${phase}-${viewport.width}-invoice-window.png`, animations: 'disabled' });
      if (phase === 'before') return;

      await expect(window.getByText('Invoice · Draft · Tax billing')).toBeVisible();
      await expect(window.getByRole('button', { name: 'Edit draft' })).toHaveCount(0);
      expect(await page.evaluate(() => localStorage.getItem('finance-book:v1:3:1'))).toBe('8');
      await window.getByRole('link', { name: 'Change the fee on the return' }).click();
      await expect(page).toHaveURL(/\/tax\/returns\/71\/fees$/);
    });

    test('J1: the vault blocks unscanned downloads and keeps a consent’s signed copy', async ({ page }) => {
      await mockApi(page);
      await page.goto('/tax/returns/71/documents');
      const list = page.getByRole('list', { name: 'Papers on this return' });
      await expect(list.getByText('Checking for viruses')).toBeVisible();
      await expect(list.getByRole('button', { name: 'Download w2-still-scanning.pdf' })).toBeDisabled();
      await page.getByRole('button', { name: 'Add a paper' }).click();
      const add = page.getByRole('dialog', { name: 'Add a paper' });
      await add.locator('input[type=file]').setInputFiles({ name: 'sample.pdf', mimeType: 'application/pdf', buffer: Buffer.from('%PDF synthetic') });
      await expect(add.getByRole('checkbox', { name: /Show to the client in their portal/ })).not.toBeChecked();
      await add.getByRole('button', { name: 'Cancel' }).click();
      await page.getByRole('button', { name: 'Delete signed-consent-form.pdf' }).click();
      const dialog = page.getByRole('dialog', { name: 'Delete signed-consent-form.pdf?' });
      await dialog.getByRole('button', { name: 'Delete file' }).click();
      await expect(dialog.getByText(/signed copy of a §7216 consent, so it’s kept for the record/)).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page, 'main button:not([disabled]), main [role="radio"]')).toEqual([]);
    });

    test('J3: a signed Use consent opens the Payroll link, and revoking it blocks the link at once', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/clients/12/payroll');
      await expect(page.getByText('Not linked.')).toBeVisible();
      await page.getByRole('button', { name: 'Record a signed paper consent' }).click();
      await expectFooterOnScreen(page, 'Record a signed paper consent', 'Record consent', viewport.height);
      const dialog = page.getByRole('dialog', { name: 'Record a signed paper consent' });
      // One kind per record: the Payroll link is a Use consent, never combined with a Disclosure.
      await expect(dialog.getByLabel('They agreed to')).toHaveCount(0);
      await dialog.getByLabel('Client who signed').fill('Sample Owner');
      await dialog.getByLabel('Version or date on the form').fill('2026-1');
      await dialog.getByLabel('The wording they signed').fill('I consent to my tax information being used with my payroll provider.');
      // Without signature evidence nothing is sent.
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(dialog.getByText('Say where the signed paper is.')).toBeVisible();
      expect(state.consents).toHaveLength(0);
      await dialog.getByRole('radio', { name: 'Scanned here' }).click();
      await dialog.getByLabel('Scan of the signed form').selectOption({ index: 1 });
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(page.getByText(/The Use consent is recorded and active/)).toBeVisible();
      expect(state.consents[0]).toMatchObject({ consent_kind: 'use', purpose_key: 'payroll_entity_link', signature_evidence_document_id: 81 });

      await expect(page.getByText('Ready to link.')).toBeVisible();
      await page.getByLabel('Payroll company', { exact: true }).selectOption('7');
      await page.getByRole('button', { name: 'Link company' }).click();
      await expect(page.getByText('Linked to Example Trading Payroll.')).toBeVisible();

      await page.getByRole('button', { name: 'Revoke' }).click();
      await page.getByRole('dialog', { name: 'Revoke this consent?' }).getByRole('button', { name: 'Revoke consent' }).click();
      await expect(page.getByText('Linked, but blocked.')).toBeVisible();
      expect(await horizontalOverflow(page)).toBe(0);
      if (phone) expect(await smallTargets(page)).toEqual([]);
    });

    test('J3: a Disclosure consent needs a named recipient and stays separate from Use consents', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/returns/71/consents');
      await page.getByRole('button', { name: 'Record a signed paper consent' }).click();
      const dialog = page.getByRole('dialog', { name: 'Record a signed paper consent' });
      await dialog.getByLabel('They agreed to').selectOption('third_party_disclosure');
      await dialog.getByLabel('Client who signed').fill('Sample Taxpayer');
      await dialog.getByLabel('Version or date on the form').fill('2026-1');
      await dialog.getByLabel('The wording they signed').fill('I consent to disclosure of my return to my lender.');
      await dialog.getByRole('radio', { name: 'Scanned here' }).click();
      await dialog.getByLabel('Scan of the signed form').selectOption({ index: 1 });
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(dialog.getByText('Name who the information goes to.')).toBeVisible();
      await dialog.getByLabel('Who receives the information').fill('Example Lender');
      await dialog.getByRole('button', { name: 'Record consent' }).click();
      await expect(page.getByText(/The Disclosure consent is recorded/)).toBeVisible();
      expect(state.consents[0]).toMatchObject({ consent_kind: 'disclosure', recipient_name: 'Example Lender', tax_return_id: 71 });
      await expect(page.getByRole('list', { name: 'Disclosure consents' }).getByText(/shared with Example Lender/)).toBeVisible();
      await expect(page.getByRole('list', { name: 'Use consents' })).toHaveCount(0);
      expect(await horizontalOverflow(page)).toBe(0);
    });
  });
}
