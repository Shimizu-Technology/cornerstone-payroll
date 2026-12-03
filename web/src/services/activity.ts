import api from './api';

const NO_COMPANY = { companyId: null } as const;
const API_BASE_URL = import.meta.env.VITE_API_URL || 'http://localhost:3000/api/v1';

export type DeployVerdictStatus = 'safe' | 'caution' | 'not_safe';

export interface AireQuietHoursStatus {
  connected: boolean;
  active_source_count: number;
  in_quiet_hours: boolean;
  guam_hour: number;
  quiet_window_label: string;
  active_window_label: string;
  last_synced_at: string | null;
  note: string;
}

export interface DeployReadinessCounts {
  active_users_5m: number;
  active_users_15m: number;
  active_users_60m: number;
  other_active_users_15m: number;
  open_pay_runs: number;
  in_flight_pay_runs: number;
  in_flight_pay_run_companies?: number;
  dormant_pay_runs?: number;
  dormant_pay_run_companies?: number;
  running_jobs: number;
  queued_jobs: number;
  blocked_jobs: number;
  failed_jobs_24h: number;
  active_check_prints: number;
  pending_reviews: number;
}

export interface PayRunActivitySummary {
  active_window_minutes: number;
  draft_window_minutes: number;
  blocking_count: number;
  blocking_company_count: number;
  newest_blocking_activity_at: string | null;
  dormant_count: number;
  dormant_company_count: number;
  newest_dormant_activity_at: string | null;
}

export interface DeployReadinessVerdict {
  status: DeployVerdictStatus;
  safe_to_deploy: boolean;
  headline: string;
  summary: string;
  checked_at: string;
  guam_time: string;
  minutes_since_last_activity: number | null;
  presence_coverage_known: boolean;
  queue_available: boolean;
  excluded_current_user: boolean;
  only_current_user_active: boolean;
  blocking_reasons: string[];
  advisory_reasons: string[];
  quiet_signals: string[];
  pay_run_activity?: PayRunActivitySummary;
  aire: AireQuietHoursStatus;
  counts: DeployReadinessCounts;
}

export interface OnlineUserEntry {
  id: number;
  name: string;
  role: string;
  role_group: 'staff' | 'client';
  is_current_user: boolean;
  organization_name: string | null;
  company_id: number | null;
  company_name: string | null;
  area: string;
  area_label: string;
  pay_period_id: number | null;
  last_active_at: string;
  seconds_ago: number;
}

export interface OpenPayRunEntry {
  id: number;
  company_id: number;
  company_name: string;
  period_label: string;
  short_period_label: string | null;
  pay_date: string;
  status: 'draft' | 'calculated' | 'approved';
  cycle: string;
  run_purpose: string;
  last_touched_at: string | null;
  last_touched_by: string | null;
  recently_touched: boolean;
  active_check_print?: boolean;
  blocks_deploy: boolean;
}

export interface PendingReviewEntry {
  id: string;
  kind: string;
  kind_label: string;
  company_id: number;
  company_name: string;
  label: string;
  status: string;
  status_label: string;
  updated_at: string | null;
  by_name: string | null;
  href: string;
}

export interface BackgroundJobEntry {
  id: number;
  class_name: string;
  queue_name: string;
  state: 'running' | 'queued';
  at: string | null;
}

export interface MidFlightTaskEntry {
  id: string;
  kind: string;
  kind_label: string;
  company_name: string;
  label: string;
  status: string;
  started_at: string | null;
  by_name: string | null;
}

export interface WorkInProgressCounts {
  open_pay_runs: number;
  in_flight_pay_runs: number;
  dormant_pay_runs?: number;
  pending_reviews: number;
  active_check_prints: number;
  mid_flight_tasks: number;
}

export interface DailyActiveUsersPoint {
  date: string;
  label: string;
  staff: number;
  client: number;
  total: number;
}

export interface TopAreaEntry {
  area: string;
  label: string;
  visits: number;
  unique_users: number;
  staff_users: number;
  client_users: number;
}

export interface ActivityOverviewResponse {
  deploy_readiness: DeployReadinessVerdict | null;
  online_now: {
    counts: {
      last_5m: number;
      last_15m: number;
      last_60m: number;
      staff_15m: number;
      client_15m: number;
    };
    users: OnlineUserEntry[];
  };
  work_in_progress: {
    pay_runs: OpenPayRunEntry[];
    dormant_pay_runs?: OpenPayRunEntry[];
    pending_reviews: PendingReviewEntry[];
    background_jobs: {
      available: boolean;
      worker_online: boolean | null;
      running_count: number;
      queued_count: number;
      blocked_count: number;
      failed_24h_count: number;
      jobs: BackgroundJobEntry[];
    } | null;
    mid_flight_tasks: MidFlightTaskEntry[];
    counts: WorkInProgressCounts;
  };
  analytics: {
    days: number;
    daily_active_users: DailyActiveUsersPoint[];
    summary: {
      unique_staff: number;
      unique_clients: number;
      avg_daily_active: number;
      peak_day: { date: string; label: string; total: number } | null;
    };
    top_areas: TopAreaEntry[];
  };
  meta: {
    scope: 'platform' | 'organization';
    organization_name: string | null;
    generated_at: string;
    guam_time: string;
    windows_minutes: number[];
    analytics_days: number;
  };
}

export interface HeartbeatPayload {
  area: string;
  company_id: number | null;
  pay_period_id: number | null;
}

export const activityApi = {
  overview: (options?: { signal?: AbortSignal }) =>
    api.get<ActivityOverviewResponse>('/admin/activity', undefined, { ...NO_COMPANY, signal: options?.signal }),
  deployReadiness: (excludeSelf = true) =>
    api.get<DeployReadinessVerdict>('/admin/activity/deploy_readiness', { exclude_self: excludeSelf }, NO_COMPANY),
  heartbeat: (payload: HeartbeatPayload) =>
    api.post<void>('/activity/heartbeat', payload, { companyId: payload.company_id, notifyMaintenance: false }),
  deployReadinessEndpointUrl: () => `${API_BASE_URL.replace(/\/$/, '')}/admin/activity/deploy_readiness`,
};
