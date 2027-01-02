import api, { adminClientDocumentsApi, adminPortalThreadsApi, clientDocumentsApi, clientEmployeesApi, clientPortalThreadsApi, employeesApi } from './api';
import type { ClientDocument, ClientPortalMessage, EmployeeRaisePlan, FirmScheduleDates, PayrollIntakeDescriptor, PayrollIntakeProfile, PortalFileRequest } from './api';
import type { PaginationMeta } from '@/types';

export type ExtraHoursWorkweek = { index: number; start_date: string; end_date: string; label: string };
/** overtime_past_40_only: true when hours past 40 in a week are this client's only overtime for the period. */
export type ExtraHoursConfig = { mode: 'split' | 'workweek'; overtime_mode: string; workweeks: ExtraHoursWorkweek[]; overtime_past_40_only?: boolean };

export type SubmissionStatus = 'waiting_for_files' | 'submitted' | 'received' | 'in_review' | 'draft_ready' | 'approved' | 'changes_requested' | 'paid';
export type ChangeKind = 'extra_hours' | 'owner_pay' | 'paid_leave' | 'new_hire' | 'wage_change' | 'deduction' | 'direct_deposit_addition';
export type ChangeRow = {
  kind: ChangeKind;
  label?: string;
  help_text?: string;
  required?: boolean;
  allow_none?: boolean;
  standing_change_id?: number;
  skipped?: boolean;
  /** An every-payday entry the client will send later. */
  later?: boolean;
  contractor?: boolean;
  employee_wage_rate_id?: number;
  rate_source?: 'regular';
  wage_rate_label?: string;
  wage_rate?: string;
  /** Sent only: the hourly rate the form showed. The server refuses the row if its own rate differs, and never stores this. */
  shown_rate?: string;
  availability_error?: string;
  last_period_amount?: string;
  employee_id?: number;
  employee_name?: string;
  employee_ids?: number[];
  employee_names?: string[];
  hours?: string;
  regular_hours?: string;
  overtime_hours?: string;
  workweek?: number;
  workweek_start_date?: string;
  workweek_end_date?: string;
  hours_mode?: 'split' | 'workweek' | 'straight_time';
  amount?: string;
  basis?: 'total' | 'each';
  name?: string;
  starting_wage?: string;
  new_wage?: string;
  wage_unit?: 'hourly' | 'salary';
  /** What a raise's amount is for, as the client saw it. Missing on ones sent before the form kept it. */
  wage_per?: RaisePer;
  start_date?: string;
  effective_date?: string;
  deduction_action?: 'start' | 'continue' | 'stop';
  description?: string;
  note?: string;
  /** A raise on the latest files, once the firm has decided it. */
  answer?: { status: 'approved' | 'declined' | 'set_up'; starts_on?: string | null; reason?: string | null };
};
export type SubmissionDocumentRole = 'revel_payroll' | 'changes_workbook' | 'attachment' | (string & {});
export type SubmissionDocument = { role: SubmissionDocumentRole; file_name: string; file_size: number; sha256?: string; document?: ClientDocument | null };
export type SubmissionRevision = {
  id: number; revision: number; current: boolean; superseded: boolean;
  submitted_at: string; submitted_by_name?: string | null;
  acknowledged_at?: string | null; acknowledged_by_name?: string | null;
  imported_at?: string | null;
  imports?: { id: number; pay_period_id: number; status: string; source_route?: 'portal' | 'pay_run'; staff_workbook?: { document_id: number; filename: string; sha256: string; attached_by_name: string; attached_at: string } | null }[];
  workbook_choice?: 'attach' | 'link' | 'none' | null;
  no_changes: boolean; notes?: string | null; changes_link_url?: string | null;
  changes: ChangeRow[]; documents: SubmissionDocument[];
};
export type SubmissionDraft = {
  id: number; revision: number; current: boolean; superseded: boolean; posted: boolean;
  posted_at?: string | null; posted_by_name?: string | null; created_by_name?: string | null; note?: string | null;
  paycheck_document?: ClientDocument | null; direct_deposit_document?: ClientDocument | null;
};
export type SubmissionHistoryEvent = {
  id: number; event: string; from_status: SubmissionStatus; to_status: SubmissionStatus; to_status_label: string;
  actor_name: string; actor_audience: 'client' | 'staff'; note?: string | null; submission_id?: number | null; draft_id?: number | null; created_at: string;
};
export type StillNeeded = { standing_change_id: number; kind: ChangeKind; employee_name: string; text: string };
export type PeriodSummary = {
  ref: string; id: number | null; start_date: string; end_date: string; label: string; pay_date: string | null;
  accepts_files?: boolean; status: SubmissionStatus; status_label: string; open_for_files: boolean; opens_on: string;
  current_revision: number | null; last_submitted_at: string | null; status_changed_at: string | null;
  review_pay_period_id?: number | null;
  client_payroll_status?: string;
  /** Client answers only: the one status every screen shows, and whether the pay date is only expected. */
  client_state?: string; pay_date_expected?: boolean;
  pay_period_link_error?: string;
  pay_period_id?: number | null; source?: 'pay_period' | 'schedule'; unread?: boolean; latest_client_event_id?: number;
  firm_schedule?: FirmScheduleDates;
  /** Staff answers only: raises still to approve or decline. Missing when the client asked for none. */
  raises_waiting?: number;
  /** Client answers only: entries they said they'd send later and haven't yet. */
  still_needed?: StillNeeded[];
};
/** A deduction or direct deposit change staff set up on the person's page. */
export type HandChange = Pick<ChangeRow, 'employee_id' | 'employee_name' | 'deduction_action' | 'description' | 'amount' | 'note'> & { kind: 'deduction' | 'direct_deposit_addition'; key: string; label: string; done: boolean; done_by?: string | null; done_at?: string | null };
/** One raise the client asked for: where it stands and, while it waits, what approving it would do. */
export type ClientRaise = {
  key: string; employee_id: number; employee_name?: string; state: 'waiting' | 'approved' | 'declined' | 'set_up' | 'already_paid' | 'gone';
  new_pay: string; per?: RaisePer; requested_on: string; note?: string;
  starts_on?: string; raise_plan?: EmployeeRaisePlan; warnings?: { code: string; key: string; message: string }[]; lower?: boolean;
  /** Why it can't be approved as it stands. other_change: another request for this person comes first. */
  refusal?: string; other_change?: boolean;
  /** Their pay was already changed on their own page, so staff can say this one is done. */
  can_mark_set_up?: boolean;
  /** What staff approved from an earlier send that the client has since changed. */
  approved_before?: { new_pay: string; starts_on?: string };
  decided_by?: string; decided_at?: string; reason?: string; jobs?: { id: number; label: string; from_cents: number; to_cents: number; starts_on: string }[];
};
export type ClientRaises = {
  rows: ClientRaise[]; waiting: number; can_decide: boolean;
  /** Who can decide, for staff who can't: up to three names, and whether there are more. */
  deciders?: { names: string[]; more: boolean };
  /** Approved, then taken off the list by the client. Their pay stays as approved. */
  removed: { employee_id: number; employee_name: string; new_pay: string; per?: RaisePer; starts_on?: string }[];
  results?: { employee_id: number; key: string; ok: boolean; message: string }[];
};
export type RaiseChoice = { employee_id: number; key: string; starts_on?: string; seen_warnings: string[]; raise_plan_revision?: string; raise_job_ids: number[] };
export type PeriodAction = 'submit' | 'approve' | 'request_changes' | 'message' | 'acknowledge' | 'start_review' | 'post_draft' | 'save_draft' | 'mark_paid';
export type PeriodDetail = PeriodSummary & {
  schedule_note: string; thread_id: number | null; allowed_actions: PeriodAction[]; file_requests?: PortalFileRequest[];
  intake_descriptor?: PayrollIntakeDescriptor | null;
  extra_hours_config?: ExtraHoursConfig;
  standing_changes?: ChangeRow[];
  /** Staff answers only. */
  hand_changes?: HandChange[];
  submissions: SubmissionRevision[]; drafts: SubmissionDraft[]; history: SubmissionHistoryEvent[];
};
export type RaisePer = 'hour' | 'year' | 'payday' | 'flat_fee';
/** What someone is paid now; null when their pay is set each payday. Only sent to a login that may see pay. */
export type PayNow = { amount: string; unit: 'hourly' | 'salary'; per: RaisePer };
export type PickerEmployee = { id: number; name: string; first_name?: string; pay_now?: PayNow | null; variable_salary?: boolean; hourly?: boolean; contractor?: boolean; regular_extra_hours_rate?: string; wage_rates?: { id: number; label: string; rate: string | number | null }[] };
type Detail = { data: PeriodDetail };
/** matches: null when the report's dates couldn't be read. */
export type HoursReportCheck = { start_date: string | null; end_date: string | null; matches: boolean | null };

const encode = (ref: string): string => encodeURIComponent(ref);
type EmployeeRow = { id: number; first_name: string; last_name: string; employment_type?: string; salary_type?: string; contractor_pay_type?: string; regular_extra_hours_rate?: string; raise_pay_now?: PayNow | null; wage_rates?: { id?: number; label: string; rate: string | number | null }[] };
type EmployeePage = { data: EmployeeRow[]; meta: PaginationMeta };
const EMPLOYEE_PAGE_SIZE = 200;
const MAX_EMPLOYEE_PAGES = 50;

// Every active employee, page by page, so a large company's later employees
// can still be chosen in a change row.
/** People in the order their names read on screen, first name first. */
export const byShownName = (a: { name: string }, b: { name: string }): number => a.name.localeCompare(b.name, 'en', { sensitivity: 'base' });

export async function loadAllEmployees(fetchPage: (page: number) => Promise<EmployeePage>): Promise<PickerEmployee[]> {
  const rows: EmployeeRow[] = [];
  for (let page = 1; page <= MAX_EMPLOYEE_PAGES; page += 1) {
    const response = await fetchPage(page);
    rows.push(...response.data);
    if (!response.data.length || page >= (response.meta?.total_pages ?? page)) break;
  }
  const seen = new Set<number>();
  // Names are shown first name first, so the list is in that order too.
  return rows.filter(row => !seen.has(row.id) && seen.add(row.id))
    .map(row => ({ id: row.id, name: `${row.first_name} ${row.last_name}`.trim(), first_name: row.first_name, regular_extra_hours_rate: row.regular_extra_hours_rate, ...(row.raise_pay_now === undefined ? {} : { pay_now: row.raise_pay_now }), wage_rates: row.wage_rates?.filter((rate): rate is { id: number; label: string; rate: string | number | null } => rate.id != null), ...(row.employment_type ? { variable_salary: row.employment_type === 'salary' && row.salary_type === 'variable', hourly: row.employment_type === 'hourly' || (row.employment_type === 'contractor' && row.contractor_pay_type === 'hourly'), contractor: row.employment_type === 'contractor' } : {}) }))
    .sort(byShownName);
}

/** Whether the signed-in client login is emailed before files are due, and how many days before. */
export interface FilesDueEmail { on: boolean; days_before_due: number | null }
interface PeriodListMeta { derives_from_schedule: boolean; files_due_email?: FilesDueEmail }

type SharedPeriodApi = {
  list: () => Promise<{ data: PeriodSummary[]; meta: PeriodListMeta }>;
  get: (ref: string) => Promise<Detail>;
  message: (ref: string, data: { body?: string; document_ids?: number[]; idempotency_key: string }) => Promise<{ data: ClientPortalMessage; thread_id: number }>;
};

function sharedApi(base: '/client' | '/admin'): SharedPeriodApi {
  const root = `${base}/payroll_submission_periods`;
  return {
    list: () => api.get<{ data: PeriodSummary[]; meta: PeriodListMeta }>(root),
    get: (ref: string) => api.get<Detail>(`${root}/${encode(ref)}`),
    message: (ref: string, data: { body?: string; document_ids?: number[]; idempotency_key: string }) =>
      api.post<{ data: ClientPortalMessage; thread_id: number }>(`${root}/${encode(ref)}/messages`, data),
  };
}

export interface ClientLoanDeduction {
  employee_id: number;
  employee_name: string;
  /** The loan's own installment; null when none is set on the loan. */
  amount: string | null;
  schedule: 'every_payday' | 'second_payday_of_month';
  /** What's left, as the Installment Loans report shows it. */
  left: string;
}

export const clientPayrollSubmissionsApi = {
  ...sharedApi('/client'),
  intakeProfile: (on?: string) => {
    const query = on ? `?on=${encodeURIComponent(on)}` : '';
    return api.get<PayrollIntakeProfile>(`/client/intake_profile${query}`);
  },
  /** Who has a loan taken out of pay: installment, how often and what's left, never what the loan is for. Refused for a view-only login. */
  loans: () => api.get<{ data: ClientLoanDeduction[] }>('/client/employee_loans').then(response => response.data),
  submit: (ref: string, form: FormData) => api.postForm<Detail & { outcome: 'created' | 'replayed' | 'duplicate'; notices?: string[] }>(`/client/payroll_submission_periods/${encode(ref)}/submissions`, form),
  /** Fill in one entry the client said they'd send later. Files and other answers stay as sent. */
  answerLater: (ref: string, data: { answer: Omit<ChangeRow, 'kind'>; based_on_revision: number; idempotency_key: string }) =>
    api.post<Detail & { outcome: 'created' | 'replayed' }>(`/client/payroll_submission_periods/${encode(ref)}/answer_later`, data),
  /** The dates printed in an hours report the client chose, read before sending. Nothing is saved. */
  checkHoursReport: (ref: string, file: File) => {
    const form = new FormData();
    form.append('revel_payroll', file);
    return api.postForm<{ data: HoursReportCheck }>(`/client/payroll_submission_periods/${encode(ref)}/check_hours_report`, form);
  },
  downloadTemplate: (ref: string, format: 'xlsx' | 'csv') =>
    api.getBlobWithParams(`/client/payroll_submission_periods/${encode(ref)}/template`, { file_format: format }),
  decide: (ref: string, data: { decision: 'approve' | 'request_changes'; draft_id: number; note?: string }) =>
    api.post<Detail>(`/client/payroll_submission_periods/${encode(ref)}/decision`, data),
  threads: clientPortalThreadsApi,
  documents: clientDocumentsApi,
  employees: (ratesOn?: string): Promise<PickerEmployee[]> =>
    loadAllEmployees(page => clientEmployeesApi.list({ status: 'active', per_page: EMPLOYEE_PAGE_SIZE, sort_by: 'name', page, ...(ratesOn ? { rates_on: ratesOn } : {}) })),
};

export const adminPayrollSubmissionsApi = {
  ...sharedApi('/admin'),
  acknowledge: (ref: string, submissionId: number) => api.post<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/acknowledge`, { submission_id: submissionId }),
  startPayroll: (ref: string, confirmedPayDate?: string) =>
    api.post<Detail & { pay_period_id: number; created: boolean }>(`/admin/payroll_submission_periods/${encode(ref)}/start_payroll`, confirmedPayDate ? { confirmed_pay_date: confirmedPayDate } : {}),
  startReview: (ref: string) => api.post<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/start_review`),
  markPaid: (ref: string, note?: string) => api.post<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/mark_paid`, { note }),
  createDraft: (ref: string, form: FormData) => api.postForm<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/drafts`, form),
  postDraft: (ref: string, draftId: number) => api.post<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/drafts/${draftId}/post`),
  markChange: (ref: string, key: string, done: boolean) => api.post<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/mark_change`, { key, done }),
  // startsOn: other start dates staff are trying, by employee id.
  raises: (ref: string, startsOn: Record<number, string> = {}) => {
    const query = new URLSearchParams(Object.entries(startsOn).map(([id, date]) => [`starts_on[${id}]`, date])).toString();
    return api.get<{ data: ClientRaises }>(`/admin/payroll_submission_periods/${encode(ref)}/raises${query ? `?${query}` : ''}`);
  },
  approveRaises: (ref: string, raises: RaiseChoice[]) => api.post<{ data: ClientRaises }>(`/admin/payroll_submission_periods/${encode(ref)}/approve_raises`, { raises }),
  declineRaise: (ref: string, raise: { employee_id: number; key: string; reason: string }) =>
    api.post<{ data: ClientRaises }>(`/admin/payroll_submission_periods/${encode(ref)}/decline_raise`, raise),
  setUpRaise: (ref: string, raise: { employee_id: number; key: string; done: boolean }) =>
    api.post<{ data: ClientRaises }>(`/admin/payroll_submission_periods/${encode(ref)}/set_up_raise`, raise),
  // C-01 per-period Files due / Approve by overrides; an empty string returns to the computed date.
  firmDeadlines: (ref: string, dates: { files_due_on: string; approval_due_on: string }) =>
    api.patch<Detail>(`/admin/payroll_submission_periods/${encode(ref)}/firm_deadlines`, dates),
  // Only after the page was shown in the foreground, through the latest client update it displayed.
  seen: (ref: string, displayedEventId: number) =>
    api.post<void>(`/admin/payroll_submission_periods/${encode(ref)}/seen`, { foreground: true, displayed_event_id: displayedEventId }, { notifyMaintenance: false }),
  threads: adminPortalThreadsApi,
  documents: adminClientDocumentsApi,
  employees: (ratesOn?: string): Promise<PickerEmployee[]> =>
    loadAllEmployees(page => employeesApi.list({ status: 'active', per_page: EMPLOYEE_PAGE_SIZE, sort_by: 'name', page, ...(ratesOn ? { rates_on: ratesOn } : {}) })),
};

export type PayrollSubmissionsApi = typeof clientPayrollSubmissionsApi | typeof adminPayrollSubmissionsApi;

export const STATUS_STEPS: { status: SubmissionStatus; label: string }[] = [
  { status: 'waiting_for_files', label: 'Waiting for files' },
  { status: 'received', label: 'Received' },
  { status: 'in_review', label: 'In review' },
  { status: 'draft_ready', label: 'Draft ready' },
  { status: 'approved', label: 'Approved' },
  { status: 'paid', label: 'Paid' },
];

// The words for each kind of change. The server writes the same ones on what was
// sent and on staff's review (api/app/services/payroll_submissions/change_rows.rb).
const CHANGE_KINDS: { kind: ChangeKind; label: string; hint: string }[] = [
  { kind: 'paid_leave', label: 'Vacation or time off', hint: 'Hours to pay for time off' },
  { kind: 'extra_hours', label: 'Hours not in your files', hint: 'For someone who worked but isn’t in your files, or hours the files missed' },
  { kind: 'new_hire', label: 'New hire', hint: 'Name, starting wage, and any hours they worked this payday' },
  { kind: 'deduction', label: 'Deduction or insurance', hint: 'Start, keep going or stop a deduction or insurance' },
  { kind: 'direct_deposit_addition', label: 'Switch to direct deposit', hint: 'For someone who gets a paper check now. Send bank details on the signed form, not here.' },
  { kind: 'owner_pay', label: 'Owner pay', hint: 'Each person’s pay for this period' },
  { kind: 'wage_change', label: 'Raise', hint: 'New pay for someone who already works here' },
];

const REVEL_HOURS = { label: 'Hours not in the Revel report', hint: 'For someone who worked but isn’t in Revel, or hours Revel missed' };

/** The kinds of change a client can list, in the order their buttons show, worded for the files they send. */
export function changeKinds(sourceType?: string | null): typeof CHANGE_KINDS {
  return sourceType === 'mosa_revel' ? CHANGE_KINDS.map(kind => kind.kind === 'extra_hours' ? { ...kind, ...REVEL_HOURS } : kind) : CHANGE_KINDS;
}
