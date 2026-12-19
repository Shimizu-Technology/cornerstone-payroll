import api from '@/services/api';

export type AccountingTargetSystem = 'quickbooks' | 'other';

export interface AccountingHandoffMetrics {
  runs_logged: number;
  median_minutes: number | null;
  mean_minutes: number | null;
  total_minutes: number;
  total_hours: number;
  total_errors: number;
  /** Runs with at least one error. */
  runs_with_errors: number;
  /** Share of runs with at least one error, 0..1. */
  error_rate: number | null;
  errors_per_run: number | null;
}

export interface AccountingHandoffClientRow extends AccountingHandoffMetrics {
  company_id: number;
  company_name: string;
  demo: boolean;
}

export interface AccountingHandoffPayPeriod {
  id: number;
  start_date: string;
  end_date: string;
  pay_date: string;
  cycle: string;
}

export interface AccountingHandoffSession {
  id: number;
  company_id: number;
  company_name: string;
  demo: boolean;
  pay_period: AccountingHandoffPayPeriod | null;
  target_system: AccountingTargetSystem;
  target_system_label: string;
  minutes_spent: number;
  error_count: number;
  error_notes: string | null;
  /** Null when the recorder is no longer in the client's organization. */
  recorded_by_name: string | null;
  recorded_at: string;
}

export interface AccountingHandoffCompany {
  id: number;
  name: string;
  demo: boolean;
  can_log: boolean;
  has_measurements: boolean;
}

export interface AccountingHandoffActiveCompany {
  id: number;
  name: string;
  demo: boolean;
  can_log: boolean;
  pay_periods: AccountingHandoffPayPeriod[];
}

export interface AccountingHandoffSummaryResponse {
  summary: {
    live: AccountingHandoffMetrics;
    demo: AccountingHandoffMetrics | null;
    demo_runs_logged: number;
  };
  by_client: AccountingHandoffClientRow[];
  sessions: AccountingHandoffSession[];
  meta: {
    companies: AccountingHandoffCompany[];
    active_company: AccountingHandoffActiveCompany | null;
    filters: {
      company_id: number | null;
      target_system: AccountingTargetSystem | null;
      include_demo: boolean;
    };
    target_systems: { value: AccountingTargetSystem; label: string }[];
    recent_limit: number;
    as_of_chst: string;
    timezone: string;
  };
}

export interface AccountingHandoffFilters {
  company_id?: number | null;
  target_system?: AccountingTargetSystem | '';
  include_demo?: boolean;
  active_company_id?: number | null;
}

export interface LogAccountingHandoffInput {
  company_id: number;
  pay_period_id?: number | null;
  target_system: AccountingTargetSystem;
  minutes_spent: number;
  error_count: number;
  error_notes?: string;
}

export const accountingHandoffApi = {
  summary(filters: AccountingHandoffFilters = {}, signal?: AbortSignal) {
    const params: Record<string, string | number | boolean | undefined> = {};
    if (filters.company_id) params.company_id = filters.company_id;
    if (filters.target_system) params.target_system = filters.target_system;
    if (filters.include_demo) params.include_demo = true;
    if (filters.active_company_id) params.active_company_id = filters.active_company_id;
    return api.get<AccountingHandoffSummaryResponse>('/admin/accounting_handoff_measurements', params, { companyId: null, signal });
  },

  availability(signal?: AbortSignal) {
    return api.get<{ available: boolean }>('/admin/accounting_handoff_measurements/availability', undefined, { companyId: null, signal });
  },

  log(input: LogAccountingHandoffInput) {
    return api.post<{ data: { id: number; company_id: number } }>(
      '/admin/accounting_handoff_measurements',
      { measurement: input },
      { companyId: null },
    );
  },

  remove(id: number) {
    return api.delete<void>(`/admin/accounting_handoff_measurements/${id}`, { companyId: null });
  },
};
