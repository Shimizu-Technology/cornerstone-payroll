import { matchRoutes, type RouteObject } from 'react-router';

export type RouteSurface = 'staff' | 'employee';

export const UNKNOWN_ROUTE_TEMPLATE = '/unknown';

/**
 * Staff surface route patterns matching `web/src/App.tsx` (excluding the `*` catch-all).
 * Kept pure (no page/component imports) so the employee bundle never pulls in staff code.
 */
export const STAFF_ROUTE_OBJECTS: RouteObject[] = [
  // Public routes
  { path: '/' },
  { path: '/login' },
  { path: '/login/invite/:inviteUserId' },
  { path: '/invite' },
  { path: '/w9' },
  { path: '/assisted-w4' },
  { path: '/privacy' },
  { path: '/terms' },
  { path: '/callback' },

  // Protected top-level routes
  { path: '/app' },
  { path: '/app/client-inbox' },
  { path: '/app/remittance-queue' },
  { path: '/app/agency-notices' },
  { path: '/app/form-941x' },
  { path: '/app/w2c-corrections' },
  { path: '/app/sign-in-as' },
  { path: '/support-access' },
  { path: '/give-coworker-access' },
  { path: '/team-access' },
  { path: '/client/team-access' },
  { path: '/messages' },
  { path: '/missing-check' },
  { path: '/payroll-files' },
  { path: '/payroll-files/:ref' },
  { path: '/app/notifications' },
  { path: '/app/account-security' },
  { path: '/app/whats-new' },
  { path: '/app/aire-account-connection' },
  { path: '/app/time-account-connection' },
  { path: '/app/aire-history-approval' },
  // Company-scoped time supervisor workspace (#874)
  { path: '/supervisor' },
  { path: '/supervisor/today' },
  { path: '/supervisor/shifts' },
  { path: '/supervisor/roles-access' },
  { path: '/supervisor/pay-stubs' },
  { path: '/supervisor/location-rules' },
  { path: '/supervisor/hours' },
  { path: '/supervisor/activity' },
  { path: '/employees' },
  { path: '/employees/contact-details' },
  { path: '/contact-details' },
  { path: '/employees/new' },
  { path: '/employees/:id' },
  { path: '/departments' },
  { path: '/pay-periods' },
  { path: '/pay-periods/:id' },

  // Company-scoped routes
  {
    path: '/companies/:companyId',
    children: [
      { path: 'reports' },
      { path: 'pay-schedule-settings' },
      { path: 'audit-logs' },
      { path: 'historical-payroll' },
      { path: 'aire-history-approval' },
      { path: 'operating-profile' },
      { path: 'closeout-checklist' },
      { path: 'package' },
      { path: 'website' },
      { path: 'policies' },
      { path: 'credentials' },
      { path: 'certified-payroll/projects' },
      { path: 'certified-payroll/projects/:projectId' },
      { path: 'certified-payroll/classifications' },
      { path: 'certified-payroll/deductions' },
      { path: 'certified-payroll/hours' },
      { path: 'certified-payroll/reports' },
      { path: 'employee-app' },
      { path: 'employee-app/rollout' },
      { path: 'employee-app/status' },
      { path: 'employee-app/switch' },
      { path: 'timekeeping-today' },
      { path: 'timekeeping-assignments' },
      { path: 'timekeeping-practice-choices' },
      { path: 'timekeeping-staff-time-history' },
      { path: 'timekeeping-kiosks' },
      { path: 'timekeeping-review' },
      { path: 'timekeeping-lock' },
      { path: 'timekeeping-schedule' },
      { path: 'timekeeping-team' },
      { path: 'timekeeping-leave' },
      { path: 'timekeeping-work-details' },
      { path: 'timekeeping-clock-rules' },
      { path: 'timekeeping-hours-report' },
      { path: 'timekeeping-roles-access' },
      { path: 'timekeeping-pay-stubs' },
      { path: 'timekeeping-location-rules' },
      { path: 'timekeeping-workforce-exports' },
      { path: 'timekeeping-activity-history' },
      { path: 'workforce-history' },
      { path: 'messages' },
      { path: 'documents' },
      { path: 'change-requests' },
      { path: 'payroll-files' },
      { path: 'payroll-files/:ref' },
      { path: 'client-documents' },
      { path: 'client-messages' },
      { path: 'payroll-submissions' },
      { path: 'payroll-submissions/:ref' },
      { path: 'contact-changes-to-confirm' },
      { path: 'client-change-requests' },
      { path: 'verifications' },
      { path: 'employees' },
      { path: 'employees/contact-details' },
      { path: 'employees/w9-reviews' },
      { path: 'employees/w9-reviews/:reviewId' },
      { path: 'employees/new' },
      { path: 'employees/:id/edit' },
      { path: 'employees/:id' },
      { path: 'employees/:id/:tab' },
      { path: 'pay-runs' },
      { path: 'pay-runs/imported/:id' },
      { path: 'pay-runs/:id/payroll-items/:payrollItemId' },
      { path: 'pay-runs/:id' },
      { path: 'pay-runs/:id/:tab' },
      { path: 'prior-provider-history' },
      { path: 'payroll-go-live' },
      { path: 'payroll-fields' },
      { path: 'year-end' },
    ],
  },

  { path: '/historical-payroll' },
  { path: '/checks-payments' },
  { path: '/checks-payments/saved-payees' },
  { path: '/checks-payments/catch-up' },
  { path: '/pay-periods/:id/form-500' },
  { path: '/payroll/run' },
  { path: '/reports' },
  { path: '/accounting-entries' },
  { path: '/reports/overrides' },
  { path: '/reports/client-profitability' },
  { path: '/reports/accounting-handoff' },
  { path: '/year-end' },
  { path: '/documents' },
  { path: '/change-requests' },
  { path: '/employee-loans' },
  { path: '/payroll-fields' },
  { path: '/tools/timecard-ocr' },
  { path: '/tools/transmittals' },
  { path: '/tools/invoices' },
  { path: '/tools/finance' },
  { path: '/tools/finance/agent-access' },
  { path: '/tools/expenses' },
  { path: '/tools/invoices/new' },
  { path: '/tools/invoices/assistant' },
  { path: '/tools/invoices/billing-profiles/:profileId/style' },
  { path: '/settings/users' },
  { path: '/settings/demo-access' },
  { path: '/settings/organizations' },
  { path: '/settings/tax-practice' },
  { path: '/settings/website' },
  { path: '/settings/organization-package' },
  { path: '/settings/tax-config' },
  { path: '/settings/audit-logs' },
  { path: '/settings/activity' },
  { path: '/settings/release-notes' },
  { path: '/settings/employee-legal-text' },
  { path: '/settings/client-documents' },
  { path: '/settings/client-messages' },
  { path: '/settings/payroll-submissions' },
  { path: '/settings/payroll-submissions/:ref' },
  { path: '/settings/client-change-requests' },
  { path: '/check-settings' },
  { path: '/payroll-reminders' },
  { path: '/time-tracking-sources' },
  { path: '/standing-changes' },
  { path: '/pay-schedule-settings' },
  { path: '/settings/clients' },

  // Tax Practice (its own shell, apart from Payroll's layout)
  { path: '/tax' },
  { path: '/tax/clients' },
  { path: '/tax/clients/:clientId/:tab?' },
  { path: '/tax/import' },
  { path: '/tax/service-types' },
  { path: '/tax/letters' },
  { path: '/tax/returns' },
  { path: '/tax/returns/:returnId/:tab?' },
  { path: '/tax/stages' },
  { path: '/tax/operations' },
  { path: '/tax/daily-tasks' },
  { path: '/tax/transmittals' },
  { path: '/tax/transmittals/:transmittalId' },
  { path: '/tax/intake' },
  { path: '/tax/intake/:submissionId' },
  { path: '/tax/settings' },
  { path: '/tax/audit-logs' },
];

/**
 * Employee surface route patterns matching `web/src/EmployeeApp.tsx` (excluding the `*` catch-all).
 */
export const EMPLOYEE_ROUTE_OBJECTS: RouteObject[] = [
  { path: '/' },
  { path: '/sign-in' },
  { path: '/activate' },
  { path: '/sign-up' },
  { path: '/sign-up/phone' },
  { path: '/sign-up/done' },
  { path: '/claim' },
  { path: '/add-access' },
  { path: '/reactivate' },
  { path: '/security' },
  { path: '/pay' },
  { path: '/pay/all' },
  { path: '/pay/:statementId' },
  { path: '/taxes' },
  { path: '/taxes/withholding' },
  { path: '/taxes/withholding/form' },
  { path: '/taxes/w9' },
  { path: '/my-info' },
  { path: '/help' },
  { path: '/go-paperless' },
  { path: '/clock' },
  { path: '/clock/work' },
  { path: '/clock/summary' },
  { path: '/kiosk' },
  { path: '/pay-stub' },
  { path: '/schedule' },
  { path: '/leave' },
];

/**
 * Resolves a raw pathname (or path+query+hash) to its matched React Router route template
 * (for example `/companies/:companyId/employees/:id` or `/pay/:statementId`).
 * Unmatched paths always return `/unknown` so arbitrary segments or short mixed-character IDs
 * can never leak into analytics.
 */
export function resolveRouteTemplate(rawPath: string, surface: RouteSurface = 'staff'): string {
  const withoutQueryOrHash = rawPath.split(/[?#]/, 1)[0]?.trim() ?? '';
  if (!withoutQueryOrHash.startsWith('/')) {
    return UNKNOWN_ROUTE_TEMPLATE;
  }

  const normalized = withoutQueryOrHash.replace(/\/{2,}/g, '/');
  const routes = surface === 'employee' ? EMPLOYEE_ROUTE_OBJECTS : STAFF_ROUTE_OBJECTS;
  const matches = matchRoutes(routes, { pathname: normalized });
  if (!matches || matches.length === 0) {
    return UNKNOWN_ROUTE_TEMPLATE;
  }

  const leaf = matches[matches.length - 1];
  // Do not match a parent layout route (such as `/companies/:companyId`) with no leaf route.
  if (leaf.route.children && leaf.route.children.length > 0) {
    return UNKNOWN_ROUTE_TEMPLATE;
  }

  const parts: string[] = [];
  for (const match of matches) {
    const pattern = match.route.path;
    if (!pattern || pattern === '/') continue;
    const trimmed = pattern.replace(/^\/+|\/+$/g, '');
    if (trimmed) {
      parts.push(trimmed);
    }
  }

  return parts.length > 0 ? `/${parts.join('/')}` : '/';
}
