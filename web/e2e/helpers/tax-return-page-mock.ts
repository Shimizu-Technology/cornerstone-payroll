import { createHash } from 'node:crypto';
import type { Page, Route } from '@playwright/test';

// One made-up firm with one return (or one letter) on its page. The mock keeps
// its state like the server does: it works out the next step from what is
// recorded, and refuses a filing without a review or a signature. A move saves
// its facts with it or nothing, a payment sent twice is recorded once, and what
// somebody else changed since is never undone. Every name, number, file and
// amount is made up.

type Json = Record<string, unknown>;

export const NOW = new Date('2027-02-15T02:00:00Z');
const PEOPLE = { joel: { id: 3, name: 'Joel Ada', tax_role: 'employee' }, tina: { id: 4, name: 'Tina Flores', tax_role: 'admin' }, ray: { id: 5, name: 'Ray Santos', tax_role: 'employee' } } as const;
type Person = keyof typeof PEOPLE;

const stage = (id: number, name: string, key: string, color: string, extra: Json = {}) => ({
  id, name, slug: key, description: null, color, position: id * 10, notify_client: false, is_active: true, requires_review_before_entry: false,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: key, is_review_stage: key === 'in_review', ...extra,
});
const GATED = { requires_review_before_entry: true, requires_signature_before_entry: true };
export const STAGES = [
  stage(1, 'Intake Received', 'intake_received', '#6B7280', { notify_client: true }),
  stage(2, 'Documents Pending', 'documents_pending', '#F59E0B', { notify_client: true, portal_action_kind: 'documents_needed' }),
  stage(3, 'In Preparation', 'in_preparation', '#3B82F6'), stage(4, 'In Review', 'in_review', '#8B5CF6'),
  stage(5, 'Ready to Sign', 'ready_to_sign', '#10B981', { notify_client: true, requires_review_before_entry: true, requests_signature_on_entry: true, portal_action_kind: 'ready_to_sign' }),
  stage(6, 'Filing', 'filing', '#06B6D4', GATED),
  stage(7, 'Ready for Pickup', 'ready_for_pickup', '#22C55E', { ...GATED, notify_client: true, portal_action_kind: 'ready_for_pickup' }),
  stage(8, 'Complete', 'complete', '#64748B', { ...GATED, is_terminal: true }),
];
export const SIGNED_FORM = 'Signed signature form (Form 8879)';
const MADE = '2027-02-15T01:00:00Z';

export class ReturnDesk {
  me: Person = 'joel';
  letter = false;
  clientName = 'Tomas Watanabe';
  first = 'Tomas';
  stageId = 1;
  preparer: Person | null = 'joel';
  reviewer: Person | null = null;
  approvedBy: string | null = null;
  sentBack: { by: string; note: string } | null = null;
  signature = 'not_needed';
  signedAt: string | null = null;
  filing = 'not_filed';
  filedAt: string | null = null;
  drt: string | null = null;
  fee = 22_500;
  paid = 0;
  notes: string | null = null;
  due: string | null = '2027-04-15';
  shown = false;
  asked: { id: number; label: string; status: 'needed' | 'received'; file: number | null }[] = [];
  files: Json[] = [];
  payments: Json[] = [];
  events: Json[] = [];
  emails: Json[] = [];
  clientEmail: string | null = 'tomas.watanabe@example.test';
  others: Json[] = [];
  /** Paths the server can't answer right now. */
  broken = new Set<string>();
  /** Every request the page made, without the app's own. */
  requests: string[] = [];
  /** What was sent with each save, by the last part of its path. */
  sent: { part: string; body: Json }[] = [];
  /** Paths whose next answer never arrives, though the server did what was asked. */
  lost = new Set<string>();
  irs: string | null = null;
  /** Billed with an invoice in the meantime. */
  invoice = false;
  /** How the virus check of a new file stands. */
  scan = 'clean';
  /** The firm's own stages. Where a return is approved is `approveAt`. */
  stages = STAGES;
  approveAt = 4;
  /** What became of the last bill, by any of its staff. */
  lastBill: Json | null = null;
  /** Milliseconds a path takes to answer, for a part that comes in late. */
  slow: Record<string, number> = {};
  /** What was recorded for the client when the return entered its stage. */
  private stageEmail: Json | null = null;
  private clock = 0;

  constructor(start: Partial<ReturnDesk> = {}) {
    Object.assign(this, start);
    this.tell(`Moved to ${this.stage.name}`);
  }

  get stage(): (typeof STAGES)[number] { return this.stages.find((item) => item.id === this.stageId) ?? this.stages[0]; }
  private get updatedAt(): string { return new Date(Date.parse(MADE) + this.clock * 1000).toISOString(); }
  private get filed(): boolean { return ['filed_drt', 'filed_irs', 'paper_filed', 'accepted'].includes(this.filing); }
  private get signed(): boolean { return ['signed', 'waived'].includes(this.signature); }
  private get owes(): number { return Math.max(0, this.fee - this.paid); }

  private tell(description: string): void {
    this.clock += 1;
    this.events.push({
      id: this.events.length + 1, event_type: 'status_changed', description, old_value: null, new_value: null, metadata: {}, actor_type: 'staff',
      actor_user_id: PEOPLE[this.me].id, actor_name: PEOPLE[this.me].name, occurred_at: this.updatedAt,
    });
  }

  addFile(filename: string, category: string, extra: Json = {}): number {
    const id = 801 + this.files.length;
    this.files.unshift({
      id, tax_return_id: 71, tax_client_id: 11, category, filename, content_type: 'application/pdf', byte_size: 24_576, checksum_sha256: 'a'.repeat(64), description: null,
      client_visible: false, scan_status: 'clean', scanned_at: MADE, downloadable: true, upload_source: 'staff', uploaded_by: PEOPLE.joel, created_at: MADE, updated_at: MADE, ...extra,
    });
    return id;
  }

  ask(label: string): void { this.asked.push({ id: 301 + this.asked.length, label, status: 'needed', file: null }); }

  /** Words and keys as TaxReturns::NextStep gives them. */
  private nextStep(): Json {
    const step = (key: string, waiting_on: string, text: string, ...detail: (string | false | null)[]) => ({ key, waiting_on, text, detail: detail.filter(Boolean).join(' ') || null });
    const waiting = this.asked.filter((item) => item.status === 'needed').map((item) => item.label).join(', ');
    const money = `$${(this.owes / 100).toFixed(2).replace('.00', '')}`;
    const owes = this.owes > 0 && `${this.first} owes ${money}`;
    const key = this.stage.platform_default_key;
    if (this.stage.is_terminal) return step('finished', 'done', 'Finished', this.owes > 0 ? `${this.first} still owes ${money}.` : 'Nothing left to do.');
    if (this.letter) {
      if (!this.filed && waiting) return step('wait_papers', 'client', `Waiting for ${waiting}`);
      if (key === 'ready_for_pickup') return step('letter_pickup', 'client', owes ? `Ready for pickup. ${owes}` : `Give ${this.first} the papers`, 'Close it when they’ve picked up.');
      if (this.filed) return step('letter_close', 'us', 'Answer recorded. Close it when you’re done', owes && `${owes}.`);
      return step('letter', 'us', 'Answer the letter', this.due ? `Answer by ${this.due}.` : 'No answer-by date is set.');
    }
    if (this.filed) {
      return owes ? step('pickup_owing', 'client', `Ready for pickup. ${owes}`, 'Take the payment when they pick up.')
        : step('pickup', 'client', `Give ${this.first} the papers`, 'Close it when they’ve picked up.');
    }
    if (this.sentBack && !this.approvedBy) return step('fix', 'us', 'Sent back: fix it', `${this.sentBack.by} sent it back: ${this.sentBack.note}.`);
    if (this.approvedBy) {
      return this.signed ? step('file', 'us', 'File it, then record it here', 'File from your tax software first.')
        : step('sign', 'client', `${this.first} needs to sign`, `Approved by ${this.approvedBy}.`, 'It can’t be filed until it’s signed, or the signature is waived.');
    }
    if (this.stage.is_review_stage) {
      if (!this.preparer) return step('set_preparer', 'us', 'Choose who prepared it, so it can be reviewed', 'Nobody is set as the preparer yet.');
      if (this.canApprove) return step('review', 'us', 'Ready for your review', `Prepared by ${PEOPLE[this.preparer].name}.`, 'Approve it, or send it back with a note.');
      return this.reviewer && this.reviewer !== this.me
        ? step('with_reviewer', 'us', `With ${PEOPLE[this.reviewer].name.split(' ')[0]} for review`, `${PEOPLE[this.reviewer].name} will approve it or send it back.`)
        : step('with_reviewer', 'us', 'Waiting for a Tax admin to review', 'Nobody is set as the reviewer yet.');
    }
    if (key === 'in_preparation') return step('prepare', 'us', 'Prepare the return', this.preparer && `${PEOPLE[this.preparer].name} has it.`, waiting && `Still waiting for ${waiting}.`, 'It needs a review when it’s done.');
    if (waiting) return step('wait_papers', 'client', `Waiting for ${waiting}`, 'Asked Feb 15.');
    if (this.asked.length > 0 || this.files.length > 0) return step('start', 'us', 'Papers are all in, start it', 'Everything we asked for is in.');
    return step('check_papers', 'us', 'Check what papers we have', 'Ask for what’s missing, or start if everything is here.');
  }

  private get canApprove(): boolean {
    return this.stageId === this.approveAt && !this.approvedBy && this.me !== this.preparer && (this.reviewer === this.me || PEOPLE[this.me].tax_role === 'admin');
  }

  private money(): Json {
    return { fee_cents: this.fee, paid_cents: this.paid, credit_cents: 0, overpaid_cents: 0, balance_cents: this.owes, due_on: null };
  }

  private paymentStatus(): string { return this.owes === 0 && this.fee > 0 ? 'paid' : this.paid > 0 ? 'partially_paid' : 'unpaid'; }

  /** What the page gets: the return, and a name for everything in it. */
  record(): Json {
    const named = (value: unknown, length: number) => createHash('sha256').update(JSON.stringify(value)).digest('hex').slice(0, length);
    const record = {
      ...this.facts(), papers_version: named([this.asked, this.files], 12), client_emails_version: named(this.emails, 12),
      client_email_waiting: this.emails.some((email) => email.status === 'pending'),
    };
    return { ...record, version: named(record, 32) };
  }

  /** Somebody else changes the return while the page is open. */
  meanwhile(who: Person, change: () => void): void {
    const { me } = this;
    this.me = who;
    change();
    this.tell(`${PEOPLE[who].name} changed it`);
    this.me = me;
  }

  /** What this save would undo that the person never saw, as the server checks it. */
  private overtaken(expected: Json | undefined, changes: Json, stageId = this.stageId): Json | undefined {
    if (!expected) return undefined;
    const now: Json = {
      signature_status: this.signature, signed_at: this.signedAt, filing_status: this.filing, filed_at: this.filedAt, drt_confirmation: this.drt, irs_confirmation: this.irs,
    };
    const fields = Object.keys(changes).filter((field) => field in now && changes[field] !== now[field] && expected[field] !== now[field]);
    if (stageId !== this.stageId && expected.stage_id !== this.stageId) fields.unshift('tax_workflow_stage_id');
    if (fields.length === 0) return undefined;
    return { code: 'return_changed', error: 'Someone else changed this return while you had this open.', changed_fields: fields, return: this.record() };
  }

  private facts(): Json {
    const person = (who: Person | null) => who && { id: PEOPLE[who].id, name: PEOPLE[who].name };
    const next = this.signed ? 6 : 5;
    return {
      id: 71, tax_client_id: 11, client_display_name: this.clientName, tax_year: 2026, return_type: this.letter ? 'notice' : 'individual', form_type: this.letter ? 'general' : '1040',
      jurisdiction: 'guam', source: 'admin_created', priority: 'normal', due_on: this.due, late: false, next_step: this.nextStep(),
      stage: { id: this.stage.id, name: this.stage.name, slug: this.stage.slug, color: this.stage.color, is_terminal: this.stage.is_terminal, portal_action_kind: this.stage.portal_action_kind, platform_default_key: this.stage.platform_default_key },
      assigned_to: person(this.preparer), reviewed_by: person(this.reviewer), filing_status: this.filing, filed_at: this.filedAt, signature_status: this.signature,
      signature_requested_at: null, signed_at: this.signedAt, drt_confirmation: this.drt, irs_confirmation: this.irs, tax_outcome_status: 'unknown', tax_outcome_amount_cents: 0, tax_outcome_notes: null,
      payment_status: this.paymentStatus(), final_fee_cents: this.fee, balance_due_cents: this.owes, base_fee_cents: this.fee, gross_fee_cents: this.fee, fee_line_items: [], fee_line_items_total_cents: 0,
      discount_amount_cents: 0, discount_reason: null, amount_paid_cents: this.paid, credit_cents: 0, paid_at: null, payment_notes: null, linked_invoice_id: this.invoice ? 401 : null, bill_shared: false,
      bill_delivery: { portal_shown: false, next_method: this.clientEmail ? 'pdf' : 'print', test_capture: false, billed_directly: this.lastBill !== null, blocked_by_invoice: false, invoice_message: null, last: this.lastBill },
      bill: { source: 'return', ...this.money() }, portal_visible: this.shown, documents_enabled: true, notice_category: this.letter ? 'income_tax' : null, received_at: MADE, completed_at: null,
      created_at: MADE, updated_at: this.updatedAt, notes: this.notes, notice_number: this.letter ? 'SAMPLE-1' : null, notice_received_on: null, payroll_notice_reference: null, related_tax_return_id: null,
      income_sources: this.letter ? [] : [{ id: 1, source_type: 'w2', payer_name: 'Example Hotel', notes: null }], events: this.events, document_count: this.files.length,
      client: { short_name: this.first, phone: '671-555-3264', email: this.clientEmail, mailing_address: '63 Example Way, Dededo, GU' },
      review: {
        expected_updated_at: this.updatedAt, approved_by: this.approvedBy, approved_at: this.approvedBy ? MADE : null, before_rule: false, in_review: this.stageId === this.approveAt,
        can_approve: this.canApprove, can_send_back: this.canApprove, requires_reason: false, signature_needed_to_move: false,
        next_stage: this.stageId === this.approveAt ? { id: next, name: STAGES[next - 1].name, notify_client: STAGES[next - 1].notify_client } : null,
      },
    };
  }

  /** What the server would refuse, in its words. */
  private refusal(needsReview: boolean, needsSignature: boolean, signature: string): { code: string; error: string } | undefined {
    if (needsReview && !this.letter && !this.approvedBy) return { code: 'tax_review_required', error: 'This return needs to be reviewed and approved first' };
    if (needsSignature && !['signed', 'waived'].includes(signature)) return { code: 'signature_required_before_filing', error: 'The return needs a signed or waived signature before it can be filed or enter this stage' };
    return undefined;
  }

  private enter(stageId: number, skip: unknown): void {
    this.stageId = stageId;
    if (this.stage.requests_signature_on_entry && !this.signed) this.signature = 'requested';
    this.stageEmail = this.stage.notify_client ? this.recordEmail(`About your 2026 tax return: ${this.stage.name}`, skip === true) : null;
    this.tell(`Moved to ${this.stage.name}`);
  }

  private recordEmail(subject: string, skipped = false): Json {
    const email = {
      id: this.emails.length + 1, status: skipped ? 'skipped' : 'pending', subject, skip_reason: skipped ? 'staff_skipped' : null,
      skip_label: skipped ? 'Staff chose not to email the client' : null, failure_reason: null, attempts: 0, stage_id: this.stageId, sent_to_portal: null,
      created_by_id: 3, deliver_after: '2027-02-15T02:05:00Z', sent_at: null, skipped_at: null, created_at: NOW.toISOString(),
    };
    this.emails.unshift(email);
    return email;
  }

  /** A stage that didn't email the client when the page loaded does now. */
  startsEmailing(stageId: number): void { this.stages = this.stages.map((item) => (item.id === stageId ? { ...item, notify_client: true } : item)); }

  /** An email to the client goes out. Nothing else on the return changes. */
  emailGoesOut(): void { this.emails[0] = { ...this.emails[0], status: 'sent', sent_at: NOW.toISOString() }; }

  /** A bill email goes into line, out, or is stopped. */
  billBecomes(status: 'pending' | 'sent' | 'skipped'): void {
    if (status === 'pending') this.recordEmail('Your bill for your 2026 tax return');
    this.emails[0] = { ...this.emails[0], status, ...(status === 'sent' ? { sent_at: NOW.toISOString() } : {}), ...(status === 'skipped' ? { skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client' } : {}) };
    this.lastBill = {
      id: 51, method: 'pdf', status, at: NOW.toISOString(), deliver_after: '2027-02-15T02:05:00Z', changed: false, test_capture: false,
      skip_label: status === 'skipped' ? 'Staff chose not to email the client' : null,
    };
  }

  private update(changes: Json): { code: string; error: string } | undefined {
    const filing = (changes.filing_status as string) ?? this.filing;
    const signature = (changes.signature_status as string) ?? this.signature;
    if (['filed_drt', 'filed_irs', 'paper_filed', 'accepted'].includes(filing) && filing !== this.filing) {
      const refused = this.refusal(true, true, signature);
      if (refused) return refused;
    }
    const byId = (id: unknown) => (Object.keys(PEOPLE) as Person[]).find((key) => PEOPLE[key].id === id) ?? null;
    if (signature === 'signed' && this.signature !== 'signed') this.signedAt = String(changes.signed_at ?? NOW.toISOString());
    Object.assign(this, { filing, signature });
    if (this.filed) this.filedAt = String(changes.filed_at ?? this.filedAt ?? NOW.toISOString());
    if ('drt_confirmation' in changes) this.drt = changes.drt_confirmation as string | null;
    if ('irs_confirmation' in changes) this.irs = changes.irs_confirmation as string | null;
    if ('assigned_to_id' in changes) this.preparer = byId(changes.assigned_to_id);
    if ('reviewed_by_id' in changes) this.reviewer = byId(changes.reviewed_by_id);
    if ('notes' in changes) this.notes = changes.notes as string | null;
    if ('due_on' in changes) this.due = changes.due_on as string | null;
    if ('portal_visible' in changes) this.shown = Boolean(changes.portal_visible);
    this.tell('Return updated');
    return undefined;
  }

  private requestState(): Json {
    return {
      document_requests: this.asked.map((item) => ({
        id: item.id, label: item.label, category: 'w2', note: null, needed_by: null, status: item.status, ask_round: 1, asked_at: MADE, asked_by: PEOPLE.joel, ask_again_reason: null,
        received_at: item.status === 'received' ? MADE : null, received_via: item.status === 'received' ? (item.file ? 'staff_file' : 'paper') : null, received_by: null,
        document: item.file ? { id: item.file, filename: this.files.find((file) => file.id === item.file)?.filename ?? 'file.pdf', scan_status: 'clean' } : null,
        file_problem: null, cancelled_at: null, cancelled_by: null,
      })),
      email: { will_email: true, subject: 'Please send us something', skip_reason: null, skip_label: null, hold_minutes: 5 },
      portal: { portal_on: true, return_shown: this.shown, uploads_on: true, client_has_login: true, shows_bill: false },
    };
  }

  private paymentState(): Json {
    return {
      payments: this.payments, recorded_cents: this.paid, paid_before_cents: 0, amount_paid_cents: this.paid, final_fee_cents: this.fee, balance_due_cents: this.owes, credit_cents: 0,
      payment_status: this.paymentStatus(), payment_notes: null, bill: { source: 'return', ...this.money() }, recorded_on: this.invoice ? 'invoice' : 'return', payment_instructions_set: true,
    };
  }

  /** With `ticking`, the test moves the clock itself, for what the page does by itself. */
  async open(page: Page, path = '/tax/returns/71', { ticking = false } = {}): Promise<void> {
    if (ticking) await page.clock.install({ time: NOW });
    else await page.clock.setFixedTime(NOW);
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const json = (body: unknown, status = 200) => {
      const loses = method !== 'GET' && this.lost.has(path);
      if (loses) this.lost = new Set([...this.lost].filter((item) => item !== path));
      return loses ? route.abort('connectionreset') : route.fulfill({ status, json: body });
    };
    const input = (): Json => (request.postData() ? request.postDataJSON() as Json : {});
    const noted = (name: string): Json => { const body = input(); this.sent.push({ part: name, body }); return body; };
    const me = PEOPLE[this.me];
    if (path === '/auth/me') {
      return json({
        user: {
          id: me.id, email: `${this.me}@example.test`, name: me.name, role: 'org_admin', organization_id: 1, organization_name: 'Tasa Bookkeeping', company_id: 7, company_name: 'Coral Lantern Kitchen',
          home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true }, entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Coral Lantern Kitchen', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Tasa Bookkeeping', demo: true, user_id: me.id, grant_id: 4, tax_role: me.tax_role, client_portal_active: true });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/returns/summary') return json({});
    if (path.startsWith('/tax_practice/')) this.requests.push(`${method} ${path.replace('/tax_practice', '')}`);
    if (this.slow[path]) await new Promise((resolve) => { setTimeout(resolve, this.slow[path]); });
    if (this.broken.has(path)) return json({ error: 'Something went wrong' }, 500);
    if (path === '/tax_practice/workflow_stages') return json({ workflow_stages: this.stages });
    if (path === '/tax_practice/staff_members') return json({ staff_members: Object.values(PEOPLE) });
    if (path === '/tax_practice/returns') return json({ returns: [this.record(), ...this.others], meta: { page: 1, per_page: 100, total: 1 + this.others.length } });
    if (path === '/tax_practice/clients/11/consents') return json({ consents: [], firm_forms: [] });
    const part = /^\/tax_practice\/returns\/71(?:\/(.*))?$/.exec(path)?.[1];
    if (path === '/tax_practice/returns/71') {
      if (method === 'PATCH') {
        const body = noted('update');
        const changes = body.tax_return as Json;
        const overtaken = this.overtaken(body.expected as Json | undefined, changes);
        if (overtaken) return json(overtaken, 409);
        const refused = this.update(changes);
        if (refused) return json(refused, 422);
      } else if (url.searchParams.get('refresh') === 'true' && url.searchParams.get('known_version') === this.record().version) {
        return json({ unchanged: true });
      }
      return json({ return: this.record() });
    }
    if (part === 'events') return json({ events: this.events });
    if (part === 'transition') {
      const body = noted('transition');
      const facts = (body.tax_return ?? {}) as Json;
      const target = this.stages.find((item) => item.id === body.tax_workflow_stage_id) ?? STAGES[0];
      const overtaken = this.overtaken(body.expected as Json | undefined, facts, target.id);
      if (overtaken) return json(overtaken, 409);
      const signature = (facts.signature_status as string | undefined) ?? this.signature;
      const refused = this.refusal(target.requires_review_before_entry, target.requires_signature_before_entry, signature)
        ?? (body.tax_return ? this.update(facts) : undefined);
      if (refused) return json(refused, 422);
      this.sentBack = null;
      if (target.id !== this.stageId) this.enter(target.id, body.skip_client_email);
      return json({ return: this.record(), previous_stage_id: null, client_email: this.stageEmail });
    }
    if (part === 'approve') {
      const body = input();
      this.approvedBy = me.name;
      this.reviewer = this.me;
      this.enter(this.signed ? 6 : 5, body.skip_client_email);
      return json({ return: this.record(), message: `Approved. Moved to ${this.stage.name}.`, client_email: this.stageEmail });
    }
    if (part === 'send_back') {
      this.sentBack = { by: me.name, note: String(input().send_back_note) };
      this.stageId = 3;
      this.tell(`Sent back: ${this.sentBack.note}`);
      return json({ return: this.record() });
    }
    if (part === 'client_emails/preview') {
      const target = this.stages.find((item) => item.id === Number(url.searchParams.get('tax_workflow_stage_id')));
      return json({ preview: { will_email: true, subject: `About your 2026 tax return: ${target?.name}`, skip_reason: null, skip_label: null, hold_minutes: 5 } });
    }
    if (part === 'client_emails') return json({ client_emails: this.emails, client_emails_off: false, client_wants_email: true, client_has_email: true });
    if (part === 'payments' && method === 'POST') {
      const body = noted('payments');
      const payment = body.payment as { amount_cents: number; request_key: string };
      const closed = () => (body.close ? { closed: this.stage.is_terminal, stage: this.record().stage, previous_stage_id: null, client_email: this.stage.is_terminal ? this.stageEmail : null } : {});
      const earlier = this.payments.find((item) => item.request_key === payment.request_key);
      if (earlier) return json({ payment: earlier, ...this.paymentState(), ...closed() });
      const no = (code: string, error: string) => json({ code, error }, 422);
      if (this.invoice) return no('payment_on_invoice', 'This return has an invoice. Record payments on the invoice, not here.');
      if (body.expected_balance_cents !== undefined && body.expected_balance_cents !== this.owes) {
        return no('payment_balance_changed', `What’s owed changed while you had this open: it’s $${(this.owes / 100).toFixed(2)} now.`);
      }
      if (body.close && !this.letter && !this.filed) {
        return no('return_not_filed', 'No filing is recorded on this return, so it can’t be closed yet. Record the filing first, or record the payment without closing it.');
      }
      const done = this.stages.find((item) => item.is_terminal && item.is_active);
      this.paid += payment.amount_cents;
      const saved = { id: 900 + this.payments.length, ...payment, recorded_at: NOW.toISOString(), recorded_by: me.name, removed_at: null, removed_by: null, removal_reason: null };
      this.payments.push(saved);
      this.tell('Payment recorded');
      if (body.close && done && !this.stage.is_terminal) this.enter(done.id, body.skip_client_email);
      return json({ payment: saved, ...this.paymentState(), ...closed() });
    }
    if (part === 'payments') return json(this.paymentState());
    if (part === 'documents' && method === 'POST') {
      const form = request.postDataBuffer()?.toString('latin1') ?? '';
      const field = (name: string) => new RegExp(`name="${name}"\\r\\n\\r\\n([^\\r]*)`).exec(form)?.[1];
      const bytes = /filename="[^"]+"[^]*?\r\n\r\n([^]*?)\r\n--/.exec(form)?.[1] ?? '';
      this.addFile(/filename="([^"]+)"/.exec(form)?.[1] ?? 'file.pdf', field('category') ?? 'other', {
        description: field('description') ?? null, client_visible: field('client_visible') === 'true', scan_status: this.scan, downloadable: this.scan === 'clean',
        checksum_sha256: createHash('sha256').update(Buffer.from(bytes, 'latin1')).digest('hex'),
      });
      this.tell('Paper added');
      return json({ document: this.files[0] }, 201);
    }
    if (part === 'documents') return json({ documents: this.files, meta: { per_page: 50, next_after_id: null } });
    if (part === 'document_requests') {
      if (method === 'POST') {
        (input().requests as { label: string }[]).forEach(({ label }) => this.ask(label));
        this.recordEmail('Please send us something for your 2026 tax return');
        this.tell('Asked the client for papers');
      }
      return json(this.requestState());
    }
    const received = /^document_requests\/(\d+)\/receive$/.exec(part ?? '');
    if (received) {
      const item = this.asked.find((entry) => entry.id === Number(received[1]));
      if (item) Object.assign(item, { status: 'received', file: (input().document_id as number | undefined) ?? null });
      this.tell('Paper received');
      return json(this.requestState());
    }
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  }
}

/** On a phone the cards somebody seldom needs wait folded under their name. Opens one, if it is folded. */
export async function unfold(page: Page, card: string): Promise<void> {
  await page.getByRole('heading', { level: 2, name: card, exact: true }).waitFor();
  const show = page.getByRole('button', { name: `Show ${card}`, exact: true });
  if (await show.count()) await show.click();
}
