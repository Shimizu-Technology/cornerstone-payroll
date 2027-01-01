import type { Page, Route } from '@playwright/test';

// One fictional firm, client and return, seen by the staff app and by the
// client's portal through the same mocked server, so what one side does shows
// on the other. Every name, file and date is made up.

type Json = Record<string, unknown>;

export const PORTAL_HOST = 'sample-firm.portal.example.test';
/** "Now" for both sides, so dates never read as late when the calendar moves on. */
export const NOW = new Date('2027-01-12T02:00:00Z');

const RETURN_BASE: Json = {
  id: 71, tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'guam', filing_status: 'not_filed',
  signature_status: 'not_needed', documents_enabled: true, received_at: '2027-01-05T00:00:00Z', completed_at: null,
};
const STAFF = { id: 3, name: 'Example Preparer' };
const NEEDED_STAGE = { name: 'Documents Pending', description: 'We’re waiting for your documents.' };
const NONE_LEFT_STAGE = { name: 'With your tax preparer', description: 'If we need anything from you, it will be listed here.' };
const LOOKING_STAGE = { name: 'Documents received', description: 'We’re looking over what you sent.' };

export interface AskedDocument {
  id: number; label: string; category: string; note: string | null; needed_by: string | null; status: 'needed' | 'received' | 'cancelled';
  ask_round: number; ask_again_reason: string | null; file: string | null; file_id?: number; via: 'portal' | 'paper' | 'staff_file' | null; problem: 'infected' | null;
}

export class SampleFirm {
  asked: AskedDocument[] = [];
  documents: Json[] = [];
  /** What the next virus check says. */
  verdict: 'clean' | 'infected' = 'clean';
  asks: Json[] = [];
  uploads: string[] = [];
  preference = 'email';
  viewOnly = false;
  /** The fee and what's paid, in cents. None unless a test sets a fee. */
  fee = 0;
  paid = 0;
  /** What staff chose to show the client. */
  returnShown = true;
  billShown = false;
  signature: 'not_needed' | 'requested' | 'signed' = 'not_needed';
  /** Something staff do while the client's file is on its way. */
  duringUpload?: () => void;
  private nextId = 300;

  add(label: string, category: string, extra: Partial<AskedDocument> = {}): AskedDocument {
    const item: AskedDocument = {
      id: ++this.nextId, label, category, note: null, needed_by: null, status: 'needed', ask_round: 1, ask_again_reason: null, file: null,
      via: null, problem: null, ...extra,
    };
    this.asked.push(item);
    return item;
  }

  /** A file the client sent, already checked. Returns its id. */
  addFile(filename: string, category: string): number {
    const id = 801 + this.documents.length;
    this.documents = [{
      id, tax_return_id: 71, category, filename, content_type: 'application/pdf', byte_size: 24_576, description: null, scan_status: 'clean',
      downloadable: true, upload_source: 'portal', uploaded_by_you: true, created_at: '2027-01-12T01:30:00Z',
    }, ...this.documents];
    return id;
  }

  private open(): AskedDocument[] {
    return this.asked.filter((item) => item.status === 'needed');
  }

  private staffState(): Json {
    return {
      document_requests: [...this.asked].sort((a, b) => Number(a.status !== 'needed') - Number(b.status !== 'needed') || a.id - b.id).map((item) => ({
        id: item.id, label: item.label, category: item.category, note: item.note, needed_by: item.needed_by, status: item.status,
        ask_round: item.ask_round, asked_at: '2027-01-12T01:00:00Z', asked_by: STAFF, ask_again_reason: item.ask_again_reason,
        received_at: item.status === 'received' ? '2027-01-12T01:30:00Z' : null, received_via: item.via, received_by: item.via === 'paper' ? STAFF : null,
        document: item.file ? { id: item.file_id ?? 801, filename: item.file, scan_status: 'clean' } : null, file_problem: item.problem,
        cancelled_at: item.status === 'cancelled' ? '2027-01-12T01:30:00Z' : null, cancelled_by: item.status === 'cancelled' ? STAFF : null,
      })),
      email: { will_email: true, subject: 'Please send us something for your 2026 tax return', skip_reason: null, skip_label: null, hold_minutes: 5 },
      portal: { portal_on: true, return_shown: this.returnShown, uploads_on: true, client_has_login: true, shows_bill: this.billShown && this.fee > 0 },
    };
  }

  private billAmounts(): { fee_cents: number; paid_cents: number; credit_cents: number; overpaid_cents: number; balance_cents: number; due_on: string } {
    return { fee_cents: this.fee, paid_cents: this.paid, credit_cents: 0, overpaid_cents: 0, balance_cents: this.fee - this.paid, due_on: '2027-02-05' };
  }

  /** TaxReturnPayload.detail's answer for this return. */
  private staffReturn(): Json {
    const bill = this.billAmounts();
    return {
      ...STAFF_RETURN, document_count: this.documents.length, signature_status: this.signature, portal_visible: this.returnShown, bill_shared: this.billShown,
      signature_requested_at: this.signature === 'requested' ? '2027-01-10T00:00:00Z' : null,
      ...(this.fee > 0 ? {
        base_fee_cents: this.fee, gross_fee_cents: this.fee, final_fee_cents: this.fee, amount_paid_cents: this.paid, balance_due_cents: bill.balance_cents,
        payment_status: this.paymentStatus(), bill_due_on: bill.due_on, bill: { source: 'return', ...bill },
      } : {}),
    };
  }

  private paymentStatus(): string {
    return this.paid >= this.fee ? 'paid' : this.paid > 0 ? 'partially_paid' : 'unpaid';
  }

  private portalRequest(item: AskedDocument): Json {
    return {
      id: item.id, label: item.label, category: item.category, note: item.note, needed_by: item.needed_by, status: item.status, ask_round: item.ask_round,
      asked_at: '2027-01-12T01:00:00Z', ask_again_reason: item.ask_again_reason, file_problem: item.problem,
      received_at: item.status === 'received' ? '2027-01-12T01:30:00Z' : null, on_paper: item.via === 'paper',
    };
  }

  /** TaxPortal::ReturnPresenter's answer for this return. */
  portalReturn(): Json {
    const listed = this.asked.filter((item) => item.status !== 'cancelled').sort((a, b) => Number(a.status !== 'needed') - Number(b.status !== 'needed') || a.id - b.id);
    const waiting = this.open().length;
    const cameIn = listed.length > 0 ? waiting === 0 : this.documents.length > 0;
    const noneLeft = !cameIn && listed.length === 0 && this.asked.length > 0;
    const stage = cameIn ? LOOKING_STAGE : noneLeft ? NONE_LEFT_STAGE : NEEDED_STAGE;
    const things = waiting === 1 ? '1 thing is' : `${waiting} things are`;
    let action: Json = { kind: 'documents_needed', message: 'Upload the documents your tax preparer asked for.', upload_allowed: !this.viewOnly };
    if (waiting > 0) {
      action = { kind: 'document_requests', count: waiting, upload_allowed: !this.viewOnly, message: this.viewOnly ? `${things} still needed from the taxpayer.` : `${things} waiting for you to send.` };
    } else if (listed.length > 0) {
      action = { kind: 'all_documents_received', message: 'You’ve sent everything we asked for. Nothing else is needed from you right now.' };
    } else if (noneLeft) {
      action = { kind: 'nothing_needed', message: 'Nothing is needed from you right now.' };
    } else if (this.documents.length > 0) {
      action = { kind: 'documents_received', upload_allowed: true, message: 'We received an upload for this return. Your tax preparer can tell you if anything else is needed.' };
    }
    // Besides documents: a signature, then the bill. With either left, nothing says the client is finished.
    const owed = this.billShown ? this.fee - this.paid : 0;
    const other: Json[] = [
      ...(this.signature === 'requested' ? [{ kind: 'signature_needed', message: 'We still need your signature. Contact your tax preparer to sign.' }] : []),
      ...(owed > 0 ? [{ kind: 'bill_due', message: `You still owe your tax preparer $${(owed / 100).toFixed(2)} for this return.` }] : []),
    ];
    if (other.length > 0 && action.kind === 'all_documents_received') action.message = 'You’ve sent everything we asked for.';
    const actions = waiting > 0 || action.kind === 'documents_needed' ? [action, ...other]
      : action.kind === 'nothing_needed' && other.length > 0 ? other : [...other, action];
    return {
      ...RETURN_BASE, signature_status: this.signature,
      bill: this.billShown && this.fee > 0
        ? { ...this.billAmounts(), status: owed <= 0 ? 'paid' : this.paid > 0 ? 'partially_paid' : 'due', due_on: owed > 0 ? '2027-02-05' : null, how_to_pay: owed > 0 ? HOW_TO_PAY : null }
        : null,
      current_stage: { id: 2, ...stage, color: null, portal_action_kind: 'documents_needed', is_terminal: false },
      progress: [
        { id: 1, name: 'Received', color: null, state: 'complete' }, { id: 2, name: stage.name, color: null, state: 'current' },
        { id: 3, name: 'In review', color: null, state: 'upcoming' }, { id: 4, name: 'Ready to sign', color: null, state: 'upcoming' },
      ],
      action_items: actions, document_requests: listed.map((item) => this.portalRequest(item)), documents_waiting_count: waiting,
      documents: { available_count: 0, processing_count: 0, blocked_count: 0 },
    };
  }

  private portalLink(): Json {
    return {
      id: 11, organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`,
      tax_client_id: 111, relationship: this.viewOnly ? 'parent' : 'self', authorization_basis: this.viewOnly ? 'form_8821' : 'self',
      notification_preference: this.preference, accepted_at: '2027-01-02T00:00:00Z',
    };
  }

  async openPortal(page: Page, path: string): Promise<void> {
    await page.clock.setFixedTime(NOW);
    await page.route('**/api/v1/**', (route) => this.portalApi(route));
    await page.goto(`${path}${path.includes('?') ? '&' : '?'}portalHost=${PORTAL_HOST}`);
  }

  private async portalApi(route: Route): Promise<void> {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body, headers: { 'Cache-Control': 'private, no-store' } });
    if (path === '/public/tax_portal_branding') return json({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' });
    if (path === '/auth/me') {
      return json({
        user: { id: 5, email: 'avery.sample@example.test', name: 'Avery Sample', role: 'tax_client' }, roles: { tax_client: true, tax_client_links_count: 1 },
        tax_portal_workspaces: [{ organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`, links_count: 1 }],
      });
    }
    if (path === '/tax_portal/context') {
      return json({
        user: { id: 5, email: 'avery.sample@example.test', name: 'Avery Sample', role: 'tax_client' },
        organization: { id: 1, name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}` },
        active_link: this.portalLink(), links: [this.portalLink()],
      });
    }
    if (path === '/tax_portal/returns') return json({ returns: [this.portalReturn()] });
    if (path === '/tax_portal/returns/71') return json({ return: this.portalReturn() });
    if (path === '/tax_portal/preferences') {
      if (request.method() === 'PATCH') this.preference = String((request.postDataJSON() as Json).notification_preference);
      return json({ preferences: { link_id: 11, notification_preference: this.preference, options: ['email', 'action_needed', 'none'], editable: true } });
    }
    if (path === '/tax_portal/returns/71/documents' && request.method() === 'GET') {
      const listed = this.documents;
      this.finishVirusCheck();
      return json({ documents: listed, meta: { truncated: false } });
    }
    if (path === '/tax_portal/returns/71/documents') return json(this.receiveUpload(request.postDataBuffer()?.toString('latin1') ?? ''), 201);
    return json({ error: 'Not mocked' }, 404);
  }

  private receiveUpload(form: string): Json {
    this.uploads.push(form);
    this.duringUpload?.();
    const field = (name: string) => new RegExp(`name="${name}"\\r\\n\\r\\n([^\\r]*)`).exec(form)?.[1];
    const filename = /filename="([^"]+)"/.exec(form)?.[1] ?? 'file.pdf';
    const document: Json = {
      id: 801 + this.documents.length, tax_return_id: 71, category: field('category'), filename, content_type: 'application/pdf', byte_size: 24_576,
      description: null, scan_status: 'pending', downloadable: false, upload_source: 'portal', uploaded_by_you: true, created_at: '2027-01-12T01:30:00Z',
    };
    this.documents = [document, ...this.documents];
    const item = this.asked.find((entry) => entry.id === Number(field('document_request_id')));
    if (!item) return { document };
    const current = item.status === 'needed' && item.ask_round === Number(field('ask_round'));
    if (current) Object.assign(item, { status: 'received', via: 'portal', file: filename, file_id: document.id, problem: null });
    const outcome = current ? 'received' : { needed: 'asked_again', received: 'already_received', cancelled: 'not_needed' }[item.status];
    return { document, document_request: { outcome, request: item.status === 'cancelled' ? null : this.portalRequest(item) } };
  }

  /** The check ends after the list has been asked for once; a refused file puts its request back to needed. */
  private finishVirusCheck(): void {
    const pending = this.documents.filter((document) => document.scan_status === 'pending');
    if (pending.length === 0) return;
    this.documents = this.documents.map((document) => (document.scan_status === 'pending' ? { ...document, scan_status: this.verdict, downloadable: this.verdict === 'clean' } : document));
    if (this.verdict === 'clean') return;
    for (const item of this.asked) {
      if (pending.some((document) => document.filename === item.file)) Object.assign(item, { status: 'needed', via: null, file: null, problem: 'infected' });
    }
  }

  async openStaff(page: Page, path: string): Promise<void> {
    await page.clock.setFixedTime(NOW);
    await page.route('**/api/v1/**', (route) => this.staffApi(route));
    await page.goto(path);
  }

  private async staffApi(route: Route): Promise<void> {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    const input = (): Json => (request.postData() ? request.postDataJSON() as Json : {});
    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'preparer@example.test', name: 'Example Preparer', role: 'org_admin', organization_id: 1, organization_name: 'Sample Tax Firm',
          company_id: 7, company_name: 'Sample Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Sample Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Sample Tax Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin', client_portal_active: true });
    if (path === '/tax_practice/staff_members') return json({ staff_members: [{ id: 3, name: 'Example Preparer', tax_role: 'admin' }] });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: [] });
    if (path === '/tax_practice/clients/11') return json({ client: CLIENT });
    if (path === '/tax_practice/returns') return json({ returns: [STAFF_RETURN], meta: { page: 1, per_page: 100, total: 1 } });
    if (path === '/tax_practice/returns/71') {
      const changes = (request.method() === 'PATCH' ? input().tax_return : {}) as { portal_visible?: boolean; bill_shared?: boolean };
      this.returnShown = changes.portal_visible ?? this.returnShown;
      this.billShown = changes.bill_shared ?? this.billShown;
      return json({ return: this.staffReturn() });
    }
    if (path === '/tax_practice/returns/71/bill') {
      if (request.method() === 'GET') return json({ preview: {
        method: 'portal', show_return: !this.returnShown, balance_cents: this.fee - this.paid,
        skip_reason: null, skip_label: null, test_capture: false,
      } });
      this.returnShown = true;
      this.billShown = true;
      return json({ bill: this.staffReturn().bill, portal_visible: true, bill_shared: true });
    }
    if (path === '/tax_practice/settings') return json({ settings: { payment_instructions: HOW_TO_PAY } });
    if (path === '/tax_practice/returns/71/payments') {
      const staff = this.staffReturn();
      return json({
        payments: [], recorded_cents: 0, paid_before_cents: this.paid, amount_paid_cents: staff.amount_paid_cents, final_fee_cents: staff.final_fee_cents, balance_due_cents: staff.balance_due_cents,
        credit_cents: 0, payment_status: staff.payment_status, payment_notes: null, bill: staff.bill, recorded_on: 'return', payment_instructions_set: true,
      });
    }
    if (path === '/tax_practice/returns/71/documents') {
      return json({
        documents: this.documents.map((document) => ({ ...document, tax_client_id: 11, checksum_sha256: 'a'.repeat(64), client_visible: true, scan_status: 'clean', scanned_at: '2027-01-12T01:31:00Z', downloadable: true, uploaded_by: { id: 5, name: 'Avery Sample' }, updated_at: '2027-01-12T01:31:00Z' })),
        meta: { per_page: 50, next_after_id: null },
      });
    }
    const deleted = /^\/tax_practice\/returns\/71\/documents\/(\d+)$/.exec(path);
    if (deleted && request.method() === 'DELETE') {
      const id = Number(deleted[1]);
      const reopened = this.asked.filter((item) => item.status === 'received' && item.file_id === id);
      this.documents = this.documents.filter((document) => document.id !== id);
      for (const item of reopened) Object.assign(item, { status: 'needed', via: null, file: null, file_id: undefined, ask_again_reason: 'the file we had was removed' });
      return json({ document: { id, deleted: true }, storage_purged: true, asked_for_again: reopened.map(({ id: requestId, label }) => ({ id: requestId, label })) });
    }
    if (path === '/tax_practice/returns/71/document_requests') {
      if (request.method() === 'POST') {
        const asks = input().requests as { label: string; category: string; note?: string; needed_by?: string }[];
        this.asks.push(...asks);
        for (const ask of asks) this.add(ask.label, ask.category, { note: ask.note ?? null, needed_by: ask.needed_by ?? null });
      }
      return json(this.staffState());
    }
    const change = /^\/tax_practice\/returns\/71\/document_requests\/(\d+)\/(receive|cancel|ask_again)$/.exec(path);
    if (change) {
      const item = this.asked.find((entry) => entry.id === Number(change[1])) as AskedDocument;
      if (change[2] === 'receive') {
        const file = this.documents.find((document) => document.id === input().document_id);
        Object.assign(item, { status: 'received', via: file ? 'staff_file' : 'paper', file: file?.filename ?? null, file_id: file?.id });
      }
      if (change[2] === 'cancel') item.status = 'cancelled';
      if (change[2] === 'ask_again') {
        Object.assign(item, { status: 'needed', via: null, file: null, ask_round: item.ask_round + (item.status === 'needed' && (input().reason ?? item.ask_again_reason) === item.ask_again_reason ? 0 : 1), ask_again_reason: input().reason ?? null });
      }
      return json(this.staffState());
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  }
}

const HOW_TO_PAY = 'Make checks payable to Sample Tax Firm.\n100 Example Road, Monday to Friday, 8am to 5pm.';

const STAFF_RETURN: Json = {
  ...RETURN_BASE, tax_client_id: 11, client_display_name: 'Avery Sample', source: 'admin_created', priority: 'normal', due_on: '2027-04-15',
  stage: { id: 2, name: 'Documents Pending', slug: 'documents_pending', color: '#3B82F6', is_terminal: false, portal_action_kind: 'documents_needed' },
  assigned_to: STAFF, reviewed_by: null, filed_at: null, tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, payment_status: 'unpaid',
  final_fee_cents: 10000, balance_due_cents: 10000, portal_visible: true, notice_category: null, created_at: '2027-01-05T00:00:00Z',
  updated_at: '2027-01-06T00:00:00Z', drt_confirmation: null, irs_confirmation: null, signature_requested_at: null, signed_at: null, tax_outcome_notes: null,
  base_fee_cents: 10000, fee_line_items: [], fee_line_items_total_cents: 0, gross_fee_cents: 10000, discount_amount_cents: 0, discount_reason: null,
  amount_paid_cents: 0, credit_cents: 0, paid_at: null, payment_notes: null, linked_invoice_id: null, notes: null, notice_number: null,
  notice_received_on: null, payroll_notice_reference: null, related_tax_return_id: null, income_sources: [], events: [],
};

const CLIENT: Json = {
  id: 11, client_type: 'individual', display_name: 'Avery Sample', first_name: 'Avery', last_name: 'Sample', business_name: null,
  email: 'avery.sample@example.test', phone: null, filing_status: 'single', system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2027-01-02T00:00:00Z', updated_at: '2027-01-02T00:00:00Z', date_of_birth: null, has_date_of_birth: false, spouse_name: null, spouse_dob: null,
  has_spouse_dob: false, mailing_address: null, notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true,
  changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null, comments: null,
  wants_direct_deposit: false, bank_account_type: null, bank_routing_number: null, bank_account_number: null, has_bank_details: false, legacy_source_id: null,
  contacts: [], dependents: [], service_types: [],
};
