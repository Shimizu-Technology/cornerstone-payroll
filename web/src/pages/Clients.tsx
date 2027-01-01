import { isReverificationCancelledError } from '@clerk/react/errors';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { sendPayrollApprovalRequest } from '@/services/payroll-approval-api';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { useFeedbackState, useFeedback, ActionFeedback } from '@/components/ui/action-feedback';
import { Fragment, useState, useEffect, useCallback, useId, useRef, type ReactElement } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router';
import { Plus, Building2, Check, X, Pencil, FlaskConical, ShieldCheck, AlertTriangle, ArrowRight, RefreshCw, Archive, RotateCcw, Clock3 } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { Card } from '@/components/ui/card';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Input } from '@/components/ui/input';
import { NumericInput } from '@/components/ui/numeric-input';
import { Select } from '@/components/ui/select';
import {
  Table, TableBody, TableCell, TableHead, TableHeader, TableRow,
} from '@/components/ui/table';
import { Badge } from '@/components/ui/badge';
import { DemoBadge } from '@/components/ui/demo-badge';
import { HelpTip } from '@/components/ui/help-tip';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { TestWorkspaceGuide, WorkspaceRoleGuide } from '@/components/test-workspaces/TestWorkspaceGuides';
import { companiesApi, ApiError } from '@/services/api';
import { RecordCreatorLine } from '@/components/records/RecordCreatorLine';
import { RecordHistoryPanel } from '@/components/records/RecordHistoryPanel';
import { PortalAlertRecipientsPanel } from '@/components/client-portal/PortalAlertRecipientsPanel';
import { ClientCapacityNotice } from '@/components/clients/ClientCapacityNotice';
import { NewClientPaydays } from '@/components/clients/NewClientPaydays';
import { EMPTY_NEW_CLIENT_PAYDAYS, newClientPaySchedule, type NewClientPaydaysValue, type PaydayPreviewState } from '@/lib/newClientPaydays';
import { capacityFromRefusal, newClientApi, newClientRequestKey, type ClientCapacity, type PreviewPayday } from '@/services/newClient';
import type { CompanyDetail, CompanyListItem, CompanyFormData, MigrationPromotionPreview, MigrationRehearsalPreview, PromotionPaymentDisposition, TestWorkspaceCopyMode, TestWorkspacePreview } from '@/services/api';
import { useCompany } from '@/contexts/CompanyContext';
import { useAuth } from '@/contexts/AuthContext';

const payFrequencyOptions = [
  { value: 'biweekly', label: 'Biweekly' },
  { value: 'weekly', label: 'Weekly' },
  { value: 'semimonthly', label: 'Semi-monthly' },
  { value: 'monthly', label: 'Monthly' },
];

const checkStockOptions = [
  { value: 'top_check', label: 'Top Check' },
  { value: 'bottom_check', label: 'Bottom Check' },
  { value: 'first_hawaiian_4up', label: 'First Hawaiian 4-Up' },
];

const emptyForm: CompanyFormData = {
  name: '',
  ein: '',
  pay_frequency: 'biweekly',
  address_line1: '',
  address_line2: '',
  city: '',
  state: '',
  zip: '',
  phone: '',
  email: '',
  bank_name: '',
  bank_address: '',
  check_stock_type: 'top_check',
  next_check_number: 1001,
  simple_payroll_register_enabled: false,
  historical_payroll_enabled: false,
  client_payroll_approval_required: false,
};

function formatEIN(value: string): string {
  const digits = value.replace(/\D/g, '').slice(0, 9);
  if (digits.length <= 2) return digits;
  return `${digits.slice(0, 2)}-${digits.slice(2)}`;
}

function formatBytes(value = 0): string {
  if (value < 1024) return `${value} B`;
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`;
  return `${(value / (1024 * 1024)).toFixed(1)} MB`;
}

function formatMoney(value: number | string): string {
  return Number(value).toLocaleString('en-US', { style: 'currency', currency: 'USD' });
}

const isTestWorkspace = (company: CompanyListItem): boolean =>
  company.test_workspace ?? company.payroll_environment === 'migration_rehearsal';

const testWorkspaceLabel = (company: CompanyListItem): string =>
  company.test_workspace_purpose_label || 'Test workspace';

const isReadOnlyWorkspace = (company: CompanyListItem): boolean =>
  company.test_workspace_read_only === true || company.test_workspace_purpose === 'backup_snapshot' || Boolean(company.test_workspace_sealed_at) || Boolean(company.test_workspace_archived_at) || company.test_workspace_expired === true;

const isExpiredWorkspace = (company: CompanyListItem): boolean =>
  company.test_workspace_expired === true || Boolean(company.test_workspace_expires_at && new Date(company.test_workspace_expires_at) <= new Date());

const testWorkspaceOpenLabel = (company: CompanyListItem): string => {
  if (company.test_workspace_purpose === 'backup_snapshot') return 'Open backup';
  if (company.test_workspace_sealed_at) return 'Open read-only';
  return 'Open test';
};

interface SettingToggleProps {
  disabled?: boolean;
  checked: boolean;
  label: string;
  description?: string;
  onToggle: () => void;
}

function SettingToggle({ checked, label, description, onToggle, disabled }: SettingToggleProps): ReactElement {
  const switchId = useId();
  const labelId = `${switchId}-label`;
  const descriptionId = description ? `${switchId}-description` : undefined;

  return (
    <div className="flex items-start gap-4 rounded-lg border border-neutral-200 bg-neutral-50 p-4">
      <button
        id={switchId}
        type="button"
        role="switch"
        aria-checked={checked}
        aria-labelledby={labelId}
        aria-describedby={descriptionId}
        onClick={onToggle}
        disabled={disabled}
        className={`relative mt-0.5 inline-flex h-6 w-11 shrink-0 items-center rounded-full transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 ${
          checked ? 'bg-blue-600' : 'bg-neutral-300'
        }`}
      >
        <span
          className={`inline-block h-4 w-4 transform rounded-full bg-white transition-transform ${
            checked ? 'translate-x-6' : 'translate-x-1'
          }`}
        />
      </button>
      <div>
        <label id={labelId} htmlFor={switchId} className="cursor-pointer text-xs font-medium text-neutral-600">{label}</label>
        {description && <p id={descriptionId} className="mt-1 text-xs leading-5 text-neutral-600">{description}</p>}
      </div>
    </div>
  );
}

/** A sandbox or training replay copy gives its staff access when it's made or retried. */
function workspaceGivesAccess(company: CompanyListItem): boolean {
  return company.test_workspace_purpose === 'sandbox' || company.test_workspace_purpose === 'training_replay';
}

export function Clients() {
  const navigate = useNavigate();
  const { hash, search, key: locationKey } = useLocation();
  const rawEdit = new URLSearchParams(search).get('edit');
  const editCompanyId = rawEdit && /^\d+$/.test(rawEdit) ? Number(rawEdit) : null;
  const editField = ['#name', '#ein', '#address_line1'].includes(hash) ? hash.slice(1) : null;
  // Sign in as or View As: no test workspace is made, retried, archived or restored,
  // since each gives or takes away staff and practice logins' access (the server refuses them).
  const supportSession = useSupportSession();
  const rehearsalNameId = useId();
  const workspaceNameId = useId();
  const renameNameId = useId();
  const clientFormId = useId();
  const { refreshCompanies, switchCompany, activeOrganizationId, activeCompanyId, companies: switchableCompanies } = useCompany();
  const { user, isAdmin: canManageClients, isAccountant, isManager, hasCapability } = useAuth();
  const canSeeRecordHistory = hasCapability('staff_workspace');
  const { notify } = useFeedback();
  const renameScope = `${user?.id ?? ''}:${activeOrganizationId ?? ''}:${activeCompanyId ?? ''}:${canManageClients}`;
  const renamePermissionScope = `${user?.id ?? ''}:${activeOrganizationId ?? ''}:${canManageClients}`;
  const renamePermissionScopeRef = useRef(renamePermissionScope);
  renamePermissionScopeRef.current = renamePermissionScope;
  const renameScopeRef = useRef(renameScope);
  renameScopeRef.current = renameScope;
  const renameMountedRef = useRef(true);
  const renameRequestRef = useRef(0);
  const renameBusyRef = useRef(false);
  const [renameClient, setRenameClient] = useState<CompanyListItem | null>(null);
  const [renameName, setRenameName] = useState('');
  const [renaming, setRenaming] = useState(false);
  const [renameError, setRenameError, renameErrorAttempt] = useFeedbackState<string | null>(null);

  useEffect(() => {
    renameMountedRef.current = true;
    return () => {
      renameMountedRef.current = false;
      renameRequestRef.current += 1;
    };
  }, []);

  useEffect(() => {
    renameRequestRef.current += 1;
    renameBusyRef.current = false;
    setRenameClient(null);
    setRenaming(false);
    setRenameError(null);
  }, [renameScope, setRenameError]);
  const canEditAssignedClients = canManageClients || isAccountant || isManager;
  // Mirrors the server's full client edit: organization admins anywhere, and
  // client administrators (managers, delegated accountants) on live clients.
  const canRenameClient = (client: CompanyListItem) => !isReadOnlyWorkspace(client)
    && (canManageClients || (!isTestWorkspace(client) && client.client_capabilities?.includes('manage_client_administration') === true));
  const [companies, setCompanies] = useState<CompanyListItem[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);

  const [showForm, setShowForm] = useState(false);
  const [editingId, setEditingId] = useState<number | null>(null);
  const [editingCompanyDetails, setEditingCompanyDetails] = useState<CompanyDetail | null>(null);
  const [savedClientApprovalRequired, setSavedClientApprovalRequired] = useState(false);
  const [editableFields, setEditableFields] = useState<string[] | null>(null);
  const [editingCompanyType, setEditingCompanyType] = useState<'client' | 'demo' | null>(null);
  const [editingCanAdminister, setEditingCanAdminister] = useState(false);
  const [editingIsTestWorkspace, setEditingIsTestWorkspace] = useState(false);
  const handledEditNavigationRef = useRef<string | null>(null);
  const editRequestRef = useRef(0);
  const canEditField = (field: keyof CompanyFormData) => editableFields ? editableFields.includes(field) : canManageClients || ['phone', 'email', 'address_line1', 'address_line2', 'city', 'state', 'zip'].includes(field);
  const canEditCore = canEditField('bank_name') || canEditField('check_stock_type') || canEditField('simple_payroll_register_enabled');
  const [form, setForm] = useState<CompanyFormData>({ ...emptyForm });
  const formatOptions = editingCompanyDetails?.payroll_file_format_options ?? [];
  const selectedFormats = form.payroll_intake_source_types ?? [];
  const primaryFormat = form.payroll_intake_primary_portal_source ?? null;
  const portalFormats = formatOptions.filter(option => option.portal_submittable && selectedFormats.includes(option.key));
  // How this client runs and Pay period files link straight to Payroll file formats.
  const payrollFileFormatsRef = useRef<HTMLFieldSetElement>(null);
  const editJumpRef = useRef<string | null>(null);
  useEffect(() => {
    if (!showForm || editJumpRef.current !== locationKey) return;
    if (editField) {
      const field = document.getElementById(`${clientFormId}-${editField}`);
      if (!field) return;
      editJumpRef.current = null;
      field.scrollIntoView?.({ block: 'center' });
      field.focus({ preventScroll: true });
      return;
    }
    const fieldset = payrollFileFormatsRef.current;
    if (!fieldset) return;
    editJumpRef.current = null;
    const control = fieldset.querySelector<HTMLElement>('select:not(:disabled)')
      ?? fieldset.querySelector<HTMLElement>('input[data-portal-format]:not(:disabled)');
    fieldset.scrollIntoView?.({ block: 'start' });
    control?.focus({ preventScroll: true });
  }, [clientFormId, editField, editingId, formatOptions.length, locationKey, showForm]);
  const [saving, setSaving] = useState(false);
  const [formError, setFormError, formErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // New client: the firm's client count before anything is typed, and its paydays.
  const [capacity, setCapacity] = useState<ClientCapacity | null>(null);
  const [capacityStatus, setCapacityStatus] = useState<'idle' | 'loading' | 'ready' | 'unavailable'>('idle');
  const [limitReachedAtOpen, setLimitReachedAtOpen] = useState(false);
  const capacityRequestRef = useRef(0);
  // One key per New client form: a repeated Create gets the first client back.
  const newClientKeyRef = useRef(newClientRequestKey());
  // Set before the first await, so a second click can't send a second Create.
  const savingRef = useRef(false);
  const [paydays, setPaydays] = useState<NewClientPaydaysValue>(EMPTY_NEW_CLIENT_PAYDAYS);
  const [paydayPreview, setPaydayPreview] = useState<PaydayPreviewState>({ status: 'idle' });
  const [createdClient, setCreatedClient] = useState<{ id: number; name: string; paydays: PreviewPayday[] | null } | null>(null);
  const [loadingEditId, setLoadingEditId] = useState<number | null>(null);
  const cancelPendingEdit = useCallback((): void => {
    editRequestRef.current += 1;
    editJumpRef.current = null;
    setLoadingEditId(null);
  }, []);
  const [workspaceBuilderOpen, setWorkspaceBuilderOpen] = useState(false);
  const [workspaceBuilderSourceId, setWorkspaceBuilderSourceId] = useState<number | null>(null);
  const [workspacePreview, setWorkspacePreview] = useState<TestWorkspacePreview | null>(null);
  const [workspaceName, setWorkspaceName] = useState('');
  const [workspaceCopyMode, setWorkspaceCopyMode] = useState<TestWorkspaceCopyMode>('all_committed');
  const [workspaceExcludedPayrolls, setWorkspaceExcludedPayrolls] = useState(2);
  const [workspaceCutoffPayPeriodId, setWorkspaceCutoffPayPeriodId] = useState<number | null>(null);
  const [workspaceExpirationDays, setWorkspaceExpirationDays] = useState<30 | 60 | 90 | 180>(90);
  const [workspaceAssignments, setWorkspaceAssignments] = useState<Record<number, 'operator' | 'reviewer' | 'workspace_admin'>>({});
  const [workspaceConfirmed, setWorkspaceConfirmed] = useState(false);
  const [loadingWorkspacePreview, setLoadingWorkspacePreview] = useState(false);
  const [creatingWorkspace, setCreatingWorkspace] = useState(false);
  const [workspaceError, setWorkspaceError, workspaceErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const workspacePreviewRequestIdRef = useRef(0);
  const [showArchivedWorkspaces, setShowArchivedWorkspaces] = useState(false);
  const [archiveWorkspace, setArchiveWorkspace] = useState<CompanyListItem | null>(null);
  const [workspaceLifecycleId, setWorkspaceLifecycleId] = useState<number | null>(null);
  const [rehearsalSourceId, setRehearsalSourceId] = useState<number | null>(null);
  const [rehearsalPreview, setRehearsalPreview] = useState<MigrationRehearsalPreview | null>(null);
  const [rehearsalName, setRehearsalName] = useState('');
  const [loadingRehearsal, setLoadingRehearsal] = useState(false);
  const [creatingRehearsal, setCreatingRehearsal] = useState(false);
  const [rehearsalConfirmed, setRehearsalConfirmed] = useState(false);
  const [rehearsalError, setRehearsalError, rehearsalErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [retryingRehearsalId, setRetryingRehearsalId] = useState<number | null>(null);
  const [promotionRehearsalId, setPromotionRehearsalId] = useState<number | null>(null);
  const [promotionPreview, setPromotionPreview] = useState<MigrationPromotionPreview | null>(null);
  const [loadingPromotion, setLoadingPromotion] = useState(false);
  const [promotionAction, setPromotionAction] = useState<'backup' | 'apply' | null>(null);
  const [promotionConfirmed, setPromotionConfirmed] = useState(false);
  const [promotionDispositions, setPromotionDispositions] = useState<Record<number, PromotionPaymentDisposition>>({});
  const [promotionError, setPromotionError, promotionErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [promotionNotice, setPromotionNotice] = useState<string | null>(null);
  const promotionPreviewRequestIdRef = useRef(0);
  const productionCompanies = companies.filter(company => !isTestWorkspace(company));
  const testWorkspaces = companies.filter(isTestWorkspace);
  const activeTestWorkspaces = testWorkspaces.filter(company => !company.test_workspace_archived_at);
  const archivedTestWorkspaces = testWorkspaces.filter(company => Boolean(company.test_workspace_archived_at));
  const allPromotionDispositionsSelected = Boolean(promotionPreview?.source_periods.length) &&
    promotionPreview!.source_periods.every(period => Boolean(promotionDispositions[period.id]));
  const groupedCompanies = [
    { label: productionCompanies.every(company => company.demo) ? 'Companies' : 'Production clients', companies: productionCompanies },
    { label: 'Test workspaces', companies: activeTestWorkspaces },
    ...(showArchivedWorkspaces ? [{ label: 'Archived test workspaces', companies: archivedTestWorkspaces }] : []),
  ].filter(group => group.companies.length > 0);
  const orderedCompanies = groupedCompanies.flatMap(group => group.companies);
  const groupStartLabels = new Map(groupedCompanies.map(group => [group.companies[0].id, group.label]));

  const load = useCallback(async (quiet = false) => {
    try {
      if (!quiet) setLoading(true);
      setError(null);
      const data = await companiesApi.list();
      setCompanies(data.companies);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load clients');
    } finally {
      if (!quiet) setLoading(false);
    }
  }, [setError]);

  useEffect(() => { load(); }, [load]);

  useEffect(() => {
    if (!companies.some(company => company.migration_rehearsal_status === 'pending')) return;
    const timer = window.setTimeout(() => {
      void Promise.all([load(true), refreshCompanies()]);
    }, 3000);
    return () => window.clearTimeout(timer);
  }, [companies, load, refreshCompanies]);

  useEffect(() => {
    if (!workspaceBuilderOpen || !workspaceBuilderSourceId) {
      setWorkspacePreview(null);
      return;
    }

    const requestId = ++workspacePreviewRequestIdRef.current;
    setWorkspacePreview(null);
    setLoadingWorkspacePreview(true);
    setWorkspaceError(null);
    setWorkspaceConfirmed(false);
    void companiesApi.testWorkspacePreview(workspaceBuilderSourceId, {
      copy_mode: workspaceCopyMode,
      excluded_payrolls: workspaceCopyMode === 'exclude_recent' ? workspaceExcludedPayrolls : undefined,
      cutoff_pay_period_id: workspaceCopyMode === 'through_pay_period' && workspaceCutoffPayPeriodId
        ? workspaceCutoffPayPeriodId
        : undefined,
    }).then(response => {
      if (workspacePreviewRequestIdRef.current === requestId) setWorkspacePreview(response.test_workspace);
    }).catch(err => {
      if (workspacePreviewRequestIdRef.current === requestId) {
        setWorkspaceError(err instanceof Error ? err.message : 'Could not preview the test workspace');
      }
    }).finally(() => {
      if (workspacePreviewRequestIdRef.current === requestId) setLoadingWorkspacePreview(false);
    });
  }, [workspaceBuilderOpen, workspaceBuilderSourceId, workspaceCopyMode, workspaceExcludedPayrolls, workspaceCutoffPayPeriodId, setWorkspaceError]);

  const refreshPromotionPreview = useCallback(async (rehearsalId: number, quiet = false) => {
    const requestId = ++promotionPreviewRequestIdRef.current;
    if (!quiet) setLoadingPromotion(true);
    setPromotionError(null);
    try {
      const response = await companiesApi.migrationPromotionPreview(rehearsalId);
      if (promotionPreviewRequestIdRef.current === requestId) {
        setPromotionPreview(response.migration_promotion);
        setPromotionDispositions(current => Object.fromEntries(
          response.migration_promotion.source_periods
            .filter(period => current[period.id])
            .map(period => [period.id, current[period.id]]),
        ));
        setPromotionConfirmed(false);
      }
    } catch (err) {
      if (promotionPreviewRequestIdRef.current === requestId) {
        setPromotionError(err instanceof Error ? err.message : 'Could not check the rehearsal promotion');
      }
    } finally {
      if (!quiet && promotionPreviewRequestIdRef.current === requestId) setLoadingPromotion(false);
    }
  }, [setPromotionError]);

  useEffect(() => {
    if (!promotionRehearsalId || promotionPreview?.backup?.status !== 'pending') return;
    const timer = window.setTimeout(() => {
      void refreshPromotionPreview(promotionRehearsalId, true);
      void load(true);
    }, 3000);
    return () => window.clearTimeout(timer);
  }, [load, promotionPreview, promotionRehearsalId, refreshPromotionPreview]);

  const handleOpenRehearsal = async (company: CompanyListItem) => {
    setWorkspaceBuilderOpen(false);
    handleClosePromotion();
    setRehearsalSourceId(company.id);
    setRehearsalPreview(null);
    setRehearsalName(`${company.name} Migration Test`);
    setRehearsalConfirmed(false);
    setRehearsalError(null);
    setLoadingRehearsal(true);
    try {
      const response = await companiesApi.migrationRehearsalPreview(company.id);
      setRehearsalPreview(response.migration_rehearsal);
    } catch (err) {
      setRehearsalError(err instanceof Error ? err.message : 'Could not prepare the rehearsal preview');
    } finally {
      setLoadingRehearsal(false);
    }
  };

  const handleCloseRehearsal = useCallback(() => {
    setRehearsalSourceId(null);
    setRehearsalPreview(null);
    setRehearsalConfirmed(false);
    setRehearsalError(null);
  }, [setRehearsalError]);

  const handleCreateRehearsal = async () => {
    if (!rehearsalSourceId || !rehearsalPreview?.historical_import_batch_id || !rehearsalConfirmed) return;
    setCreatingRehearsal(true);
    setRehearsalError(null);
    try {
      await companiesApi.createMigrationRehearsal(rehearsalSourceId, {
        name: rehearsalName.trim(),
        historical_import_batch_id: rehearsalPreview.historical_import_batch_id,
        acknowledgement: 'CREATE MIGRATION REHEARSAL',
      });
      handleCloseRehearsal();
      await load();
      await refreshCompanies();
    } catch (err) {
      setRehearsalError(err instanceof Error ? err.message : 'Could not create the migration rehearsal');
    } finally {
      setCreatingRehearsal(false);
    }
  };

  const handleOpenPromotion = (company: CompanyListItem) => {
    handleCloseWorkspaceBuilder();
    handleCloseRehearsal();
    setPromotionRehearsalId(company.id);
    setPromotionPreview(null);
    setPromotionDispositions({});
    setPromotionConfirmed(false);
    setPromotionError(null);
    setPromotionNotice(null);
    void refreshPromotionPreview(company.id);
  };

  const handleClosePromotion = useCallback(() => {
    promotionPreviewRequestIdRef.current += 1;
    setPromotionRehearsalId(null);
    setPromotionPreview(null);
    setPromotionDispositions({});
    setPromotionConfirmed(false);
    setPromotionError(null);
    setPromotionAction(null);
  }, [setPromotionError]);

  const handleCreatePromotionBackup = async () => {
    if (!promotionRehearsalId || !promotionPreview?.ready_to_back_up || !promotionConfirmed) return;
    setPromotionAction('backup');
    setPromotionError(null);
    try {
      await companiesApi.createMigrationPromotionBackup(promotionRehearsalId, 'CREATE READ-ONLY BACKUP');
      await Promise.all([load(true), refreshCompanies()]);
      await refreshPromotionPreview(promotionRehearsalId, true);
    } catch (err) {
      setPromotionError(err instanceof Error ? err.message : 'Could not create the clean-client backup');
    } finally {
      setPromotionAction(null);
    }
  };

  const handleApplyPromotion = async () => {
    if (!promotionRehearsalId || !promotionPreview?.ready_to_apply || !promotionConfirmed ||
      !promotionPreview.source_periods.every(period => promotionDispositions[period.id])) return;
    setPromotionAction('apply');
    setPromotionError(null);
    try {
      const response = await companiesApi.applyMigrationPromotion(
        promotionRehearsalId,
        'APPLY REHEARSAL TO LIVE CLIENT',
        promotionDispositions,
      );
      const targetName = response.company.name;
      handleClosePromotion();
      setPromotionNotice(`${targetName} now has the verified rehearsal setup and both migrated payrolls.`);
      await Promise.all([load(), refreshCompanies()]);
    } catch (err) {
      setPromotionError(err instanceof Error ? err.message : 'Could not apply the rehearsal to the clean client');
    } finally {
      setPromotionAction(null);
    }
  };

  const handleRetryWorkspace = async (company: CompanyListItem) => {
    setRetryingRehearsalId(company.id);
    setError(null);
    try {
      if (company.test_workspace_purpose === 'sandbox') {
        await companiesApi.retryTestWorkspace(company.id);
      } else if (company.test_workspace_purpose === 'training_replay') {
        await companiesApi.retryTrainingReplay(company.id);
      } else {
        await companiesApi.retryMigrationRehearsal(company.id);
      }
      await load();
      await refreshCompanies();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not retry the test workspace copy');
    } finally {
      setRetryingRehearsalId(null);
    }
  };

  const handleOpenReadyRehearsal = (companyId: number) => {
    switchCompany(companyId);
    navigate(`/companies/${companyId}/pay-runs`);
  };

  const handleAddNew = useCallback(() => {
    cancelPendingEdit();
    setWorkspaceBuilderOpen(false);
    handleCloseRehearsal();
    handleClosePromotion();
    setEditingId(null);
    setForm({ ...emptyForm });
    setPaydays(EMPTY_NEW_CLIENT_PAYDAYS);
    setPaydayPreview({ status: 'idle' });
    setCreatedClient(null);
    setFormError(null);
    setShowForm(true);
    newClientKeyRef.current = newClientRequestKey();
    const requestId = ++capacityRequestRef.current;
    setCapacity(null);
    setLimitReachedAtOpen(false);
    setCapacityStatus('loading');
    newClientApi.capacity().then((response) => {
      if (capacityRequestRef.current !== requestId) return;
      setCapacity(response.client_capacity);
      setLimitReachedAtOpen(response.client_capacity.at_limit);
      setCapacityStatus('ready');
    }).catch(() => {
      if (capacityRequestRef.current === requestId) setCapacityStatus('unavailable');
    });
  }, [cancelPendingEdit, handleCloseRehearsal, handleClosePromotion, setFormError]);

  const [searchParams, setSearchParams] = useSearchParams();
  useEffect(() => {
    if (searchParams.get('add') !== '1') return;
    setSearchParams(current => {
      const next = new URLSearchParams(current);
      next.delete('add');
      return next;
    }, { replace: true });
    if (canManageClients) handleAddNew();
  }, [searchParams, setSearchParams, canManageClients, handleAddNew]);

  const handleOpenWorkspaceBuilder = () => {
    cancelPendingEdit();
    setShowForm(false);
    handleCloseRehearsal();
    handleClosePromotion();
    const source = productionCompanies.length === 1 ? productionCompanies[0] : null;
    setWorkspaceBuilderSourceId(source?.id ?? null);
    setWorkspaceName(source ? `${source.name} Test Workspace` : '');
    setWorkspaceCopyMode('all_committed');
    setWorkspaceExcludedPayrolls(2);
    setWorkspaceCutoffPayPeriodId(null);
    setWorkspaceExpirationDays(90);
    setWorkspaceAssignments({});
    setWorkspaceConfirmed(false);
    setWorkspaceError(null);
    setWorkspaceBuilderOpen(true);
  };

  const handleCloseWorkspaceBuilder = () => {
    workspacePreviewRequestIdRef.current += 1;
    setWorkspaceBuilderOpen(false);
    setWorkspaceBuilderSourceId(null);
    setWorkspacePreview(null);
    setWorkspaceAssignments({});
    setWorkspaceConfirmed(false);
    setWorkspaceError(null);
  };

  const handleSelectWorkspaceSource = (companyId: number | null) => {
    const source = productionCompanies.find(company => company.id === companyId);
    setWorkspaceBuilderSourceId(companyId);
    setWorkspaceName(source ? `${source.name} Test Workspace` : '');
    setWorkspaceAssignments({});
    setWorkspaceCutoffPayPeriodId(null);
    setWorkspaceConfirmed(false);
  };

  const handleCreateWorkspace = async () => {
    if (!workspaceBuilderSourceId || !workspacePreview?.ready || !workspaceName.trim() || !workspaceConfirmed) return;

    setCreatingWorkspace(true);
    setWorkspaceError(null);
    try {
      await companiesApi.createTestWorkspace(workspaceBuilderSourceId, {
        name: workspaceName.trim(),
        copy_mode: workspaceCopyMode,
        excluded_payrolls: workspaceCopyMode === 'exclude_recent' ? workspaceExcludedPayrolls : undefined,
        cutoff_pay_period_id: workspaceCopyMode === 'through_pay_period' && workspaceCutoffPayPeriodId
          ? workspaceCutoffPayPeriodId
          : undefined,
        expiration_days: workspaceExpirationDays,
        acknowledgement: 'CREATE TEST WORKSPACE',
        assignments: Object.entries(workspaceAssignments).map(([userId, workspaceAccessLevel]) => ({
          user_id: Number(userId),
          workspace_access_level: workspaceAccessLevel,
        })),
      });
      handleCloseWorkspaceBuilder();
      await Promise.all([load(), refreshCompanies()]);
    } catch (err) {
      setWorkspaceError(err instanceof Error ? err.message : 'Could not create the test workspace');
    } finally {
      setCreatingWorkspace(false);
    }
  };

  const handleArchiveWorkspace = async () => {
    if (!archiveWorkspace) return;
    setWorkspaceLifecycleId(archiveWorkspace.id);
    setError(null);
    try {
      await companiesApi.archiveTestWorkspace(archiveWorkspace.id);
      setArchiveWorkspace(null);
      await Promise.all([load(), refreshCompanies()]);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not archive the test workspace');
    } finally {
      setWorkspaceLifecycleId(null);
    }
  };

  const handleRestoreWorkspace = async (company: CompanyListItem) => {
    setWorkspaceLifecycleId(company.id);
    setError(null);
    try {
      await companiesApi.restoreTestWorkspace(company.id);
      await Promise.all([load(), refreshCompanies()]);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not restore the test workspace');
    } finally {
      setWorkspaceLifecycleId(null);
    }
  };

  const workspaceBuilderSource = productionCompanies.find(company => company.id === workspaceBuilderSourceId);

  const handleEdit = async (id: number, jumpKey: string | null = null): Promise<void> => {
    const requestId = ++editRequestRef.current;
    editJumpRef.current = null;
    handleCloseWorkspaceBuilder();
    handleCloseRehearsal();
    handleClosePromotion();
    setLoadingEditId(id);
    try {
      const data = await companiesApi.get(id);
      if (requestId !== editRequestRef.current) return;
      const c = data.company;
      setEditingCompanyDetails(c);
      setEditableFields(c.editable_fields ?? null);
      setEditingCompanyType(c.company_type ?? null);
      setEditingIsTestWorkspace(isTestWorkspace(c) && c.company_type !== 'demo');
      setEditingCanAdminister(
        canManageClients || c.client_capabilities?.includes('manage_client_administration') === true,
      );
      setForm({
        payroll_intake_source_types: c.payroll_intake_source_types,
        payroll_intake_primary_portal_source: c.payroll_intake_primary_portal_source,
        name: c.name || '',
        ein: c.ein || '',
        pay_frequency: c.pay_frequency || 'biweekly',
        active: c.active,
        address_line1: c.address_line1 || '',
        address_line2: c.address_line2 || '',
        city: c.city || '',
        state: c.state || '',
        zip: c.zip || '',
        phone: c.phone || '',
        email: c.email || '',
        bank_name: c.bank_name || '',
        bank_address: c.bank_address || '',
        check_stock_type: c.check_stock_type || 'bottom_check',
        next_check_number: c.next_check_number ?? 1001,
        simple_payroll_register_enabled: c.simple_payroll_register_enabled === true,
        historical_payroll_enabled: c.historical_payroll_enabled === true,
        client_payroll_approval_required: c.client_payroll_approval_required === true,
      });
      setSavedClientApprovalRequired(c.client_payroll_approval_required === true);
      setEditingId(id);
      setFormError(null);
      editJumpRef.current = jumpKey;
      setShowForm(true);
    } catch (err) {
      if (requestId !== editRequestRef.current) return;
      setError(err instanceof Error ? err.message : 'Failed to load client details');
    } finally {
      if (requestId === editRequestRef.current) setLoadingEditId(null);
    }
  };
  const handleEditRef = useRef(handleEdit);
  handleEditRef.current = handleEdit;

  useEffect(() => {
    if (handledEditNavigationRef.current === locationKey || loading) return;
    const movedHere = handledEditNavigationRef.current !== null;
    handledEditNavigationRef.current = locationKey;
    // Going anywhere else drops an edit that is still loading, so it can't open late, even over
    // an open form. The first look, right after the list shows, drops nothing: only a very quick
    // Edit click can be loading.
    if (movedHere) cancelPendingEdit();
    if (showForm) return;
    if (!editCompanyId) return;
    const match = companies.find((company) => company.id === editCompanyId && !isReadOnlyWorkspace(company));
    if (match) void handleEditRef.current(match.id, editField || hash === '#payroll-file-formats' ? locationKey : null);
  }, [cancelPendingEdit, companies, loading, editCompanyId, editField, hash, locationKey, showForm]);

  const handleOpenRename = (client: CompanyListItem) => {
    if (!canRenameClient(client) || client.migration_rehearsal_status === 'pending' || renameBusyRef.current) return;
    setRenameClient(client);
    setRenameName(client.name);
    setRenameError(null);
  };

  const handleCloseRename = () => {
    if (renameBusyRef.current) return;
    renameRequestRef.current += 1;
    setRenameClient(null);
    setRenameError(null);
  };

  const handleRename = async () => {
    if (!renameClient || !canRenameClient(renameClient) || renameBusyRef.current) return;
    const name = renameName.trim();
    if (!name) {
      setRenameError('Enter a client name. This name appears on reports and earnings statements.');
      return;
    }
    if (name === renameClient.name) {
      handleCloseRename();
      return;
    }
    const clientId = renameClient.id;
    const scope = renameScopeRef.current;
    const requestId = ++renameRequestRef.current;
    const isCurrent = () => renameMountedRef.current && renameScopeRef.current === scope && renameRequestRef.current === requestId;
    renameBusyRef.current = true;
    setRenaming(true);
    setRenameError(null);
    try {
      await companiesApi.update(clientId, { name });
      if (!isCurrent()) {
        // A client switch can abandon this dialog without abandoning its saved change.
        // Refresh only while the same administrator and organization remain active.
        if (renameMountedRef.current && renamePermissionScopeRef.current === renamePermissionScope) {
          await Promise.allSettled([load(true), refreshCompanies()]);
        }
        return;
      }
      // Publish the save result before refreshing client context or leaving the dialog.
      notify({ tone: 'success', message: 'Client name updated.' });
      setCompanies(current => current.map(client => client.id === clientId ? { ...client, name } : client));
      setRenameClient(null);
      const results = await Promise.allSettled([companiesApi.list(), refreshCompanies()]);
      if (!isCurrent()) return;
      if (results[0].status === 'fulfilled') setCompanies(results[0].value.companies);
      if (results.some(result => result.status === 'rejected')) {
        notify({ tone: 'warning', message: 'The client name was saved, but the client list could not fully refresh. Refresh the page before opening a report.' });
      }
    } catch (err) {
      if (isCurrent()) setRenameError(err instanceof Error ? err.message : 'Could not save the client name. Try again.');
    } finally {
      if (isCurrent()) {
        renameBusyRef.current = false;
        setRenaming(false);
      }
    }
  };

  const handleCancel = () => {
    cancelPendingEdit();
    capacityRequestRef.current += 1;
    setCapacity(null);
    setCapacityStatus('idle');
    setLimitReachedAtOpen(false);
    setShowForm(false);
    setEditingCompanyDetails(null);
    setEditableFields(null);
    setEditingCompanyType(null);
    setEditingCanAdminister(false);
    setEditingIsTestWorkspace(false);
    setEditingId(null);
    setForm({ ...emptyForm });
    setFormError(null);
  };

  const disablingClientApproval = !!editingId && savedClientApprovalRequired && form.client_payroll_approval_required === false;
  const sendApprovalSetting = useOptionalStepUpRequest((token: string, id: number, company: Partial<CompanyFormData>) =>
    sendPayrollApprovalRequest(token, activeCompanyId, `/admin/companies/${id}`, 'PUT', { company }));
  const canDisableClientApproval = hasCapability('override_client_approval');

  const handleSave = async () => {
    if (disablingClientApproval && canDisableClientApproval) {
      const length = Array.from(form.client_approval_disable_reason?.trim() || '').length;
      if (length < 10 || length > 500) {
        setFormError('Enter a reason of 10–500 characters to turn off client approval.');
        return;
      }
    }
    if (canEditField('name') && !form.name.trim()) {
      setFormError('Client name is required');
      return;
    }

    if (savingRef.current) return;
    savingRef.current = true;
    cancelPendingEdit();
    setSaving(true);
    setFormError(null);

    try {
      if (editingId) {
        const { payroll_intake_source_types, payroll_intake_primary_portal_source, ...clientFields } = form;
        const payload = editableFields ? Object.fromEntries(Object.entries(clientFields).filter(([field]) => editableFields.includes(field))) : { ...clientFields };
        const savedFormats = editingCompanyDetails?.payroll_intake_source_types ?? [];
        if (formatOptions.length > 0 && (primaryFormat !== editingCompanyDetails?.payroll_intake_primary_portal_source ||
          savedFormats.length !== selectedFormats.length || selectedFormats.some(key => !savedFormats.includes(key)))) {
          if (portalFormats.length > 0 && !primaryFormat) {
            setFormError('Choose the format clients should see in Pay period files.');
            return;
          }
          Object.assign(payload, { payroll_intake_source_types, payroll_intake_primary_portal_source });
        }
        if (disablingClientApproval) {
          const response = await sendApprovalSetting(editingId, { ...payload, client_approval_disable_reason: form.client_approval_disable_reason });
          if (!response.ok) {
            const result = await response.json().catch(() => null);
            throw new Error(stepUpErrorMessage(result, 'Could not turn off client approval.'));
          }
        } else {
          await companiesApi.update(editingId, payload);
        }
      } else {
        const schedule = newClientPaySchedule(paydays);
        if (schedule && !schedule.first_pay_date) {
          setFormError('Enter the first payday, or choose “I don’t know yet”.');
          return;
        }
        if (schedule && paydayPreview.status === 'invalid') {
          setFormError(paydayPreview.message);
          return;
        }
        const created = await newClientApi.create(form, schedule, newClientKeyRef.current);
        handleCancel();
        // What the server saved, not the preview: it may not have loaded yet.
        setCreatedClient({
          id: created.company.id,
          name: created.company.name,
          paydays: created.pay_schedule?.paydays.length ? created.pay_schedule.paydays : null,
        });
        await load();
        refreshCompanies();
        return;
      }
      handleCancel();
      await load();
      refreshCompanies();
    } catch (err) {
      if (isReverificationCancelledError(err)) return;
      if (err instanceof ApiError) {
        // The limit was reached while the form was open: say so, keep everything typed.
        const refusedCapacity = capacityFromRefusal(err.data);
        if (refusedCapacity) {
          setCapacity(refusedCapacity);
          setCapacityStatus('ready');
          setFormError(null);
          notify({ tone: 'warning', message: err.message });
          return;
        }
        setFormError(err.message);
        // An earlier try did add the client: show it in the list behind the form.
        if ((err.data as { code?: unknown } | null | undefined)?.code === 'client_already_added') {
          void Promise.all([load(true), refreshCompanies()]);
        }
      } else {
        setFormError(err instanceof Error ? err.message : 'Failed to save');
      }
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };

  const updateField = (field: keyof CompanyFormData, value: string | number | boolean) => {
    setForm(prev => ({ ...prev, [field]: value }));
  };

  const togglePayrollFormat = (key: string) => {
    const sources = selectedFormats.includes(key) ? selectedFormats.filter(source => source !== key) : [...selectedFormats, key];
    const portal = formatOptions.filter(option => option.portal_submittable && sources.includes(option.key));
    setForm(prev => ({
      ...prev,
      payroll_intake_source_types: sources,
      payroll_intake_primary_portal_source: portal.some(option => option.key === primaryFormat)
        ? primaryFormat : portal.length === 1 ? portal[0].key : null,
    }));
  };

  const openClientIntegrations = (companyId: number) => {
    switchCompany(companyId);
    navigate('/time-tracking-sources');
  };

  return (
    <>
      <Header
        organizationWide
        title="All clients"
        subtitle={canManageClients ? 'Manage payroll clients' : 'View and update your assigned clients'}
        actions={canManageClients && !showForm && (
          <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
            {!supportSession && <div className="flex flex-col items-stretch gap-2 sm:items-end">
              <Button variant="outline" onClick={handleOpenWorkspaceBuilder} aria-expanded={workspaceBuilderOpen} disabled={productionCompanies.length === 0}>
                <FlaskConical className="mr-2 h-4 w-4" />
                Create test workspace
              </Button>
              {productionCompanies.length === 0 && <p className="text-xs text-neutral-600">Add a production client before creating a test workspace.</p>}
            </div>}
            <Button onClick={handleAddNew}>
              <Plus className="w-4 h-4 mr-2" />
              Add New Client
            </Button>
          </div>
        )}
      />

      <div className="space-y-6 p-4 sm:p-6">
        {supportSession && canManageClients && <SupportSessionNote />}
        {/* Error */}
        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />
        )}
        {promotionNotice && (
          <ActionFeedback tone="success" message={promotionNotice}><div className="flex items-start gap-3"><ShieldCheck className="mt-0.5 h-4 w-4 shrink-0" /><span>{promotionNotice}</span></div>
            <button type="button" onClick={() => setPromotionNotice(null)} aria-label="Dismiss promotion confirmation" className="text-success-700 hover:text-success-800"><X className="h-4 w-4" /></button></ActionFeedback>
        )}

        {createdClient && (
          <Card role="status" aria-labelledby="created-client-heading" className="border-success-200 p-4 sm:p-6">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
              <div className="min-w-0 space-y-2">
                <h2 id="created-client-heading" className="flex items-center gap-2 font-semibold text-neutral-950">
                  <Check className="h-5 w-5 shrink-0 text-success-700" aria-hidden="true" />{createdClient.name} added
                </h2>
                {createdClient.paydays ? (
                  <p className="text-sm text-neutral-700">First paydays: {createdClient.paydays.map(payday => formatDate(payday.pay_date)).join(', ')}.</p>
                ) : (
                  <p className="text-sm text-neutral-700">Paydays are still to do. Its Client overview lists them until you set them on Pay schedule.</p>
                )}
              </div>
              <div className="flex shrink-0 flex-col gap-2 sm:flex-row">
                <Button
                  disabled={!switchableCompanies.some((company) => company.id === createdClient.id)}
                  onClick={() => { if (switchCompany(createdClient.id)) navigate('/app'); }}
                >
                  Open {createdClient.name}<ArrowRight className="ml-2 h-4 w-4" aria-hidden="true" />
                </Button>
                <Button variant="outline" onClick={() => setCreatedClient(null)} aria-label={`Dismiss: ${createdClient.name} added`}>
                  <X className="h-4 w-4" aria-hidden="true" />
                </Button>
              </div>
            </div>
          </Card>
        )}

        {workspaceBuilderOpen && (
          <Card className="overflow-hidden border-primary-200">
            <div className="border-b border-primary-100 bg-primary-50/70 p-4 sm:p-6">
              <div className="flex items-start justify-between gap-4">
                <div>
                  <p className="text-xs font-bold text-primary-700">Safe copy</p>
                  <h2 className="mt-2 text-lg font-semibold tracking-tight text-neutral-950">Create a test workspace</h2>
                  <p className="mt-2 max-w-3xl text-sm leading-6 text-neutral-600">Copy a production client into an isolated workspace, give the right staff access, and test freely without changing live payroll.</p>
                </div>
                <Button variant="ghost" size="sm" onClick={handleCloseWorkspaceBuilder} aria-label="Close test workspace setup">
                  <X className="h-4 w-4" />
                </Button>
              </div>
            </div>
            <div className="space-y-6 p-4 sm:p-6">
              <div className="grid gap-5 lg:grid-cols-2">
                <div>
                  <label htmlFor="test-workspace-source" className="text-xs font-semibold text-neutral-600">Production client</label>
                  <Select
                    id="test-workspace-source"
                    className="mt-2"
                    value={workspaceBuilderSourceId ?? ''}
                    onChange={event => handleSelectWorkspaceSource(event.target.value ? Number(event.target.value) : null)}
                  >
                    <option value="">Select a production client</option>
                    {productionCompanies.map(company => <option key={company.id} value={company.id}>{company.name}</option>)}
                  </Select>
                  <p className="mt-2 text-xs leading-5 text-neutral-600">The production client is only read while the isolated copy is built.</p>
                </div>
                <div>
                  <label htmlFor={workspaceNameId} className="text-xs font-semibold text-neutral-600">Workspace name</label>
                  <Input id={workspaceNameId} className="mt-2" value={workspaceName} onChange={event => setWorkspaceName(event.target.value)} disabled={!workspaceBuilderSource} />
                  <p className="mt-2 text-xs leading-5 text-neutral-600">Use a name that makes the test and owner obvious.</p>
                </div>
              </div>

              {workspaceBuilderSource && (
                <>
                  <div>
                    <p className="text-sm font-semibold text-neutral-900">What should be copied?</p>
                    <div className="mt-3 grid gap-3 lg:grid-cols-2">
                      {([
                        ['all_committed', 'Setup + committed payroll history', 'Best for general testing with the same year-to-date starting point.'],
                        ['exclude_recent', 'Leave out the latest payrolls', 'Copy the setup and earlier history, then let someone process new practice payrolls.'],
                        ['through_pay_period', 'Copy through a chosen payroll', 'Use a specific payroll as the last locked history in the workspace.'],
                        ['setup_only', 'Setup and employees only', 'Copy employee setup, recurring items, schedules, and settings without payroll history.'],
                      ] as Array<[TestWorkspaceCopyMode, string, string]>).map(([mode, title, description]) => (
                        <label key={mode} className={`cursor-pointer rounded-xl border p-4 transition ${workspaceCopyMode === mode ? 'border-primary-400 bg-primary-50/70 ring-2 ring-primary-100' : 'border-neutral-200 hover:border-primary-200'}`}>
                          <span className="flex items-start gap-3">
                            <input type="radio" name="test-workspace-copy-mode" value={mode} checked={workspaceCopyMode === mode} onChange={() => { setWorkspaceCopyMode(mode); setWorkspaceCutoffPayPeriodId(null); }} className="mt-1 h-4 w-4" />
                            <span><span className="block text-sm font-semibold text-neutral-900">{title}</span><span className="mt-1 block text-xs leading-5 text-neutral-600">{description}</span></span>
                          </span>
                        </label>
                      ))}
                    </div>
                  </div>

                  {workspaceCopyMode === 'exclude_recent' && (
                    <div className="max-w-sm">
                      <label htmlFor="test-workspace-excluded-count" className="text-xs font-semibold text-neutral-600">Recent payrolls to leave out</label>
                      <Select id="test-workspace-excluded-count" className="mt-2" value={workspaceExcludedPayrolls} onChange={event => setWorkspaceExcludedPayrolls(Number(event.target.value))}>
                        {Array.from({ length: 12 }, (_, index) => index + 1).map(count => <option key={count} value={count}>{count} payroll{count === 1 ? '' : 's'}</option>)}
                      </Select>
                    </div>
                  )}

                  {workspaceCopyMode === 'through_pay_period' && (
                    <div className="max-w-xl">
                      <label htmlFor="test-workspace-cutoff" className="text-xs font-semibold text-neutral-600">Last payroll to include</label>
                      <Select id="test-workspace-cutoff" className="mt-2" value={workspaceCutoffPayPeriodId ?? ''} onChange={event => setWorkspaceCutoffPayPeriodId(event.target.value ? Number(event.target.value) : null)}>
                        <option value="">Select a payroll</option>
                        {workspacePreview?.recent_payrolls.map(period => <option key={period.id} value={period.id}>{formatDateRange(period.start_date, period.end_date)} · {period.status}</option>)}
                      </Select>
                    </div>
                  )}

                  {loadingWorkspacePreview ? (
                    <div role="status" className="flex items-center gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-600"><RefreshCw className="h-4 w-4 animate-spin" />Checking what will be copied…</div>
                  ) : workspacePreview && (
                    <div className="space-y-4">
                      <div className="grid gap-3 sm:grid-cols-3">
                        <div className="rounded-xl bg-neutral-50 p-4"><p className="text-xs text-neutral-600">Employees</p><p className="mt-1 font-semibold">{workspacePreview.copy_summary.active_employees} active · {workspacePreview.copy_summary.employees} total</p></div>
                        <div className="rounded-xl bg-neutral-50 p-4"><p className="text-xs text-neutral-600">Locked payroll history</p><p className="mt-1 font-semibold">{workspacePreview.copy_summary.payrolls_to_copy} payrolls</p></div>
                        <div className="rounded-xl bg-neutral-50 p-4">
                          <p className="text-xs text-neutral-600">Not copied</p>
                          <p className="mt-1 font-semibold">
                            {workspacePreview.copy_mode === 'exclude_recent'
                              ? `${workspacePreview.copy_summary.recent_payrolls_excluded} latest · ${workspacePreview.copy_summary.other_open_payrolls_not_copied} other open`
                              : `${workspacePreview.copy_summary.open_payrolls_not_copied} open payrolls`}
                          </p>
                        </div>
                      </div>

                      {workspacePreview.copy_mode === 'exclude_recent' && workspacePreview.copy_summary.recent_payrolls_excluded > 0 && (
                        <div className="rounded-xl border border-amber-200 bg-amber-50/70 p-4">
                          <p className="text-sm font-semibold text-amber-950">Latest payrolls left out for practice</p>
                          <div className="mt-3 grid gap-2 sm:grid-cols-2">
                            {workspacePreview.recent_payrolls.slice(0, workspacePreview.copy_summary.recent_payrolls_excluded).map(period => (
                              <div key={period.id} className="rounded-lg border border-amber-100 bg-white/80 p-3 text-sm text-neutral-700">
                                <p className="font-semibold text-neutral-900">{formatDateRange(period.start_date, period.end_date)}</p>
                                <p className="mt-1 text-xs text-neutral-600">Pay date {formatDate(period.pay_date)} · <span className="capitalize">{period.status}</span></p>
                              </div>
                            ))}
                          </div>
                          <p className="mt-3 text-xs leading-5 text-amber-900">These payrolls are not copied, even when they are Draft or Calculated. Staff can recreate them—or test anything else—in the isolated workspace.</p>
                        </div>
                      )}

                      {workspacePreview.blockers.length > 0 && (
                        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800"><div className="flex items-center gap-2 font-semibold"><AlertTriangle className="h-4 w-4" />Fix this before copying</div><ul className="mt-2 list-disc space-y-1 pl-6">{workspacePreview.blockers.map(item => <li key={item}>{item}</li>)}</ul></div>
                      )}
                      <div className="rounded-xl border border-success-100 bg-success-50 p-4 text-sm text-success-800"><div className="flex items-center gap-2 font-semibold"><ShieldCheck className="h-4 w-4" />Production stays protected</div><ul className="mt-2 list-disc space-y-1 pl-6">{workspacePreview.warnings.map(item => <li key={item}>{item}</li>)}</ul></div>
                    </div>
                  )}

                  <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_14rem]">
                    <div>
                      <p className="text-sm font-semibold text-neutral-900">Who should have access?</p>
                      <p className="mt-1 text-sm text-neutral-600">Admins already have full access. Assign managers and accountants only when they need this copy.</p>
                      <div className="mt-3"><WorkspaceRoleGuide /></div>
                      {workspacePreview && workspacePreview.assignable_staff.length > 0 && (
                        <div className="mt-3 divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                          {workspacePreview.assignable_staff.map(staff => {
                            const access = workspaceAssignments[staff.id];
                            return <div key={staff.id} className="flex flex-col gap-3 p-4 sm:flex-row sm:items-center sm:justify-between">
                              <label className="flex cursor-pointer items-start gap-2"><input type="checkbox" checked={Boolean(access)} onChange={event => setWorkspaceAssignments(current => { const next = { ...current }; if (event.target.checked) next[staff.id] = 'operator'; else delete next[staff.id]; return next; })} className="mt-0.5 h-4 w-4 rounded border-neutral-300" /><span><span className="block text-sm font-medium text-neutral-900">{staff.name}</span><span className="mt-1 block text-xs text-neutral-600">{staff.email} · {staff.role}</span></span></label>
                              {access && <Select aria-label={`Access level for ${staff.name}`} value={access} onChange={event => setWorkspaceAssignments(current => ({ ...current, [staff.id]: event.target.value as 'operator' | 'reviewer' | 'workspace_admin' }))} className="sm:w-48"><option value="operator">Operator — process</option><option value="reviewer">Reviewer — review</option><option value="workspace_admin">Workspace admin</option></Select>}
                            </div>;
                          })}
                        </div>
                      )}
                    </div>
                    <div>
                      <label htmlFor="test-workspace-expiration" className="flex items-center gap-2 text-xs font-semibold text-neutral-600"><Clock3 className="h-4 w-4 text-neutral-500" />Automatic expiration</label>
                      <Select id="test-workspace-expiration" className="mt-2" value={workspaceExpirationDays} onChange={event => setWorkspaceExpirationDays(Number(event.target.value) as 30 | 60 | 90 | 180)}>
                        <option value={30}>30 days</option><option value={60}>60 days</option><option value={90}>90 days</option><option value={180}>180 days</option>
                      </Select>
                      <p className="mt-2 text-xs leading-5 text-neutral-600">After this date the workspace becomes read-only until an admin restores it.</p>
                    </div>
                  </div>

                  <label className="flex cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-4 text-xs text-neutral-600"><input type="checkbox" checked={workspaceConfirmed} onChange={event => setWorkspaceConfirmed(event.target.checked)} className="mt-0.5 h-4 w-4 rounded border-neutral-300" /><span>I understand this copy contains protected employee and payroll data and live payroll actions stay blocked.</span></label>
                  {workspaceError && <ActionFeedback retryKey={workspaceErrorFeedbackAttempt} tone="error" message={workspaceError} />}

                  <div className="flex flex-col-reverse gap-3 border-t border-neutral-200 pt-5 sm:flex-row sm:items-center sm:justify-between">
                    <button type="button" onClick={() => void handleOpenRehearsal(workspaceBuilderSource)} className="text-left text-sm font-semibold text-warning-800 hover:text-warning-900">Need an exact migration rehearsal and verified promotion instead?</button>
                    <div className="flex justify-end gap-3"><Button variant="outline" onClick={handleCloseWorkspaceBuilder}>Cancel</Button><Button onClick={handleCreateWorkspace} disabled={!workspacePreview?.ready || !workspaceName.trim() || !workspaceConfirmed || creatingWorkspace}>{creatingWorkspace ? <RefreshCw className="mr-2 h-4 w-4 animate-spin" /> : <FlaskConical className="mr-2 h-4 w-4" />}{creatingWorkspace ? 'Creating protected copy…' : 'Create test workspace'}</Button></div>
                  </div>
                </>
              )}
            </div>
          </Card>
        )}

        {rehearsalSourceId && (
          <Card className="border-amber-200 p-4 sm:p-6">
            <div className="flex items-start justify-between gap-4">
              <div className="flex items-start gap-3">
                <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-amber-100 text-amber-800">
                  <FlaskConical className="h-5 w-5" />
                </div>
                <div>
                  <h3 className="font-semibold text-neutral-950">Create a migration rehearsal</h3>
                  <p className="mt-1 max-w-3xl text-sm leading-6 text-neutral-600">
                    Make a verified working copy of the imported payroll and employee setup. Cornerstone can review, edit setup, and calculate practice payroll here without changing the clean migration client.
                  </p>
                </div>
              </div>
              <Button variant="ghost" size="sm" onClick={handleCloseRehearsal} aria-label="Close migration rehearsal setup">
                <X className="h-4 w-4" />
              </Button>
            </div>

            {loadingRehearsal ? (
              <p className="mt-6 text-sm text-neutral-500">Checking the source archive…</p>
            ) : rehearsalPreview && (
              <div className="mt-6 space-y-4">
                <div className="grid gap-3 sm:grid-cols-4">
                  <div className="rounded-xl bg-neutral-50 p-3"><p className="text-xs text-neutral-600">Employees</p><p className="mt-1 font-semibold">{rehearsalPreview.copy_summary.employees ?? 0}</p></div>
                  <div className="rounded-xl bg-neutral-50 p-3"><p className="text-xs text-neutral-600">Imported pay periods</p><p className="mt-1 font-semibold">{rehearsalPreview.copy_summary.imported_pay_periods ?? 0}</p></div>
                  <div className="rounded-xl bg-neutral-50 p-3"><p className="text-xs text-neutral-600">Imported paychecks</p><p className="mt-1 font-semibold">{rehearsalPreview.copy_summary.imported_paychecks ?? 0}</p></div>
                  <div className="rounded-xl bg-neutral-50 p-3"><p className="text-xs text-neutral-600">Source evidence</p><p className="mt-1 font-semibold">{rehearsalPreview.copy_summary.retained_source_files ?? 0} files · {formatBytes(rehearsalPreview.copy_summary.source_file_bytes)}</p></div>
                </div>

                <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm text-neutral-700">
                  <p className="font-semibold text-neutral-900">Copy boundaries</p>
                  <ul className="mt-2 list-disc space-y-1 pl-6">{rehearsalPreview.warnings.map(item => <li key={item}>{item}</li>)}</ul>
                </div>

                {rehearsalPreview.blockers.length > 0 && (
                  <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800">
                    <div className="flex items-center gap-2 font-semibold"><AlertTriangle className="h-4 w-4" />Not ready to copy</div>
                    <ul className="mt-2 list-disc space-y-1 pl-6">{rehearsalPreview.blockers.map(item => <li key={item}>{item}</li>)}</ul>
                  </div>
                )}

                {rehearsalPreview.ready && (
                  <>
                    <div className="rounded-xl border border-success-100 bg-success-50 p-4 text-sm text-success-800">
                      <div className="flex items-center gap-2 font-semibold"><ShieldCheck className="h-4 w-4" />Built-in safety</div>
                      <p className="mt-1 leading-6">The original remains untouched. Practice runs are always parallel-only and cannot be committed. Check, payment, and official filing actions are blocked.</p>
                    </div>
                    <div className="max-w-xl">
                      <label htmlFor={rehearsalNameId} className="mb-1 block text-xs font-medium text-neutral-600">Rehearsal name</label>
                      <Input id={rehearsalNameId} value={rehearsalName} onChange={event => setRehearsalName(event.target.value)} />
                    </div>
                    <label className="flex cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-4 text-xs text-neutral-600">
                      <input type="checkbox" checked={rehearsalConfirmed} onChange={event => setRehearsalConfirmed(event.target.checked)} className="mt-0.5 h-4 w-4 rounded border-neutral-300" />
                      <span>I understand this copy contains protected payroll and employee data and must only be used inside Cornerstone for migration testing.</span>
                    </label>
                  </>
                )}
              </div>
            )}

            {rehearsalError && <ActionFeedback retryKey={rehearsalErrorFeedbackAttempt} tone="error" message={rehearsalError} />}
            <div className="mt-6 flex justify-end gap-3 border-t border-neutral-200 pt-4">
              <Button variant="outline" onClick={handleCloseRehearsal}>Cancel</Button>
              <Button onClick={handleCreateRehearsal} disabled={!rehearsalPreview?.ready || !rehearsalConfirmed || !rehearsalName.trim() || creatingRehearsal}>
                <FlaskConical className="mr-2 h-4 w-4" />{creatingRehearsal ? 'Creating verified copy…' : 'Create migration test'}
              </Button>
            </div>
          </Card>
        )}

        {promotionRehearsalId && (
          <Card className="overflow-hidden border-primary-200">
            <div className="border-b border-primary-100 bg-primary-50/70 p-4 sm:p-6">
              <div className="flex items-start justify-between gap-4">
                <div className="flex items-start gap-4">
                  <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-100 text-primary-800">
                    <ShieldCheck className="h-5 w-5" />
                  </div>
                  <div>
                    <p className="text-xs font-bold text-primary-700">Verified migration handoff</p>
                    <h3 className="mt-1 text-lg font-semibold tracking-tight text-neutral-950">Move rehearsal results to the clean client</h3>
                    <p className="mt-2 max-w-3xl text-sm leading-6 text-neutral-600">
                      Cornerstone verifies the employee match and both payrolls, takes a sealed backup, then applies everything in one transaction. Nothing is sent, printed, filed, or synced externally.
                    </p>
                  </div>
                </div>
                <Button variant="ghost" size="sm" onClick={handleClosePromotion} aria-label="Close migration handoff">
                  <X className="h-4 w-4" />
                </Button>
              </div>
            </div>

            <div className="p-4 sm:p-6">
              {loadingPromotion ? (
                <div role="status" className="flex items-center gap-3 py-8 text-sm text-neutral-600">
                  <RefreshCw className="h-4 w-4 animate-spin" />Verifying the rehearsal, clean client, and backup…
                </div>
              ) : promotionPreview && (
                <div className="space-y-6">
                  <div className="grid gap-3 lg:grid-cols-[1fr_auto_1fr] lg:items-center">
                    <div className="rounded-xl border border-amber-200 bg-amber-50 p-4">
                      <p className="text-xs font-bold text-amber-800">Rehearsal source</p>
                      <p className="mt-2 font-semibold text-neutral-950">{promotionPreview.rehearsal.name}</p>
                      <p className="mt-1 text-sm text-neutral-600">
                        {promotionPreview.rehearsal.employee_count} employees · {promotionPreview.source_periods.length} reviewed {promotionPreview.source_periods.length === 1 ? 'payroll' : 'payrolls'}
                      </p>
                    </div>
                    <ArrowRight className="mx-auto hidden h-5 w-5 text-neutral-400 lg:block" />
                    <div className="rounded-xl border border-primary-200 bg-primary-50 p-4">
                      <p className="text-xs font-bold text-primary-800">Clean client destination</p>
                      <p className="mt-2 font-semibold text-neutral-950">{promotionPreview.target_company?.name || 'Missing clean client'}</p>
                      <p className="mt-1 text-sm text-neutral-600">{promotionPreview.target_company?.employee_count ?? 0} employee records</p>
                    </div>
                  </div>

                  <div className="grid gap-3 sm:grid-cols-3">
                    <div className="border-l-2 border-success-500 px-4 py-2"><p className="flex items-center gap-2 text-xs text-neutral-600">Employees matched <HelpTip label="employees matched">Existing clean-client employees that Cornerstone matched to the rehearsal by protected identity fields.</HelpTip></p><p className="mt-1 text-xl font-semibold text-neutral-950">{promotionPreview.employee_mapping.matched}</p></div>
                    <div className="border-l-2 border-primary-500 px-4 py-2"><p className="flex items-center gap-2 text-xs text-neutral-600">New employees to add <HelpTip label="new employees to add">Employees found in the rehearsal but not in the clean client. They will be added during the verified handoff.</HelpTip></p><p className="mt-1 text-xl font-semibold text-neutral-950">{promotionPreview.employee_mapping.new}</p></div>
                    <div className="border-l-2 border-amber-500 px-4 py-2"><p className="flex items-center gap-2 text-xs text-neutral-600">Empty drafts replaced <HelpTip label="empty drafts replaced">Matching clean-client drafts can be replaced only when they contain no payroll results. Drafts with work in them block the handoff.</HelpTip></p><p className="mt-1 text-xl font-semibold text-neutral-950">{promotionPreview.replaceable_drafts.length}</p></div>
                  </div>

                  <div>
                    <p className="text-sm font-semibold text-neutral-900">Choose how each payroll should continue</p>
                    <p className="mt-1 max-w-3xl text-sm leading-6 text-neutral-600">
                      Tell Cornerstone whether each rehearsal payroll was already paid elsewhere or still needs to be paid from the clean client.
                    </p>
                    <div className="mt-3 grid gap-3 md:grid-cols-2">
                      {promotionPreview.source_periods.map((period, index) => (
                        <div key={period.id} className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                          <div className="flex items-center justify-between gap-3">
                            <p className="text-sm font-semibold text-neutral-900">Payroll {index + 1}</p>
                            <Badge variant="default"><span className="capitalize">{period.status}</span></Badge>
                          </div>
                          <p className="mt-2 text-sm text-neutral-600">{formatDateRange(period.start_date, period.end_date)}</p>
                          <p className="mt-1 text-xs text-neutral-600">Pay date {formatDate(period.pay_date)} · {period.employee_count} employees</p>
                          <div className="mt-3 flex gap-6 border-t border-neutral-200 pt-3 text-sm"><span><span className="text-neutral-500">Gross </span><strong>{formatMoney(period.gross_pay)}</strong></span><span><span className="text-neutral-500">Net </span><strong>{formatMoney(period.net_pay)}</strong></span></div>
                          <fieldset className="mt-4 space-y-2">
                            <legend className="sr-only">Payment status for payroll {index + 1}</legend>
                            <label className={`flex cursor-pointer items-start gap-3 rounded-xl border bg-white p-3 transition ${promotionDispositions[period.id] === 'record_only' ? 'border-primary-400 ring-2 ring-primary-100' : 'border-neutral-200 hover:border-primary-200'}`}>
                              <input
                                type="radio"
                                name={`promotion-disposition-${period.id}`}
                                value="record_only"
                                checked={promotionDispositions[period.id] === 'record_only'}
                                onChange={() => {
                                  setPromotionDispositions(current => ({ ...current, [period.id]: 'record_only' }));
                                  setPromotionConfirmed(false);
                                }}
                                className="mt-1 h-4 w-4 border-neutral-300 text-primary-700"
                              />
                              <span>
                                <span className="block text-sm font-semibold text-neutral-900">Already paid elsewhere — record only</span>
                                <span className="mt-1 block text-xs leading-5 text-neutral-600">Save it as a locked historical payroll and rebuild YTD totals. No checks or payment actions will be created.</span>
                              </span>
                            </label>
                            <label className={`flex cursor-pointer items-start gap-3 rounded-xl border bg-white p-3 transition ${promotionDispositions[period.id] === 'process_in_cornerstone' ? 'border-primary-400 ring-2 ring-primary-100' : 'border-neutral-200 hover:border-primary-200'}`}>
                              <input
                                type="radio"
                                name={`promotion-disposition-${period.id}`}
                                value="process_in_cornerstone"
                                checked={promotionDispositions[period.id] === 'process_in_cornerstone'}
                                onChange={() => {
                                  setPromotionDispositions(current => ({ ...current, [period.id]: 'process_in_cornerstone' }));
                                  setPromotionConfirmed(false);
                                }}
                                className="mt-1 h-4 w-4 border-neutral-300 text-primary-700"
                              />
                              <span>
                                <span className="block text-sm font-semibold text-neutral-900">Unpaid — process in Cornerstone</span>
                                <span className="mt-1 block text-xs leading-5 text-neutral-600">Bring it in as calculated. Review, approve, and commit it normally before assigning and printing checks.</span>
                              </span>
                            </label>
                          </fieldset>
                        </div>
                      ))}
                    </div>
                    {promotionPreview.ready_to_apply && !allPromotionDispositionsSelected && (
                      <p role="alert" className="mt-3 flex items-center gap-2 text-sm font-medium text-amber-800">
                        <AlertTriangle className="h-4 w-4 shrink-0" />Choose a payment status for every payroll before applying the rehearsal.
                      </p>
                    )}
                  </div>

                  <div className="grid gap-4 lg:grid-cols-2">
                    <div className={`rounded-xl border p-4 ${promotionPreview.backup?.status === 'ready' && promotionPreview.backup.current ? 'border-success-100 bg-success-50' : 'border-neutral-200 bg-neutral-50'}`}>
                      <div className="flex items-start gap-3">
                        <div className={`flex h-8 w-8 shrink-0 items-center justify-center rounded-full text-sm font-bold ${promotionPreview.backup?.status === 'ready' && promotionPreview.backup.current ? 'bg-success-600 text-white' : 'bg-neutral-200 text-neutral-700'}`}>1</div>
                        <div>
                          <p className="flex items-center gap-2 font-semibold text-neutral-950">Seal a clean-client backup <HelpTip label="current backup">A backup is current only while the clean client remains unchanged after the backup was created. Any later change requires a fresh backup.</HelpTip></p>
                          {promotionPreview.backup ? (
                            <p className="mt-1 text-sm leading-6 text-neutral-600">
                              {promotionPreview.backup.status === 'pending'
                                ? 'The backup is being copied and verified now. This page will refresh automatically.'
                                : promotionPreview.backup.status === 'failed'
                                  ? 'The last backup did not finish. Create a replacement before applying.'
                                  : promotionPreview.backup.current
                                    ? `${promotionPreview.backup.name} is verified and read only.`
                                    : 'The clean client changed after this backup. Create a fresh replacement.'}
                            </p>
                          ) : <p className="mt-1 text-sm leading-6 text-neutral-600">Required before the clean client can change. The backup keeps its current setup, archive, and empty draft.</p>}
                        </div>
                      </div>
                    </div>
                    <div className={`rounded-xl border p-4 ${promotionPreview.ready_to_apply ? 'border-primary-200 bg-primary-50' : 'border-neutral-200 bg-neutral-50'}`}>
                      <div className="flex items-start gap-3">
                        <div className={`flex h-8 w-8 shrink-0 items-center justify-center rounded-full text-sm font-bold ${promotionPreview.ready_to_apply ? 'bg-primary-700 text-white' : 'bg-neutral-200 text-neutral-700'}`}>2</div>
                        <div>
                          <p className="font-semibold text-neutral-950">Apply setup and both payrolls</p>
                          <p className="mt-1 text-sm leading-6 text-neutral-600">Replaces only the verified setup and matching empty draft. Paid payrolls become locked records; unpaid payrolls return to the normal review-and-payment workflow. The rehearsal is then sealed.</p>
                        </div>
                      </div>
                    </div>
                  </div>

                  {promotionPreview.blockers.length > 0 && !promotionPreview.ready_to_back_up && (
                    <div role="alert" className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-800">
                      <div className="flex items-center gap-2 font-semibold"><AlertTriangle className="h-4 w-4" />Action required</div>
                      <ul className="mt-2 list-disc space-y-1 pl-6">{promotionPreview.blockers.map(item => <li key={item}>{item}</li>)}</ul>
                    </div>
                  )}

                  {(promotionPreview.ready_to_back_up || (promotionPreview.ready_to_apply && allPromotionDispositionsSelected)) && (
                    <label className="flex cursor-pointer items-start gap-3 rounded-xl border border-neutral-300 p-4 text-xs text-neutral-600">
                      <input type="checkbox" checked={promotionConfirmed} onChange={event => setPromotionConfirmed(event.target.checked)} className="mt-0.5 h-4 w-4 rounded border-neutral-300" />
                      <span>{promotionPreview.ready_to_apply
                        ? `I reviewed the employee match, both payroll totals, and the verified backup. Apply this rehearsal to ${promotionPreview.target_company?.name}.`
                        : `Create a sealed, read-only backup of ${promotionPreview.target_company?.name} before any migration data is applied.`}</span>
                    </label>
                  )}
                </div>
              )}

              {promotionError && <ActionFeedback retryKey={promotionErrorFeedbackAttempt} tone="error" message={promotionError} />}
              <div className="mt-6 flex flex-col-reverse gap-3 border-t border-neutral-200 pt-4 sm:flex-row sm:justify-between">
                <Button variant="outline" onClick={handleClosePromotion}>Cancel</Button>
                <div className="flex flex-col gap-3 sm:flex-row">
                  <Button variant="outline" onClick={() => void refreshPromotionPreview(promotionRehearsalId)} disabled={loadingPromotion || Boolean(promotionAction)}>
                    <RefreshCw className={`mr-2 h-4 w-4 ${loadingPromotion ? 'animate-spin' : ''}`} />Refresh verification
                  </Button>
                  {promotionPreview?.ready_to_back_up && (
                    <Button onClick={handleCreatePromotionBackup} disabled={!promotionConfirmed || Boolean(promotionAction)}>
                      <ShieldCheck className="mr-2 h-4 w-4" />{promotionAction === 'backup' ? 'Creating backup…' : promotionPreview.backup ? 'Replace backup' : 'Create read-only backup'}
                    </Button>
                  )}
                  {promotionPreview?.ready_to_apply && (
                    <Button onClick={handleApplyPromotion} disabled={!promotionConfirmed || !allPromotionDispositionsSelected || Boolean(promotionAction)}>
                      <ArrowRight className="mr-2 h-4 w-4" />{promotionAction === 'apply' ? 'Applying verified migration…' : 'Apply to clean client'}
                    </Button>
                  )}
                </div>
              </div>
            </div>
          </Card>
        )}

        {/* Create / Edit form */}
        {showForm && (
          <Card className="p-6">
            <h3 className="text-lg font-semibold mb-4">
              {editingId ? 'Edit Client' : 'New Client'}
            </h3>

            {!editingId && (
              <ClientCapacityNotice capacity={capacity} loading={capacityStatus === 'loading'} unavailable={capacityStatus === 'unavailable'} />
            )}

            {formError && (
              <ActionFeedback retryKey={formErrorFeedbackAttempt} tone="error" message={formError} />
            )}

            {!editingId && limitReachedAtOpen ? (
              <div className="flex justify-end gap-3 border-t pt-4">
                <Button variant="outline" onClick={handleCancel}>
                  <X className="w-4 h-4 mr-1" /> Close
                </Button>
              </div>
            ) : (<>

            {editingId && formatOptions.length > 0 && (
              <fieldset id="payroll-file-formats" ref={payrollFileFormatsRef} disabled={saving} className="mb-6 scroll-mt-24 lg:scroll-mt-44 space-y-2 rounded-lg border border-neutral-200 p-4">
                <legend className="px-1 text-sm font-semibold text-neutral-900">Payroll file formats</legend>
                <p className="text-sm text-neutral-700">Select the formats staff can import on the pay run. Leave all unchecked to turn off file imports.</p>
                <div className="flex flex-wrap gap-x-5">
                  {formatOptions.map(option => (
                    <label key={option.key} className="flex min-h-11 items-center gap-2 text-sm">
                      <input type="checkbox" data-portal-format={option.portal_submittable || undefined}
                        checked={selectedFormats.includes(option.key)} onChange={() => togglePayrollFormat(option.key)} />
                      {option.label}{!option.portal_submittable && <span className="text-neutral-600">(staff only)</span>}
                    </label>
                  ))}
                </div>
                {portalFormats.length > 0 ? (
                  <div className="max-w-md">
                    <Select label="Primary portal format" value={primaryFormat ?? ''} onChange={event => setForm(prev => ({ ...prev, payroll_intake_primary_portal_source: event.target.value || null }))}>
                      <option value="" disabled>Choose a format</option>
                      {portalFormats.map(option => <option key={option.key} value={option.key}>{option.label}</option>)}
                    </Select>
                    <p className="mt-1 text-sm text-neutral-600">Clients see this format in Pay period files.</p>
                  </div>
                ) : <p className="text-sm text-neutral-600">Clients have no payroll upload format.</p>}
                <p className="text-sm text-neutral-700">For clients without a point-of-sale report, select Cornerstone payroll workbook and make it the primary portal format. Clients download this period’s Excel template in Pay period files; the portal accepts only that template.</p>
              </fieldset>
            )}

            {/* Basic Info */}
            <div className="space-y-4">
              <h4 className="text-sm font-medium text-neutral-700 border-b pb-1">Basic Information</h4>
              <div className="grid grid-cols-1 md:grid-cols-3 gap-4">
                <div>
                  <label htmlFor={`${clientFormId}-name`} className="block text-xs font-medium text-neutral-600 mb-1">
                    Client Name <span className="text-red-500">*</span>
                  </label>
                  <Input
                    id={`${clientFormId}-name`}
                    value={form.name}
                    onChange={(e) => updateField('name', e.target.value)}
                    placeholder="e.g. Harbor Finch Kitchen"
                    disabled={!canEditField('name')}
                  />
                  <p className="mt-1 text-xs text-neutral-600">Shown on reports and earnings statements.</p>
                </div>
                <div>
                  <label htmlFor={`${clientFormId}-ein`} className="block text-xs font-medium text-neutral-600 mb-1">EIN</label>
                  <Input
                    id={`${clientFormId}-ein`}
                    value={form.ein || ''}
                    onChange={(e) => updateField('ein', formatEIN(e.target.value))}
                    placeholder="XX-XXXXXXX"
                    disabled={!canEditField('ein')}
                  />
                </div>
                {(editingId || paydays.mode === 'later') && <div>
                  <label htmlFor={`${clientFormId}-pay_frequency`} className="block text-xs font-medium text-neutral-600 mb-1">{editingId ? 'Pay Frequency' : 'How often are they paid? (if you know)'}</label>
                  <Select
                    id={`${clientFormId}-pay_frequency`}
                    value={form.pay_frequency}
                    onChange={(e) => updateField('pay_frequency', e.target.value)}
                    disabled={!canEditField('pay_frequency')}
                  >
                    {payFrequencyOptions.map(opt => (
                      <option key={opt.value} value={opt.value}>{opt.label}</option>
                    ))}
                  </Select>
                </div>}
              </div>
              {!editingId && (
                <NewClientPaydays value={paydays} onChange={setPaydays} onPreviewChange={setPaydayPreview} disabled={saving} />
              )}
              {editingId && editingCompanyType === 'demo' && (
                <div>
                  <p className="text-xs font-medium text-neutral-600">Company type</p>
                  <p className="mt-1 text-sm font-medium text-neutral-950">Demo</p>
                  <p className="mt-1 text-xs text-neutral-600">
                    Not a real client. Filings, payments, outside email, integrations, billing and firm totals stay off. Only organization admins see this.
                  </p>
                </div>
              )}

              {/* Contact */}
              <h4 className="text-sm font-medium text-neutral-700 border-b pb-1 pt-2">Contact</h4>
              <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                <div>
                  <label htmlFor={`${clientFormId}-phone`} className="block text-xs font-medium text-neutral-600 mb-1">Phone</label>
                  <Input
                    id={`${clientFormId}-phone`}
                    disabled={!canEditField('phone')}
                    value={form.phone || ''}
                    onChange={(e) => updateField('phone', e.target.value)}
                    placeholder="(671) 555-1234"
                  />
                </div>
                <div>
                  <label htmlFor={`${clientFormId}-email`} className="block text-xs font-medium text-neutral-600 mb-1">Email</label>
                  <Input
                    id={`${clientFormId}-email`}
                    disabled={!canEditField('email')}
                    type="email"
                    value={form.email || ''}
                    onChange={(e) => updateField('email', e.target.value)}
                    placeholder="payroll@company.com"
                  />
                </div>
              </div>

              {/* Address */}
              <h4 className="text-sm font-medium text-neutral-700 border-b pb-1 pt-2">Address</h4>
              <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                <div>
                  <label htmlFor={`${clientFormId}-address_line1`} className="block text-xs font-medium text-neutral-600 mb-1">Address Line 1</label>
                  <Input
                    id={`${clientFormId}-address_line1`}
                    disabled={!canEditField('address_line1')}
                    value={form.address_line1 || ''}
                    onChange={(e) => updateField('address_line1', e.target.value)}
                    placeholder="123 Main St"
                  />
                </div>
                <div>
                  <label htmlFor={`${clientFormId}-address_line2`} className="block text-xs font-medium text-neutral-600 mb-1">Address Line 2</label>
                  <Input
                    id={`${clientFormId}-address_line2`}
                    disabled={!canEditField('address_line2')}
                    value={form.address_line2 || ''}
                    onChange={(e) => updateField('address_line2', e.target.value)}
                    placeholder="Suite 100"
                  />
                </div>
              </div>
              <div className="grid grid-cols-1 md:grid-cols-3 gap-4">
                <div>
                  <label htmlFor={`${clientFormId}-city`} className="block text-xs font-medium text-neutral-600 mb-1">City</label>
                  <Input
                    id={`${clientFormId}-city`}
                    disabled={!canEditField('city')}
                    value={form.city || ''}
                    onChange={(e) => updateField('city', e.target.value)}
                    placeholder="Tamuning"
                  />
                </div>
                <div>
                  <label htmlFor={`${clientFormId}-state`} className="block text-xs font-medium text-neutral-600 mb-1">State</label>
                  <Input
                    id={`${clientFormId}-state`}
                    disabled={!canEditField('state')}
                    value={form.state || ''}
                    onChange={(e) => updateField('state', e.target.value)}
                    placeholder="GU"
                  />
                </div>
                <div>
                  <label htmlFor={`${clientFormId}-zip`} className="block text-xs font-medium text-neutral-600 mb-1">ZIP</label>
                  <Input
                    id={`${clientFormId}-zip`}
                    disabled={!canEditField('zip')}
                    value={form.zip || ''}
                    onChange={(e) => updateField('zip', e.target.value)}
                    placeholder="96913"
                  />
                </div>
              </div>

              {canEditCore && (
                <>
                  {/* Bank Info */}
                  <h4 className="text-sm font-medium text-neutral-700 border-b pb-1 pt-2">Bank Information</h4>
                  <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                    <div>
                      <label htmlFor={`${clientFormId}-bank_name`} className="block text-xs font-medium text-neutral-600 mb-1">Bank Name</label>
                      <Input
                        id={`${clientFormId}-bank_name`}
                        disabled={!canEditField('bank_name')}
                        value={form.bank_name || ''}
                        onChange={(e) => updateField('bank_name', e.target.value)}
                        placeholder="Bank of Guam"
                      />
                    </div>
                    <div>
                      <label htmlFor={`${clientFormId}-bank_address`} className="block text-xs font-medium text-neutral-600 mb-1">Bank Address</label>
                      <Input
                        id={`${clientFormId}-bank_address`}
                        disabled={!canEditField('bank_address')}
                        value={form.bank_address || ''}
                        onChange={(e) => updateField('bank_address', e.target.value)}
                        placeholder="111 Chalan Santo Papa"
                      />
                    </div>
                  </div>

                  {/* Payroll Reporting */}
                  <h4 className="text-sm font-medium text-neutral-700 border-b pb-1 pt-2">Payroll Reporting</h4>
                  <SettingToggle
                    disabled={!canEditField('simple_payroll_register_enabled')}
                    checked={form.simple_payroll_register_enabled === true}
                    label="Simple payroll register Excel format"
                    description="Adds a compact payroll register as the first worksheet while preserving the detailed payroll sheets. Leave this off for clients that require a different register format."
                    onToggle={() => updateField('simple_payroll_register_enabled', form.simple_payroll_register_enabled !== true)}
                  />

                  <SettingToggle
                    disabled={!canEditField('historical_payroll_enabled')}
                    checked={form.historical_payroll_enabled === true}
                    label="Historical payroll workspace"
                    description="Opens the protected QuickBooks migration workspace for this client. Keep this off until the source bundle is ready for review."
                    onToggle={() => updateField('historical_payroll_enabled', form.historical_payroll_enabled !== true)}
                  />

                  <SettingToggle
                    disabled={!canEditField('client_payroll_approval_required') || (!!editingId && savedClientApprovalRequired && !canDisableClientApproval)}
                    checked={form.client_payroll_approval_required === true}
                    label="Require client approval before payroll commit"
                    description="After staff approve payroll, the client is notified to review the preview. Commit requires an assigned client user to approve that exact revision in the portal or through a retained email attestation. Turning this off applies to future calculations. Payroll already calculated still needs approval."
                    onToggle={() => updateField('client_payroll_approval_required', form.client_payroll_approval_required !== true)}
                  />

                  {disablingClientApproval && canDisableClientApproval && <div>
                    <label htmlFor={`${clientFormId}-approval-disable-reason`} className="block text-sm font-medium">Reason for turning off client approval (10–500 characters)</label>
                    <textarea id={`${clientFormId}-approval-disable-reason`} className="w-full rounded border p-2" maxLength={500}
                      value={form.client_approval_disable_reason || ''} onChange={event => updateField('client_approval_disable_reason', event.target.value)} />
                  </div>}

                  {/* Check Settings */}
                  <h4 className="text-sm font-medium text-neutral-700 border-b pb-1 pt-2">Check Settings</h4>
                  <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                    <div>
                      <label htmlFor={`${clientFormId}-check_stock_type`} className="block text-xs font-medium text-neutral-600 mb-1">Check Stock Type</label>
                      <Select
                        id={`${clientFormId}-check_stock_type`}
                        disabled={!canEditField('check_stock_type')}
                        value={form.check_stock_type || 'bottom_check'}
                        onChange={(e) => updateField('check_stock_type', e.target.value)}
                      >
                        {checkStockOptions.map(opt => (
                          <option key={opt.value} value={opt.value}>{opt.label}</option>
                        ))}
                      </Select>
                    </div>
                    <div>
                      <label htmlFor={`${clientFormId}-next_check_number`} className="block text-xs font-medium text-neutral-600 mb-1">Next Check Number</label>
                      <NumericInput
                        id={`${clientFormId}-next_check_number`}
                        disabled={!canEditField('next_check_number')}
                        value={form.next_check_number ?? 1001}
                        onValueChange={(value) => updateField('next_check_number', Math.max(1, Math.round(value ?? 1001)))}
                        min={1}
                        fixedDecimalsOnBlur={0}
                      />
                    </div>
                  </div>
                </>
              )}

              {editingId && canSeeRecordHistory && <RecordHistoryPanel companyId={editingId} recordId={editingId} recordType="companies" />}

              {/* Active toggle (edit only) */}
              {/* Sign in as: a client isn't turned on or off as someone else (the server refuses it). */}
              {editingId && canEditField('active') && !supportSession && (
                <SettingToggle
                  checked={form.active !== false}
                  label="Active client"
                  onToggle={() => updateField('active', form.active === false)}
                />
              )}
            </div>

            {/* Actions */}
            <div className="flex justify-end gap-3 mt-6 pt-4 border-t">
              <Button variant="outline" onClick={handleCancel} disabled={saving}>
                <X className="w-4 h-4 mr-1" /> Cancel
              </Button>
              <Button onClick={handleSave} disabled={saving || (!editingId && capacityStatus === 'loading')}>
                <Check className="w-4 h-4 mr-1" />
                {saving ? 'Saving…' : editingId ? 'Update Client' : 'Create Client'}
              </Button>
            </div>
            </>)}
          </Card>
        )}

        {showForm && editingId && editingCanAdminister && !editingIsTestWorkspace && (
          <PortalAlertRecipientsPanel key={editingId} companyId={editingId} />
        )}

        {canManageClients && <TestWorkspaceGuide />}

        {canManageClients && archivedTestWorkspaces.length > 0 && (
          <div className="flex justify-end">
            <Button variant="outline" size="sm" onClick={() => setShowArchivedWorkspaces(value => !value)}>
              <Archive className="mr-2 h-4 w-4" />
              {showArchivedWorkspaces ? 'Hide archived workspaces' : `Show archived workspaces (${archivedTestWorkspaces.length})`}
            </Button>
          </div>
        )}

        {/* Clients list */}
        {loading ? (
          <div className="flex items-center justify-center py-12 text-neutral-500">Loading clients…</div>
        ) : (
          <>
            <div className="space-y-3 sm:hidden">
              {orderedCompanies.length === 0 ? (
                <MobileRecordCard className="text-center text-sm text-neutral-500">
                  {canManageClients ? 'No clients found. Add a new client to get started.' : 'No assigned clients found.'}
                </MobileRecordCard>
              ) : orderedCompanies.map((c) => (
                <Fragment key={c.id}>
                  {groupStartLabels.has(c.id) && (
                    <h2 className="px-1 pt-2 text-xs font-bold text-neutral-600">
                      {groupStartLabels.get(c.id)}
                    </h2>
                  )}
                  <MobileRecordCard>
                  <div className="flex items-start gap-3">
                    <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                      <Building2 className="h-5 w-5" />
                    </div>
                    <div className="min-w-0 flex-1">
                      <div className="flex items-start justify-between gap-3">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <p className="break-words font-semibold text-neutral-950">{c.name}</p>
                            {c.demo && <DemoBadge />}
                          </div>
                          {canSeeRecordHistory && <>
                            <RecordCreatorLine creator={c.creator} />
                            <RecordHistoryPanel companyId={c.id} recordId={c.id} recordType="companies" />
                          </>}
                          {isTestWorkspace(c) && (
                            <p className="mt-0.5 text-xs font-semibold text-amber-700">{testWorkspaceLabel(c)} · {c.migration_rehearsal_status}</p>
                          )}
                        </div>
                        <Badge variant={c.test_workspace_archived_at ? 'default' : c.migration_rehearsal_status === 'pending' ? 'info' : c.migration_rehearsal_status === 'failed' ? 'danger' : c.active !== false ? 'success' : 'default'}>
                          {c.test_workspace_archived_at
                            ? 'Archived'
                            : isExpiredWorkspace(c)
                              ? 'Expired · read only'
                            : c.migration_rehearsal_status === 'pending'
                            ? 'Preparing'
                            : c.migration_rehearsal_status === 'failed'
                              ? 'Needs attention'
                              : isReadOnlyWorkspace(c)
                                ? 'Read only'
                                : isTestWorkspace(c)
                                ? 'Ready to test'
                                : c.active !== false ? 'Active' : 'Inactive'}
                        </Badge>
                      </div>
                      <div className="mt-4 grid grid-cols-2 gap-3">
                        <MobileField label="Pay frequency" value={<span className="capitalize">{c.pay_frequency}</span>} />
                        <MobileField label="Employees" value={`${c.active_employees} active / ${c.total_employees} total`} />
                      </div>
                      {canEditAssignedClients && (
                        <MobileCardActions>
                          {isTestWorkspace(c) && c.migration_rehearsal_status === 'ready' && (
                            <Button size="sm" onClick={() => handleOpenReadyRehearsal(c.id)}>
                              {testWorkspaceOpenLabel(c)} <ArrowRight className="ml-1 h-4 w-4" />
                            </Button>
                          )}
                          {canManageClients && !isReadOnlyWorkspace(c) && c.test_workspace_purpose === 'migration_rehearsal' && !c.test_workspace_sealed_at && c.migration_rehearsal_status === 'ready' && c.test_workspace_manifest?.promotion_status !== 'completed' && (
                            <Button size="sm" variant="outline" onClick={() => handleOpenPromotion(c)}>
                              <ShieldCheck className="mr-1 h-4 w-4" />Promote rehearsal
                            </Button>
                          )}
                          {!isReadOnlyWorkspace(c) && (
                            <Button
                              size="sm"
                              variant="outline"
                              onClick={() => handleEdit(c.id)}
                              disabled={saving || loadingEditId === c.id || c.migration_rehearsal_status === 'pending'}
                            >
                              <Pencil className="mr-1 h-4 w-4" />
                              {loadingEditId === c.id ? 'Loading...' : 'Edit'}
                            </Button>
                          )}
                          {canRenameClient(c) && (
                            <Button size="sm" variant="outline" className="text-xs" onClick={() => handleOpenRename(c)} aria-label={`Rename ${c.name}`} disabled={renaming || c.migration_rehearsal_status === 'pending'}>
                              Rename
                            </Button>
                          )}
                          {!isTestWorkspace(c) && (
                            <Button size="sm" variant="outline" className="text-xs" aria-label={`Prior-provider history for ${c.name}`} onClick={() => { switchCompany(c.id); navigate(`/companies/${c.id}/prior-provider-history`); }}>Prior-provider history</Button>
                          )}
                          {canManageClients && !isTestWorkspace(c) && (
                            <Button size="sm" variant="outline" onClick={() => openClientIntegrations(c.id)} aria-label={`Time tracking settings for ${c.name}`}>
                              Time tracking
                            </Button>
                          )}
                          {canManageClients && !isReadOnlyWorkspace(c) && c.migration_rehearsal_status === 'failed' && !(supportSession && workspaceGivesAccess(c)) && (
                            <Button size="sm" variant="outline" onClick={() => handleRetryWorkspace(c)} disabled={retryingRehearsalId === c.id}>
                              {retryingRehearsalId === c.id ? 'Retrying…' : 'Retry copy'}
                            </Button>
                          )}
                          {canManageClients && !supportSession && isTestWorkspace(c) && !c.test_workspace_archived_at && c.test_workspace_purpose !== 'backup_snapshot' && (
                            <Button size="sm" variant="outline" onClick={() => setArchiveWorkspace(c)} disabled={workspaceLifecycleId === c.id}>
                              <Archive className="mr-1 h-4 w-4" />Archive
                            </Button>
                          )}
                          {canManageClients && !supportSession && (Boolean(c.test_workspace_archived_at) || isExpiredWorkspace(c)) && c.test_workspace_purpose !== 'backup_snapshot' && (
                            <Button size="sm" variant="outline" onClick={() => void handleRestoreWorkspace(c)} disabled={workspaceLifecycleId === c.id}>
                              <RotateCcw className="mr-1 h-4 w-4" />{workspaceLifecycleId === c.id ? 'Updating…' : isExpiredWorkspace(c) ? 'Extend 90 days' : 'Restore'}
                            </Button>
                          )}
                        </MobileCardActions>
                      )}
                    </div>
                  </div>
                  </MobileRecordCard>
                </Fragment>
              ))}
            </div>
            <Card className="hidden sm:block">
              <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Client Name</TableHead>
                  <TableHead>Pay Frequency</TableHead>
                  <TableHead className="text-center">Employees</TableHead>
                  <TableHead className="text-center">Status</TableHead>
                  {canEditAssignedClients && <TableHead className="text-right">Actions</TableHead>}
                </TableRow>
              </TableHeader>
              <TableBody>
                {orderedCompanies.length === 0 ? (
                  <TableRow>
                    <TableCell colSpan={canEditAssignedClients ? 5 : 4} className="text-center py-8 text-neutral-500">
                      {canManageClients ? 'No clients found. Click "Add New Client" to get started.' : 'No assigned clients found.'}
                    </TableCell>
                  </TableRow>
                ) : (
                  orderedCompanies.map((c) => (
                    <Fragment key={c.id}>
                    {groupStartLabels.has(c.id) && (
                      <TableRow className="bg-neutral-50/80 hover:bg-neutral-50/80">
                        <TableCell colSpan={canEditAssignedClients ? 5 : 4} className="py-2 text-xs font-bold text-neutral-600">
                          {groupStartLabels.get(c.id)}
                        </TableCell>
                      </TableRow>
                    )}
                    <TableRow>
                      <TableCell>
                        <div className="flex items-center gap-2">
                          {isTestWorkspace(c) ? <FlaskConical className="h-4 w-4 text-amber-700" /> : <Building2 className="w-4 h-4 text-neutral-400" />}
                          <div>
                            <div className="flex flex-wrap items-center gap-1.5">
                              <span className="font-medium text-neutral-900">{c.name}</span>
                              {c.demo && <DemoBadge />}
                            </div>
                            {canSeeRecordHistory && <>
                              <RecordCreatorLine creator={c.creator} />
                              <RecordHistoryPanel companyId={c.id} recordId={c.id} recordType="companies" />
                            </>}
                            {isTestWorkspace(c) && (
                              <p className="text-xs font-medium text-amber-700">{testWorkspaceLabel(c)} · source: {c.migration_source_company_name || 'linked client'}</p>
                            )}
                            {c.migration_rehearsal_status === 'failed' && c.migration_rehearsal_error && (
                              <p className="mt-1 max-w-md text-xs text-red-700">{c.migration_rehearsal_error}</p>
                            )}
                          </div>
                        </div>
                      </TableCell>
                      <TableCell className="text-neutral-600 capitalize">{c.pay_frequency}</TableCell>
                      <TableCell className="text-center">
                        <span className="text-neutral-900 font-medium">{c.active_employees} active</span>
                        <span className="text-neutral-600 text-xs ml-1">/ {c.total_employees} total</span>
                      </TableCell>
                      <TableCell className="text-center">
                        {c.test_workspace_archived_at ? (
                          <Badge variant="default">Archived</Badge>
                        ) : isExpiredWorkspace(c) ? (
                          <Badge variant="default">Expired · read only</Badge>
                        ) : c.migration_rehearsal_status === 'pending' ? (
                          <Badge variant="info">Preparing</Badge>
                        ) : c.migration_rehearsal_status === 'failed' ? (
                          <Badge variant="danger">Needs attention</Badge>
                        ) : c.active !== false ? (
                          <Badge variant="success">{isReadOnlyWorkspace(c) ? 'Read only' : isTestWorkspace(c) ? 'Ready to test' : 'Active'}</Badge>
                        ) : (
                          <Badge variant="default">Inactive</Badge>
                        )}
                      </TableCell>
                      {canEditAssignedClients && (
                        <TableCell className="text-right">
                          <div className="flex justify-end gap-2">
                            {isTestWorkspace(c) && c.migration_rehearsal_status === 'ready' && (
                              <Button size="sm" onClick={() => handleOpenReadyRehearsal(c.id)} className="text-xs">
                                {testWorkspaceOpenLabel(c)} <ArrowRight className="ml-1 h-3.5 w-3.5" />
                              </Button>
                            )}
                            {canManageClients && !isReadOnlyWorkspace(c) && c.test_workspace_purpose === 'migration_rehearsal' && !c.test_workspace_sealed_at && c.migration_rehearsal_status === 'ready' && c.test_workspace_manifest?.promotion_status !== 'completed' && (
                              <Button size="sm" variant="outline" onClick={() => handleOpenPromotion(c)} className="text-xs">
                                <ShieldCheck className="mr-1 h-3.5 w-3.5" />Promote rehearsal
                              </Button>
                            )}
                            {canManageClients && !isReadOnlyWorkspace(c) && c.migration_rehearsal_status === 'failed' && !(supportSession && workspaceGivesAccess(c)) && (
                              <Button size="sm" variant="outline" onClick={() => handleRetryWorkspace(c)} disabled={retryingRehearsalId === c.id} className="text-xs">
                                {retryingRehearsalId === c.id ? 'Retrying…' : 'Retry copy'}
                              </Button>
                            )}
                            {canManageClients && !supportSession && isTestWorkspace(c) && !c.test_workspace_archived_at && c.test_workspace_purpose !== 'backup_snapshot' && (
                              <Button size="sm" variant="outline" onClick={() => setArchiveWorkspace(c)} disabled={workspaceLifecycleId === c.id} className="text-xs">
                                <Archive className="mr-1 h-3.5 w-3.5" />Archive
                              </Button>
                            )}
                            {canManageClients && !supportSession && (Boolean(c.test_workspace_archived_at) || isExpiredWorkspace(c)) && c.test_workspace_purpose !== 'backup_snapshot' && (
                              <Button size="sm" variant="outline" onClick={() => void handleRestoreWorkspace(c)} disabled={workspaceLifecycleId === c.id} className="text-xs">
                                <RotateCcw className="mr-1 h-3.5 w-3.5" />{workspaceLifecycleId === c.id ? 'Updating…' : isExpiredWorkspace(c) ? 'Extend 90 days' : 'Restore'}
                              </Button>
                            )}
                            {!isReadOnlyWorkspace(c) && (
                              <Button
                                size="sm"
                                variant="outline"
                                onClick={() => handleEdit(c.id)}
                                className="text-xs"
                                disabled={saving || loadingEditId === c.id || c.migration_rehearsal_status === 'pending'}
                              >
                                {loadingEditId === c.id ? (
                                  <>
                                    <div className="w-3 h-3 mr-1 animate-spin rounded-full border-2 border-neutral-300 border-t-neutral-600" />
                                    Loading...
                                  </>
                                ) : (
                                  <><Pencil className="w-3 h-3 mr-1" /> Edit</>
                                )}
                              </Button>
                            )}
                            {canRenameClient(c) && (
                              <Button size="sm" variant="outline" className="text-xs" onClick={() => handleOpenRename(c)} aria-label={`Rename ${c.name}`} disabled={renaming || c.migration_rehearsal_status === 'pending'}>
                                Rename
                              </Button>
                            )}
                            {!isTestWorkspace(c) && (
                            <Button size="sm" variant="outline" className="text-xs" aria-label={`Prior-provider history for ${c.name}`} onClick={() => { switchCompany(c.id); navigate(`/companies/${c.id}/prior-provider-history`); }}>Prior-provider history</Button>
                          )}
                          {canManageClients && !isTestWorkspace(c) && (
                              <Button size="sm" variant="outline" className="text-xs" onClick={() => openClientIntegrations(c.id)} aria-label={`Time tracking settings for ${c.name}`}>
                                Time tracking
                              </Button>
                            )}
                          </div>
                        </TableCell>
                      )}
                    </TableRow>
                    </Fragment>
                  ))
                )}
              </TableBody>
              </Table>
            </Card>
          </>
        )}
      </div>

      <Dialog open={renameClient !== null} onOpenChange={open => { if (!open) handleCloseRename(); }} dismissOnEscape={!renaming}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Rename client</DialogTitle>
            <DialogDescription>Use the employer name that should appear on newly generated reports and earnings statements. Previously downloaded reports and saved print packages keep their original name.</DialogDescription>
          </DialogHeader>
          <form onSubmit={event => { event.preventDefault(); void handleRename(); }}>
            <div className="space-y-2 py-4">
              <label htmlFor={renameNameId} className="text-xs font-medium">Client name</label>
              <Input id={renameNameId} value={renameName} onChange={event => setRenameName(event.target.value)} disabled={renaming} aria-describedby={`${renameNameId}-help`} aria-invalid={Boolean(renameError)} />
              <p id={`${renameNameId}-help`} className="text-xs text-neutral-600">Shown on reports and earnings statements.</p>
              {renameError && <ActionFeedback retryKey={renameErrorAttempt} tone="error" message={renameError} />}
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={handleCloseRename} disabled={renaming}>Cancel</Button>
              <Button type="submit" disabled={renaming}>{renaming ? 'Saving…' : 'Save client name'}</Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog open={archiveWorkspace !== null} onOpenChange={open => { if (!open && workspaceLifecycleId === null) setArchiveWorkspace(null); }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Archive this test workspace?</DialogTitle>
            <DialogDescription>{archiveWorkspace?.name} will leave the normal client list and become read-only. Its payroll data and audit history are preserved, and an admin can restore it later.</DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setArchiveWorkspace(null)} disabled={workspaceLifecycleId !== null}>Cancel</Button>
            <Button onClick={() => void handleArchiveWorkspace()} disabled={workspaceLifecycleId !== null}>
              <Archive className="mr-2 h-4 w-4" />{workspaceLifecycleId !== null ? 'Archiving…' : 'Archive workspace'}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
