import type { Page, Route } from '@playwright/test';
import { clientReturn } from '../../src/test-support/tax-client-return';

// One made-up firm with a handful of clients, returns and letters, and the
// online page of one of its clients. It answers only what the Tax pages read,
// and keeps what they save in a list. Every name, number and amount is made up.

type Json = Record<string, unknown>;
const ME = { id: 3, name: 'Joel Ada' };
const TINA = { id: 4, name: 'Tina Flores' };
export const PORTAL_HOST = 'sample-firm.portal.example.test';
export const INTAKE_ID = '5f0c2a52-8e0f-4a4e-9a51-0d8b1d7f6c12';
export const CONSENT_TEXT = Array.from({ length: 14 }, (_, index) =>
  `Sample part ${index + 1}. This stands in for the firm’s own consent text, which these pages show word for word and never change. It is long on purpose, as the real one is.`).join('\n\n');

const stage = (id: number, name: string, color: string, extra: Json = {}) => ({
  id, name, slug: name.toLowerCase().replaceAll(' ', '_'), description: null, color, position: id * 10, notify_client: false, is_active: true, requires_review_before_entry: false,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: name.toLowerCase().replaceAll(' ', '_'), ...extra,
});
const STAGES = [
  stage(1, 'Intake Received', '#6B7280'), stage(2, 'Documents Pending', '#F59E0B'), stage(3, 'In Preparation', '#3B82F6'), stage(4, 'In Review', '#8B5CF6'),
  stage(5, 'Ready to Sign', '#10B981'), stage(6, 'Filing', '#06B6D4'), stage(7, 'Ready for Pickup', '#22C55E'), stage(8, 'Complete', '#64748B', { is_terminal: true }),
];
const client = (id: number, name: string, extra: Json = {}): Json => {
  const business = name.endsWith('LLC');
  return {
    id, client_type: business ? 'business' : 'individual', display_name: name, first_name: business ? null : name.split(' ')[0], last_name: business ? null : name.split(' ')[1],
    business_name: business ? name : null, email: `client${id}@example.test`, phone: `671-555-01${String(id).padStart(2, '0')}`, filing_status: business ? null : 'single', system_kind: null,
    internal: false, archived: false, archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2027-01-08T00:00:00Z', latest_return: null,
    portal: { status: 'not_invited' }, ...extra,
  };
};
const CLIENTS = [
  client(1, 'Rosa Demo', { filing_status: 'married_filing_jointly' }), client(2, 'Harbor Sample LLC'), client(3, 'Mina Example', { email: null }), client(4, 'Peter Sample'),
  client(5, 'Joseph Example'), client(6, 'Kira Demo'), client(7, 'Toves Sample LLC'),
];
const DETAIL: Json = {
  date_of_birth: null, has_date_of_birth: false, spouse_name: 'Tomas Demo', spouse_dob: null, has_spouse_dob: false, mailing_address: '12 Sample Street, Hagåtña, GU',
  notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true, changes_from_prior_year: null, denied_eic_actc: false, denied_eic_actc_year: null,
  has_crypto_transactions: false, other_income: null, comments: null, wants_direct_deposit: true, bank_account_type: null, bank_routing_number: null, bank_account_number: null,
  has_bank_details: false, legacy_source_id: null, contacts: [], dependents: [], service_types: [],
};
const taxReturn = (id: number, clientId: number, stageId: number, step: string, extra: Json = {}): Json => {
  const who = CLIENTS[clientId - 1];
  const at = STAGES[stageId - 1];
  return {
    id, tax_client_id: clientId, client_display_name: who.display_name, tax_year: 2026, return_type: who.client_type, form_type: who.client_type === 'business' ? '1120S' : '1040', jurisdiction: 'guam',
    due_on: '2027-04-15', late: false, stage: at, assigned_to: ME, reviewed_by: null, filing_status: 'not_filed', filed_at: null, signature_status: 'not_needed', payment_status: 'unpaid',
    balance_due_cents: 0, notice_number: null, agency_name: null, next_step: { key: 'example', waiting_on: 'us', text: step, detail: null }, ...extra,
  };
};
export const RETURNS = [
  taxReturn(71, 1, 5, 'Rosa needs to sign'),
  taxReturn(72, 2, 1, 'Answer the letter', { return_type: 'notice', form_type: 'general', due_on: '2027-01-14', notice_number: 'SAMPLE-44', agency_name: 'Guam DRT' }),
  taxReturn(73, 3, 7, 'Ready for pickup. Mina owes $250', { tax_year: 2025, due_on: '2026-04-15', filed_at: '2026-02-03T01:00:00Z', filing_status: 'filed_drt', balance_due_cents: 25_000 }),
  taxReturn(74, 4, 2, 'Waiting for W-2', { due_on: '2027-02-05' }),
  taxReturn(75, 5, 3, 'Prepare the return', { tax_year: 2025, due_on: '2026-10-15', late: true }),
  taxReturn(76, 7, 4, 'With Tina for review', { due_on: '2027-03-15', reviewed_by: TINA }),
];
const LETTERS = [
  { kind: 'tax', id: 72, client_name: 'Harbor Sample LLC', agency: 'guam_drt', number: 'SAMPLE-44', subject: 'Gross receipts tax', due_on: '2027-01-14', assignee_name: ME.name, assigned_to_id: ME.id, answered: false },
  { kind: 'tax', id: 78, client_name: 'Rosa Demo', agency: 'irs', number: 'SAMPLE-20', subject: 'A question about wages', due_on: null, assignee_name: null, assigned_to_id: null, answered: false },
];

export class TaxPages {
  today = '2027-01-09';
  saved: { path: string; method: string; body: Json }[] = [];
  /** The firm's setting that holds its client emails. */
  emailsOnHold = true;
  /** Staff who can open Payroll's letters as well as Tax's. */
  payroll = true;
  tax = true;
  /** Who is signed in to the client's own page. */
  relationship = 'self';
  returns = RETURNS.map((item) => ({ ...item }));
  signed: Json | null = null;
  private online = false;

  async open(page: Page, path: string): Promise<void> {
    this.online = path.includes('portalHost=');
    await page.clock.setFixedTime(new Date(`${this.today}T02:00:00Z`));
    await page.route('**/api/v1/**', (route) => this.answer(route));
    await page.goto(path);
  }

  private async answer(route: Route): Promise<void> {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (request.method() !== 'GET') this.saved.push({ path, method: request.method(), body: (request.postDataJSON() ?? {}) as Json });
    if (path.startsWith('/tax_portal/') || path === '/public/tax_portal_branding') return this.portal(path, request.method(), json);
    if (path === '/auth/me') {
      if (this.online) return json({ user: { id: 5, email: 'rosa.demo@example.test', name: 'Rosa Demo', role: 'tax_client' }, roles: { tax_client: true, tax_client_links_count: 1 }, tax_portal_workspaces: [] });
      return json({
        user: {
          id: ME.id, email: 'joel@example.test', name: ME.name, role: this.payroll ? 'org_admin' : 'tax_only', organization_id: 1, organization_name: 'Example Firm', company_id: this.payroll ? 7 : null,
          company_name: 'Example Bakery', home_company_id: null, assigned_company_ids: this.payroll ? [7] : [], capabilities: this.payroll ? ['payroll_operations'] : [], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: this.tax, tax_workspace_active: this.tax },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Example Bakery', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/admin/agency_notices') {
      const companies = [{ id: 7, name: 'Example Bakery' }];
      return json({
        data: [], summary: { overdue_count: 0, due_soon_count: 0, open_count: 0, demo_open_count: 0 },
        meta: { eligible_companies: companies, filter_companies: companies, filter_assignees: [], total_count: 0, page: 1, per_page: 50 },
      });
    }
    if (path.startsWith('/tax_practice/')) return this.staff(path.replace('/tax_practice', ''), url.searchParams, json);
    return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
  }

  private staff(path: string, params: URLSearchParams, json: (body: unknown, status?: number) => Promise<void>): Promise<void> {
    if (path === '/context') return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: ME.id, grant_id: 4, tax_role: 'admin', client_portal_active: true, public_intake_active: true });
    if (path === '/staff_members') return json({ staff_members: [{ ...ME, tax_role: 'admin' }, { ...TINA, tax_role: 'admin' }] });
    if (path === '/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/workflow_stages') return json({ workflow_stages: STAGES });
    if (path === '/portal_share_requests' || path === '/share_requests') return json({ share_requests: [] });
    if (path === '/home') {
      return json({
        today: this.today,
        counts: { total: 6, open: 6, late: 1, mine: 5, waiting_for_my_review: 0, due_soon: 1, due_thirty_days: 2, nobody: 0, unpaid: 1 },
        stages: [{ stage_id: 5, name: 'Ready to Sign', kind: 'sign', count: 1 }, { stage_id: 6, name: 'Filing', kind: 'file', count: 0 }, { stage_id: 7, name: 'Ready for Pickup', kind: 'pickup', count: 1 }],
        next_up: { total: 3, skipped: 0, items: [this.returns[1], this.returns[4], this.returns[3]].map((item) => ({ reason: 'own', new_paper: false, return: item })) },
        tasks: [],
      });
    }
    if (path === '/clients') {
      const wanted = (params.get('q') ?? '').toLowerCase();
      const found = CLIENTS.filter((item) => String(item.display_name).toLowerCase().includes(wanted)).map((item) => {
        const latest = this.returns.find((entry) => entry.tax_client_id === item.id);
        return { ...item, latest_return: latest ? { id: latest.id, tax_year: latest.tax_year, return_type: latest.return_type, due_on: latest.due_on, late: latest.late, stage: latest.stage } : null };
      });
      return json({ clients: found, meta: { page: 1, per_page: 50, total: found.length } });
    }
    const one = /^\/clients\/(\d+)(\/.+)?$/.exec(path);
    if (one) {
      if (one[2] === '/portal_access') {
        const link = {
          tax_client_id: 1, notification_preference: 'email', authority_document_id: null, tax_return_consent_id: null, authorization_notes: null, user_id: 5, invited_by_id: 3, invited_at: '2026-12-10T00:00:00Z',
          invite_expires_at: null, invite_expired: false, accepted_at: '2026-12-11T00:00:00Z', revoked_at: null, revoked_by_id: null, revocation_reason: null, status: 'active',
        };
        return json({
          links: [{ ...link, id: 11, relationship: 'self', authorization_basis: 'self', invited_email: 'rosa.demo@example.test' },
            { ...link, id: 12, relationship: 'spouse', authorization_basis: 'joint_return_spouse', invited_email: 'tomas.demo@example.test' }],
          email_hold: { held: this.emailsOnHold, released: !this.emailsOnHold, reason: this.emailsOnHold ? 'not_listed' : 'released' },
        });
      }
      if (one[2]?.includes('share_requests')) return json({ share_requests: [] });
      if (one[2]) return json({ consents: [], returns: this.returns.filter((item) => item.tax_client_id === Number(one[1])), meta: { per_page: 100, next_after_id: null, page: 1, total: 1 } });
      return json({ client: { ...DETAIL, ...CLIENTS[Number(one[1]) - 1] } });
    }
    if (path === '/letters') {
      const tab = params.get('tab') ?? 'to_answer';
      const rows = tab === 'answered' ? [] : tab === 'mine' ? LETTERS.filter((item) => item.assigned_to_id === ME.id) : LETTERS;
      return json({ letters: rows, counts: { to_answer: 2, mine: 1, answered: 0 }, meta: { today: this.today, after: null, can_open_payroll: this.payroll, can_log_payroll: this.payroll } });
    }
    if (path === '/daily_tasks') return json({ daily_tasks: [], meta: { from: this.today, to: this.today, scope: 'firm', today: this.today }, statuses: [], done_statuses: [], priorities: [] });
    if (path === '/operation_templates') return json({ operation_templates: [], active_categories: ['general'], recurrences: ['monthly'] });
    if (path === '/operation_assignments') return json({ operation_assignments: [], meta: { page: 1, per_page: 200, total: 0 } });
    if (path === '/transmittals') return json({ transmittals: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === `/intake_submissions/${INTAKE_ID}`) {
      return json({
        submission: {
          id: INTAKE_ID, status: 'pending_review', source: 'public_intake', first_name: 'Sample', last_name: 'Visitor', email: 'sample.visitor@example.test', tax_year: 2026, submitted_at: '2027-01-08T01:00:00Z',
          matched_tax_client: null, tax_client_id: null, tax_return_id: null, upload_files_count: 0, upload_bytes_total: 0, upload_open: false, reviewed_at: null, reviewed_by_id: null, documents: [],
          answers: { first_name: 'Sample', last_name: 'Visitor', email: 'sample.visitor@example.test', phone: '671-555-0190', filing_status: 'single', tax_year: 2026 },
        },
      });
    }
    if (path === '/returns/start') return json({ return: { ...this.returns[1], id: 79 }, client: CLIENTS[0], document_requests: [], repeated: false }, 201);
    if (path === '/returns') {
      const within = (item: Json, days: number) => typeof item.due_on === 'string' && !item.filed_at && item.due_on >= this.today
        && Date.parse(item.due_on) - Date.parse(this.today) <= days * 86_400_000;
      const due = params.get('due');
      const wanted = this.returns.filter((item) => !params.get('tax_client_id') || item.tax_client_id === Number(params.get('tax_client_id')))
        .filter((item) => (due === 'late' ? item.late : due === 'month' ? within(item, 30) : due === 'three_weeks' ? within(item, 21) : due === 'week' ? within(item, 7) : true));
      const count = (test: (item: Json) => boolean) => this.returns.filter(test).length;
      return json({
        returns: wanted,
        meta: {
          page: 1, per_page: 50, total: wanted.length,
          counts: {
            open: this.returns.length, finished: 0, late: count((item) => Boolean(item.late)), due_three_weeks: count((item) => within(item, 21)), due_thirty_days: count((item) => within(item, 30)),
            mine: this.returns.length, to_review: 0, nobody: 0, unpaid: 1, by_stage: STAGES.map((entry) => ({ stage_id: entry.id, count: count((item) => item.stage === entry) })).filter((entry) => entry.count > 0),
          },
        },
      });
    }
    return json({ data: [], meta: {} });
  }

  private portal(path: string, method: string, json: (body: unknown, status?: number) => Promise<void>): Promise<void> {
    const viewOnly = this.relationship !== 'self' && this.relationship !== 'spouse';
    const link = {
      id: 11, organization_id: 1, organization_name: 'Example Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`, tax_client_id: 1, relationship: this.relationship,
      authorization_basis: this.relationship === 'self' ? 'self' : viewOnly ? 'form_8821' : 'joint_return_spouse', notification_preference: 'email', accepted_at: '2026-12-11T00:00:00Z',
    };
    const row = { status: 'active', invited_at: '2026-12-10T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-11T00:00:00Z', revoked_at: null, access: 'now' };
    if (path === '/public/tax_portal_branding') return json({ name: 'Example Firm', portal_host_label: 'sample-firm' });
    if (path === '/tax_portal/context') {
      return json({
        user: { id: 5, email: 'rosa.demo@example.test', name: 'Rosa Demo', role: 'tax_client' }, organization: { id: 1, name: 'Example Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}` },
        active_link: link, links: [link],
      });
    }
    if (path === '/tax_portal/returns') return json({ returns: [clientReturn()] });
    if (path === '/tax_portal/returns/71') return json({ return: clientReturn() });
    if (path === '/tax_portal/returns/71/documents') return json({ documents: [], meta: { truncated: false } });
    if (path === '/tax_portal/preferences') {
      return json({ preferences: { link_id: 11, notification_preference: 'email', options: ['email', 'action_needed', 'none'], editable: !viewOnly, emails_on_hold: this.emailsOnHold } });
    }
    if (path.startsWith('/tax_portal/consents') && method === 'POST') {
      this.signed = this.saved.at(-1)?.body ?? null;
      return json({ consent: this.consent() }, 201);
    }
    if (path === '/tax_portal/consents/32') return json({ consent: this.consent() });
    if (path === '/tax_portal/consents') {
      return json({
        consents: this.signed ? [this.consent()] : [],
        consent_forms: [
          { id: 'portal_third_party_access', purpose_key: 'portal_third_party_access', consent_kind: 'disclosure', title: 'Consent to share', disclosure_version: '2027.1', template_sha256: 'a'.repeat(64), default_expiry_days: 365, scope: 'client_or_year', recipient_required: true, preview_text: CONSENT_TEXT, can_sign: this.relationship === 'self' },
          { id: 'advisory_cross_service', purpose_key: 'advisory_cross_service', consent_kind: 'use', title: 'Consent to use', disclosure_version: '2027.1', template_sha256: 'b'.repeat(64), default_expiry_days: 365, scope: 'client', recipient_required: false, preview_text: CONSENT_TEXT, can_sign: this.relationship === 'self' },
        ],
      });
    }
    if (path === '/tax_portal/account_links') {
      const self = { ...row, id: 11, relationship: 'self', authorization_basis: 'self', email: 'r***a@example.test', current: this.relationship === 'self', can_revoke: false };
      const mine = { ...row, id: 11, relationship: this.relationship, authorization_basis: link.authorization_basis, email: 't***s@example.test', current: true, can_revoke: false };
      const helper = { ...row, id: 14, relationship: 'authorized_representative', authorization_basis: 'form_2848_poa', email: 'h***r@example.test', current: false, can_revoke: true };
      const gone = { ...helper, id: 15, email: 'o***d@example.test', access: 'ended', status: 'revoked', revoked_at: '2026-12-20T00:00:00Z', can_revoke: false };
      const lapsed = { ...helper, id: 16, relationship: 'parent', authorization_basis: 'sec_7216_disclosure_consent', email: 'l***d@example.test', access: 'ended' };
      const invited = { ...helper, id: 17, relationship: 'parent', authorization_basis: 'form_8821', email: 'n***w@example.test', access: 'waiting', status: 'invited', accepted_at: null, invite_expires_at: '2027-01-20T00:00:00Z' };
      const ranOut = { ...invited, id: 18, email: 'l***e@example.test', access: 'expired', invite_expires_at: '2027-01-02T00:00:00Z' };
      return json(this.relationship === 'self' ? { can_manage_links: true, links: [self, helper, gone, lapsed, invited, ranOut], share_requests: [] } : { can_manage_links: false, links: [mine], share_requests: [] });
    }
    return json({ error: 'Not found' }, 404);
  }

  private consent(): Json {
    return {
      id: 32, purpose_key: 'portal_third_party_access', consent_kind: 'disclosure', status: 'active', tax_year: null, tax_return_id: null, recipient_name: String(this.signed?.recipient_name ?? 'Tomas Demo'),
      granted_at: '2027-01-09T02:00:00Z', expires_at: '2028-01-09T02:00:00Z', revoked_at: null, disclosure_version: '2027.1', disclosure_text: CONSENT_TEXT, disclosure_text_verified: true,
      signature_method: 'portal_esign', signer_name: 'Rosa Demo', signed_by_you: this.relationship === 'self', can_revoke: true,
    };
  }
}
