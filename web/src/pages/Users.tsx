import { formatGuamDateTime } from '@/lib/utils';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { roleLabel } from '@/lib/role-labels';
import { invitationNotSent, invitationOutcomeMessage } from '@/lib/invitationOutcome';
import { inviteEmailClash, type ExistingLogin } from '@/lib/invite-email-clash';
import { useState, useEffect, useCallback, useId, useRef, type Dispatch, type SetStateAction } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { Plus, Check, X, AlertCircle, UserCheck, UserX, Mail, MailX, RefreshCw, Trash2, UserCircle, Activity, ShieldCheck, ArrowRightLeft, FlaskConical, ChevronDown, MoreHorizontal } from 'lucide-react';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Card } from '@/components/ui/card';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { usersApi, companiesApi, ApiError } from '@/services/api';
import type { ClientAccessLevel, TaxStaffRole, User, UserRole } from '@/types';
import type { CompanyListItem, InvitationDeliveryResponse, UserCreatePayload, UserUpdatePayload } from '@/services/api';
import { useAuth } from '@/contexts/AuthContext';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { ClientManagementDialog } from '@/components/users/ClientManagementDialog';
import { UserActivityPanel } from '@/components/users/UserActivityPanel';
import { RecoverClerkLoginDialog } from '@/components/users/RecoverClerkLoginDialog';
import { PhoneNumberLookupCard } from '@/components/users/PhoneNumberLookupCard';
import { ResetTwoStepDialog } from '@/components/users/ResetTwoStepDialog';
import { MovePracticeLoginDialog } from '@/components/users/MovePracticeLoginDialog';
import { RoleGuide, RoleHint, type RoleOption } from '@/components/users/RoleGuide';
import {
  assignmentCompanyIdsForRole,
  groupAssignmentCompanies,
  isPreparingPracticeCopy,
  isTestWorkspaceCompany,
  needsClientAssignment,
  toggleAssignment,
  type AssignmentOption,
} from '@/lib/user-company-access';

const PRIVILEGED_ROLES: UserRole[] = ['super_admin', 'org_admin'];

const allRoleOptions: RoleOption[] = [
  { value: 'super_admin', label: 'Super Admin', scope: 'Every organization and client', can: 'Manage platform organizations, recover access, and perform every organization-admin action.', cannot: 'This is an exceptional platform role and should not be used for normal payroll work.', assignment: 'No client assignment required.', exceptional: true },
  { value: 'org_admin', label: 'Organization Admin', scope: 'Every client in their organization', can: 'Manage users, clients, tax configuration, audit history, client check controls, employee readiness overrides, and payroll operations.', cannot: 'Cannot manage other organizations or platform-wide settings.', assignment: 'Automatically receives all organization clients.' },
  { value: 'admin', label: 'Organization Admin (legacy)', scope: 'Every client in their organization', can: 'Same access as Organization Admin, except employee readiness overrides which require Organization Admin or Super Admin.', cannot: 'Legacy role name retained for existing accounts; use Organization Admin for new invitations.', assignment: 'Automatically receives all organization clients.', legacy: true },
  { value: 'manager', label: 'Manager', scope: 'Only assigned payroll clients', can: 'Run payroll, manage employees, verify client employee changes, configure client settings, and manage the shared printer-profile library.', cannot: 'Cannot manage users, organization tax configuration, employee readiness overrides, or organization-wide audit history.', assignment: 'At least one payroll client should be assigned.' },
  { value: 'accountant', label: 'Accountant', scope: 'Only assigned payroll clients', can: 'Run payroll, manage employees and payroll fields, view employee verification queues and assigned-client history, and create, select, or copy printer profiles.', cannot: 'Client management (including verifying client employee changes) is off by default. An administrator can grant it separately for each assigned client. This never grants Users, employee readiness overrides, source credentials, firm-wide settings, or another person’s printer-profile access.', assignment: 'At least one payroll client should be assigned.' },
  { value: 'client', label: 'Client Portal User', scope: 'Only assigned client portal workspaces', can: 'As a Client manager: add, edit, terminate, and rehire employees (directly in client-managed mode, where incomplete setup blocks pay unless an Organization Admin overrides it and Cornerstone verifies afterwards), upload documents, review payroll and reports, and submit approvals or change requests. A Client viewer can only view.', cannot: 'Cannot enter the internal payroll workspace, print checks, override incomplete setup, or see firm-wide settings and audit history.', assignment: 'Assign only the client companies this person represents.' },
  { value: 'tax_only', label: 'Tax-Only Staff', scope: 'Cornerstone Tax staff entrance only', can: 'Sign in at the Cornerstone Tax staff entrance with two-step sign-in (MFA) using an explicit Tax staff access grant.', cannot: 'Cannot open the Payroll console, access any payroll client company, view employee records, or see pay data.', assignment: 'No payroll client assignment allowed.' },
  { value: 'website_editor', label: 'Website Editor', scope: 'Assigned company websites', can: 'Edit pages, publish and read inquiries.', cannot: 'Cannot open payroll, HR, timekeeping or tax workspaces.', assignment: 'Choose companies with Website access.' },
  { value: 'time_supervisor', label: 'Time Supervisor', scope: 'Team time in assigned review groups at assigned companies', can: 'Review, correct and approve team shifts and decide leave requests in the review groups an Organization Admin assigns, and open their own employee view with the same sign-in.', cannot: 'Cannot see pay, pay statements, identity or tax details, run payroll, change settings or the weekly schedule, decide their own shifts or leave, or open other companies.', assignment: 'Invite from a company’s Roles & access page.', separateInvite: true },
  { value: 'employee', label: 'Employee', scope: 'No payroll workspace access today', can: 'Reserved for a future employee self-service experience.', cannot: 'Cannot currently sign in to staff or client payroll workspaces.', assignment: 'Do not use for active access until the employee portal is released.' },
];

// A failed or unknown delivery means the person was created but cannot sign in yet.
function invitationNeedsRetry(response: InvitationDeliveryResponse): boolean {
  return response.invitation_delivery_status === 'failed'
    || !['captured', 'queued', 'submitted', 'not_requested'].includes(response.invitation_delivery_status);
}

function errorCode(err: unknown): string | undefined {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return undefined;
  const code = (err.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

const sameIds = (left: number[], right: number[]) =>
  left.length === right.length && left.every((id, index) => id === right[index]);

function inviteFailureReason(response: InvitationDeliveryResponse): string {
  if (response.invitation_delivery_status === 'failed') {
    return `Invitation email failed${response.invitation_error ? `: ${response.invitation_error}` : ''}.`;
  }
  return invitationOutcomeMessage(response);
}

// The account list keeps the editor's "(legacy)" marker for older admin accounts.
function accountRoleLabel(role: UserRole): string {
  if (role === 'portal_employee') return 'Employee app';
  return allRoleOptions.find((option) => option.value === role)?.label ?? roleLabel(role);
}

const clientAccessOptions: { value: ClientAccessLevel; label: string; hint: string }[] = [
  { value: 'manager', label: 'Client manager', hint: 'Full client portal access: add and edit employees (sent to Cornerstone for approval first, or saved directly in client-managed mode, which also lets them terminate and rehire), approve payroll, upload documents, send messages and invite employees.' },
  { value: 'viewer', label: 'Client viewer', hint: 'View only: sees payroll, employees, reports and documents, and can send messages. Can’t change anything.' },
];

function clientAccessLabel(level: ClientAccessLevel | null | undefined): string {
  return clientAccessOptions.find((option) => option.value === (level ?? 'manager'))?.label ?? 'Client manager';
}

function userRoleLabel(user: User): string {
  return user.role === 'client' ? `${accountRoleLabel(user.role)} · ${clientAccessLabel(user.client_access_level)}` : accountRoleLabel(user.role);
}

function ClientAccessField({ value, onChange, disabled }: { value: ClientAccessLevel; onChange: (level: ClientAccessLevel) => void; disabled?: boolean }) {
  return (
    <div className="space-y-1">
      <Select label="Client access" value={value} disabled={disabled} onChange={(event) => onChange(event.target.value as ClientAccessLevel)}>
        {clientAccessOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
      </Select>
      <p className="text-xs text-neutral-600">{clientAccessOptions.find((option) => option.value === value)?.hint}</p>
    </div>
  );
}

const taxRoleOptions: { value: TaxStaffRole; label: string; hint: string }[] = [
  { value: 'employee', label: 'Tax Staff (Employee)', hint: 'Standard Cornerstone Tax staff access. Requires two-step sign-in (MFA) and grants no Payroll console or pay access.' },
  { value: 'admin', label: 'Tax Admin', hint: 'Cornerstone Tax administrator access. Requires two-step sign-in (MFA) and grants no Payroll console or pay access.' },
];

function TaxRoleField({ value, onChange, disabled }: { value: TaxStaffRole; onChange: (role: TaxStaffRole) => void; disabled?: boolean }) {
  return (
    <div className="space-y-1">
      <Select label="Tax staff role" value={value} disabled={disabled} onChange={(event) => onChange(event.target.value as TaxStaffRole)}>
        {taxRoleOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
      </Select>
      <p className="text-xs text-neutral-600">{taxRoleOptions.find((option) => option.value === value)?.hint}</p>
    </div>
  );
}

type InviteFieldErrors = { email?: string; clients?: string; taxUserId?: string };
const INVALID_EMAIL_MESSAGE = 'Enter a full email address, like name@example.com.';
const DEMO_INVITE_NOTE = 'This person will see demo data and get emails from the demo.';
const CLIENT_REQUIRED_MESSAGE = 'Choose at least one client for a client portal user.';
const TAX_USER_ID_REQUIRED_MESSAGE = 'Enter a valid positive Tax User ID from Cornerstone Tax.';
const TAX_USER_ID_HELPER_TEXT = 'Copy the Tax User ID from Cornerstone Tax → Admin → Users.';

function parsePositiveIntegerId(raw: string): number | null {
  const trimmed = raw.trim();
  if (!/^[1-9]\d*$/.test(trimmed)) return null;
  const parsed = Number(trimmed);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

function inviteFieldErrors(email: string, role: UserRole, companyIds: number[], taxUserId: string): InviteFieldErrors {
  const errors: InviteFieldErrors = {};
  const trimmed = email.trim();
  if (!trimmed) errors.email = 'Enter the email address to send the invitation to.';
  else if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(trimmed)) errors.email = INVALID_EMAIL_MESSAGE;
  if (role === 'website_editor' && companyIds.length === 0) errors.clients = 'Choose at least one company for the Website editor.';
  if (role === 'client' && companyIds.length === 0) errors.clients = CLIENT_REQUIRED_MESSAGE;
  if (role === 'tax_only' && parsePositiveIntegerId(taxUserId) === null) errors.taxUserId = TAX_USER_ID_REQUIRED_MESSAGE;
  return errors;
}

const STEP_UP_CANCELLED_MESSAGE = 'Sign-in check cancelled. Nothing was changed.';

/**
 * A refused step-up request as an ApiError, so the usual field and notice
 * handling applies. mfa_enrollment_required and mfa_required keep the
 * server's own guidance; a reverification that wasn't completed reads as such.
 */
async function stepUpResponseError(response: Response, fallback: string): Promise<ApiError> {
  const body: unknown = await response.json().catch(() => null);
  const raw = body && typeof body === 'object' ? (body as { error?: unknown }).error : undefined;
  const message = Array.isArray(raw) && raw.length > 0 ? raw.map(String).join(' ') : stepUpErrorMessage(body, fallback);
  return new ApiError(message, response.status, undefined, body);
}

// Server refusals that name one field go under that field.
function inviteServerFieldErrors(err: ApiError): InviteFieldErrors {
  const clash = inviteEmailClash(err);
  if (clash) return { email: clash.message };
  const code = errorCode(err);
  if (code === 'client_required') return { clients: CLIENT_REQUIRED_MESSAGE };
  if (code === 'tax_user_id_required' || code === 'invalid_tax_user_id' || code === 'tax_user_already_bound') {
    return { taxUserId: err.message || TAX_USER_ID_REQUIRED_MESSAGE };
  }
  const raw = err.data && typeof err.data === 'object' ? (err.data as { error?: unknown }).error : undefined;
  const messages = (Array.isArray(raw) ? raw : [raw]).filter((value): value is string => typeof value === 'string');
  if (messages.length === 0 || !messages.every((message) => /^Email\b/.test(message))) return {};
  if (messages.some((message) => /already been taken/i.test(message))) {
    return { email: 'This email can’t be invited right now. Try another email or contact support.' };
  }
  return { email: emailErrorText(messages) };
}

// One sentence per problem, each on its own line. An address that isn't
// valid gets only the format hint, since nothing else can be checked yet.
function emailErrorText(messages: string[]): string {
  if (messages.some((message) => /^Email is invalid\b/i.test(message))) return INVALID_EMAIL_MESSAGE;
  return [...new Set(messages)].map((message) => (/[.!?]$/.test(message.trim()) ? message.trim() : `${message.trim()}.`)).join('\n');
}

export function Users() {
  const { user: currentUser } = useAuth();
  // Sign in as (or View As) only looks: no invite, login or access change.
  const supportSession = useSupportSession();
  const inviteEmailId = useId();
  const inviteClientsId = useId();
  const inviteTaxUserIdId = useId();
  const isSuperAdmin = currentUser?.role === 'super_admin';
  // Tax-only staff and Tax staff access grants are managed only by
  // organization and platform admins, with their own fresh second factor (#970).
  const canManageTaxStaff = isSuperAdmin || currentUser?.role === 'org_admin';
  const roleOptions = allRoleOptions.filter((role) =>
    (isSuperAdmin || role.value !== 'super_admin') && (canManageTaxStaff || role.value !== 'tax_only'));
  const sendCreateWithStepUp = useOptionalStepUpRequest(useCallback(
    (token: string, payload: UserCreatePayload) => usersApi.createWithToken(token, payload), []),
  { notifyMfaRequired: false });
  const sendUpdateWithStepUp = useOptionalStepUpRequest(useCallback(
    (token: string, id: number, payload: UserUpdatePayload) => usersApi.updateWithToken(token, id, payload), []),
  { notifyMfaRequired: false });
  // Organization admins can reset two-step sign-in, so only a super admin
  // grants, removes or resends Organization Admin or Super Admin (the API
  // enforces it).
  const roleAssignable = (role: UserRole | undefined) => isSuperAdmin || !PRIVILEGED_ROLES.includes(role as UserRole);
  const invitationRoleOptions = roleOptions.filter((role) => !role.legacy && !role.separateInvite && role.value !== 'employee' && roleAssignable(role.value));
  const roleGuideOptions = roleOptions.filter((role) => !role.legacy && !role.separateInvite);

  const [users, setUsers] = useState<User[]>([]);
  const [isLoading, setIsLoading] = useState(true);
  const [error, setErrorMessage, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // Next steps offered beside a refused action, such as Move for a login whose practice copy closed.
  const [errorActions, setErrorActions] = useState<{ user: User; deactivate?: boolean; move?: boolean } | null>(null);
  const setError = useCallback((message: string | null, actions: { user: User; deactivate?: boolean; move?: boolean } | null = null) => {
    setErrorMessage(message);
    setErrorActions(actions);
  }, [setErrorMessage]);
  const { notify } = useFeedback();
  // The account exists but the sign-in invitation did not go out. Kept apart from
  // success so it reads as unfinished work, with a retry beside it.
  const [inviteWarning, setInviteWarning] = useState<{ user: User; reason: string; confirmedFailure: boolean } | null>(null);

  // New user form
  const [isAddingNew, setIsAddingNew] = useState(false);
  const [newName, setNewName] = useState('');
  const [newEmail, setNewEmail] = useState('');
  const [newRole, setNewRole] = useState<UserRole>('accountant');
  const [newClientAccess, setNewClientAccess] = useState<ClientAccessLevel>('manager');
  const [newTaxRole, setNewTaxRole] = useState<TaxStaffRole>('employee');
  const [newTaxUserId, setNewTaxUserId] = useState('');
  const [newError, setNewError, newErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  // Errors that belong to one field are shown under that field, not as a notice.
  const [newFieldErrors, setNewFieldErrors] = useState<InviteFieldErrors>({});
  const [newEmailExisting, setNewEmailExisting] = useState<ExistingLogin | null>(null);
  // ?person=<id>: open with that person's row in view (from an invite that
  // named them), or the person an invite here found under the same email.
  const [personInView, setPersonInView] = useState<number | null>(() => Number(new URLSearchParams(window.location.search).get('person')) || null);
  const [personScrollRequest, setPersonScrollRequest] = useState(0);
  // The name to use if that person can't be shown, and what we said about it.
  const [personInViewName, setPersonInViewName] = useState<string | null>(null);
  const [personMissing, setPersonMissing] = useState<string | null>(null);
  const [personRefreshTick, setPersonRefreshTick] = useState(0);
  const handledPersonRequest = useRef<string | null>(null);
  const refreshedPersonRequest = useRef<string | null>(null);
  const [isSavingNew, setIsSavingNew] = useState(false);
  const [newClientIds, setNewClientIds] = useState<number[]>([]);
  const [availableCompanies, setAvailableCompanies] = useState<CompanyListItem[]>([]);
  const [isLoadingCompanies, setIsLoadingCompanies] = useState(false);
  const [companiesLoadError, setCompaniesLoadError] = useState<string | null>(null);
  const [companiesLoadCount, setCompaniesLoadCount] = useState(0);
  const companiesRequestIdRef = useRef(0);

  // Edit user
  const [editingId, setEditingId] = useState<number | null>(null);
  const [editName, setEditName] = useState('');
  const [editRole, setEditRole] = useState<UserRole>('employee');
  const [editClientAccess, setEditClientAccess] = useState<ClientAccessLevel>('manager');
  // The level the form opened with, so a list refresh mid-edit can't hide a
  // change someone else made (expected_client_access_level).
  const [editOpenedAccess, setEditOpenedAccess] = useState<ClientAccessLevel>('manager');
  const [editClientIds, setEditClientIds] = useState<number[]>([]);
  const [editTaxRole, setEditTaxRole] = useState<TaxStaffRole>('employee');
  const [editTaxUserId, setEditTaxUserId] = useState('');
  // Snapshot the active Tax grant when the form opens so a background list
  // refresh never marks untouched grant fields dirty, and edits carry
  // expected_updated_at for optimistic concurrency control.
  const [editHadActiveTaxGrant, setEditHadActiveTaxGrant] = useState(false);
  const [editOpenedTaxRole, setEditOpenedTaxRole] = useState<TaxStaffRole | null>(null);
  const [editOpenedTaxUserId, setEditOpenedTaxUserId] = useState<number | null>(null);
  const [editOpenedGrantUpdatedAt, setEditOpenedGrantUpdatedAt] = useState<string | null>(null);
  const [editError, setEditError, editErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [isSavingEdit, setIsSavingEdit] = useState(false);
  // A time supervisor's role is fixed (invited from Roles & access): its option
  // comes from the saved account, not the editor's draft, so it always shows.
  const editOriginalRole = users.find((candidate) => candidate.id === editingId)?.role;
  const editRoleOptions = roleOptions.filter((role) =>
    (role.value !== 'website_editor' && !role.legacy && !role.separateInvite && role.value !== 'employee' && roleAssignable(role.value))
    || editRole === role.value || editOriginalRole === role.value);

  const [resendingId, setResendingId] = useState<number | null>(null);
  const [deletingId, setDeletingId] = useState<number | null>(null);
  const [togglingId, setTogglingId] = useState<number | null>(null);
  const [managementUser, setManagementUser] = useState<User | null>(null);
  const [recoveryUser, setRecoveryUser] = useState<User | null>(null);
  const recoveryAction = (user: User) => user.can_recover_clerk_invitation
    ? <Button size="sm" variant="outline" onClick={() => setRecoveryUser(user)}>Recover login</Button> : null;
  const [twoStepUser, setTwoStepUser] = useState<User | null>(null);
  const twoStepAction = (user: User) => user.can_reset_two_step
    ? <Button size="sm" variant="outline" onClick={() => setTwoStepUser(user)}>Reset two-step sign-in</Button> : null;
  const [moveUser, setMoveUser] = useState<User | null>(null);
  const canDelegate = ['admin', 'org_admin', 'super_admin'].includes(currentUser?.role ?? '');
  const managementAction = (user: User) => !supportSession && canDelegate && user.role === 'accountant' && user.id !== currentUser?.id
    ? <Button size="sm" variant="outline" onClick={() => setManagementUser(user)}>Client management</Button> : null;
  const [activityUser, setActivityUser] = useState<User | null>(null);
  const handleCloseActivity = useCallback(() => setActivityUser(null), []);
  // The Activity button pressed, kept from the click so focus goes back to it on close.
  const activityOpener = useRef<HTMLElement | null>(null);

  // keepFeedback refreshes the list without touching a result the caller just
  // showed; a failure is returned so the caller can add it to that result.
  const fetchUsers = useCallback(async ({ keepFeedback = false }: { keepFeedback?: boolean } = {}): Promise<string | null> => {
    setIsLoading(true);
    if (!keepFeedback) setError(null);
    try {
      const response = await usersApi.list();
      setUsers(response.data);
      return null;
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to load users';
      if (!keepFeedback) setError(message);
      return message;
    } finally {
      setIsLoading(false);
    }
  }, [setError]);

  // Each request (person and request number) scrolls and focuses once, when
  // the row is there; a later list refresh leaves the page where it is. A
  // person not in the loaded list gets one refresh first; if they still
  // aren't there, the page says so instead of doing nothing.
  useEffect(() => {
    if (!personInView || isLoading) return;
    const request = `${personInView}:${personScrollRequest}`;
    if (handledPersonRequest.current === request) return;
    if (!users.some((listed) => listed.id === personInView)) {
      if (refreshedPersonRequest.current !== request) {
        refreshedPersonRequest.current = request;
        void fetchUsers({ keepFeedback: true }).finally(() => setPersonRefreshTick((tick) => tick + 1));
        return;
      }
      handledPersonRequest.current = request;
      setPersonMissing(`${personInViewName ?? 'That person'} isn’t in the list on this page, so there’s no one to show. Reload the page to check again.`);
      return;
    }
    const wide = window.matchMedia?.('(min-width: 640px)').matches ?? true;
    const target = document.getElementById(`${wide ? 'user-row' : 'user-card'}-${personInView}`);
    if (!target) return;
    handledPersonRequest.current = request;
    setPersonMissing(null);
    target.scrollIntoView?.({ block: 'center' });
    target.focus({ preventScroll: true });
  }, [personInView, personInViewName, personScrollRequest, personRefreshTick, isLoading, users, fetchUsers]);

  const loadCompanies = useCallback(async () => {
    const requestId = companiesRequestIdRef.current + 1;
    companiesRequestIdRef.current = requestId;
    setIsLoadingCompanies(true);
    setCompaniesLoadError(null);
    let shouldUpdate = true;
    try {
      const res = await companiesApi.list();
      if (requestId !== companiesRequestIdRef.current) {
        shouldUpdate = false;
        return;
      }
      setAvailableCompanies(res.companies);
    } catch (err) {
      if (requestId !== companiesRequestIdRef.current) {
        shouldUpdate = false;
        return;
      }
      setCompaniesLoadError(err instanceof Error ? err.message : 'Failed to load payroll clients');
    } finally {
      if (shouldUpdate && requestId === companiesRequestIdRef.current) {
      setIsLoadingCompanies(false);
      setCompaniesLoadCount(count => count + 1);
      }
    }
  }, []);

  useEffect(() => {
    fetchUsers();
  }, [fetchUsers]);

  useEffect(() => {
    loadCompanies();
  }, [loadCompanies]);


  // --- New user form ---
  const handleStartAddNew = async () => {
    setIsAddingNew(true);
    setNewError(null);
    setNewFieldErrors({});
    setNewEmailExisting(null);
    setPersonMissing(null);
    setNewClientIds([]);
    // Practice copies finish preparing in the background, so a list loaded
    // earlier can be stale. Refresh whenever the picker opens.
    await loadCompanies();
  };

  const handleCancelAddNew = () => {
    setIsAddingNew(false);
    setNewName('');
    setNewEmail('');
    setNewRole('accountant');
    setNewClientAccess('manager');
    setNewTaxRole('employee');
    setNewTaxUserId('');
    setNewError(null);
    setNewFieldErrors({});
    setNewEmailExisting(null);
    setPersonMissing(null);
    setNewClientIds([]);
  };

  const handleAddNew = async (): Promise<void> => {
    const companyIds = assignmentCompanyIdsForRole(newRole, newClientIds, availableCompanies);
    const email = cleanEmailInput(newEmail);
    setNewEmail(email);
    const fieldErrors = inviteFieldErrors(email, newRole, companyIds, newTaxUserId);
    setNewFieldErrors(fieldErrors);
    setNewError(null);
    if (Object.keys(fieldErrors).length > 0) {
      const focusTargetId = fieldErrors.email
        ? inviteEmailId
        : fieldErrors.taxUserId
          ? inviteTaxUserIdId
          : inviteClientsId;
      document.getElementById(focusTargetId)?.focus();
      return;
    }
    setIsSavingNew(true);
    try {
      const parsedTaxUserId = newRole === 'tax_only' ? parsePositiveIntegerId(newTaxUserId) : null;
      const payload = {
        email,
        name: newName.trim() || email.split('@')[0],
        role: newRole,
        ...(newRole === 'client' ? { client_access_level: newClientAccess } : {}),
        ...(newRole === 'tax_only' && parsedTaxUserId !== null
          ? { tax_role: newTaxRole, tax_user_id: parsedTaxUserId }
          : {}),
        company_ids: companyIds,
      };
      let response: Awaited<ReturnType<typeof usersApi.create>>;
      if (newRole === 'tax_only') {
        const raw = await sendCreateWithStepUp(payload);
        if (!raw.ok) throw await stepUpResponseError(raw, 'Could not create the user. Try again.');
        response = await raw.json() as Awaited<ReturnType<typeof usersApi.create>>;
      } else {
        response = await usersApi.create(payload);
      }
      setInviteWarning(null);
      if (invitationNeedsRetry(response)) {
        setInviteWarning({ user: response.data, reason: inviteFailureReason(response), confirmedFailure: invitationNotSent(response) });
      } else {
        notify({ tone: 'success', message: `Account created. ${invitationOutcomeMessage(response)}` });
      }

      handleCancelAddNew();
      await fetchUsers();
    } catch (err) {
      if (isReverificationCancelledError(err)) {
        setNewError(STEP_UP_CANCELLED_MESSAGE);
        return;
      }
      const serverFieldErrors = err instanceof ApiError ? inviteServerFieldErrors(err) : {};
      if (Object.keys(serverFieldErrors).length > 0) {
        setNewFieldErrors(serverFieldErrors);
        setNewEmailExisting(inviteEmailClash(err)?.existing ?? null);
        // The message sits beside its field, so move there: it may be out of view.
        document.getElementById(serverFieldErrors.email ? inviteEmailId : serverFieldErrors.taxUserId ? inviteTaxUserIdId : inviteClientsId)?.focus();
      } else setNewError(err instanceof ApiError ? err.message : 'Could not create the user. Try again.');
    } finally {
      setIsSavingNew(false);
    }
  };

  // --- Resend invitation ---
  const handleResendInvitation = async (user: User): Promise<void> => {
    setResendingId(user.id);
    try {
      const response = await usersApi.resendInvitation(user.id);
      await fetchUsers();
      setError(null);
      setInviteWarning(null);
      if (invitationNeedsRetry(response)) setInviteWarning({ user, reason: inviteFailureReason(response), confirmedFailure: invitationNotSent(response) });
      else notify({ tone: 'success', message: invitationOutcomeMessage(response) });
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to resend invitation';
      setError(message, errorCode(err) === 'practice_copy_closed' ? { user, move: true } : null);
    } finally {
      setResendingId(null);
    }
  };

  // --- Edit user ---
  const handleStartEdit = (user: User): void => {
    const activeGrant = user.active_tax_staff_access_grant ?? null;
    setEditingId(user.id);
    setEditName(user.name);
    setEditRole(user.role);
    setEditClientAccess(user.client_access_level ?? 'manager');
    setEditOpenedAccess(user.client_access_level ?? 'manager');
    setEditClientIds(user.assigned_company_ids || []);
    setEditHadActiveTaxGrant(Boolean(activeGrant));
    setEditTaxRole(activeGrant?.tax_role ?? 'employee');
    setEditTaxUserId(activeGrant?.tax_user_id != null ? String(activeGrant.tax_user_id) : '');
    setEditOpenedTaxRole(activeGrant?.tax_role ?? null);
    setEditOpenedTaxUserId(activeGrant?.tax_user_id ?? null);
    setEditOpenedGrantUpdatedAt(activeGrant?.updated_at ?? null);
    setEditError(null);
    void loadCompanies();
  };

  const handleSaveEdit = async (): Promise<void> => {
    if (!editingId || !editName.trim()) { setEditError('Name is required'); return; }
    const editingUser = users.find(user => user.id === editingId);

    let nextGrantTaxUserId: number | null = editOpenedTaxUserId;
    let grantChanged = false;
    if (editHadActiveTaxGrant && canManageTaxStaff) {
      const trimmedTaxUserId = editTaxUserId.trim();
      if (trimmedTaxUserId === '') {
        if (editRole === 'tax_only') {
          setEditError(TAX_USER_ID_REQUIRED_MESSAGE);
          return;
        }
        nextGrantTaxUserId = null;
      } else {
        const parsed = parsePositiveIntegerId(trimmedTaxUserId);
        if (parsed === null) {
          setEditError(TAX_USER_ID_REQUIRED_MESSAGE);
          return;
        }
        nextGrantTaxUserId = parsed;
      }
      grantChanged = editTaxRole !== editOpenedTaxRole || nextGrantTaxUserId !== editOpenedTaxUserId;
    }

    setIsSavingEdit(true);
    setEditError(null);
    try {
      const loadedAccess = editOpenedAccess;
      const payload: {
        name: string;
        role: UserRole;
        client_access_level?: ClientAccessLevel;
        expected_client_access_level?: ClientAccessLevel;
        company_ids?: number[];
        tax_staff_access_grant?: {
          tax_role: TaxStaffRole;
          tax_user_id: number | null;
          expected_updated_at?: string;
        };
      } = {
        name: editName.trim(),
        // A time supervisor's role never changes from this editor.
        role: editingUser?.role === 'website_editor' ? 'website_editor' : editingUser?.role === 'time_supervisor' ? 'time_supervisor' : editRole,
        // Only an access level the admin changed is sent, with the level they
        // saw, so a stale form can't quietly undo someone else's change.
        ...(editRole === 'client' && editClientAccess !== loadedAccess
          ? { client_access_level: editClientAccess, expected_client_access_level: loadedAccess }
          : {}),
        ...(grantChanged
          ? {
              tax_staff_access_grant: {
                tax_role: editTaxRole,
                tax_user_id: nextGrantTaxUserId,
                ...(editOpenedGrantUpdatedAt ? { expected_updated_at: editOpenedGrantUpdatedAt } : {}),
              },
            }
          : {}),
      };

      if (editingUser?.practice_company_id) {
        // A practice-only login keeps exactly its own copy. A closed copy is
        // changed with Move, so a rename never touches its assignment.
        if (!editingUser.practice_copy_closed_reason) payload.company_ids = [editingUser.practice_company_id];
      } else {
        payload.company_ids = assignmentCompanyIdsForRole(editRole, editClientIds, availableCompanies);
      }

      if (payload.tax_staff_access_grant) {
        const raw = await sendUpdateWithStepUp(editingId, payload);
        if (!raw.ok) throw await stepUpResponseError(raw, 'Failed to update user');
      } else {
        await usersApi.update(editingId, payload);
      }
      setEditingId(null);
      setEditClientIds([]);
      setEditTaxUserId('');
      setEditHadActiveTaxGrant(false);
      setEditOpenedTaxRole(null);
      setEditOpenedTaxUserId(null);
      setEditOpenedGrantUpdatedAt(null);
      notify({ tone: 'success', message: 'User access saved.' });
      fetchUsers();
    } catch (err) {
      if (isReverificationCancelledError(err)) {
        setEditError(STEP_UP_CANCELLED_MESSAGE);
      } else if (errorCode(err) === 'stale_tax_staff_access_grant') {
        try {
          const refreshed = await usersApi.list();
          setUsers(refreshed.data);
          const refreshedUser = refreshed.data.find((row) => row.id === editingId);
          const latestGrant = refreshedUser?.active_tax_staff_access_grant ?? null;
          setEditHadActiveTaxGrant(Boolean(latestGrant));
          setEditTaxRole(latestGrant?.tax_role ?? 'employee');
          setEditTaxUserId(latestGrant?.tax_user_id != null ? String(latestGrant.tax_user_id) : '');
          setEditOpenedTaxRole(latestGrant?.tax_role ?? null);
          setEditOpenedTaxUserId(latestGrant?.tax_user_id ?? null);
          setEditOpenedGrantUpdatedAt(latestGrant?.updated_at ?? null);
          setEditError('Tax staff access grant was modified by another administrator. The latest values have been loaded—review them and save again.');
        } catch {
          setEditError(err instanceof ApiError ? err.message : 'Failed to update user');
        }
      } else {
        setEditError(err instanceof ApiError ? err.message : 'Failed to update user');
      }
    } finally {
      setIsSavingEdit(false);
    }
  };

  const handleCancelEdit = (): void => {
    setEditingId(null);
    setEditClientIds([]);
    setEditTaxUserId('');
    setEditHadActiveTaxGrant(false);
    setEditOpenedTaxRole(null);
    setEditOpenedTaxUserId(null);
    setEditOpenedGrantUpdatedAt(null);
    setEditError(null);
  };

  // --- Activate / Deactivate ---
  const handleToggleActive = async (user: User): Promise<void> => {
    setTogglingId(user.id);
    try {
      if (user.active === false) { await usersApi.activate(user.id); }
      else { await usersApi.deactivate(user.id); }
      setError(null);
      notify({ tone: 'success', message: user.active === false ? `${user.name} can sign in again.` : `${user.name} is deactivated and can no longer sign in.` });
      fetchUsers();
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to update user';
      setError(message, errorCode(err) === 'practice_copy_closed' ? { user, move: true } : null);
    } finally {
      setTogglingId(null);
    }
  };

  // --- Delete ---
  const handleDeleteUser = async (user: User): Promise<void> => {
    if (!window.confirm(`Are you sure you want to delete ${user.name} (${user.email})? This cannot be undone.`)) return;
    setDeletingId(user.id);
    try {
      await usersApi.delete(user.id);
      setError(null);
      notify({ tone: 'success', message: `${user.name} has been deleted` });
      fetchUsers();
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to delete user';
      setError(message, errorCode(err) === 'user_has_retained_history'
        ? { user, deactivate: user.active !== false, move: Boolean(user.practice_copy_closed_reason) }
        : null);
    } finally {
      setDeletingId(null);
    }
  };

  const handleMoved = ({ user, fromName, toName, invitation }: { user: User; fromName: string; toName: string; invitation?: InvitationDeliveryResponse }) => {
    setMoveUser(null);
    setError(null);
    setInviteWarning(null);
    const moved = `${user.name} now uses ${toName}. Their history in ${fromName} keeps their name.`;
    const inviteFailure = invitation && invitationNeedsRetry(invitation)
      // The skipped message already says when to resend.
      ? `${moved} ${inviteFailureReason(invitation)}${invitation.invitation_delivery_status === 'skipped' ? '' : ' Use Resend on their row to try again.'}` : null;
    if (inviteFailure) {
      setError(inviteFailure);
    } else {
      notify({ tone: 'success', message: `${moved}${user.active === false ? ' The login is still inactive.' : ''}${invitation ? ` ${invitationOutcomeMessage(invitation)}` : ''}` });
    }
    void fetchUsers({ keepFeedback: true }).then(refreshError => {
      if (refreshError) setError([inviteFailure, `The user list could not be refreshed: ${refreshError}`].filter(Boolean).join(' '));
    });
  };

  const openMove = (user: User) => {
    setError(null);
    setMoveUser(user);
    void loadCompanies();
  };

  const handleNewRoleChange = (role: UserRole): void => {
    setNewRole(role);
    setNewFieldErrors((current) => ({ email: current.email }));
    setNewClientIds(selectedIds => assignmentCompanyIdsForRole(role, selectedIds, availableCompanies));
    if (role === 'client' || role === 'website_editor') void loadCompanies();
  };

  const handleEditRoleChange = (role: UserRole): void => {
    setEditRole(role);
    setEditClientIds(selectedIds => assignmentCompanyIdsForRole(role, selectedIds, availableCompanies));
    if (role === 'client' || role === 'website_editor') void loadCompanies();
  };

  // A refreshed list can close a selected copy; keep only what is still valid.
  useEffect(() => {
    setNewClientIds(ids => {
      const next = assignmentCompanyIdsForRole(newRole, ids, availableCompanies);
      return sameIds(ids, next) ? ids : next;
    });
  }, [availableCompanies, newRole]);

  // While the picker shows a copy that is still being prepared, check again
  // after each load (failed ones included), for up to about three minutes.
  const pickerOpen = isAddingNew || editingId !== null;
  const hasPreparingCopy = availableCompanies.some(isPreparingPracticeCopy);
  const preparingPollsRef = useRef(0);
  useEffect(() => {
    if (!pickerOpen) preparingPollsRef.current = 0;
  }, [pickerOpen]);
  useEffect(() => {
    if (!pickerOpen || !hasPreparingCopy || preparingPollsRef.current >= 36) return;
    const timer = window.setTimeout(() => {
      preparingPollsRef.current += 1;
      void loadCompanies();
    }, 5000);
    return () => window.clearTimeout(timer);
  }, [pickerOpen, hasPreparingCopy, companiesLoadCount, loadCompanies]);

  const assignedCompaniesForUser = (user: User) =>
    needsClientAssignment(user.role) ? (user.assigned_companies || []) : [];

  const renderAssignedCompanies = (user: User) => {
    if (user.practice_company_id && user.practice_copy_closed_reason) {
      return (
        <div className="mt-1 flex flex-wrap gap-1.5">
          <span className="inline-flex items-center gap-1 rounded-full bg-amber-50 px-2 py-0.5 text-xs font-medium text-amber-800 [overflow-wrap:anywhere]">
            <FlaskConical className="h-3 w-3" aria-hidden="true" />
            {user.practice_company_name || 'Practice copy'} · {user.practice_copy_closed_reason}
          </span>
        </div>
      );
    }
    if (user.role === 'portal_employee') {
      const assigned = user.assigned_companies ?? [];
      const home = availableCompanies.find(company => company.id === user.company_id);
      const names = [...new Set([...assigned.map(company => company.name), ...(home ? [home.name] : [])])];
      return names.length ? <p className="mt-2 break-words text-sm text-neutral-700">{names.join(', ')}</p> : null;
    }
    const assignedCompanies = assignedCompaniesForUser(user);
    const activeTaxGrant = user.active_tax_staff_access_grant;
    if (assignedCompanies.length === 0 && !activeTaxGrant) {
      return needsClientAssignment(user.role) ? (
        <p className="mt-1 text-xs text-neutral-600">No assigned payroll clients</p>
      ) : null;
    }

    return (
      <div className="mt-1 space-y-1">
        <div className="flex flex-wrap gap-1.5">
          {activeTaxGrant && (
            <span className="inline-flex items-center rounded-full bg-primary-50 px-2 py-0.5 text-xs font-medium text-primary-700">
              Tax staff: {activeTaxGrant.tax_role === 'admin' ? 'Admin' : 'Employee'}
              {activeTaxGrant.tax_user_id ? ` · Tax User ID #${activeTaxGrant.tax_user_id}` : ''}
            </span>
          )}
          {assignedCompanies.map((company) => (
            <span
              key={company.id}
              className="inline-flex items-center rounded-full bg-neutral-100 px-2 py-0.5 text-xs font-medium text-neutral-600 [overflow-wrap:anywhere]"
            >
              {company.name}{company.test_workspace ? user.role === 'client' ? ' · Practice copy only' : ` · ${company.workspace_access_level?.replace('_', ' ') || 'operator'}` : ''}
            </span>
          ))}
        </div>
        {assignedCompanies.length === 0 && needsClientAssignment(user.role) && (
          <p className="text-xs text-neutral-600">No assigned payroll clients</p>
        )}
      </div>
    );
  };

  // A server refusal (practice_copy_closed) offers Move even when the loaded row
  // predates the copy closing; row actions rely on the loaded reason.
  const moveAction = (user: User, size: 'full' | 'compact' = 'full', refused = false) => !supportSession && (refused || user.practice_copy_closed_reason) ? (
    <Button size="sm" variant="outline" aria-label={`Move ${user.name} to another practice copy`} onClick={() => openMove(user)}>
      <ArrowRightLeft className="mr-1 h-4 w-4" aria-hidden="true" />
      {size === 'full' ? 'Move to practice copy' : 'Move'}
    </Button>
  ) : null;

  const renderTaxGrantEditPanel = (user: User) => {
    if (!user.active_tax_staff_access_grant || !canManageTaxStaff) return null;
    return (
      <div className="rounded-lg border border-primary-200 bg-white p-3">
        <p className="mb-2 text-xs font-semibold uppercase tracking-wide text-primary-700">
          Active Cornerstone Tax Staff Access Grant
        </p>
        <div className="grid grid-cols-1 gap-3 md:grid-cols-2 md:items-start">
          <TaxRoleField value={editTaxRole} onChange={setEditTaxRole} disabled={isSavingEdit} />
          <div className="space-y-1">
            <Input
              label="Tax User ID"
              type="text"
              inputMode="numeric"
              autoComplete="off"
              required={editRole === 'tax_only'}
              aria-required={editRole === 'tax_only' ? 'true' : undefined}
              placeholder="e.g. 42"
              value={editTaxUserId}
              helperText={TAX_USER_ID_HELPER_TEXT}
              disabled={isSavingEdit}
              onChange={(e) => {
                setEditTaxUserId(e.target.value);
                setEditError(null);
              }}
            />
            <p className="text-xs text-amber-800">
              Changing this after the staff member has signed in to Cornerstone Tax requires an administrator to unlink their Tax account first.
            </p>
          </div>
        </div>
      </div>
    );
  };

  // A practice-only login is fixed to one copy. Edit shows that copy instead of
  // the picker; a closed copy is changed with Move.
  const renderPracticeLoginPanel = (user: User) => (
    <div className="rounded-lg border border-amber-200 bg-amber-50/60 p-3 text-sm text-neutral-700">
      <p className="flex items-center gap-2 font-medium text-neutral-900">
        <FlaskConical className="h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
        Practice-only login for {user.practice_company_name || 'its practice copy'}
      </p>
      {user.practice_copy_closed_reason ? (
        <>
          <p className="mt-1">That copy is {user.practice_copy_closed_reason}. Move this login to a current practice copy to use it again.</p>
          <div className="mt-3">{moveAction(user)}</div>
        </>
      ) : (
        <p className="mt-1">It can reach only this copy, never a real client. Use a different email for anyone who needs real client access.</p>
      )}
    </div>
  );

  const renderAssignmentOption = (
    option: AssignmentOption,
    selectedIds: number[],
    setSelectedIds: Dispatch<SetStateAction<number[]>>,
    role: UserRole
  ) => {
    const { company } = option;
    const selected = selectedIds.includes(company.id);
    const disabled = !option.selectable && !selected;
    const isTest = isTestWorkspaceCompany(company);
    return (
      <label
        key={company.id}
        className={`flex items-center gap-2 rounded-lg border p-2 text-xs transition-colors ${
          disabled ? 'cursor-not-allowed border-neutral-200 bg-neutral-50 opacity-80'
            : selected ? 'cursor-pointer border-primary-300 bg-primary-50'
              : 'cursor-pointer border-neutral-200 bg-white hover:bg-neutral-50'
        }`}
      >
        <input
          type="checkbox"
          checked={selected}
          disabled={disabled}
          onChange={() => setSelectedIds(current => toggleAssignment(role, current, company, availableCompanies))}
          className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
        />
        <div className="min-w-0">
          <div className="flex items-center gap-2"><span className="truncate font-medium text-neutral-900">{company.name}</span>{company.demo && <DemoBadge />}</div>
          <p className={`text-xs ${option.preparing ? 'text-primary-700' : isTest ? 'font-medium text-amber-700' : 'text-neutral-600'}`}>{option.detail}</p>
        </div>
      </label>
    );
  };

  const renderClientAssignmentPicker = (
    selectedIds: number[],
    setSelectedIds: Dispatch<SetStateAction<number[]>>,
    role: UserRole,
    summaryLabel?: string
  ) => {
    if (companiesLoadError && availableCompanies.length === 0) {
      return (
        <div className="rounded-lg border border-danger-200 bg-danger-50 p-3">
          <p className="text-sm text-danger-700">{companiesLoadError}</p>
          <div className="mt-3">
            <Button size="sm" variant="outline" onClick={() => void loadCompanies()} disabled={isLoadingCompanies}>
              {isLoadingCompanies ? 'Retrying...' : 'Retry'}
            </Button>
          </div>
        </div>
      );
    }

    if (isLoadingCompanies && availableCompanies.length === 0) {
      return <p className="text-sm text-neutral-500">Loading payroll clients...</p>;
    }

    const groups = groupAssignmentCompanies(availableCompanies, role, selectedIds);
    if (groups.production.length + groups.practice.length + groups.unavailable.length === 0) {
      return <p className="text-sm text-neutral-500">No payroll clients available.</p>;
    }
    const grid = 'grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3';
    const refreshing = isLoadingCompanies && availableCompanies.length > 0;

    return (
      <div className="space-y-4" aria-busy={refreshing || undefined}>
        {groups.production.length > 0 && (
          <section>
            <h4 className="mb-2 text-xs font-bold text-neutral-600">Production clients</h4>
            <div className={grid}>{groups.production.map(option => renderAssignmentOption(option, selectedIds, setSelectedIds, role))}</div>
          </section>
        )}
        {role !== 'website_editor' && <section>
          <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
            <h4 className="text-xs font-bold text-neutral-600">Test / practice workspaces</h4>
            <div className="flex items-center gap-2">
              <span role="status" className="text-xs text-neutral-500">{refreshing ? 'Checking for updates…' : ''}</span>
              <Button size="sm" variant="ghost" onClick={() => void loadCompanies()} disabled={isLoadingCompanies} aria-label="Refresh test and practice workspaces">
                <RefreshCw className={`mr-1 h-3.5 w-3.5 ${refreshing ? 'animate-spin' : ''}`} aria-hidden="true" />
                Refresh
              </Button>
            </div>
          </div>
          {role === 'client' && (
            <p className="mb-2 text-xs leading-5 text-neutral-600">
              For practice, use a separate email and choose one practice copy. This login cannot access real clients and is deactivated when the copy is archived or expires.
            </p>
          )}
          {groups.practice.length > 0 ? (
            <div className={grid}>{groups.practice.map(option => renderAssignmentOption(option, selectedIds, setSelectedIds, role))}</div>
          ) : (
            <p className="text-xs text-neutral-500">
              {role === 'client' ? 'No ready practice copies. Make one from Client Management.' : 'No open test workspaces.'}
            </p>
          )}
        </section>}
        {groups.unavailable.length > 0 && (
          <details className="group">
            <summary className="flex cursor-pointer list-none items-center gap-1 text-xs font-semibold text-neutral-600 marker:hidden focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
              <ChevronDown className="h-3.5 w-3.5 transition-transform group-open:rotate-180" aria-hidden="true" />
              Archived, expired or read-only ({groups.unavailable.length})
            </summary>
            <p className="mb-2 mt-2 text-xs text-neutral-500">These can’t take new access.</p>
            <div className={grid}>{groups.unavailable.map(option => renderAssignmentOption(option, selectedIds, setSelectedIds, role))}</div>
          </details>
        )}
        {summaryLabel && (
          <p className="text-xs text-neutral-600">{summaryLabel}</p>
        )}
      </div>
    );
  };

  return (
    <div>
      <Header
        title="Users & access"
        organizationWide
        description="Manage staff accounts, roles, and payroll client access"
        actions={
          !isAddingNew && !supportSession && (
            <Button onClick={handleStartAddNew}>
              <Plus className="w-4 h-4 mr-2" />
              Invite User
            </Button>
          )
        }
      />

      <div className="p-4 sm:p-6 lg:p-8">
        {supportSession && <SupportSessionNote className="mb-4" />}
        <RoleGuide roles={roleGuideOptions} />
        {!supportSession && (currentUser?.role === 'super_admin' || currentUser?.role === 'org_admin') && (
          <PhoneNumberLookupCard users={users} onResetTwoStep={setTwoStepUser} />
        )}

        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error}>
            <div className="space-y-2">
              <p className="flex gap-2 text-danger-700"><AlertCircle className="mt-0.5 h-5 w-5 shrink-0 text-danger-600" aria-hidden="true" />{error}</p>
              {errorActions && (errorActions.move || errorActions.deactivate) && (
                <div className="flex flex-wrap gap-2">
                  {errorActions.move && moveAction(errorActions.user, 'full', true)}
                  {errorActions.deactivate && (
                    <Button size="sm" variant="outline" onClick={() => void handleToggleActive(errorActions.user)} disabled={togglingId === errorActions.user.id}>
                      <UserX className="mr-1 h-4 w-4" aria-hidden="true" />Deactivate instead
                    </Button>
                  )}
                </div>
              )}
            </div>
          </ActionFeedback>
        )}

        {inviteWarning && (
          <ActionFeedback tone="warning" message={`Account created for ${inviteWarning.user.name || inviteWarning.user.email}, but ${inviteWarning.confirmedFailure ? 'the invitation was not sent' : 'the invitation could not be confirmed'}. ${inviteWarning.reason}`}>
            <div className="space-y-2">
              {inviteWarning.confirmedFailure
                ? <p><span className="font-semibold">{inviteWarning.user.name || inviteWarning.user.email}</span> has an account, but cannot sign in yet because no invitation was sent.</p>
                : <p><span className="font-semibold">{inviteWarning.user.name || inviteWarning.user.email}</span> has an account. We could not confirm whether the invitation was sent; check their status in the list below before retrying.</p>}
              <p className="text-amber-900">{inviteWarning.reason}</p>
              <Button size="sm" variant="outline" onClick={() => void handleResendInvitation(inviteWarning.user)} disabled={resendingId === inviteWarning.user.id}>
                <RefreshCw className="mr-1 h-3.5 w-3.5" aria-hidden="true" />
                {resendingId === inviteWarning.user.id ? 'Retrying…' : 'Retry invitation'}
              </Button>
            </div>
          </ActionFeedback>
        )}


        {/* Invite New User Form */}
        {isAddingNew && (
          <Card className="mb-6 p-5">
            <h3 className="text-sm font-semibold text-neutral-900 mb-1">Invite New User</h3>
            <p className="text-xs text-neutral-600 mb-4">
              Create a pending account and request an invitation email. Their name will update from their profile when they accept.
            </p>
            {newError && (
              <ActionFeedback retryKey={newErrorFeedbackAttempt} tone="error" message={newError}><p className="text-sm text-danger-600">{newError}</p></ActionFeedback>
            )}
            <div className="grid grid-cols-1 md:grid-cols-3 gap-3 md:items-start">
              <div>
                <Input id={inviteEmailId} label="Email address" type="email" autoComplete="off" required aria-required="true"
                  value={newEmail} error={newFieldErrors.email} className="min-h-11"
                  onPaste={(e) => pasteCleanEmail(e, (value) => { setNewEmail(value); setNewFieldErrors((current) => ({ ...current, email: undefined })); })}
                  onBlur={() => setNewEmail((value) => cleanEmailInput(value))}
                  onChange={(e) => { setNewEmail(e.target.value); setNewEmailExisting(null); setNewFieldErrors((current) => ({ ...current, email: undefined })); }} />
                {newEmailExisting && newFieldErrors.email && (
                  <button type="button" onClick={() => { setPersonInView(newEmailExisting.id); setPersonInViewName(newEmailExisting.name || newEmailExisting.email); setPersonMissing(null); setPersonScrollRequest((count) => count + 1); }}
                    className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline">
                    Show {newEmailExisting.name || newEmailExisting.email} in the list
                  </button>
                )}
                {personMissing && newEmailExisting && <p role="status" className="text-sm text-neutral-700">{personMissing}</p>}
              </div>
              <Input label="Name (optional)" value={newName} onChange={(e) => setNewName(e.target.value)} />
              <Select label="Role" value={newRole} onChange={(e) => handleNewRoleChange(e.target.value as UserRole)}>
                {invitationRoleOptions.map((role) => (
                  <option key={role.value} value={role.value}>{role.label}</option>
                ))}
              </Select>
            </div>
            <RoleHint role={roleOptions.find((role) => role.value === newRole)} />
            {newRole === 'client' && <div className="mt-3 max-w-md"><ClientAccessField value={newClientAccess} onChange={setNewClientAccess} disabled={isSavingNew} /></div>}
            {newRole === 'tax_only' && (
              <div className="mt-3 grid grid-cols-1 gap-3 md:grid-cols-2 md:items-start">
                <TaxRoleField value={newTaxRole} onChange={setNewTaxRole} disabled={isSavingNew} />
                <Input
                  id={inviteTaxUserIdId}
                  label="Tax User ID"
                  type="text"
                  inputMode="numeric"
                  autoComplete="off"
                  required
                  aria-required="true"
                  placeholder="e.g. 42"
                  value={newTaxUserId}
                  error={newFieldErrors.taxUserId}
                  helperText={TAX_USER_ID_HELPER_TEXT}
                  disabled={isSavingNew}
                  onChange={(e) => {
                    setNewTaxUserId(e.target.value);
                    setNewFieldErrors((current) => ({ ...current, taxUserId: undefined }));
                  }}
                />
              </div>
            )}

            {needsClientAssignment(newRole) && (
              <div className="mt-4 pt-4 border-t border-neutral-200">
                <p id={inviteClientsId} tabIndex={-1} className="text-sm font-medium text-neutral-700 mb-2">
                  {newRole === 'website_editor' ? 'Assign company websites' : 'Assign Payroll Clients'}
                  <span className="text-xs font-normal text-neutral-600 ml-2">
                    {newRole === 'client' || newRole === 'website_editor' ? '(choose at least one)' : '(can also be changed later)'}
                  </span>
                </p>
                {newFieldErrors.clients && <p role="alert" className="mb-2 text-sm text-danger-600">{newFieldErrors.clients}</p>}
                {renderClientAssignmentPicker(
                  newClientIds,
                  (next) => { setNewClientIds(next); setNewFieldErrors((current) => ({ ...current, clients: undefined })); },
                  newRole,
                  newClientIds.length > 0 ? `${newClientIds.length} client${newClientIds.length !== 1 ? 's' : ''} selected` : undefined
                )}
                {newRole === 'client' && availableCompanies.some((company) => company.demo && newClientIds.includes(company.id)) && (
                  <p role="note" className="mt-3 flex items-start gap-2 rounded-lg border border-amber-200 bg-amber-50 px-3 py-2 text-sm text-amber-900">
                    <FlaskConical className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
                    {DEMO_INVITE_NOTE}
                  </p>
                )}
              </div>
            )}

            <div className="mt-4 flex gap-2">
              <Button onClick={handleAddNew} disabled={isSavingNew}>
                <Mail className="w-4 h-4 mr-2" />
                {isSavingNew ? 'Sending...' : 'Send Invitation'}
              </Button>
              <Button variant="ghost" onClick={handleCancelAddNew} disabled={isSavingNew}>Cancel</Button>
            </div>
          </Card>
        )}

        {/* User List */}
        {personMissing && !(isAddingNew && newEmailExisting) && <p role="status" className="mb-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">{personMissing}</p>}
        {isLoading ? (
          <div className="flex items-center justify-center py-12">
            <div className="text-center">
              <div className="animate-spin rounded-full h-8 w-8 border-b-2 border-primary-600 mx-auto" />
              <p className="mt-2 text-sm text-neutral-500">Loading users...</p>
            </div>
          </div>
        ) : (
          <>
            <div className="space-y-3 sm:hidden">
              {users.map((user) => (
                <div key={user.id} id={`user-card-${user.id}`} tabIndex={-1} className={personInView === user.id ? 'rounded-2xl outline-none ring-2 ring-primary-500' : 'outline-none'}>
                <MobileRecordCard>
                  <div className="flex items-start gap-3">
                    <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                      <UserCircle className="h-5 w-5" />
                    </div>
                    <div className="min-w-0 flex-1">
                      {editingId === user.id ? (
                        <div className="space-y-3">
                          <Input aria-label="Name" value={editName} onChange={(e) => setEditName(e.target.value)} />
                          <Select aria-label="Role" value={editRole} disabled={Boolean(user.practice_company_id) || !roleAssignable(user.role) || user.role === 'time_supervisor' || user.role === 'website_editor'} onChange={(e) => handleEditRoleChange(e.target.value as UserRole)}>
                            {editRoleOptions.map((role) => (
                              <option key={role.value} value={role.value}>{role.label}</option>
                            ))}
                          </Select>
                          {editRole === 'client' && <ClientAccessField value={editClientAccess} onChange={setEditClientAccess} disabled={isSavingEdit} />}
                          {renderTaxGrantEditPanel(user)}
                          {user.practice_company_id ? renderPracticeLoginPanel(user) : needsClientAssignment(editRole) ? renderClientAssignmentPicker(editClientIds, setEditClientIds, editRole) : (
                            <p className="rounded-xl bg-neutral-50 p-3 text-sm text-neutral-500">
                              This role does not use payroll client assignments. Saving will clear any existing client assignments.
                            </p>
                          )}
                          {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
                          <MobileCardActions className="mt-0 grid grid-cols-2">
                            <Button size="sm" onClick={handleSaveEdit} disabled={isSavingEdit}>
                              <Check className="mr-1 h-4 w-4" />
                              {isSavingEdit ? 'Saving...' : 'Save'}
                            </Button>
                            <Button size="sm" variant="outline" aria-label={`Cancel editing ${user.name} (${user.email})`} onClick={handleCancelEdit} disabled={isSavingEdit}>Cancel</Button>
                          </MobileCardActions>
                        </div>
                      ) : (
                        <>
                          <div className="flex items-start justify-between gap-3">
                            <div className="min-w-0">
                              <p className="flex flex-wrap items-center gap-2 break-words font-semibold text-neutral-950">
                                {user.name}
                                {user.platform_owner && <OwnerBadge />}
                              </p>
                              <p className="break-all text-sm text-neutral-500">{user.email}</p>
                            </div>
                            <StatusBadges user={user} />
                          </div>
                          <div className="mt-4 grid grid-cols-2 gap-3">
                            <MobileField label="Role" value={userRoleLabel(user)} />
                            <MobileField label="Last active" value={user.last_active_at ? formatGuamDateTime(user.last_active_at, { second: undefined }) : '—'} />
                          </div>
                          <div className="mt-3">{renderAssignedCompanies(user)}</div>
                          {/* On a phone, Edit and Resend stay out; the rarer actions sit under More, a
                              <details> that opens in place so keyboards and screen readers reach every button by name. */}
                          <div role="group" aria-label={`Actions for ${user.name}`} className="mt-4 grid grid-cols-2 gap-2">
                            {!supportSession && !user.platform_owner && <Button size="sm" variant="outline" onClick={() => handleStartEdit(user)}>Edit</Button>}
                            {!supportSession && user.invitation_pending && user.active !== false && roleAssignable(user.role) && (
                              <Button size="sm" variant="outline" onClick={() => handleResendInvitation(user)} disabled={resendingId === user.id}>
                                <RefreshCw className={`mr-1 h-4 w-4 ${resendingId === user.id ? 'animate-spin' : ''}`} />
                                Resend
                              </Button>
                            )}
                            <details data-user-more className="group col-span-2" onKeyDown={event => { if (event.key === 'Escape' && event.currentTarget.open) { event.preventDefault(); event.currentTarget.removeAttribute('open'); event.currentTarget.querySelector('summary')?.focus(); } }}>
                              <summary aria-label={`More actions for ${user.name}`} className="inline-flex min-h-11 w-full cursor-pointer list-none items-center justify-center gap-2 rounded-lg border border-neutral-300 bg-white px-4 text-sm font-medium text-neutral-800 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-700 [&::-webkit-details-marker]:hidden">
                                <MoreHorizontal className="h-4 w-4" aria-hidden="true" />More
                              </summary>
                              <div className="mt-2 grid grid-cols-1 gap-2">
                                <Button size="sm" variant="outline" onClick={event => { activityOpener.current = event.currentTarget; setActivityUser(user); }}><Activity className="mr-1 h-4 w-4" />Activity</Button>
                                {managementAction(user)}
                                {recoveryAction(user)}
                                {twoStepAction(user)}
                                {moveAction(user, 'compact')}
                                {!supportSession && user.id !== currentUser?.id && !user.platform_owner && (
                                  <>
                                    <Button size="sm" variant="ghost" onClick={() => handleToggleActive(user)} disabled={togglingId === user.id || deletingId === user.id}>
                                      {user.active === false ? 'Activate' : 'Deactivate'}
                                    </Button>
                                    <Button size="sm" variant="ghost" className="text-danger-700" aria-label={`Delete user ${user.name} (${user.email})`} onClick={() => handleDeleteUser(user)} disabled={deletingId === user.id || togglingId === user.id}>
                                      Delete
                                    </Button>
                                  </>
                                )}
                              </div>
                            </details>
                          </div>
                        </>
                      )}
                    </div>
                  </div>
                </MobileRecordCard>
                </div>
              ))}
            </div>
            <Card className="hidden sm:block">
              <Table className="[&_td]:px-4 [&_th]:px-4">
                <TableHeader>
                <TableRow>
                  <TableHead>User</TableHead>
                  <TableHead>Role</TableHead>
                  <TableHead>Status</TableHead>
                  <TableHead>Last Active</TableHead>
                </TableRow>
              </TableHeader>
                {/* One row group per person: their details, then their actions on a full-width line. */}
                {users.map((user) => (
                  <TableBody key={user.id} aria-label={user.name} className="divide-y-0 border-b border-neutral-200 last:border-b-0">
                    <TableRow id={`user-row-${user.id}`} tabIndex={-1} className={`border-b-0 ${personInView === user.id ? 'bg-primary-50 outline-none ring-2 ring-inset ring-primary-500' : 'outline-none'}`}>
                      <TableCell className="min-w-[11rem] whitespace-normal">
                        {editingId === user.id ? (
                          <Input aria-label="Name" value={editName} onChange={(e) => setEditName(e.target.value)} />
                        ) : (
                          <span className="flex flex-wrap items-center gap-2 font-medium text-neutral-900">
                            {user.name}
                            {user.platform_owner && <OwnerBadge />}
                          </span>
                        )}
                        <span className="mt-0.5 block break-all text-xs text-neutral-600">{user.email}</span>
                      </TableCell>
                      <TableCell className="min-w-[10rem] whitespace-normal">
                        {editingId === user.id ? (
                          <div className="space-y-2">
                            <Select aria-label="Role" value={editRole} disabled={Boolean(user.practice_company_id) || !roleAssignable(user.role) || user.role === 'time_supervisor' || user.role === 'website_editor'} onChange={(e) => handleEditRoleChange(e.target.value as UserRole)}>
                              {editRoleOptions.map((role) => (
                                <option key={role.value} value={role.value}>{role.label}</option>
                              ))}
                            </Select>
                            {editRole === 'client' && <ClientAccessField value={editClientAccess} onChange={setEditClientAccess} disabled={isSavingEdit} />}
                          </div>
                        ) : (
                          <div>
                            <span className="inline-flex items-center gap-1.5">
                              {userRoleLabel(user)}
                            </span>
                            {renderAssignedCompanies(user)}
                          </div>
                        )}
                      </TableCell>
                      <TableCell>
                        <StatusBadges user={user} />
                      </TableCell>
                      <TableCell className="whitespace-nowrap text-neutral-600">
                        {user.last_active_at ? (
                          <time dateTime={user.last_active_at} title={formatGuamDateTime(user.last_active_at)}>
                            {formatGuamDateTime(user.last_active_at, { second: undefined })}
                          </time>
                        ) : '\u2014'}
                      </TableCell>
                    </TableRow>
                    {/* Row actions get the row's full width, so none is cut off at 1280 (Dec 29 blind test). */}
                    <TableRow className={personInView === user.id ? 'bg-primary-50' : 'hover:bg-transparent'}>
                      <TableCell colSpan={4} className="whitespace-normal pt-0">
                        {editingId === user.id ? (
                          <div className="flex flex-wrap gap-2">
                            <Button size="sm" onClick={handleSaveEdit} disabled={isSavingEdit}>
                              <Check className="w-4 h-4 mr-1" />
                              {isSavingEdit ? 'Saving...' : 'Save'}
                            </Button>
                            <Button size="sm" variant="ghost" aria-label={`Cancel editing ${user.name} (${user.email})`} onClick={handleCancelEdit} disabled={isSavingEdit}>
                              <X className="w-4 h-4 mr-1" />Cancel
                            </Button>
                          </div>
                        ) : (
                          <div role="group" aria-label={`Actions for ${user.name}`} className="flex flex-wrap gap-1.5 [&_button]:text-xs">
                            <Button size="sm" variant="outline" onClick={event => { activityOpener.current = event.currentTarget; setActivityUser(user); }}><Activity className="mr-1 h-4 w-4" />Activity</Button>
                            {managementAction(user)}
                            {recoveryAction(user)}
                            {twoStepAction(user)}
                            {moveAction(user, 'compact')}
                            {!supportSession && !user.platform_owner && <Button size="sm" variant="outline" onClick={() => handleStartEdit(user)}>Edit</Button>}
                            {!supportSession && user.invitation_pending && user.active !== false && roleAssignable(user.role) && (
                              <Button
                                size="sm"
                                variant="outline"
                                onClick={() => handleResendInvitation(user)}
                                disabled={resendingId === user.id}
                              >
                                <RefreshCw className={`w-4 h-4 mr-1 ${resendingId === user.id ? 'animate-spin' : ''}`} />
                                Resend
                              </Button>
                            )}
                            {!supportSession && user.id !== currentUser?.id && !user.platform_owner && (
                              <>
                                <Button size="sm" variant="ghost" onClick={() => handleToggleActive(user)} disabled={togglingId === user.id || deletingId === user.id}>
                                  {togglingId === user.id ? (
                                    <span className="flex items-center"><div className="w-4 h-4 mr-1 animate-spin rounded-full border-2 border-neutral-300 border-t-neutral-600" />{user.active === false ? 'Activating...' : 'Deactivating...'}</span>
                                  ) : user.active === false ? (
                                    <span className="flex items-center"><UserCheck className="w-4 h-4 mr-1" />Activate</span>
                                  ) : (
                                    <span className="flex items-center text-danger-700"><UserX className="w-4 h-4 mr-1" />Deactivate</span>
                                  )}
                                </Button>
                                <Button size="sm" variant="ghost" aria-label={`Delete user ${user.name} (${user.email})`} onClick={() => handleDeleteUser(user)} disabled={deletingId === user.id || togglingId === user.id}>
                                  {deletingId === user.id ? (
                                    <div className="w-4 h-4 animate-spin rounded-full border-2 border-red-300 border-t-red-600" />
                                  ) : (
                                    <span className="flex items-center text-danger-700"><Trash2 className="w-4 h-4 mr-1" />Delete</span>
                                  )}
                                </Button>
                              </>
                            )}
                          </div>
                        )}
                        {editingId === user.id && editError && (
                          <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />
                        )}
                      </TableCell>
                    </TableRow>

                    {/* Inline edit details row */}
                    {editingId === user.id && (
                      <TableRow>
                        <TableCell colSpan={4} className="bg-neutral-50 p-0">
                          <div className="space-y-4 px-6 py-4">
                            {renderTaxGrantEditPanel(user)}
                            {user.practice_company_id ? renderPracticeLoginPanel(user) : needsClientAssignment(editRole) ? (
                              <>
                                <div className="mb-3 flex items-center justify-between">
                                  <p className="text-sm font-medium text-neutral-700">
                                    Payroll clients for <strong>{editName || user.name}</strong>
                                  </p>
                                  <span className="text-xs text-neutral-600">
                                    {editClientIds.length} selected
                                  </span>
                                </div>

                                {renderClientAssignmentPicker(editClientIds, setEditClientIds, editRole)}
                              </>
                            ) : (
                              <p className="text-sm text-neutral-500">
                                This role does not use payroll client assignments. Saving will clear any existing client assignments.
                              </p>
                            )}
                          </div>
                        </TableCell>
                      </TableRow>
                    )}
                  </TableBody>
                ))}
              </Table>
            </Card>
          </>
        )}
      </div>
      {managementUser && <ClientManagementDialog key={managementUser.id} accountant={managementUser} onClose={() => setManagementUser(null)} />}
      {moveUser && (
        <MovePracticeLoginDialog
          key={moveUser.id}
          user={moveUser}
          companies={availableCompanies}
          loadingCompanies={isLoadingCompanies}
          loadError={companiesLoadError}
          onRefreshCompanies={() => void loadCompanies()}
          onClose={() => setMoveUser(null)}
          onMoved={handleMoved}
        />
      )}
      {recoveryUser && (
        <RecoverClerkLoginDialog
          user={recoveryUser}
          onClose={() => setRecoveryUser(null)}
          onBound={(updated) => {
            setUsers((rows) => rows.map((row) => row.id === updated.id ? updated : row));
            setInviteWarning((warning) => warning?.user.id === updated.id ? null : warning);
            setError(null);
            notify({ tone: 'success', message: `Clerk account linked for ${updated.name}.` });
            setRecoveryUser(null);
          }}
        />
      )}
      {twoStepUser && <ResetTwoStepDialog key={twoStepUser.id} user={twoStepUser} onClose={() => setTwoStepUser(null)} />}
      {activityUser && <UserActivityPanel user={activityUser} onClose={handleCloseActivity} returnFocusRef={activityOpener} />}
    </div>
  );
}

// The send happens in a background job, so a skip or failure shows up here
// rather than in the response to the invite.
const INVITE_EMAIL_NOT_SENT = new Set(['skipped', 'failed', 'refused']);

function StatusBadges({ user }: { user: User }) {
  return (
    <span className="flex flex-wrap items-center gap-1.5">
      {/* One status: an invited login isn't active for the person until they accept. */}
      {user.active === false ? <Badge>Inactive</Badge>
        : user.invitation_pending ? <Badge variant="warning"><Mail className="mr-1 h-3 w-3" aria-hidden="true" />Invited</Badge>
          : <Badge variant="success">Active</Badge>}
      {user.active !== false && user.invitation_pending && INVITE_EMAIL_NOT_SENT.has(user.invite_email_status ?? '') && (
        <Badge variant="danger"><MailX className="mr-1 h-3 w-3" aria-hidden="true" />Invite email not sent</Badge>
      )}
    </span>
  );
}

function OwnerBadge() {
  return (
    <span className="inline-flex shrink-0 items-center gap-1 rounded-full bg-primary-50 px-2 py-0.5 text-xs font-semibold text-primary-700" title="Permanent primary platform owner">
      <ShieldCheck className="h-3 w-3" /> Primary owner
    </span>
  );
}
