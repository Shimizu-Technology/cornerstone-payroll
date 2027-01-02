export type EmployeeWorkspaceTab = 'overview' | 'pay-setup' | 'documents' | 'pay-history' | 'pay-stubs' | 'hours-payroll' | 'activity';
export type PayRunWorkspaceTab = 'overview' | 'work' | 'checks' | 'reports' | 'activity';

interface ReturnContext {
  returnTo?: string;
}

const MAX_APP_URL_LENGTH = 2048;

function normalizeQuery(query: string): string {
  if (!query || query === '?') return '';
  return query.startsWith('?') ? query : `?${query}`;
}

function withReturnContext(path: string, context: ReturnContext = {}): string {
  if (!context.returnTo) return path;

  const params = new URLSearchParams({ return_to: context.returnTo });
  const contextualPath = `${path}?${params.toString()}`;
  return contextualPath.length <= MAX_APP_URL_LENGTH ? contextualPath : path;
}

export function accountingHandoffPath(): string {
  return '/reports/accounting-handoff';
}

export function companyPath(companyId: number): string {
  return `/companies/${companyId}`;
}

export function employeesPath(companyId: number, query = ''): string {
  return `${companyPath(companyId)}/employees${normalizeQuery(query)}`;
}

export function employeeContactDetailsPath(companyId: number, query = ''): string {
  return `${employeesPath(companyId)}/contact-details${normalizeQuery(query)}`;
}

export function w4ReviewsPath(companyId: number, reviewId?: number): string {
  return `${employeesPath(companyId)}/w4-reviews${reviewId ? `/${reviewId}` : ''}`;
}

export function w9ReviewsPath(companyId: number, reviewId?: number): string {
  return `${employeesPath(companyId)}/w9-reviews${reviewId ? `/${reviewId}` : ''}`;
}

export function w4ExemptRenewalsPath(companyId: number, query = ''): string {
  return `${employeesPath(companyId)}/w4-exempt-renewals${normalizeQuery(query)}`;
}

export function formsTrackerPath(companyId: number): string {
  return `${employeesPath(companyId)}/forms`;
}

export function workProfilesPath(companyId: number): string {
  return `${employeesPath(companyId)}/work-profiles`;
}

export function newEmployeePath(companyId: number, context: ReturnContext = {}): string {
  return withReturnContext(`${employeesPath(companyId)}/new`, context);
}

export function employeePath(
  companyId: number,
  employeeId: number,
  tab: EmployeeWorkspaceTab = 'overview',
  context: ReturnContext = {},
): string {
  return withReturnContext(`${employeesPath(companyId)}/${employeeId}/${tab}`, context);
}

export function employeeEditPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return withReturnContext(`${employeesPath(companyId)}/${employeeId}/edit`, context);
}

export const CONTRACTOR_W9_FIELD_ID = 'employee-w9-on-file';

export function contractorW9EntryPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return `${employeeEditPath(companyId, employeeId, context)}#${CONTRACTOR_W9_FIELD_ID}`;
}

/** Opens Edit employee with the paper W-4 entry already started, scrolled to the W-4 card. */
export function paperW4EntryPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  const base = `${employeesPath(companyId)}/${employeeId}/edit`;
  const params = new URLSearchParams({ paper_w4: '1' });
  if (context.returnTo) params.set('return_to', context.returnTo);
  const path = `${base}?${params.toString()}#employee-tax`;
  return path.length <= MAX_APP_URL_LENGTH ? path : `${base}?paper_w4=1#employee-tax`;
}

export const EMPLOYMENT_STATUS_ID = 'employee-status';
/** Opens Edit employee where staff mark someone inactive or terminate them. */
export function employeeStatusPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return `${employeeEditPath(companyId, employeeId, context)}#${EMPLOYMENT_STATUS_ID}`;
}

export const EMPLOYEE_WORK_PROFILE_ID = 'employee-work-profile';
export function employeeWorkProfilePath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return `${employeeEditPath(companyId, employeeId, context)}#${EMPLOYEE_WORK_PROFILE_ID}`;
}

export const PAY_ITEMS_ID = 'employee-pay-items';
/** Opens a person's additions and deductions. */
export function employeePayItemsPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return `${employeeEditPath(companyId, employeeId, context)}#${PAY_ITEMS_ID}`;
}

/** Staff's list of changes clients asked for, on one of them when given. */
export function changeRequestsPath(companyId: number, requestId?: number): string {
  return `${companyPath(companyId)}/client-change-requests${requestId ? `?request_id=${requestId}` : ''}`;
}

export const PAYMENT_METHOD_ID = 'payment-method';
/** Opens how a person is paid: paper check or direct deposit. */
export function employeePaymentMethodPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return `${employeePath(companyId, employeeId, 'pay-setup', context)}#${PAYMENT_METHOD_ID}`;
}

/** Opens the employee's document manager, where new-hire documents are uploaded and verified. */
export function employeeDocumentsPath(companyId: number, employeeId: number, context: ReturnContext = {}): string {
  return employeePath(companyId, employeeId, 'documents', context);
}

export function retirementSetupPath(
  companyId: number,
  employeeId: number,
  year: number,
  section: 'retirement-plan' | 'retirement-year-evidence',
  context: ReturnContext = {},
): string {
  const path = employeePath(companyId, employeeId, 'pay-setup', context);
  const params = new URLSearchParams(path.split('?')[1]);
  if (Number.isInteger(year) && year >= 2000 && year <= 2200) params.set('retirement_year', String(year));
  const base = `${companyPath(companyId)}/employees/${employeeId}/pay-setup`;
  const result = `${base}${params.size ? `?${params.toString()}` : ''}#${section}`;
  if (result.length <= MAX_APP_URL_LENGTH) return result;
  params.delete('return_to');
  return `${base}${params.size ? `?${params.toString()}` : ''}#${section}`;
}

export function yearEndPath(year?: number): string {
  return year ? `/year-end?year=${year}` : '/year-end';
}

export function yearEndChecklistPath(companyId: number, year?: number): string {
  return `${companyPath(companyId)}/year-end${year ? `?year=${year}` : ''}`;
}

export function payRunsPath(companyId: number, query = ''): string {
  return `${companyPath(companyId)}/pay-runs${normalizeQuery(query)}`;
}

export function employeeAppRolloutPath(companyId: number): string {
  return `${companyPath(companyId)}/employee-app/rollout`;
}

export function employeeAppStatusPath(companyId: number): string {
  return `${companyPath(companyId)}/employee-app/status`;
}

export function employeeAppSettingsPath(companyId: number): string {
  return `${companyPath(companyId)}/employee-app`;
}

export function employeeAppSwitchPath(companyId: number): string {
  return `${companyPath(companyId)}/employee-app/switch`;
}

/** The company's plan, add-ons, payer and enforcement mode (Company package). */
export function companyPackagePath(companyId: number): string {
  return `${companyPath(companyId)}/package`;
}

export const ORGANIZATION_PACKAGE_PATH = '/settings/organization-package';

/** The firm's own website (org.website): address, pages, publishing, domains and leads. */
export const FIRM_WEBSITE_PATH = '/settings/website';

/** A client company's own website (company.website). */
export function companyWebsitePath(companyId: number): string {
  return `${companyPath(companyId)}/website`;
}

/** Organization Package & Firm Defaults: one tab per area, kept in ?tab= (the first tab has none). */
export function organizationPackagePath(tab?: string): string {
  return tab ? `${ORGANIZATION_PACKAGE_PATH}?${new URLSearchParams({ tab })}` : ORGANIZATION_PACKAGE_PATH;
}

/** The Organization Package tabs other screens link straight to. */
export const FIRM_DEFAULTS_TAB = 'firm-defaults';
export const FIRM_CHECKLISTS_TAB = 'checklists';
export const FIRM_CLIENT_CONTACT_TAB = 'client-contact';

/** How this client runs (Company Operating Profile). */
export function companyOperatingProfilePath(companyId: number): string {
  return `${companyPath(companyId)}/operating-profile`;
}

/** The client's close-out checklist: inherited firm items, its changes to them, and its own items. */
export function companyCloseoutChecklistPath(companyId: number): string {
  return `${companyPath(companyId)}/closeout-checklist`;
}

/** The Modules card on How this client runs, where switches are turned on and off. */
export function companyModulesPath(companyId: number): string {
  return `${companyPath(companyId)}/operating-profile#company-modules`;
}

export function payrollGoLivePath(companyId: number): string {
  return `${companyPath(companyId)}/payroll-go-live`;
}

export function aireAccountConnectionPath(sourceId?: number, returnTo?: string): string {
  const query = new URLSearchParams();
  if (sourceId && Number.isSafeInteger(sourceId) && sourceId > 0) query.set('source_id', String(sourceId));
  if (returnTo) query.set('return_to', safeInternalReturnPath(returnTo, '/app'));
  const path = `/app/aire-account-connection${query.size ? `?${query}` : ''}`;
  return path.length <= MAX_APP_URL_LENGTH ? path : aireAccountConnectionPath(sourceId);
}

export function payRunPath(
  companyId: number,
  payRunId: number,
  tab: PayRunWorkspaceTab = 'overview',
  context: ReturnContext = {},
): string {
  return withReturnContext(`${payRunsPath(companyId)}/${payRunId}/${tab}`, context);
}

export function importedPayRunPath(companyId: number, importedPayPeriodId: number, context: ReturnContext = {}): string {
  return withReturnContext(`${companyPath(companyId)}/pay-runs/imported/${importedPayPeriodId}`, context);
}

export function correctionRunPath(
  companyId: number | undefined,
  payRunId: number,
  context: ReturnContext = {},
): string {
  const path = companyId
    ? `${payRunsPath(companyId)}/${payRunId}/work`
    : `/pay-periods/${payRunId}`;
  return withReturnContext(path, context);
}

export function payrollItemPath(
  companyId: number,
  payRunId: number,
  payrollItemId: number,
  context: ReturnContext = {},
): string {
  return withReturnContext(
    `${payRunsPath(companyId)}/${payRunId}/payroll-items/${payrollItemId}`,
    context,
  );
}

export function safeInternalReturnPath(value: string | null, fallback: string): string {
  if (
    !value
    || value.length > MAX_APP_URL_LENGTH
    || !value.startsWith('/')
    || value.startsWith('//')
    || value.includes('\\')
  ) return fallback;

  try {
    const internalOrigin = 'https://cornerstone-payroll.local';
    const parsed = new URL(value, internalOrigin);
    if (parsed.origin !== internalOrigin) return fallback;
    // Dot segments can normalize to `//host`, which a router treats as external.
    const path = `${parsed.pathname}${parsed.search}${parsed.hash}`;
    if (/^\/[/\\]/.test(parsed.pathname) || /^\/[/\\]/.test(decodeURIComponent(parsed.pathname))) return fallback;
    if (new URL(path, internalOrigin).origin !== internalOrigin) return fallback;
    return path;
  } catch {
    return fallback;
  }
}

/** Safe internal return path for Check printing setup, excluding setup itself. */
export function safeCheckPrintingReturnPath(value: string | null | undefined): string {
  const safeReturn = value ? safeInternalReturnPath(value, '') : '';
  if (!safeReturn) return '';
  const pathname = safeReturn.split(/[?#]/, 1)[0];
  return pathname === '/check-settings' || pathname.startsWith('/check-settings/') ? '' : safeReturn;
}

/** Check printing setup, with a way back when it is opened from another page. */
export function checkPrintingSetupPath(returnTo?: string): string {
  const back = safeCheckPrintingReturnPath(returnTo) || undefined;
  return withReturnContext('/check-settings', { returnTo: back });
}

export function currentAppPath(pathname: string, search = ''): string {
  return `${pathname}${search}`;
}

export const addClientPath = '/settings/clients?add=1';

export function clientDetailsEditPath(companyId: number, field: 'name' | 'ein' | 'address_line1'): string {
  return `/settings/clients?edit=${companyId}#${field}`;
}
