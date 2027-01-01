import api from './api';

/**
 * Pay stub requests and links (#880). Every shape here is blind: names, pay
 * dates and delivery counts, never an amount, a PDF, a link or an address.
 */
export interface StatementRequest {
  id: string;
  employee_id: string;
  full_name: string;
  source: 'kiosk';
  /** What the time clock told the worker they'd get. */
  asked_for?: 'latest';
  status: 'open' | 'fulfilled' | 'dismissed';
  requested_at: string;
  resolved_at: string | null;
}

export interface StatementWorker {
  employee_id: string;
  full_name: string;
  /** Whether the worker's record has an email; the address itself is never sent. */
  email_on_file: boolean;
  open_request_id: string | null;
}

export interface StatementLimits {
  link_hours: number;
  uses_per_link: number;
  sends_per_worker_per_day: number;
  sends_per_statement_per_day: number;
}

export interface StatementsHelp {
  /** "company" for staff; "review_groups" for a time supervisor. */
  scope: 'company' | 'review_groups';
  review_groups_assigned: boolean;
  open_request_count: number;
  requests: StatementRequest[];
  workers: StatementWorker[];
  limits: StatementLimits;
}

export interface SendableStatement {
  id: string;
  pay_date: string;
  period_start: string | null;
  period_end: string | null;
  sent_today: number;
  sent_total: number;
  can_send: boolean;
}

export interface StatementLinkSummary {
  id: string;
  statement_id: string;
  pay_date: string;
  period_start: string | null;
  period_end: string | null;
  origin: 'self' | 'staff' | 'supervisor';
  email_status: 'pending' | 'sent' | 'captured' | 'failed' | 'suppressed';
  state: 'active' | 'pending' | 'failed' | 'revoked' | 'expired' | 'used_up';
  sent_at: string | null;
  expires_at: string;
  max_uses: number;
  uses_left: number;
}

export interface WorkerStatements {
  worker: StatementWorker;
  sends_left_today: number;
  statements: SendableStatement[];
  recent_links: StatementLinkSummary[];
}

export interface StatementSendResult {
  link: StatementLinkSummary;
  request?: StatementRequest;
}

export type StatementsApi = ReturnType<typeof createStatementsApi>;

/** Staff use `/admin/timekeeping_statements`; a time supervisor uses `/supervisor/statements`. */
export function createStatementsApi(base: string) {
  return {
    getHelp: () => api.get<StatementsHelp>(base),
    getWorker: (employeeId: string) => api.get<WorkerStatements>(`${base}/workers/${encodeURIComponent(employeeId)}`),
    send: (employeeId: string, params: { statementId?: string; requestId?: string }) =>
      api.post<StatementSendResult>(`${base}/workers/${encodeURIComponent(employeeId)}/deliver`, {
        ...(params.statementId ? { statement_id: params.statementId } : {}),
        ...(params.requestId ? { request_id: params.requestId } : {}),
      }),
    dismiss: (requestId: string, reason: string) =>
      api.post<{ request: StatementRequest }>(`${base}/requests/${encodeURIComponent(requestId)}/dismiss`, { reason }),
    /** Turns off an active emailed link at once; the answer is the same blind link summary. */
    revoke: (linkId: string, reason: string) =>
      api.post<{ link: StatementLinkSummary }>(`${base}/links/${encodeURIComponent(linkId)}/revoke`, { reason }),
  };
}

export const staffStatementsApi = createStatementsApi('/admin/timekeeping_statements');
export const supervisorStatementsApi = createStatementsApi('/supervisor/statements');
