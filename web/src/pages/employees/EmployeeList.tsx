import { EmployeeOrganizationPanel } from '@/components/employees/EmployeeOrganizationPanel';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useState, useEffect, useLayoutEffect, useCallback, useMemo, useRef } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router';
import {
  Plus,
  Search,
  ChevronLeft,
  ChevronRight,
  ChevronDown,
  ArrowUp,
  ArrowDown,
  ArrowUpDown,
  Users,
  Mail,
  Upload,
  FileCheck2,
  Clock3
} from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { ActionMenu, type ActionMenuItem } from '@/components/ui/action-menu';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card } from '@/components/ui/card';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Input } from '@/components/ui/input';
import { ListRowsSkeleton, LoadingRegion, Skeleton, UpdatingIndicator } from '@/components/ui/skeleton';
import { Select } from '@/components/ui/select';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import {
  formatCurrency,
  employeeStatusBadge,
  employmentTypeLabels,
  getInitials,
} from '@/lib/utils';
import { clientEmployeesApi, employeesApi, departmentsApi, clientDepartmentsApi } from '@/services/api';
import { useUrlSearchText } from '@/hooks/useUrlSearchText';
import { clientEmployeeLifecycleApi } from '@/services/clientEmployeeLifecycle';
import { EmployeeReadinessBadge } from './EmployeeReadinessCard';
import { useAuth } from '@/contexts/AuthContext';
import { canWriteClientEmployeeProfile, canWriteCompany } from '@/lib/company-write-access';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useCompany } from '@/contexts/CompanyContext';
import { currentAppPath, employeeContactDetailsPath, employeePath, employeeStatusPath, formsTrackerPath, newEmployeePath, w4ExemptRenewalsPath, w4ReviewsPath, w9ReviewsPath, workProfilesPath } from '@/lib/routes';
import { EmployeeIntakeSettingsPanel } from '@/components/employees/EmployeeIntakeSettingsPanel';
import { EmployeeBulkImportModal } from '@/components/employees/EmployeeBulkImportModal';
import { NotPaidRecentlyHelp, type NotPaidRecentlyReader } from '@/components/employees/NotPaidRecentlyHelp';
import { AddW9ContractorDialog } from '@/components/employees/AddW9ContractorDialog';
import { FilterChip, FilterChipRow } from '@/components/tax/FilterChipRow';
import { loadOnboardingPermissions, type OnboardingPermissions } from '@/services/onboarding-requests';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { formatDate } from '@/lib/display-date';
import { employeePaymentDelivery, paymentMethodMissing } from '@/lib/employee-payment-delivery';
import { NOT_PAID_YET, paydayAhead } from '@/lib/last-paid';
import type { Employee, Department, EmployeeWageRate, PaginationMeta } from '@/types';

type SortColumn = 'name' | 'department' | 'rate' | 'last_paid' | 'status';

const DEV_COMPANY_ID = parseInt(import.meta.env.VITE_COMPANY_ID || '1', 10);

const TYPE_ORDER = ['salary', 'hourly', 'contractor'] as const;
const TYPE_COLORS: Record<string, string> = {
  salary: 'bg-purple-50 text-purple-700 border-purple-200',
  hourly: 'bg-blue-50 text-blue-700 border-blue-200',
  contractor: 'bg-amber-50 text-amber-700 border-amber-200',
};

function wageRateRowKey(employeeId: number, rate: EmployeeWageRate, index: number) {
  return rate.id ? `${employeeId}-wage-rate-${rate.id}` : `${employeeId}-wage-rate-${index}-${rate.label}-${rate.rate}`;
}

/** The value under "Last paid"; a dash if the server didn't send one. */
function lastPaidDay(employee: Employee): string {
  if (employee.last_paid_on === undefined) return '—';
  return employee.last_paid_on ? formatDate(employee.last_paid_on) : NOT_PAID_YET;
}

export function EmployeeList() {
  const location = useLocation();
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const { user, isClient, isClientViewer, hasCapability } = useAuth();
  const { activeCompanyId, activeCompany } = useCompany();
  const firm = useFirmName();
  const readOnlyWorkspace = !canWriteCompany(activeCompany);
  const companyId = activeCompanyId ?? user?.company_id ?? DEV_COMPANY_ID;
  const clientManaged = isClient && activeCompany?.id === companyId && activeCompany.employee_lifecycle_mode === 'client_managed';
  // A practice-copy client adds employees through the client profile flow,
  // which the staff payroll permission above does not cover.
  const canAddEmployee = isClient
    // A viewer can't add anyone in either mode: the server refuses the new-hire request too.
    ? canWriteClientEmployeeProfile(activeCompany) && !isClientViewer && !activeCompany?.client_view_only
    : !readOnlyWorkspace;
  const viewOnlyClient = isClient && (isClientViewer || activeCompany?.client_view_only === true);
  const canEndEmployment = useSelectedCompanyCapability('manage_client_configuration', companyId)
    && !isClient && canWriteCompany(activeCompany, 'manage_client_configuration');
  const notPaidRecently = searchParams.get('not_paid_recently') === 'true';
  const returnTo = currentAppPath(location.pathname, location.search);
  const openEmployee = (employeeId: number): void => {
    // Staff end employment on Edit employee; a client does it on the person's overview.
    void navigate(notPaidRecently && canEndEmployment
      ? employeeStatusPath(companyId, employeeId, { returnTo })
      : employeePath(companyId, employeeId, 'overview', { returnTo }));
  };
  
  const [employees, setEmployees] = useState<Employee[]>([]);
  const [departments, setDepartments] = useState<(Department & { employee_count: number })[]>([]);
  const [meta, setMeta] = useState<PaginationMeta | null>(null);
  const [employeeCompanyId, setEmployeeCompanyId] = useState<number | null>(null);
  const [departmentCompanyId, setDepartmentCompanyId] = useState<number | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [switchNotice, setSwitchNotice] = useState<string | null>(() => {
    const state = location.state as { companySwitchNotice?: string } | null;
    return state?.companySwitchNotice ?? null;
  });
  const [saveNotice, setSaveNotice] = useState<string | null>(() => {
    const state = location.state as { portalNotice?: string } | null;
    return state?.portalNotice ?? null;
  });
  const [showBulkImport, setShowBulkImport] = useState(false);
  // Set from More: the roles and departments form, or the temporary rule for incomplete entry.
  const [panel, setPanel] = useState<'organization' | 'entry' | null>(null);
  useEffect(() => { setPanel(null); }, [companyId]);
  const canChangeEntryRules = useSelectedCompanyCapability('manage_client_administration', companyId) && canWriteCompany(activeCompany, 'manage_client_administration');
  // Phones only: filters stay folded until asked for, so the first name is near the top.
  const [filtersOpen, setFiltersOpen] = useState(false);
  const [attention, setAttention] = useState<{ companyId: number; count: number }>();
  const [attentionRetry, setAttentionRetry] = useState(0);
  const [attentionError, setAttentionError] = useState<number>();
  const [collapsedGroups, setCollapsedGroups] = useState<Set<string>>(new Set());
  // Onboarding requests (slice 2): null while hr.form_requests is off.
  const [onboarding, setOnboarding] = useState<{ companyId: number; permissions: OnboardingPermissions | null }>();
  const [showAddContractor, setShowAddContractor] = useState(false);
  const employeeRequestIdRef = useRef(0);
  const departmentRequestIdRef = useRef(0);
  const companyIdRef = useRef(companyId);
  const employeeCompanyIdRef = useRef<number | null>(null);
  const departmentCompanyIdRef = useRef<number | null>(null);

  useLayoutEffect((): void => {
    companyIdRef.current = companyId;
    setShowBulkImport(false);
    setIsLoading(true);
    setError(null);
  }, [companyId, setError]);

  const search = searchParams.get('search') || '';
  const needsAttention = clientManaged && searchParams.get('needs_attention') === 'true';
  // "Not paid in 60 days" only ever holds active people.
  const status = notPaidRecently ? 'active' : searchParams.get('status') ?? (needsAttention ? 'all' : 'active');
  const departmentId = searchParams.get('department_id') || '';
  const employmentType = searchParams.get('employment_type') || '';
  const intakeStatus = searchParams.get('intake_status') || '';
  const w9IntakeParam = searchParams.get('w9_intake');
  const w9Intake: 'only' | 'include' | undefined = w9IntakeParam === 'only' || w9IntakeParam === 'include' ? w9IntakeParam : undefined;
  // Pre-engagement contractors are inactive until Engage, so the W-9 view ignores the status filter.
  const listStatus = w9Intake === 'only' || status === 'all' ? undefined : (status || undefined);
  const configurationReviewStatus = searchParams.get('configuration_review_status') || '';
  const sortBy = (searchParams.get('sort_by') as SortColumn | null) ?? 'name';
  const sortDirection = (searchParams.get('sort_direction') as 'asc' | 'desc' | null) ?? 'asc';
  const page = parseInt(searchParams.get('page') || '1', 10);

  const fetchEmployees = useCallback(async (): Promise<void> => {
    const requestedCompanyId = companyId;
    if (requestedCompanyId !== companyIdRef.current) return;
    const requestId = ++employeeRequestIdRef.current;

    if (employeeCompanyIdRef.current !== requestedCompanyId) {
      employeeCompanyIdRef.current = null;
      setEmployeeCompanyId(null);
      setEmployees([]);
      setMeta(null);
    }

    setIsLoading(true);
    setError(null);
    try {
      const payload = isClient
        ? await clientEmployeesApi.list({
            search: search || undefined,
            status: listStatus,
            w9_intake: w9Intake,
            department_id: departmentId ? parseInt(departmentId, 10) : undefined,
            employment_type: employmentType || undefined,
            page,
            per_page: 500,
            group_by: 'employment_type',
            sort_by: sortBy,
            sort_direction: sortDirection,
            include_last_paid: true,
            ...(notPaidRecently ? { not_paid_recently: true } : {}),
            ...(needsAttention ? { needs_attention: true } : {}),
            // Someone the manager just added shows on the default list, marked as waiting.
            ...(listStatus === 'active' ? { include_new_hires: true } : {}),
          })
        : await employeesApi.list({
            company_id: companyId,
            search: search || undefined,
            status: listStatus,
            w9_intake: w9Intake,
            department_id: departmentId ? parseInt(departmentId, 10) : undefined,
            employment_type: employmentType || undefined,
            intake_status: intakeStatus === 'incomplete' ? 'incomplete' : undefined,
            configuration_review_status: configurationReviewStatus === 'needs_review' ? 'needs_review' : undefined,
            page,
            per_page: 500,
            group_by: 'employment_type',
            sort_by: sortBy,
            sort_direction: sortDirection,
            include_last_paid: true,
            ...(notPaidRecently ? { not_paid_recently: true } : {}),
          });
      if (requestId !== employeeRequestIdRef.current || requestedCompanyId !== companyIdRef.current) return;
      setEmployees(payload.data);
      setMeta(payload.meta);
      employeeCompanyIdRef.current = requestedCompanyId;
      setEmployeeCompanyId(requestedCompanyId);
    } catch (err) {
      if (requestId !== employeeRequestIdRef.current || requestedCompanyId !== companyIdRef.current) return;
      setEmployees([]);
      setMeta(null);
      setError(err instanceof Error ? err.message : 'Failed to load employees');
    } finally {
      if (requestId === employeeRequestIdRef.current && requestedCompanyId === companyIdRef.current) {
        setIsLoading(false);
      }
    }
  }, [companyId, intakeStatus, configurationReviewStatus, departmentId, employmentType, isClient, listStatus, needsAttention, notPaidRecently, page, search, setError, sortBy, sortDirection, w9Intake]);

  // Not tied to digital W-9: Engage also works from a paper W-9 or a typed taxpayer ID.
  useEffect(() => {
    const controller = new AbortController();
    void loadOnboardingPermissions(companyId, isClient ? 'client' : 'staff', controller.signal).then((permissions) => {
      if (!controller.signal.aborted) setOnboarding({ companyId, permissions });
    });
    return () => controller.abort();
  }, [companyId, isClient]);
  const onboardingPermissions = onboarding?.companyId === companyId ? onboarding.permissions : null;

  const fetchDepartments = useCallback(async (): Promise<void> => {
    const requestedCompanyId = companyId;
    if (requestedCompanyId !== companyIdRef.current) return;
    const requestId = ++departmentRequestIdRef.current;

    if (departmentCompanyIdRef.current !== requestedCompanyId) {
      departmentCompanyIdRef.current = null;
      setDepartmentCompanyId(null);
      setDepartments([]);
    }

    try {
      const response = isClient
        ? await clientDepartmentsApi.list({ active: true })
        : await departmentsApi.list({ company_id: companyId, active: true });
      if (requestId !== departmentRequestIdRef.current || requestedCompanyId !== companyIdRef.current) return;
      setDepartments(response.data);
      departmentCompanyIdRef.current = requestedCompanyId;
      setDepartmentCompanyId(requestedCompanyId);
    } catch (err) {
      if (requestId !== departmentRequestIdRef.current || requestedCompanyId !== companyIdRef.current) return;
      setError(`Could not load the department filter. Refresh to try again. ${err instanceof Error ? err.message : ''}`);
    }
  }, [companyId, isClient, setError]);

  useEffect(() => {
    fetchEmployees();
    fetchDepartments();
  }, [fetchEmployees, fetchDepartments]);

  useEffect(() => {
    if (!clientManaged) return;
    let current = true;
    void clientEmployeeLifecycleApi.returnedCount().then(
      (count) => { if (current) { setAttention({ companyId, count }); setAttentionError(undefined); } },
      () => { if (current) setAttentionError(companyId); },
    );
    return () => { current = false; };
  }, [attentionRetry, clientManaged, companyId]);

  useEffect(() => {
    const state = location.state as { companySwitchNotice?: string } | null;
    if (!state?.companySwitchNotice) return;

    setSwitchNotice(state.companySwitchNotice);
    navigate({ pathname: location.pathname, search: location.search }, { replace: true, state: null });
  }, [location.pathname, location.search, location.state, navigate]);

  useEffect(() => {
    const state = location.state as { portalNotice?: string } | null;
    if (!state?.portalNotice) return;

    setSaveNotice(state.portalNotice);
    navigate({ pathname: location.pathname, search: location.search }, { replace: true, state: null });
  }, [location.pathname, location.search, location.state, navigate]);

  useEffect(() => {
    if (!switchNotice) return;

    const timer = window.setTimeout(() => {
      setSwitchNotice(null);
    }, 6000);

    return () => window.clearTimeout(timer);
  }, [switchNotice]);

  useEffect(() => {
    if (!saveNotice) return;

    const timer = window.setTimeout(() => {
      setSaveNotice(null);
    }, 6000);

    return () => window.clearTimeout(timer);
  }, [saveNotice]);

  const updateFilter = (key: string, value: string, replace = false): void => {
    const newParams = new URLSearchParams(searchParams);
    if (value) {
      newParams.set(key, value);
    } else {
      newParams.delete(key);
    }
    // One chip is on at a time, and choosing a status leaves "Not paid in 60 days".
    if (key === 'not_paid_recently') ['w9_intake', 'status'].forEach((other) => newParams.delete(other));
    if (key === 'w9_intake' || key === 'status') newParams.delete('not_paid_recently');
    if (key !== 'page') {
      newParams.delete('page');
    }
    setSearchParams(newParams, { replace });
  };

  const [searchText, handleSearch] = useUrlSearchText('search');

  const toggleSort = (column: SortColumn) => {
    const nextDirection = sortBy === column && sortDirection === 'asc' ? 'desc' : 'asc';
    const newParams = new URLSearchParams(searchParams);
    newParams.set('sort_by', column);
    newParams.set('sort_direction', nextDirection);
    newParams.delete('page');
    setSearchParams(newParams);
  };

  const toggleGroup = (type: string) => {
    setCollapsedGroups(prev => {
      const next = new Set(prev);
      if (next.has(type)) next.delete(type);
      else next.add(type);
      return next;
    });
  };

  const companyEmployees = useMemo(
    (): Employee[] => employeeCompanyId === companyId ? employees : [],
    [companyId, employeeCompanyId, employees],
  );
  // A search or filter change keeps this client's list on screen while the new one loads.
  const refreshing = isLoading && companyEmployees.length > 0;
  const companyDepartments = departmentCompanyId === companyId ? departments : [];
  const companyMeta = employeeCompanyId === companyId ? meta : null;
  const grouped = useMemo(() => {
    const groups: Record<string, Employee[]> = {};
    for (const emp of companyEmployees) {
      const type = emp.employment_type || 'hourly';
      if (!groups[type]) groups[type] = [];
      groups[type].push(emp);
    }
    return TYPE_ORDER
      .filter(t => groups[t]?.length)
      .map(t => ({ type: t, label: employmentTypeLabels[t] || t, employees: groups[t] }));
  }, [companyEmployees]);

  const narrowed = !!(search || departmentId || employmentType || configurationReviewStatus || intakeStatus || needsAttention);
  const hasActiveFilters = narrowed || status !== 'active';
  const notPaidReader: NotPaidRecentlyReader = isClient
    ? `${clientManaged ? 'client_managed' : 'client_asks_firm'}${viewOnlyClient ? '_view_only' : ''}`
    : canEndEmployment ? 'staff' : 'staff_cannot_end';
  const attentionCount = attention?.companyId === companyId ? attention.count : 0;
  const filterAttention = (enabled: boolean) => setSearchParams((previous) => {
    const next = new URLSearchParams(previous);
    if (enabled) next.set('needs_attention', 'true');
    else next.delete('needs_attention');
    next.delete('status');
    next.delete('page');
    return next;
  });

  const iconClass = 'h-4 w-4';
  const contactDetailsWaiting = companyMeta?.needs_contact_details_count ?? 0;
  const canReviewForms = !isClient && hasCapability?.('payroll_operations');
  // Staff find these under More; clients have few enough to keep as buttons.
  const headerLinks: ActionMenuItem[] = [
    { key: 'contact', label: `${isClient ? 'Employee contact details' : 'Contact details'}${contactDetailsWaiting > 0 ? ` (${contactDetailsWaiting} to finish)` : ''}`,
      icon: <Mail className={iconClass} />, onSelect: () => navigate(employeeContactDetailsPath(companyId)) },
    ...(isClient || hasCapability?.('payroll_operations') ? [{ key: 'tracker', label: 'W-4 and W-9 tracker',
      icon: <FileCheck2 className={iconClass} />, onSelect: () => navigate(formsTrackerPath(companyId)) }] : []),
    ...(!isClient ? [{ key: 'work-profiles', label: 'Work profiles',
      icon: <Clock3 className={iconClass} />, onSelect: () => navigate(workProfilesPath(companyId)) }] : []),
    ...(canReviewForms && activeCompany?.w4_digital_enabled === true ? [{ key: 'w4-reviews', label: 'W-4s to review',
      icon: <FileCheck2 className={iconClass} />, onSelect: () => navigate(w4ReviewsPath(companyId)) }] : []),
    ...(canReviewForms && activeCompany?.w9_digital_enabled === true ? [{ key: 'w9-reviews', label: 'W-9s to review',
      icon: <FileCheck2 className={iconClass} />, onSelect: () => navigate(w9ReviewsPath(companyId)) }] : []),
    ...((isClient ? !isClientViewer : hasCapability?.('payroll_operations')) && activeCompany?.w4_digital_enabled === true ? [{ key: 'exempt', label: 'Exempt W-4 Renewals',
      icon: <FileCheck2 className={iconClass} />, onSelect: () => navigate(w4ExemptRenewalsPath(companyId)) }] : []),
    ...(!isClient && canAddEmployee ? [
      { key: 'bulk', label: 'Add many from a file', icon: <Upload className={iconClass} />, onSelect: () => setShowBulkImport(true) },
      { key: 'organization', label: 'Roles and departments', icon: <Users className={iconClass} />, onSelect: () => setPanel('organization') },
    ] : []),
    ...(!isClient && canChangeEntryRules ? [{ key: 'entry', label: 'Allow incomplete entry temporarily', icon: <Clock3 className={iconClass} />, onSelect: () => setPanel('entry') }] : []),
  ];
  const activeFilters = [status !== 'active', employmentType, departmentId, needsAttention, intakeStatus, configurationReviewStatus].filter(Boolean).length;

  return (
    <div>
      <Header
        title="Employees"
        description={clientManaged
          ? isClientViewer || activeCompany?.client_view_only
            ? 'View employees and their setup. Your access is view only.'
            : `Add, edit, terminate, and rehire employees directly. Incomplete setup blocks pay until finished or an admin at ${firm} overrides it. ${sentenceStart(firm)} verifies the changes afterwards.`
          : 'Choose a name to open their record.'}
        actions={
          <div className="flex flex-wrap items-center gap-2">
            {isClient && headerLinks.map((link) => (
              <Button key={link.key} variant="outline" onClick={() => link.onSelect?.(null)}>{link.icon}<span className="ml-2">{link.label}</span></Button>
            ))}
            {onboardingPermissions?.add_contractor && !readOnlyWorkspace && (
              <Button variant="outline" onClick={() => setShowAddContractor(true)}>
                <Plus className="w-4 h-4 mr-2" />
                Add contractor (W-9 first)
              </Button>
            )}
            {canAddEmployee && (
              <Button onClick={() => navigate(newEmployeePath(companyId, { returnTo }))}>
                <Plus className="w-4 h-4 mr-2" />
                Add Employee
              </Button>
            )}
            {!isClient && <ActionMenu size="md" items={headerLinks} menuLabel="More for employees" ariaLabel="More for employees" />}
          </div>
        }
      />

      <div className="p-4 sm:p-6 lg:p-8">
        {clientManaged && attentionCount > 0 && <div className="mb-4 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-warning-200 bg-warning-50 p-4 text-warning-900">
          <div>
            <h2 className="text-sm font-semibold">Needs attention <Badge variant="warning">{attentionCount}</Badge></h2>
            <p className="mt-1 text-sm">{sentenceStart(firm)} sent back {attentionCount === 1 ? 'an employee update' : 'employee updates'} for review.</p>
          </div>
          {!needsAttention && <Button variant="outline" className="min-h-11" onClick={() => filterAttention(true)}>Show employees</Button>}
        </div>}
        {clientManaged && attentionError === companyId && <ActionFeedback tone="error" message={`Could not check for items sent back by ${firm}.`}>
          <div className="flex flex-wrap items-center gap-2">
            <span>Could not check for items sent back by {firm}.</span>
            <Button variant="outline" className="min-h-11" onClick={() => setAttentionRetry((count) => count + 1)}>Try again</Button>
          </div>
        </ActionFeedback>}
        {!clientManaged && <EmployeeIntakeSettingsPanel key={`intake-${companyId}-${panel === 'entry'}`} companyId={companyId} isClient={isClient} readOnly={readOnlyWorkspace}
          quiet={!isClient && panel !== 'entry'} startOpen={panel === 'entry'} onClose={() => setPanel(null)} />}
        {canAddEmployee && !isClientViewer && (isClient || panel === 'organization') && (
          <EmployeeOrganizationPanel key={`org-${companyId}`} onClose={isClient ? undefined : () => setPanel(null)} companyId={companyId} isClient={isClient} employees={companyEmployees}
            onSaved={() => { void fetchEmployees(); void fetchDepartments(); }} />
        )}
        {/* Filters */}
        <div className="mb-6 flex flex-col gap-4 sm:flex-row sm:flex-wrap sm:items-start">
          <div className="relative w-full sm:w-72 sm:shrink-0">
            <Search className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-gray-400" />
            <Input
              type="text"
              aria-label="Search employees"
              placeholder="Search employees..."
              value={searchText}
              onChange={(e) => handleSearch(e.target.value)}
              className="pl-10"
            />
          </div>
          
          <Button variant="outline" className="w-full sm:hidden" aria-expanded={filtersOpen} aria-controls="employee-filters" onClick={() => setFiltersOpen((open) => !open)}>
            {filtersOpen ? 'Hide filters' : activeFilters > 0 ? `Filters (${activeFilters} on)` : 'Filters'}
          </Button>
          <div id="employee-filters" className={`min-w-0 grid-cols-1 gap-4 sm:flex sm:flex-1 sm:basis-96 sm:flex-wrap ${filtersOpen ? 'grid' : 'hidden'}`}>
            <Select
              aria-label="Employee status"
              value={status}
              onChange={(e) => updateFilter('status', e.target.value)}
              className="w-full sm:w-36"
            >
              <option value="active">Active</option>
              <option value="all">All Status</option>
              <option value="inactive">Inactive</option>
              <option value="terminated">Terminated</option>
            </Select>

            <Select
              aria-label="Employment type"
              value={employmentType}
              onChange={(e) => updateFilter('employment_type', e.target.value)}
              className="w-full sm:w-36"
            >
              <option value="">All Types</option>
              <option value="salary">Salary</option>
              <option value="hourly">Hourly</option>
              <option value="contractor">Contractor</option>
            </Select>

            <Select
              aria-label="Department"
              value={departmentId}
              onChange={(e) => updateFilter('department_id', e.target.value)}
              className="w-full sm:w-44"
            >
              <option value="">All Departments</option>
              {companyDepartments.map((dept) => (
                <option key={dept.id} value={dept.id}>
                  {dept.name} ({dept.employee_count})
                </option>
              ))}
            </Select>

            {clientManaged && <Select
              aria-label={`Review by ${firm}`}
              value={needsAttention ? 'true' : ''}
              onChange={(event) => filterAttention(event.target.value === 'true')}
              className="w-full sm:w-44"
            >
              <option value="">All reviews</option>
              <option value="true">Needs attention</option>
            </Select>}

            {!isClient && <Select value={intakeStatus} onChange={(event) => updateFilter('intake_status', event.target.value)} className="w-full sm:w-44" aria-label="Profile completeness"><option value="">Any details</option><option value="incomplete">Details missing</option></Select>}
            {!isClient && (
              <Select
                value={configurationReviewStatus}
                onChange={(e) => updateFilter('configuration_review_status', e.target.value)}
                className="w-full sm:w-44"
                aria-label="Setup review status"
              >
                <option value="">Any setup</option>
                <option value="needs_review">Setup to check</option>
              </Select>
            )}
          </div>
        </div>

        <FilterChipRow ariaLabel="People to show" className="-mt-2 mb-6">
          <FilterChip label="Workers" active={!w9Intake && !notPaidRecently} onClick={() => updateFilter('w9_intake', '')} />
          <FilterChip label="Not paid in 60 days" active={notPaidRecently} count={companyMeta?.not_paid_recently_count}
            onClick={() => updateFilter('not_paid_recently', 'true')} />
          {onboardingPermissions && <>
            <FilterChip label="W-9 requested" active={w9Intake === 'only'} onClick={() => updateFilter('w9_intake', 'only')} />
            <FilterChip label="Everyone" active={w9Intake === 'include'} onClick={() => updateFilter('w9_intake', 'include')} />
          </>}
        </FilterChipRow>

        {/* Error State */}
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}
        {switchNotice && (
          <ActionFeedback tone="success" message={switchNotice}><span>{switchNotice}</span>
            <button
              type="button"
              onClick={() => setSwitchNotice(null)}
              className="shrink-0 rounded-md px-2 py-1 text-sm font-medium text-primary-700 transition-colors hover:bg-primary-100 hover:text-primary-900"
              aria-label="Dismiss company switch notice"
            >
              Dismiss
            </button></ActionFeedback>
        )}
        {saveNotice && (
          <ActionFeedback tone="success" message={saveNotice}><span>{saveNotice}</span>
            <button
              type="button"
              onClick={() => setSaveNotice(null)}
              className="shrink-0 rounded-md px-2 py-1 text-sm font-medium text-emerald-700 transition-colors hover:bg-emerald-100 hover:text-emerald-900"
              aria-label="Dismiss update notice"
            >
              Dismiss
            </button></ActionFeedback>
        )}

        {/* Loading State */}
        <div className="mb-2 flex min-h-6 justify-end"><UpdatingIndicator active={refreshing} /></div>
        {isLoading && !refreshing ? (
          <LoadingRegion label="Loading employees" className="space-y-3">
            <Skeleton className="h-11 w-32" />
            <Card className="px-4 py-1 sm:px-6"><ListRowsSkeleton rows={6} /></Card>
          </LoadingRegion>
        ) : companyEmployees.length === 0 && notPaidRecently && !narrowed && !error ? (
          <div className="text-center py-12">
            <Users className="mx-auto h-12 w-12 text-gray-400" />
            <h3 className="mt-2 text-sm font-medium text-gray-900">No one to check</h3>
            <p className="mt-1 text-sm text-gray-500">Everyone active was paid in the last 60 days, or is new.</p>
          </div>
        ) : companyEmployees.length === 0 ? (
          <div className="text-center py-12">
            <Users className="mx-auto h-12 w-12 text-gray-400" />
            <h3 className="mt-2 text-sm font-medium text-gray-900">No employees found</h3>
            <p className="mt-1 text-sm text-gray-500">
              {hasActiveFilters
                ? 'Try adjusting your filters.'
                : !canAddEmployee
                  ? 'There are no employees here yet.'
                : 'Get started by adding your first employee.'}
            </p>
            {!hasActiveFilters && canAddEmployee && (
              <div className="mt-6">
                <Button onClick={() => navigate(newEmployeePath(companyId, { returnTo }))}>
                  <Plus className="w-4 h-4 mr-2" />
                  Add Employee
                </Button>
              </div>
            )}
          </div>
        ) : (
          <div aria-busy={refreshing || undefined}>
            {notPaidRecently && <NotPaidRecentlyHelp reader={notPaidReader} firmName={firm} />}
            <div inert={refreshing} className={`space-y-6 transition-opacity duration-150 motion-reduce:transition-none ${refreshing ? 'opacity-60' : ''}`}>
              {grouped.map(({ type, label, employees: groupEmployees }) => {
                const isCollapsed = collapsedGroups.has(type);
                return (
                  <div key={type}>
                    <button
                      onClick={() => toggleGroup(type)}
                      className="mb-3 flex min-h-11 items-center gap-2 group cursor-pointer"
                    >
                      <ChevronDown className={`w-4 h-4 text-gray-400 transition-transform ${isCollapsed ? '-rotate-90' : ''}`} />
                      <h3 className="text-sm font-semibold text-gray-500 uppercase tracking-wider group-hover:text-gray-700">
                        {label}
                      </h3>
                      <span className={`inline-flex items-center rounded-full px-2 py-0.5 text-xs font-medium border ${TYPE_COLORS[type] || 'bg-gray-50 text-gray-700 border-gray-200'}`}>
                        {groupEmployees.length}
                      </span>
                    </button>
                    {!isCollapsed && (
                      <>
                        <div className="space-y-3 sm:hidden">
                          {groupEmployees.map((employee) => (
                            <EmployeeMobileCard
                              key={employee.id}
                              employee={employee}
                              departments={companyDepartments}
                              actionLabel="Open employee"
                              onOpen={() => openEmployee(employee.id)}
                              showReadiness={clientManaged}
                            />
                          ))}
                        </div>
                        <Card className="hidden sm:block [&_td]:px-4 [&_th]:px-4 [&_th]:normal-case [&_th]:tracking-normal">
                          <Table stickyHeader containerClassName="max-h-[32rem]">
                            <TableHeader>
                            <TableRow>
                              <SortableHead
                                label="Employee"
                                column="name"
                                activeColumn={sortBy}
                                direction={sortDirection}
                                onToggle={toggleSort}
                                stickyLeft
                                sentenceCase
                              />
                              <SortableHead
                                label="Department"
                                column="department"
                                activeColumn={sortBy}
                                direction={sortDirection}
                                onToggle={toggleSort}
                                sentenceCase
                              />
                              <SortableHead
                                label="Pay rate"
                                column="rate"
                                activeColumn={sortBy}
                                direction={sortDirection}
                                onToggle={toggleSort}
                                sentenceCase
                              />
                              <TableHead><span className="inline-flex min-h-11 items-center">Paid by</span></TableHead>
                              <SortableHead
                                label="Last paid"
                                column="last_paid"
                                activeColumn={sortBy}
                                direction={sortDirection}
                                onToggle={toggleSort}
                                sentenceCase
                              />
                              <SortableHead
                                label="Status"
                                column="status"
                                activeColumn={sortBy}
                                direction={sortDirection}
                                onToggle={toggleSort}
                                sentenceCase
                              />
                              <TableHead className="text-right"><span className="inline-flex min-h-11 items-center">Actions</span></TableHead>
                            </TableRow>
                          </TableHeader>
                          <TableBody>
                            {groupEmployees.map((employee, index) => (
                              <EmployeeTableRow
                                key={employee.id}
                                employee={employee}
                                departments={companyDepartments}
                                rowTone={index % 2 === 0 ? 'bg-white' : 'bg-slate-100'}
                                actionLabel="Open"
                                onOpen={() => openEmployee(employee.id)}
                                showReadiness={clientManaged}
                              />
                            ))}
                            </TableBody>
                          </Table>
                        </Card>
                      </>
                    )}
                  </div>
                );
              })}
            </div>

            {companyMeta && (
              <div className="mt-4 flex items-center justify-between">
                <p className="text-sm text-gray-500">
                  {companyMeta.total_count} employee{companyMeta.total_count !== 1 ? 's' : ''} total
                </p>
                {companyMeta.total_pages > 1 && (
                  <div className="flex gap-2">
                    <Button
                      variant="outline"
                      size="sm"
                      className="min-h-11 min-w-11 sm:min-h-11"
                      disabled={refreshing || companyMeta.current_page === 1}
                      onClick={() => updateFilter('page', String(companyMeta.current_page - 1))}
                    >
                      <ChevronLeft className="w-4 h-4" />
                    </Button>
                    <Button
                      variant="outline"
                      size="sm"
                      className="min-h-11 min-w-11 sm:min-h-11"
                      disabled={refreshing || companyMeta.current_page === companyMeta.total_pages}
                      onClick={() => updateFilter('page', String(companyMeta.current_page + 1))}
                    >
                      <ChevronRight className="w-4 h-4" />
                    </Button>
                  </div>
                )}
              </div>
            )}
          </div>
        )}
      </div>

      <EmployeeBulkImportModal
        key={companyId}
        readOnly={readOnlyWorkspace}
        open={!isClient && showBulkImport}
        onClose={() => setShowBulkImport(false)}
        onComplete={() => { setShowBulkImport(false); fetchEmployees(); }}
      />
      {onboardingPermissions?.add_contractor && (
        <AddW9ContractorDialog
          open={showAddContractor}
          onOpenChange={setShowAddContractor}
          companyId={companyId}
          audience={isClient ? 'client' : 'staff'}
          onAdded={(contractor) => {
            setShowAddContractor(false);
            openEmployee(contractor.id);
          }}
        />
      )}
    </div>
  );
}

function EmployeeMobileCard({
  employee,
  departments,
  actionLabel,
  onOpen,
  showReadiness,
}: {
  employee: Employee;
  departments: (Department & { employee_count: number })[];
  actionLabel: string;
  onOpen: () => void;
  showReadiness: boolean;
}) {
  const status = employeeStatusBadge(employee);
  const deptName = departments.find(d => d.id === employee.department_id)?.name;
  const activeWageRates = (employee.wage_rates || []).filter((rate) => rate.active !== false);
  const supportsHourlyMultiRate =
    employee.employment_type === 'hourly' ||
    (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly');
  const hasMultipleRates = supportsHourlyMultiRate && activeWageRates.length > 1;
  const payRateLabel = hasMultipleRates
    ? `${activeWageRates.length} hourly rates`
    : employee.employment_type === 'salary' && (employee.salary_type === 'variable' || employee.pay_rate === 0)
      ? 'Variable'
      : employee.employment_type === 'hourly'
        ? `${formatCurrency(employee.pay_rate)}/hr`
        : employee.employment_type === 'contractor'
          ? employee.contractor_pay_type === 'hourly'
            ? `${formatCurrency(employee.pay_rate)}/hr`
            : `${formatCurrency(employee.pay_rate)}/period`
          : employee.salary_type === 'per_period'
            ? `${formatCurrency(employee.pay_rate)}/period`
            : `${formatCurrency(employee.pay_rate)}/yr`;

  return (
    <MobileRecordCard>
      <div className="flex items-start gap-3">
        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full bg-primary-100 text-sm font-semibold text-primary-700">
          {getInitials(employee.first_name, employee.last_name)}
        </div>
        <div className="min-w-0 flex-1">
          <div className="flex items-start justify-between gap-3">
            <div className="min-w-0">
              <button type="button" onClick={onOpen} className="inline-flex min-h-11 max-w-full items-center truncate text-left font-semibold text-primary-800 hover:text-primary-950 hover:underline">
                {employee.first_name} {employee.last_name}
              </button>
              {employee.email && <p className="truncate text-sm text-neutral-500">{employee.email}</p>}
            </div>
            <div className="flex flex-col items-end gap-2">
              <Badge variant={status.variant}>{status.label}</Badge>
              {employee.intake_readiness?.profile_incomplete && <Badge variant="warning">Profile incomplete</Badge>}
              {employee.w9_intake_pending && <Badge variant="info">{employee.w9_intake_closed_at ? 'W-9 intake closed' : 'W-9 requested'}</Badge>}
              {employee.configuration_review_status === 'needs_review' && <Badge variant="warning">Setup review</Badge>}
            </div>
          </div>
          {showReadiness && employee.readiness && <div className="mt-2"><EmployeeReadinessBadge status={employee.readiness.status} /></div>}
          <div className="mt-4 grid grid-cols-2 gap-3">
            <MobileField label="Department" value={deptName || '—'} />
            <MobileField label="Pay" value={payRateLabel} />
            <MobileField label="Paid by" value={showReadiness && paymentMethodMissing(employee.readiness) ? 'Not chosen' : employeePaymentDelivery(employee).label} />
            <MobileField label={paydayAhead(employee.last_paid_on) ? 'Payday' : 'Last paid'} value={lastPaidDay(employee)} />
          </div>
          {!showReadiness && !employee.payment_delivery_method && <p className="mt-2 text-xs font-medium text-amber-700">Payment method not reviewed</p>}
          {hasMultipleRates && (
            <div className="mt-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3">
              {activeWageRates.map((rate, index) => (
                <p key={wageRateRowKey(employee.id, rate, index)} className="text-xs text-neutral-600">
                  <span className="font-semibold text-neutral-900">{rate.label}</span> {formatCurrency(rate.rate)}/hr
                </p>
              ))}
            </div>
          )}
          <MobileCardActions>
            <Button variant="outline" size="sm" className="min-h-11 sm:min-h-11" onClick={onOpen}>{actionLabel}</Button>
          </MobileCardActions>
        </div>
      </div>
    </MobileRecordCard>
  );
}

function EmployeeTableRow({
  employee,
  departments,
  rowTone,
  actionLabel,
  onOpen,
  showReadiness,
}: {
  employee: Employee;
  departments: (Department & { employee_count: number })[];
  rowTone: string;
  actionLabel: string;
  onOpen: () => void;
  showReadiness: boolean;
}) {
  const status = employeeStatusBadge(employee);
  const deptName = departments.find(d => d.id === employee.department_id)?.name;
  const activeWageRates = (employee.wage_rates || []).filter((rate) => rate.active !== false);
  const supportsHourlyMultiRate =
    employee.employment_type === 'hourly' ||
    (employee.employment_type === 'contractor' && employee.contractor_pay_type === 'hourly');
  const hasMultipleRates = supportsHourlyMultiRate && activeWageRates.length > 1;

  return (
    <TableRow className={rowTone}>
      <TableCell stickyLeft className={rowTone}>
        <div className="flex items-center gap-3">
          <div className="w-10 h-10 bg-primary-100 rounded-full flex items-center justify-center">
            <span className="text-primary-700 font-medium text-sm">
              {getInitials(employee.first_name, employee.last_name)}
            </span>
          </div>
          <div>
            <button type="button" onClick={onOpen} className="inline-flex min-h-11 items-center text-left font-medium text-primary-800 hover:text-primary-950 hover:underline">
              {employee.first_name} {employee.last_name}
            </button>
            {employee.email && (
              <p className="text-sm text-gray-500">{employee.email}</p>
            )}
          </div>
        </div>
      </TableCell>
      <TableCell>
        <span className="text-sm text-gray-700">
          {deptName || '—'}
        </span>
      </TableCell>
      <TableCell>
        <div className="space-y-1">
          {hasMultipleRates ? (
            <div className="space-y-1">
              {activeWageRates.map((rate, index) => (
                <div key={wageRateRowKey(employee.id, rate, index)} className="text-xs">
                  <span className="font-medium text-gray-900">{rate.label}</span>{' '}
                  <span className="text-gray-500">{formatCurrency(rate.rate)}/hr</span>
                </div>
              ))}
            </div>
          ) : (
            <span className="font-medium text-gray-900">
              {employee.employment_type === 'salary' && (employee.salary_type === 'variable' || employee.pay_rate === 0)
                ? 'Variable'
                : employee.employment_type === 'hourly'
                ? `${formatCurrency(employee.pay_rate)}/hr`
                : employee.employment_type === 'contractor'
                ? employee.contractor_pay_type === 'hourly'
                  ? `${formatCurrency(employee.pay_rate)}/hr`
                  : `${formatCurrency(employee.pay_rate)}/period`
                : employee.salary_type === 'per_period'
                ? `${formatCurrency(employee.pay_rate)}/period`
                : `${formatCurrency(employee.pay_rate)}/yr`}
            </span>
          )}
          {hasMultipleRates && (
            <p className="text-xs text-gray-500">
              {activeWageRates.length} hourly rates configured
            </p>
          )}
        </div>
      </TableCell>
      <TableCell>
        <span className="text-sm font-medium text-neutral-900">{showReadiness && paymentMethodMissing(employee.readiness) ? 'Not chosen' : employeePaymentDelivery(employee).label}</span>
        {!showReadiness && !employee.payment_delivery_method && <span className="block text-xs text-amber-700">Not reviewed</span>}
      </TableCell>
      <TableCell>
        <span className="text-sm text-gray-700">{paydayAhead(employee.last_paid_on) && 'Payday '}<span className="whitespace-nowrap">{lastPaidDay(employee)}</span></span>
      </TableCell>
      <TableCell>
        <div className="flex flex-col items-start gap-2">
          <Badge variant={status.variant}>{status.label}</Badge>
          {showReadiness && employee.readiness && <EmployeeReadinessBadge status={employee.readiness.status} />}
          {employee.intake_readiness?.profile_incomplete && <Badge variant="warning">Profile incomplete</Badge>}
          {employee.w9_intake_pending && <Badge variant="info">{employee.w9_intake_closed_at ? 'W-9 intake closed' : 'W-9 requested'}</Badge>}
              {employee.configuration_review_status === 'needs_review' && <Badge variant="warning">Setup review</Badge>}
        </div>
      </TableCell>
      <TableCell className="text-right">
        <Button 
          variant="ghost" 
          size="sm"
          className="min-h-11 sm:min-h-11"
          onClick={onOpen}
        >
          {actionLabel}
        </Button>
      </TableCell>
    </TableRow>
  );
}

function SortableHead({
  label,
  column,
  activeColumn,
  direction,
  onToggle,
  className,
  stickyLeft = false,
  sentenceCase = false,
}: {
  label: string;
  column: SortColumn;
  activeColumn: SortColumn;
  direction: 'asc' | 'desc';
  onToggle: (column: SortColumn) => void;
  className?: string;
  stickyLeft?: boolean;
  sentenceCase?: boolean;
}) {
  const Icon = activeColumn !== column ? ArrowUpDown : direction === 'asc' ? ArrowUp : ArrowDown;

  return (
    <TableHead stickyLeft={stickyLeft} className={className}>
      <button
        type="button"
        onClick={() => onToggle(column)}
        className={sentenceCase
          ? 'inline-flex min-h-11 items-center gap-1.5 rounded text-left text-xs font-medium text-neutral-600 transition-colors hover:text-neutral-900'
          : 'inline-flex items-center gap-1.5 rounded text-left text-xs font-medium uppercase tracking-wider text-gray-500 transition-colors hover:text-gray-700'}
      >
        <span>{label}</span>
        <Icon className="h-3.5 w-3.5" />
      </button>
    </TableHead>
  );
}
