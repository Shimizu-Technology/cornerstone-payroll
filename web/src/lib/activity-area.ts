import { resolveRouteTemplate } from './analytics-routes';

export interface ResolvedActivityArea {
  area: string;
  payPeriodId: number | null;
}

const TEMPLATE_TO_AREA: Record<string, string> = {
  '/app': 'dashboard',
  '/app/client-inbox': 'client_inbox',
  '/app/notifications': 'account_settings',
  '/app/account-security': 'account_settings',
  '/app/aire-account-connection': 'time_tracking',
  '/app/time-account-connection': 'time_tracking',
  '/app/aire-history-approval': 'time_tracking',
  '/app/sign-in-as': 'client_settings',
  '/support-access': 'account_settings',
  '/give-coworker-access': 'team_access',
  '/team-access': 'team_access',
  '/client/team-access': 'team_access',
  '/messages': 'client_messages',
  '/payroll-files': 'payroll_submissions',
  '/payroll-files/:ref': 'payroll_submissions',
  '/employees': 'employees',
  '/employees/contact-details': 'contact_details',
  '/contact-details': 'contact_details',
  '/employees/new': 'employees',
  '/employees/:id': 'employee_detail',
  '/departments': 'departments',
  '/pay-periods': 'pay_runs',
  '/pay-periods/:id': 'pay_run_detail',
  '/pay-periods/:id/form-500': 'pay_run_detail',
  '/payroll/run': 'pay_runs',
  '/companies/:companyId/operating-profile': 'client_settings',
  '/companies/:companyId/employee-app': 'employee_app',
  '/companies/:companyId/employee-app/rollout': 'employee_app',
  '/companies/:companyId/employee-app/status': 'employee_app',
  '/companies/:companyId/employee-app/switch': 'employee_app',
  '/companies/:companyId/messages': 'client_messages',
  '/companies/:companyId/documents': 'client_documents',
  '/companies/:companyId/change-requests': 'change_requests',
  '/companies/:companyId/payroll-files': 'payroll_submissions',
  '/companies/:companyId/client-documents': 'client_documents',
  '/companies/:companyId/client-messages': 'client_messages',
  '/companies/:companyId/payroll-submissions': 'payroll_submissions',
  '/companies/:companyId/payroll-submissions/:ref': 'payroll_submissions',
  '/companies/:companyId/contact-changes-to-confirm': 'contact_details',
  '/companies/:companyId/client-change-requests': 'change_requests',
  '/companies/:companyId/verifications': 'verifications',
  '/companies/:companyId/employees': 'employees',
  '/companies/:companyId/employees/contact-details': 'contact_details',
  '/companies/:companyId/employees/new': 'employees',
  '/companies/:companyId/employees/:id/edit': 'employee_detail',
  '/companies/:companyId/employees/:id': 'employee_detail',
  '/companies/:companyId/employees/:id/:tab': 'employee_detail',
  '/companies/:companyId/pay-runs': 'pay_runs',
  '/companies/:companyId/pay-runs/imported/:id': 'pay_runs',
  '/companies/:companyId/pay-runs/:id': 'pay_run_detail',
  '/companies/:companyId/pay-runs/:id/:tab': 'pay_run_detail',
  '/companies/:companyId/pay-runs/:id/payroll-items/:payrollItemId': 'payroll_item_detail',
  '/companies/:companyId/prior-provider-history': 'historical_payroll',
  '/companies/:companyId/payroll-go-live': 'payroll_go_live',
  '/companies/:companyId/payroll-fields': 'payroll_fields',
  '/companies/:companyId/year-end': 'year_end',
  '/historical-payroll': 'historical_payroll',
  '/checks-payments': 'checks_payments',
  '/checks-payments/catch-up': 'checks_payments',
  '/reports': 'reports',
  '/reports/client-profitability': 'client_profitability',
  '/year-end': 'year_end',
  '/documents': 'client_documents',
  '/change-requests': 'change_requests',
  '/employee-loans': 'employee_loans',
  '/payroll-fields': 'payroll_fields',
  '/tools/timecard-ocr': 'timecard_ocr',
  '/tools/transmittals': 'transmittals',
  '/tools/invoices': 'finance',
  '/tools/finance': 'finance',
  '/tools/finance/agent-access': 'finance',
  '/tools/expenses': 'finance',
  '/tools/invoices/new': 'finance',
  '/tools/invoices/assistant': 'finance',
  '/tools/invoices/billing-profiles/:profileId/style': 'finance',
  '/settings/users': 'admin_users',
  '/settings/organizations': 'admin_organizations',
  '/settings/tax-config': 'admin_tax_config',
  '/settings/audit-logs': 'admin_audit_logs',
  '/settings/activity': 'admin_activity',
  '/settings/client-documents': 'client_documents',
  '/settings/client-messages': 'client_messages',
  '/settings/payroll-submissions': 'payroll_submissions',
  '/settings/payroll-submissions/:ref': 'payroll_submissions',
  '/settings/client-change-requests': 'change_requests',
  '/settings/clients': 'admin_clients',
  '/check-settings': 'client_settings',
  '/payroll-reminders': 'client_settings',
  '/time-tracking-sources': 'time_tracking',
  '/standing-changes': 'client_settings',
  '/pay-schedule-settings': 'client_settings',
};

const PAY_RUN_PATH_PATTERNS = [
  /^\/companies\/\d+\/pay-runs\/(\d+)(?:\/|$)/,
  /^\/pay-periods\/(\d+)(?:\/|$)/,
];

/**
 * Maps a raw pathname to a privacy-safe allowlisted area key (plus numeric
 * payPeriodId when viewing a pay run). Query strings, hashes, and arbitrary
 * segments are stripped and never transmitted.
 */
export function resolveActivityArea(rawPathname: string, isClient = false): ResolvedActivityArea {
  const cleanPath = rawPathname.split(/[?#]/, 1)[0]?.replace(/\/{2,}/g, '/') ?? '';
  const template = resolveRouteTemplate(cleanPath, 'staff');
  let area = TEMPLATE_TO_AREA[template] ?? 'other';
  if (isClient && area === 'dashboard') {
    area = 'client_portal_home';
  }

  let payPeriodId: number | null = null;
  if (area === 'pay_run_detail' || area === 'payroll_item_detail') {
    for (const pattern of PAY_RUN_PATH_PATTERNS) {
      const match = pattern.exec(cleanPath);
      if (match) {
        const parsed = Number(match[1]);
        if (Number.isSafeInteger(parsed) && parsed > 0) {
          payPeriodId = parsed;
        }
        break;
      }
    }
  }

  return { area, payPeriodId };
}

export function formatRelativeAge(isoTimestamp: string | null | undefined, nowMs: number = Date.now()): string {
  if (!isoTimestamp) return 'Unknown';
  const parsed = Date.parse(isoTimestamp);
  if (Number.isNaN(parsed)) return 'Unknown';

  const diffSeconds = Math.max(0, Math.floor((nowMs - parsed) / 1000));
  if (diffSeconds < 45) return 'Just now';
  const minutes = Math.floor(diffSeconds / 60);
  if (minutes < 60) return `${minutes}m ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h ago`;
  const days = Math.floor(hours / 24);
  return `${days}d ago`;
}
