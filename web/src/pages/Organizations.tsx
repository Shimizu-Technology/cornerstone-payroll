import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { invitationNotSent, invitationOutcomeMessage } from '@/lib/invitationOutcome';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { Fragment, useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import {
  AlertCircle,
  Building2,
  Check,
  Landmark,
  Mail,
  MailX,
  Pencil,
  Plus,
  RefreshCw,
  Send,
  ShieldCheck,
  Trash2,
  UserCheck,
  UserX,
  X,
} from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { DemoBadge } from '@/components/ui/demo-badge';
import { readStepUpResponse, stepUpThrownMessage } from '@/components/tax-setup/stepUp';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { taxSetupPath } from '@/lib/tax-practice';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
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
import {
  ApiError,
  organizationsApi,
  type OrganizationAdminDeleteResponse,
  type OrganizationAdminSummary,
  type OrganizationAdminWriteResponse,
  type OrganizationCompanyTransferPreview,
  type OrganizationCreatePayload,
  type OrganizationCreateResponse,
  type OrganizationSummary,
} from '@/services/api';
import type { PaginationMeta } from '@/types';

const TAX_SETUP_LINK_CLASS =
  'inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full border border-neutral-300 bg-white/80 px-3.5 text-xs font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9';

function isInviteFailed(admin: OrganizationAdminSummary): boolean {
  return Boolean(admin.invitation_pending && (admin.invite_email_status === 'failed' || admin.invite_email_status === 'refused'));
}

function isLastActiveOrgAdmin(organization: OrganizationSummary, admin: OrganizationAdminSummary): boolean {
  if (admin.active === false) return false;
  const activePeers = organization.org_admins.filter((candidate) => candidate.active !== false && candidate.id !== admin.id);
  if (activePeers.length === 0) return true;
  if (admin.invitation_pending) return false;
  return activePeers.every((candidate) => candidate.invitation_pending);
}

function AdminStatusBadge({ admin }: { admin: OrganizationAdminSummary }) {
  if (admin.active === false) {
    return <Badge variant="outline">Inactive</Badge>;
  }
  if (isInviteFailed(admin)) {
    return <Badge variant="warning">Invite failed</Badge>;
  }
  if (admin.invitation_pending) {
    return <Badge variant="info">Pending invite</Badge>;
  }
  return null;
}

export function Organizations() {
  const [organizations, setOrganizations] = useState<OrganizationSummary[]>([]);
  const [isLoading, setIsLoading] = useState(true);
  const [page, setPage] = useState(1);
  const [meta, setMeta] = useState<PaginationMeta | null>(null);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [successMessage, setSuccessMessage] = useState<string | null>(null);
  // An invite email that didn't go out is a warning, and stays until dismissed by the next action.
  const [successTone, setSuccessTone] = useState<'success' | 'warning'>('success');
  const showSuccess = (message: string | null, tone: 'success' | 'warning' = 'success') => {
    setSuccessTone(tone);
    setSuccessMessage(message);
  };

  const [isAdding, setIsAdding] = useState(false);
  // Sign in as or View As: no firm or admin login is made and no client moves (the server refuses them).
  const supportSession = useSupportSession();
  const [isSavingNew, setIsSavingNew] = useState(false);
  const [newName, setNewName] = useState('');
  const [newSlug, setNewSlug] = useState('');
  const [newPrimaryCompanyName, setNewPrimaryCompanyName] = useState('');
  const [newClientLimit, setNewClientLimit] = useState('3');
  const [newUnlimitedClients, setNewUnlimitedClients] = useState(false);
  const [newAdminName, setNewAdminName] = useState('');
  const [newAdminEmail, setNewAdminEmail] = useState('');
  const [newDemo, setNewDemo] = useState(false);
  const createWithStepUp = useOptionalStepUpRequest(
    useCallback((token: string, payload: OrganizationCreatePayload) => organizationsApi.createWithToken(token, payload), []),
    { notifyMfaRequired: false }
  );
  const createAdminWithStepUp = useOptionalStepUpRequest(
    useCallback(
      (token: string, args: { organizationId: number; email: string; name?: string }) =>
        organizationsApi.createAdminUserWithToken(token, args.organizationId, { email: args.email, name: args.name }),
      []
    ),
    { notifyMfaRequired: false }
  );
  const updateAdminWithStepUp = useOptionalStepUpRequest(
    useCallback(
      (token: string, args: { organizationId: number; userId: number; data: { name?: string; email?: string; active?: boolean } }) =>
        organizationsApi.updateAdminUserWithToken(token, args.organizationId, args.userId, args.data),
      []
    ),
    { notifyMfaRequired: false }
  );
  const resendAdminWithStepUp = useOptionalStepUpRequest(
    useCallback(
      (token: string, args: { organizationId: number; userId: number }) =>
        organizationsApi.resendAdminInvitationWithToken(token, args.organizationId, args.userId),
      []
    ),
    { notifyMfaRequired: false }
  );
  const deleteAdminWithStepUp = useOptionalStepUpRequest(
    useCallback(
      (token: string, args: { organizationId: number; userId: number }) =>
        organizationsApi.deleteAdminUserWithToken(token, args.organizationId, args.userId),
      []
    ),
    { notifyMfaRequired: false }
  );

  const [newError, setNewError, newErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [isTransferring, setIsTransferring] = useState(false);
  const [transferCompanyId, setTransferCompanyId] = useState('');
  const [transferProfileId, setTransferProfileId] = useState('');
  const [transferName, setTransferName] = useState('');
  const [transferSlug, setTransferSlug] = useState('');
  const [transferIssuer, setTransferIssuer] = useState('');
  const [transferPreview, setTransferPreview] = useState<OrganizationCompanyTransferPreview | null>(null);
  const [transferBusy, setTransferBusy] = useState(false);
  const [transferError, setTransferError, transferErrorFeedbackAttempt] = useFeedbackState<string | null>(null);

  const [editingId, setEditingId] = useState<number | null>(null);
  const [editName, setEditName] = useState('');
  const [editSlug, setEditSlug] = useState('');
  const [editStatus, setEditStatus] = useState<'active' | 'inactive'>('active');
  const [editClientLimit, setEditClientLimit] = useState('3');
  const [editUnlimitedClients, setEditUnlimitedClients] = useState(false);
  const [editError, setEditError, editErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [isSavingEdit, setIsSavingEdit] = useState(false);

  const [adminOrgId, setAdminOrgId] = useState<number | null>(null);
  const [adminName, setAdminName] = useState('');
  const [adminEmail, setAdminEmail] = useState('');
  const [adminError, setAdminError, adminErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [isSavingAdmin, setIsSavingAdmin] = useState(false);

  const [editingAdminTarget, setEditingAdminTarget] = useState<{ organizationId: number; admin: OrganizationAdminSummary } | null>(null);
  const [editAdminName, setEditAdminName] = useState('');
  const [editAdminEmail, setEditAdminEmail] = useState('');
  const [editAdminError, setEditAdminError, editAdminErrorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [isSavingAdminEdit, setIsSavingAdminEdit] = useState(false);

  const [adminActionId, setAdminActionId] = useState<number | null>(null);
  const standaloneAdminFormRef = useRef<HTMLDivElement | null>(null);

  const fetchOrganizations = useCallback(async (nextPage = page) => {
    setIsLoading(true);
    setError(null);
    try {
      const response = await organizationsApi.list({ page: nextPage, per_page: 25 });
      setOrganizations(response.data);
      setMeta(response.meta ?? null);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load organizations');
    } finally {
      setIsLoading(false);
    }
  }, [page, setError]);

  useEffect(() => {
    void fetchOrganizations();
  }, [fetchOrganizations]);

  useEffect(() => {
    if (!successMessage || successTone === 'warning') return;
    const timer = setTimeout(() => setSuccessMessage(null), 6000);
    return () => clearTimeout(timer);
  }, [successMessage, successTone]);

  const parseClientLimit = (value: string) => {
    const parsed = Number.parseInt(value, 10);
    return Number.isFinite(parsed) ? parsed : 0;
  };

  const resetNewForm = () => {
    setIsAdding(false);
    setNewName('');
    setNewSlug('');
    setNewPrimaryCompanyName('');
    setNewClientLimit('3');
    setNewUnlimitedClients(false);
    setNewAdminName('');
    setNewAdminEmail('');
    setNewDemo(false);
    setNewError(null);
  };

  const handleCreateOrganization = async () => {
    if (!newName.trim()) {
      setNewError('Organization name is required');
      return;
    }
    if (!newPrimaryCompanyName.trim()) {
      setNewError('Primary company name is required');
      return;
    }
    if (!newUnlimitedClients && parseClientLimit(newClientLimit) < 1) {
      setNewError('Client limit must be at least 1, or choose unlimited');
      return;
    }

    setIsSavingNew(true);
    setNewError(null);
    try {
      const cleanedEmail = cleanEmailInput(newAdminEmail).trim();
      const payload: OrganizationCreatePayload = {
        name: newName.trim(),
        slug: newSlug.trim() || undefined,
        client_limit: newUnlimitedClients ? null : parseClientLimit(newClientLimit),
        unlimited_clients: newUnlimitedClients,
        primary_company_name: newPrimaryCompanyName.trim(),
        admin: cleanedEmail ? {
          email: cleanedEmail,
          name: newAdminName.trim() || undefined,
        } : undefined,
      };
      let response: OrganizationCreateResponse;
      if (newDemo) {
        // A demo organization needs a fresh sign-in check (#970).
        const result = await readStepUpResponse<OrganizationCreateResponse>(
          await createWithStepUp({ ...payload, demo: true }),
          'Failed to create organization'
        );
        if (!result.ok) {
          setNewError(result.failure.message);
          return;
        }
        response = result.body;
      } else {
        response = await organizationsApi.create(payload);
      }

      showSuccess(
        `Organization created. ${invitationOutcomeMessage(response, 'this page')}`.trim(),
        invitationNotSent(response) ? 'warning' : 'success'
      );
      resetNewForm();
      setPage(1);
      await fetchOrganizations(1);
    } catch (err) {
      setNewError(newDemo ? stepUpThrownMessage(err, 'Failed to create organization') : err instanceof ApiError ? err.message : 'Failed to create organization');
    } finally {
      setIsSavingNew(false);
    }
  };

  const reviewTransfer = async () => {
    const companyId = Number(transferCompanyId);
    if (!Number.isSafeInteger(companyId) || companyId < 1) {
      setTransferError('Enter an existing company ID.');
      return;
    }
    setTransferBusy(true);
    setTransferError(null);
    try {
      const response = await organizationsApi.companyTransferPreview(companyId, transferProfileId ? Number(transferProfileId) : undefined);
      setTransferPreview(response.transfer);
      setTransferName((current) => current || response.transfer.company.name);
      setTransferSlug((current) => current || response.transfer.company.name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, ''));
      if (transferProfileId) setTransferIssuer((current) => current || response.transfer.billing_profiles.find((profile) => profile.id === Number(transferProfileId))?.legal_name || response.transfer.company.name);
    } catch (err) {
      setTransferPreview(null);
      setTransferError(err instanceof Error ? err.message : 'Could not review the transfer');
    } finally {
      setTransferBusy(false);
    }
  };

  const executeTransfer = async () => {
    if (!transferPreview || transferPreview.blockers.length || !transferName.trim() || !transferSlug.trim() || (transferProfileId && !transferIssuer.trim())) return;
    setTransferBusy(true);
    setTransferError(null);
    try {
      await organizationsApi.transferCompany({
        company_id: transferPreview.company.id,
        billing_profile_id: transferProfileId ? Number(transferProfileId) : undefined,
        source_organization_id: transferPreview.source_organization.id,
        name: transferName.trim(),
        slug: transferSlug.trim(),
        issuer_legal_name: transferProfileId ? transferIssuer.trim() : undefined,
      });
      showSuccess(`${transferPreview.company.name} moved with its existing payroll history.`);
      setIsTransferring(false);
      setTransferPreview(null);
      setTransferCompanyId('');
      setTransferProfileId('');
      setTransferName('');
      setTransferSlug('');
      setTransferIssuer('');
      await fetchOrganizations(1);
    } catch (err) {
      setTransferError(err instanceof Error ? err.message : 'Could not move the company');
    } finally {
      setTransferBusy(false);
    }
  };

  const handleStartEdit = (organization: OrganizationSummary) => {
    setEditingId(organization.id);
    setEditName(organization.name);
    setEditSlug(organization.slug);
    setEditStatus(organization.status);
    setEditUnlimitedClients(organization.unlimited_clients);
    setEditClientLimit(String(organization.client_limit ?? 3));
    setEditError(null);
    setEditingAdminTarget(null);
    setEditAdminError(null);
  };

  const handleCloseEdit = () => {
    setEditingId(null);
    setEditError(null);
    setEditingAdminTarget(null);
    setEditAdminError(null);
    if (adminOrgId === editingId) {
      setAdminOrgId(null);
      setAdminError(null);
    }
  };

  const handleSaveEdit = async () => {
    if (!editingId || !editName.trim()) {
      setEditError('Organization name is required');
      return;
    }
    if (!editUnlimitedClients && parseClientLimit(editClientLimit) < 1) {
      setEditError('Client limit must be at least 1, or choose unlimited');
      return;
    }

    setIsSavingEdit(true);
    setEditError(null);
    try {
      await organizationsApi.update(editingId, {
        name: editName.trim(),
        slug: editSlug.trim(),
        status: editStatus,
        client_limit: editUnlimitedClients ? null : parseClientLimit(editClientLimit),
        unlimited_clients: editUnlimitedClients,
      });
      setEditingId(null);
      showSuccess('Organization updated.');
      await fetchOrganizations();
    } catch (err) {
      setEditError(err instanceof ApiError ? err.message : 'Failed to update organization');
    } finally {
      setIsSavingEdit(false);
    }
  };

  const handleStartAdmin = (organization: OrganizationSummary) => {
    setAdminOrgId(organization.id);
    setAdminName('');
    setAdminEmail('');
    setAdminError(null);
    setEditingAdminTarget(null);
    setEditAdminError(null);
  };

  const handleCreateAdmin = async () => {
    if (!adminOrgId) return;
    const cleanedEmail = cleanEmailInput(adminEmail).trim();
    if (!cleanedEmail) {
      setAdminError('Admin email is required');
      return;
    }

    setIsSavingAdmin(true);
    setAdminError(null);
    try {
      const result = await readStepUpResponse<OrganizationAdminWriteResponse>(
        await createAdminWithStepUp({
          organizationId: adminOrgId,
          email: cleanedEmail,
          name: adminName.trim() || undefined,
        }),
        'Failed to create organization admin'
      );
      if (!result.ok) {
        setAdminError(result.failure.message);
        return;
      }
      const response = result.body;
      showSuccess(
        `Organization admin created. ${invitationOutcomeMessage(response, 'this page')}`.trim(),
        invitationNotSent(response) ? 'warning' : 'success'
      );
      setAdminOrgId(null);
      setAdminName('');
      setAdminEmail('');
      await fetchOrganizations();
    } catch (err) {
      setAdminError(stepUpThrownMessage(err, 'Failed to create organization admin'));
    } finally {
      setIsSavingAdmin(false);
    }
  };

  const handleStartEditAdmin = (organization: OrganizationSummary, admin: OrganizationAdminSummary) => {
    setEditingAdminTarget({ organizationId: organization.id, admin });
    setEditAdminName(admin.name);
    setEditAdminEmail(admin.email);
    setEditAdminError(null);
    setAdminOrgId(null);
    setAdminError(null);
  };

  const handleSaveEditAdmin = async () => {
    if (!editingAdminTarget) return;
    const { organizationId, admin } = editingAdminTarget;
    const trimmedName = editAdminName.trim();
    if (!trimmedName) {
      setEditAdminError('Admin name is required.');
      return;
    }

    const payload: { name?: string; email?: string } = {};
    if (trimmedName !== admin.name) {
      payload.name = trimmedName;
    }
    if (admin.invitation_pending) {
      const cleanedEmail = cleanEmailInput(editAdminEmail).trim().toLowerCase();
      if (!cleanedEmail) {
        setEditAdminError('Admin email is required.');
        return;
      }
      if (cleanedEmail !== admin.email.toLowerCase()) {
        payload.email = cleanedEmail;
      }
    }

    if (Object.keys(payload).length === 0) {
      setEditingAdminTarget(null);
      setEditAdminError(null);
      return;
    }

    setIsSavingAdminEdit(true);
    setEditAdminError(null);
    try {
      const result = await readStepUpResponse<OrganizationAdminWriteResponse>(
        await updateAdminWithStepUp({ organizationId, userId: admin.id, data: payload }),
        'Failed to update organization admin'
      );
      if (!result.ok) {
        setEditAdminError(result.failure.message);
        return;
      }
      const response = result.body;
      const outcome = response.invitation_delivery_status ? invitationOutcomeMessage(response, 'this page') : '';
      showSuccess(
        outcome ? `Organization admin updated. ${outcome}` : 'Organization admin updated.',
        response.invitation_delivery_status && invitationNotSent(response) ? 'warning' : 'success'
      );
      setEditingAdminTarget((current) => (current?.admin.id === admin.id ? null : current));
      await fetchOrganizations();
    } catch (err) {
      setEditAdminError(stepUpThrownMessage(err, 'Failed to update organization admin'));
    } finally {
      setIsSavingAdminEdit(false);
    }
  };

  const handleResendAdminInvitation = async (organization: OrganizationSummary, admin: OrganizationAdminSummary) => {
    setAdminActionId(admin.id);
    setError(null);
    try {
      const result = await readStepUpResponse<OrganizationAdminWriteResponse>(
        await resendAdminWithStepUp({ organizationId: organization.id, userId: admin.id }),
        'Failed to resend invitation'
      );
      if (!result.ok) {
        setError(result.failure.message);
        return;
      }
      const response = result.body;
      showSuccess(
        `Invitation resent to ${admin.email}. ${invitationOutcomeMessage(response, 'this page')}`.trim(),
        invitationNotSent(response) ? 'warning' : 'success'
      );
      await fetchOrganizations();
    } catch (err) {
      setError(stepUpThrownMessage(err, 'Failed to resend invitation'));
    } finally {
      setAdminActionId(null);
    }
  };

  const handleToggleAdminActive = async (organization: OrganizationSummary, admin: OrganizationAdminSummary) => {
    const nextActive = admin.active === false;
    if (!nextActive && isLastActiveOrgAdmin(organization, admin)) {
      setError('Cannot deactivate the last active organization admin.');
      return;
    }

    setAdminActionId(admin.id);
    setError(null);
    try {
      const result = await readStepUpResponse<OrganizationAdminWriteResponse>(
        await updateAdminWithStepUp({ organizationId: organization.id, userId: admin.id, data: { active: nextActive } }),
        'Failed to update organization admin'
      );
      if (!result.ok) {
        setError(result.failure.message);
        return;
      }
      showSuccess(nextActive ? 'Organization admin activated.' : 'Organization admin deactivated.');
      await fetchOrganizations();
    } catch (err) {
      setError(stepUpThrownMessage(err, 'Failed to update organization admin'));
    } finally {
      setAdminActionId(null);
    }
  };

  const handleRemoveAdmin = async (organization: OrganizationSummary, admin: OrganizationAdminSummary) => {
    if (isLastActiveOrgAdmin(organization, admin)) {
      setError('Cannot remove the last active organization admin.');
      return;
    }
    if (!window.confirm(`Remove ${admin.name} (${admin.email}) as an organization admin?`)) return;

    setAdminActionId(admin.id);
    setError(null);
    try {
      const result = await readStepUpResponse<OrganizationAdminDeleteResponse>(
        await deleteAdminWithStepUp({ organizationId: organization.id, userId: admin.id }),
        'Failed to remove organization admin'
      );
      if (!result.ok) {
        setError(result.failure.message);
        return;
      }
      if (editingAdminTarget?.admin.id === admin.id) {
        setEditingAdminTarget(null);
      }
      if (result.body.removed_mode === 'deactivated') {
        showSuccess(result.body.message);
      } else {
        showSuccess(`Removed ${admin.email}.`);
      }
      await fetchOrganizations();
    } catch (err) {
      setError(stepUpThrownMessage(err, 'Failed to remove organization admin'));
    } finally {
      setAdminActionId(null);
    }
  };

  const renderAdminInlineEditForm = (organization: OrganizationSummary) => {
    if (!editingAdminTarget || editingAdminTarget.organizationId !== organization.id) return null;
    const { admin } = editingAdminTarget;
    const canEditEmail = Boolean(admin.invitation_pending);
    return (
      <div className="mt-3 space-y-3 rounded-xl border border-primary-200 bg-primary-50/40 p-4">
        <div className="flex items-start justify-between gap-3">
          <div>
            <h5 className="text-sm font-semibold text-neutral-900">Edit Organization Admin</h5>
            <p className="mt-0.5 text-xs text-neutral-600">
              {canEditEmail
                ? 'Changing a pending admin’s email sends a new invitation to the updated address. You’ll be asked to confirm it’s you.'
                : 'Email can’t be changed after the invitation is accepted. You’ll be asked to confirm it’s you.'}
            </p>
          </div>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="min-h-11 min-w-11 p-0 sm:min-h-8 sm:min-w-8"
            aria-label="Close edit admin form"
            disabled={isSavingAdminEdit}
            onClick={() => { setEditingAdminTarget(null); setEditAdminError(null); }}
          >
            <X className="h-4 w-4" />
          </Button>
        </div>
        {editAdminError && (
          <ActionFeedback retryKey={editAdminErrorFeedbackAttempt} tone="error" message={editAdminError} />
        )}
        <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
          <Input
            label="Admin name *"
            value={editAdminName}
            disabled={isSavingAdminEdit}
            onChange={(event) => setEditAdminName(event.target.value)}
          />
          <Input
            label="Admin email *"
            type="email"
            value={editAdminEmail}
            disabled={!canEditEmail || isSavingAdminEdit}
            onPaste={(event) => pasteCleanEmail(event, (value) => setEditAdminEmail(value))}
            onBlur={() => setEditAdminEmail((value) => cleanEmailInput(value))}
            onChange={(event) => setEditAdminEmail(event.target.value)}
          />
        </div>
        <div className="flex flex-wrap gap-2">
          <Button type="button" size="sm" className="min-h-11 sm:min-h-9" onClick={handleSaveEditAdmin} disabled={isSavingAdminEdit}>
            {isSavingAdminEdit ? 'Saving...' : 'Save Admin'}
          </Button>
          <Button
            type="button"
            size="sm"
            variant="ghost"
            className="min-h-11 sm:min-h-9"
            disabled={isSavingAdminEdit}
            onClick={() => { setEditingAdminTarget(null); setEditAdminError(null); }}
          >
            Cancel
          </Button>
        </div>
      </div>
    );
  };

  const renderAddAdminInlineForm = (organization: OrganizationSummary) => {
    if (adminOrgId !== organization.id) return null;
    return (
      <div className="mt-3 space-y-3 rounded-xl border border-neutral-200 bg-white p-4">
        <div className="flex items-start justify-between gap-3">
          <div>
            <h5 className="text-sm font-semibold text-neutral-900">Add Organization Admin</h5>
            <p className="mt-0.5 text-xs text-neutral-600">
              {organization.demo
                ? 'The new admin is created under the primary company and their email is automatically approved for this demo. You’ll be asked to confirm it’s you.'
                : 'The new admin is created under the organization’s primary company. You’ll be asked to confirm it’s you.'}
            </p>
          </div>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="min-h-11 min-w-11 p-0 sm:min-h-8 sm:min-w-8"
            aria-label="Close add admin form"
            disabled={isSavingAdmin}
            onClick={() => { setAdminOrgId(null); setAdminError(null); }}
          >
            <X className="h-4 w-4" />
          </Button>
        </div>
        {adminError && (
          <ActionFeedback retryKey={adminErrorFeedbackAttempt} tone="error" message={adminError} />
        )}
        <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
          <Input
            placeholder="Admin email *"
            label="Admin email *"
            type="email"
            value={adminEmail}
            disabled={isSavingAdmin}
            onPaste={(event) => pasteCleanEmail(event, (value) => setAdminEmail(value))}
            onBlur={() => setAdminEmail((value) => cleanEmailInput(value))}
            onChange={(event) => setAdminEmail(event.target.value)}
          />
          <Input
            placeholder="Admin name (optional)"
            label="Admin name (optional)"
            value={adminName}
            disabled={isSavingAdmin}
            onChange={(event) => setAdminName(event.target.value)}
          />
        </div>
        <div className="flex flex-wrap gap-2">
          <Button type="button" size="sm" className="min-h-11 sm:min-h-9" onClick={handleCreateAdmin} disabled={isSavingAdmin}>
            {isSavingAdmin ? 'Creating...' : 'Create Admin'}
          </Button>
          <Button
            type="button"
            size="sm"
            variant="ghost"
            className="min-h-11 sm:min-h-9"
            disabled={isSavingAdmin}
            onClick={() => { setAdminOrgId(null); setAdminError(null); }}
          >
            Cancel
          </Button>
        </div>
      </div>
    );
  };

  const renderAdminManagementSection = (organization: OrganizationSummary) => (
    <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h4 className="text-sm font-semibold text-neutral-900">Organization Admins</h4>
          <p className="mt-0.5 text-xs text-neutral-600">
            Edit admin names or pending emails, resend failed or pending invitations, add more admins, or remove admins. At least one active admin is required.
          </p>
        </div>
        {!supportSession && (
          <Button
            type="button"
            size="sm"
            variant="outline"
            className="min-h-11 sm:min-h-9"
            onClick={() => handleStartAdmin(organization)}
          >
            <Plus className="mr-1.5 h-4 w-4" />Add Admin
          </Button>
        )}
      </div>

      {organization.org_admins.length === 0 ? (
        <p className="mt-3 text-sm text-danger-600">No organization admins yet. Use Add Admin above to invite one.</p>
      ) : (
        <div className="mt-3 divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
          {organization.org_admins.map((admin) => {
            const lastActive = isLastActiveOrgAdmin(organization, admin);
            const isProtected = Boolean(admin.platform_owner);
            const busy = adminActionId === admin.id;
            const canResend = Boolean(admin.invitation_pending && admin.active !== false);
            return (
              <div key={admin.id} className="flex flex-col gap-3 p-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    <p className="break-words text-sm font-medium text-neutral-900">{admin.name}</p>
                    <AdminStatusBadge admin={admin} />
                  </div>
                  <p className="break-all text-xs text-neutral-500">{admin.email}</p>
                  {lastActive && (
                    <p className="mt-1 text-xs text-neutral-500">Last active admin — add another active admin before removing or deactivating.</p>
                  )}
                </div>
                {!supportSession && <div className="flex flex-wrap items-center gap-2">
                  {canResend && (
                    <Button
                      type="button"
                      size="sm"
                      variant={isInviteFailed(admin) ? 'primary' : 'outline'}
                      className="min-h-11 sm:min-h-8"
                      disabled={busy}
                      onClick={() => handleResendAdminInvitation(organization, admin)}
                    >
                      <Send className="mr-1.5 h-3.5 w-3.5" />
                      {busy ? 'Sending...' : 'Resend invite'}
                    </Button>
                  )}
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11 sm:min-h-8"
                    disabled={busy || isProtected || isSavingAdminEdit}
                    aria-label={`Edit ${admin.name}`}
                    onClick={() => handleStartEditAdmin(organization, admin)}
                  >
                    <Pencil className="mr-1.5 h-3.5 w-3.5" />Edit
                  </Button>
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11 sm:min-h-8"
                    disabled={busy || isProtected || (admin.active !== false && lastActive)}
                    title={admin.active !== false && lastActive ? 'Add another active admin before deactivating the last one.' : undefined}
                    aria-label={`${admin.active === false ? 'Activate' : 'Deactivate'} ${admin.name}`}
                    onClick={() => handleToggleAdminActive(organization, admin)}
                  >
                    {admin.active === false ? (
                      <><UserCheck className="mr-1.5 h-3.5 w-3.5" />Activate</>
                    ) : (
                      <><UserX className="mr-1.5 h-3.5 w-3.5" />Deactivate</>
                    )}
                  </Button>
                  <Button
                    type="button"
                    size="sm"
                    variant="outline"
                    className="min-h-11 text-danger-600 hover:text-danger-700 sm:min-h-8"
                    disabled={busy || isProtected || lastActive}
                    title={lastActive ? 'Add another active admin before removing the last one.' : undefined}
                    aria-label={`Remove ${admin.name}`}
                    onClick={() => handleRemoveAdmin(organization, admin)}
                  >
                    <Trash2 className="mr-1.5 h-3.5 w-3.5" />Remove
                  </Button>
                </div>}
              </div>
            );
          })}
        </div>
      )}

      {renderAdminInlineEditForm(organization)}
      {renderAddAdminInlineForm(organization)}
    </div>
  );

  const activeCount = organizations.filter((org) => org.status === 'active').length;
  const totalCompanies = organizations.reduce((sum, org) => sum + org.companies_count, 0);
  const totalUsers = organizations.reduce((sum, org) => sum + org.users_count, 0);
  const totalOrganizations = meta?.total_count ?? organizations.length;
  const standaloneAddAdminOrg = adminOrgId && adminOrgId !== editingId
    ? organizations.find((org) => org.id === adminOrgId) ?? null
    : null;
  const standaloneEditAdminOrg = editingAdminTarget && editingAdminTarget.organizationId !== editingId
    ? organizations.find((org) => org.id === editingAdminTarget.organizationId) ?? null
    : null;

  useEffect(() => {
    if (standaloneAddAdminOrg || standaloneEditAdminOrg) {
      standaloneAdminFormRef.current?.scrollIntoView?.({ behavior: 'auto', block: 'nearest' });
    }
  }, [standaloneAddAdminOrg, standaloneEditAdminOrg]);

  return (
    <div>
      <Header
        title="Organizations"
        organizationWide
        description="Manage accounting firm workspaces and their administrators"
        actions={supportSession ? undefined : (
          <div className="flex flex-wrap gap-2">
            <Button variant="outline" onClick={() => setIsTransferring(true)} disabled={isTransferring}>
              Move existing client
            </Button>
            <Button onClick={() => setIsAdding(true)} disabled={isAdding}>
              <Plus className="mr-2 h-4 w-4" />New Organization
            </Button>
          </div>
        )}
      />

      <div className="p-4 sm:p-6 lg:p-8">
        {supportSession && <SupportSessionNote className="mb-6" />}
        <div className="mb-6 grid grid-cols-1 gap-4 md:grid-cols-3">
          <Card className="p-4">
            <div className="flex items-center gap-3">
              <div className="flex h-9 w-9 items-center justify-center rounded-lg bg-primary-50 text-primary-700">
                <Building2 className="h-5 w-5" />
              </div>
              <div>
                <p className="text-xs font-medium uppercase tracking-wide text-neutral-500">Organizations</p>
                <p className="text-2xl font-semibold text-neutral-900">{totalOrganizations}</p>
              </div>
            </div>
          </Card>
          <Card className="p-4">
            <div className="flex items-center gap-3">
              <div className="flex h-9 w-9 items-center justify-center rounded-lg bg-green-50 text-green-700">
                <Check className="h-5 w-5" />
              </div>
              <div>
                <p className="text-xs font-medium uppercase tracking-wide text-neutral-500">Active on Page</p>
                <p className="text-2xl font-semibold text-neutral-900">{activeCount}</p>
              </div>
            </div>
          </Card>
          <Card className="p-4">
            <div className="flex items-center gap-3">
              <div className="flex h-9 w-9 items-center justify-center rounded-lg bg-blue-50 text-blue-700">
                <ShieldCheck className="h-5 w-5" />
              </div>
              <div>
                <p className="text-xs font-medium uppercase tracking-wide text-neutral-500">Clients on Page</p>
                <p className="text-2xl font-semibold text-neutral-900">{totalCompanies}</p>
                <p className="text-xs text-neutral-500">{totalUsers} users</p>
              </div>
            </div>
          </Card>
        </div>

        {error && (
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error}>
            <AlertCircle className="mt-0.5 h-5 w-5 shrink-0 text-danger-600" />
            <p className="text-danger-700">{error}</p>
          </ActionFeedback>
        )}

        {successMessage && (successTone === 'warning' ? (
          <ActionFeedback tone="warning" message={successMessage}>
            <MailX className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" aria-hidden="true" />
            <p className="text-amber-900">{successMessage}</p>
          </ActionFeedback>
        ) : (
          <ActionFeedback tone="success" message={successMessage}>
            <Mail className="mt-0.5 h-5 w-5 shrink-0 text-green-600" />
            <p className="text-green-700">{successMessage}</p>
          </ActionFeedback>
        ))}

        {isTransferring && (
          <Card className="mb-6 space-y-4 p-5">
            <div className="flex items-start justify-between gap-4">
              <div>
                <h3 className="text-base font-semibold text-neutral-900">Move an existing client into its own organization</h3>
                <p className="mt-1 text-sm text-neutral-600">
                  The company keeps its payroll history and ID. The selected invoice sender and its invoices move with it. Review the affected records before continuing.
                </p>
              </div>
              <Button variant="ghost" size="sm" aria-label="Close transfer form" disabled={transferBusy} onClick={() => setIsTransferring(false)}>
                <X className="h-4 w-4" />
              </Button>
            </div>
            <div className="grid gap-3 md:grid-cols-3">
              <label className="space-y-1 text-sm font-medium text-neutral-700">
                Existing company ID
                <Input type="number" min={1} value={transferCompanyId} onChange={(event) => { setTransferCompanyId(event.target.value); setTransferPreview(null); }} />
              </label>
              <label className="space-y-1 text-sm font-medium text-neutral-700">
                Invoice sender to move
                <Select value={transferProfileId} onChange={(event) => { setTransferProfileId(event.target.value); setTransferPreview(null); }}>
                  <option value="">No invoice sender</option>
                  {transferPreview?.billing_profiles.map((profile) => (
                    <option key={profile.id} value={profile.id}>{profile.name} · {profile.invoice_count} invoices</option>
                  ))}
                </Select>
              </label>
              <div className="flex items-end">
                <Button variant="outline" onClick={reviewTransfer} disabled={transferBusy}>
                  {transferBusy ? 'Checking...' : 'Review transfer'}
                </Button>
              </div>
            </div>
            {transferPreview && (
              <div className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm">
                <p className="font-semibold text-neutral-900">
                  {transferPreview.company.name} from {transferPreview.source_organization.name}
                </p>
                <p className="text-neutral-700">
                  {transferPreview.employee_count} employees · {transferPreview.payroll_periods} pay periods · {transferPreview.selected_invoice_count} selected invoices · {transferPreview.home_users_to_move} client users move · {transferPreview.staff_home_users_to_rehome} staff users return to the source company · {transferPreview.assignments_to_remove} staff assignments removed
                </p>
                {transferPreview.billing_profiles.length > 0 && !transferProfileId && (
                  <p className="text-amber-800">No sender selected. Invoices under an organization sender will remain in the source workspace.</p>
                )}
                {transferPreview.selected_invoice_numbers.length > 0 && (
                  <p className="text-neutral-600">Invoices: {transferPreview.selected_invoice_numbers.join(', ')}</p>
                )}
                {transferPreview.source_invoice_numbers_to_unlink.length > 0 && (
                  <p className="text-neutral-600">
                    Invoices staying with {transferPreview.source_organization.name}: {transferPreview.source_invoice_numbers_to_unlink.join(', ')}. Their old payroll client link will be removed.
                  </p>
                )}
                {(transferPreview.assistant_sessions_to_move > 0 || transferPreview.assistant_sessions_to_unlink > 0) && (
                  <p className="text-neutral-600">
                    Invoice assistant sessions: {transferPreview.assistant_sessions_to_move} move with selected invoices; {transferPreview.assistant_sessions_to_unlink} stay with {transferPreview.source_organization.name} and lose the old payroll client link.
                  </p>
                )}
                {transferPreview.blockers.map((blocker) => (
                  <p key={blocker} className="text-danger-700">{blocker}</p>
                ))}
                <div className="grid gap-3 md:grid-cols-2">
                  <label className="space-y-1 font-medium text-neutral-700">
                    New organization name
                    <Input value={transferName} onChange={(event) => setTransferName(event.target.value)} />
                  </label>
                  <label className="space-y-1 font-medium text-neutral-700">
                    New organization slug
                    <Input value={transferSlug} onChange={(event) => setTransferSlug(event.target.value)} />
                  </label>
                  {transferProfileId && (
                    <label className="space-y-1 font-medium text-neutral-700">
                      Legal invoice issuer
                      <Input value={transferIssuer} onChange={(event) => setTransferIssuer(event.target.value)} />
                    </label>
                  )}
                </div>
                <Button
                  onClick={executeTransfer}
                  disabled={transferBusy || transferPreview.blockers.length > 0 || !transferName.trim() || !transferSlug.trim() || (transferProfileId !== '' && !transferIssuer.trim())}
                >
                  {transferBusy ? 'Moving...' : 'Move company and selected invoices'}
                </Button>
              </div>
            )}
            {transferError && <ActionFeedback retryKey={transferErrorFeedbackAttempt} tone="error" message={transferError} />}
          </Card>
        )}

        {isAdding && (
          <Card className="mb-6 p-5">
            <div className="mb-4 flex items-start justify-between gap-4">
              <div>
                <h3 className="text-sm font-semibold text-neutral-900">New Organization</h3>
                <p className="mt-1 text-xs text-neutral-500">
                  This creates the firm workspace, its first company, and a pending org admin.
                </p>
              </div>
              <Button variant="ghost" size="sm" onClick={resetNewForm} disabled={isSavingNew} aria-label="Close new organization form">
                <X className="h-4 w-4" />
              </Button>
            </div>
            {newError && (
              <ActionFeedback retryKey={newErrorFeedbackAttempt} tone="error" message={newError} />
            )}
            <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
              <Input placeholder="Organization name *" value={newName} onChange={(event) => setNewName(event.target.value)} />
              <Input placeholder="Slug (optional)" value={newSlug} onChange={(event) => setNewSlug(event.target.value)} />
              <Input placeholder="Primary company name *" value={newPrimaryCompanyName} onChange={(event) => setNewPrimaryCompanyName(event.target.value)} />
              <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
                <Input
                  placeholder="Client limit"
                  type="number"
                  min={1}
                  value={newClientLimit}
                  onChange={(event) => setNewClientLimit(event.target.value)}
                  disabled={newUnlimitedClients}
                />
                <label className="flex shrink-0 items-center gap-2 text-sm text-neutral-700">
                  <input
                    type="checkbox"
                    className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                    checked={newUnlimitedClients}
                    onChange={(event) => setNewUnlimitedClients(event.target.checked)}
                  />
                  Unlimited
                </label>
              </div>
              <Input
                placeholder="First admin email (optional)"
                type="email"
                value={newAdminEmail}
                onPaste={(event) => pasteCleanEmail(event, (value) => setNewAdminEmail(value))}
                onBlur={() => setNewAdminEmail((value) => cleanEmailInput(value))}
                onChange={(event) => setNewAdminEmail(event.target.value)}
              />
              <Input placeholder="First admin name (optional)" value={newAdminName} onChange={(event) => setNewAdminName(event.target.value)} disabled={!newAdminEmail.trim()} />
              <p className="text-xs leading-5 text-neutral-600">
                A first admin is optional. The platform owner can manage invoices for this organization by selecting its primary company, then opening Invoice Center.
              </p>
            </div>
            <label className="mt-4 flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-3 text-sm text-neutral-800">
              <input
                type="checkbox"
                className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                checked={newDemo}
                onChange={(event) => setNewDemo(event.target.checked)}
              />
              <span>
                <span className="font-semibold">Demo organization</span>
                <span className="mt-0.5 block text-xs leading-5 text-neutral-600">
                  For practice and training with made-up people. Tax Practice can be tried here without counsel clearance, and real client records can’t be moved in.
                </span>
              </span>
            </label>
            {newDemo && (
              <p role="note" className="mt-2 rounded-xl border border-warning-200 bg-warning-50 p-3 text-xs leading-5 text-warning-950">
                This can’t be changed later: a demo organization stays a demo, and a live organization can never become one. You’ll be asked to confirm it’s you.
              </p>
            )}
            <div className="mt-4 flex gap-2">
              <Button onClick={handleCreateOrganization} disabled={isSavingNew}>
                {isSavingNew ? 'Creating...' : 'Create Organization'}
              </Button>
              <Button variant="ghost" onClick={resetNewForm} disabled={isSavingNew}>Cancel</Button>
            </div>
          </Card>
        )}

        {isLoading ? (
          <div className="flex items-center justify-center py-12">
            <div className="text-center">
              <RefreshCw className="mx-auto h-8 w-8 animate-spin text-primary-600" />
              <p className="mt-2 text-sm text-neutral-500">Loading organizations...</p>
            </div>
          </div>
        ) : (
          <>
            <div className="space-y-3 sm:hidden">
              {organizations.map((organization) => (
                <MobileRecordCard key={organization.id}>
                  {editingId === organization.id ? (
                    <div className="space-y-4">
                      <div className="space-y-3">
                        <Input label="Organization name" value={editName} onChange={(event) => setEditName(event.target.value)} />
                        <Input label="Slug" value={editSlug} onChange={(event) => setEditSlug(event.target.value)} />
                        <Select label="Status" value={editStatus} onChange={(event) => setEditStatus(event.target.value as 'active' | 'inactive')}>
                          <option value="active">Active</option>
                          <option value="inactive">Inactive</option>
                        </Select>
                        <div className="flex flex-col gap-3">
                          <Input label="Client limit" type="number" min={1} value={editClientLimit} onChange={(event) => setEditClientLimit(event.target.value)} disabled={editUnlimitedClients} />
                          <label className="flex min-h-11 shrink-0 items-center gap-2 text-sm text-neutral-700">
                            <input
                              type="checkbox"
                              className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                              checked={editUnlimitedClients}
                              onChange={(event) => setEditUnlimitedClients(event.target.checked)}
                            />
                            Unlimited clients
                          </label>
                        </div>
                        {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
                        <MobileCardActions className="mt-0 grid grid-cols-2">
                          <Button size="sm" className="min-h-11" onClick={handleSaveEdit} disabled={isSavingEdit}>
                            {isSavingEdit ? 'Saving...' : 'Save'}
                          </Button>
                          <Button size="sm" variant="outline" className="min-h-11" onClick={handleCloseEdit} disabled={isSavingEdit}>
                            Cancel
                          </Button>
                        </MobileCardActions>
                      </div>
                      {renderAdminManagementSection(organization)}
                    </div>
                  ) : (
                    <>
                      <div className="flex items-start gap-3">
                        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                          <Building2 className="h-5 w-5" />
                        </div>
                        <div className="min-w-0 flex-1">
                          <div className="flex items-start justify-between gap-3">
                            <div className="min-w-0">
                              <p className="flex flex-wrap items-center gap-2 break-words font-semibold text-neutral-950">
                                {organization.name}{organization.demo && <DemoBadge />}
                              </p>
                              <p className="break-all text-sm text-neutral-500">{organization.slug}</p>
                            </div>
                            <span className={organization.status === 'active' ? 'text-sm font-medium text-green-700' : 'text-sm text-neutral-500'}>
                              {organization.status === 'active' ? 'Active' : 'Inactive'}
                            </span>
                          </div>
                          <div className="mt-4 grid grid-cols-2 gap-3">
                            <MobileField label="Clients" value={`${organization.active_companies_count} active / ${organization.companies_count}`} />
                            <MobileField label="Users" value={organization.users_count} />
                            <MobileField label="Limit" value={organization.unlimited_clients ? 'Unlimited' : organization.client_limit} />
                            <MobileField label="Admins" value={organization.org_admins.length || 'None'} />
                          </div>
                          {organization.org_admins.length > 0 && (
                            <div className="mt-3 space-y-2 rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                              {organization.org_admins.map((admin) => {
                                const lastActive = isLastActiveOrgAdmin(organization, admin);
                                const isProtected = Boolean(admin.platform_owner);
                                const busy = adminActionId === admin.id;
                                const canResend = Boolean(admin.invitation_pending && admin.active !== false);
                                return (
                                  <div key={admin.id} className="space-y-2 border-b border-neutral-200 pb-2 last:border-b-0 last:pb-0 text-sm">
                                    <div className="min-w-0">
                                      <div className="flex flex-wrap items-center gap-1.5">
                                        <p className="break-words font-medium text-neutral-800">{admin.name}</p>
                                        <AdminStatusBadge admin={admin} />
                                      </div>
                                      <p className="break-all text-xs text-neutral-500">{admin.email}</p>
                                    </div>
                                    {!supportSession && <div className="flex flex-wrap items-center gap-1.5">
                                      {canResend && (
                                        <Button
                                          size="sm"
                                          variant={isInviteFailed(admin) ? 'primary' : 'outline'}
                                          className="min-h-11"
                                          onClick={() => handleResendAdminInvitation(organization, admin)}
                                          disabled={busy}
                                        >
                                          <Send className="mr-1.5 h-3.5 w-3.5" />
                                          {busy ? 'Sending...' : 'Resend invite'}
                                        </Button>
                                      )}
                                      <Button
                                        size="sm"
                                        variant="ghost"
                                        className="h-11 w-11 p-0"
                                        onClick={() => handleStartEditAdmin(organization, admin)}
                                        disabled={busy || isProtected || isSavingAdminEdit}
                                        aria-label={`Edit ${admin.name}`}
                                      >
                                        <Pencil className="h-4 w-4" />
                                      </Button>
                                      <Button
                                        size="sm"
                                        variant="ghost"
                                        className="h-11 w-11 p-0"
                                        onClick={() => handleToggleAdminActive(organization, admin)}
                                        disabled={busy || isProtected || (admin.active !== false && lastActive)}
                                        aria-label={`${admin.active === false ? 'Activate' : 'Deactivate'} ${admin.name}`}
                                      >
                                        {admin.active === false ? <UserCheck className="h-4 w-4" /> : <UserX className="h-4 w-4" />}
                                      </Button>
                                      <Button
                                        size="sm"
                                        variant="ghost"
                                        className="h-11 w-11 p-0 text-danger-600 hover:text-danger-700"
                                        onClick={() => handleRemoveAdmin(organization, admin)}
                                        disabled={busy || isProtected || lastActive}
                                        aria-label={`Remove ${admin.name}`}
                                      >
                                        <Trash2 className="h-4 w-4" />
                                      </Button>
                                    </div>}
                                  </div>
                                );
                              })}
                            </div>
                          )}
                          <MobileCardActions>
                            {!supportSession && <>
                              <Button size="sm" variant="outline" className="min-h-11" onClick={() => handleStartEdit(organization)}>Edit</Button>
                              <Button size="sm" variant="outline" className="min-h-11" onClick={() => handleStartAdmin(organization)}>Add Admin</Button>
                            </>}
                            <Link to={taxSetupPath(organization.id)} className={TAX_SETUP_LINK_CLASS}>
                              <Landmark aria-hidden="true" className="mr-1.5 h-4 w-4" />Tax setup
                            </Link>
                          </MobileCardActions>
                        </div>
                      </div>
                    </>
                  )}
                </MobileRecordCard>
              ))}
            </div>
            <Card className="hidden overflow-hidden sm:block">
              <Table className="min-w-[1280px]" containerClassName="overflow-x-auto">
                <TableHeader>
                  <TableRow>
                    <TableHead className="w-[300px]">Organization</TableHead>
                    <TableHead className="w-[150px]">Status</TableHead>
                    <TableHead className="w-[210px]">Clients</TableHead>
                    <TableHead className="w-[90px]">Users</TableHead>
                    <TableHead className="w-[410px]">Org Admins</TableHead>
                    <TableHead className="w-[260px] text-right">Actions</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {organizations.map((organization) => (
                    <Fragment key={organization.id}>
                      <TableRow>
                        <TableCell>
                          {editingId === organization.id ? (
                            <div className="space-y-2">
                              <Input className="w-64" aria-label="Organization name" value={editName} onChange={(event) => setEditName(event.target.value)} />
                              <Input className="w-64" aria-label="Organization slug" value={editSlug} onChange={(event) => setEditSlug(event.target.value)} />
                              {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
                            </div>
                          ) : (
                            <div>
                              <p className="flex items-center gap-2 font-medium text-neutral-900">
                                {organization.name}{organization.demo && <DemoBadge />}
                              </p>
                              <p className="text-xs text-neutral-500">{organization.slug}</p>
                            </div>
                          )}
                        </TableCell>
                        <TableCell>
                          {editingId === organization.id ? (
                            <Select aria-label="Organization status" value={editStatus} onChange={(event) => setEditStatus(event.target.value as 'active' | 'inactive')}>
                              <option value="active">Active</option>
                              <option value="inactive">Inactive</option>
                            </Select>
                          ) : (
                            <span className={organization.status === 'active' ? 'text-sm text-green-700' : 'text-sm text-neutral-500'}>
                              {organization.status === 'active' ? 'Active' : 'Inactive'}
                            </span>
                          )}
                        </TableCell>
                        <TableCell>
                          {editingId === organization.id ? (
                            <div className="space-y-2">
                              <Input
                                className="w-28"
                                aria-label="Client limit"
                                type="number"
                                min={1}
                                value={editClientLimit}
                                onChange={(event) => setEditClientLimit(event.target.value)}
                                disabled={editUnlimitedClients}
                              />
                              <label className="flex items-center gap-2 text-xs text-neutral-700">
                                <input
                                  type="checkbox"
                                  className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
                                  checked={editUnlimitedClients}
                                  onChange={(event) => setEditUnlimitedClients(event.target.checked)}
                                />
                                Unlimited clients
                              </label>
                            </div>
                          ) : (
                            <div>
                              <p>{organization.active_companies_count} active, {organization.companies_count} total</p>
                              <p className="text-xs text-neutral-500">
                                Limit: {organization.unlimited_clients ? 'Unlimited' : organization.client_limit}
                              </p>
                            </div>
                          )}
                        </TableCell>
                        <TableCell>{organization.users_count}</TableCell>
                        <TableCell>
                          <div className="space-y-2">
                            {organization.org_admins.length > 0 ? organization.org_admins.map((admin) => {
                              const lastActive = isLastActiveOrgAdmin(organization, admin);
                              const isProtected = Boolean(admin.platform_owner);
                              const busy = adminActionId === admin.id;
                              const canResend = Boolean(admin.invitation_pending && admin.active !== false);
                              return (
                                <div key={admin.id} className="flex items-center justify-between gap-2 text-sm">
                                  <div className="min-w-0">
                                    <div className="flex flex-wrap items-center gap-1.5">
                                      <p className="truncate font-medium text-neutral-800">{admin.name}</p>
                                      <AdminStatusBadge admin={admin} />
                                    </div>
                                    <p className="truncate text-xs text-neutral-500">{admin.email}</p>
                                  </div>
                                  {!supportSession && <div className="flex shrink-0 items-center gap-1">
                                    {canResend && (
                                      <Button
                                        size="sm"
                                        variant={isInviteFailed(admin) ? 'primary' : 'outline'}
                                        className="h-8 px-2.5 text-xs"
                                        onClick={() => handleResendAdminInvitation(organization, admin)}
                                        disabled={busy}
                                        title="Resend invitation"
                                      >
                                        <Send className="mr-1 h-3.5 w-3.5" />
                                        {busy ? 'Sending...' : 'Resend invite'}
                                      </Button>
                                    )}
                                    <Button
                                      size="icon"
                                      variant="ghost"
                                      onClick={() => handleStartEditAdmin(organization, admin)}
                                      disabled={busy || isProtected || isSavingAdminEdit}
                                      title="Edit admin"
                                      aria-label={`Edit ${admin.name}`}
                                    >
                                      <Pencil className="h-4 w-4" />
                                    </Button>
                                    <Button
                                      size="icon"
                                      variant="ghost"
                                      onClick={() => handleToggleAdminActive(organization, admin)}
                                      disabled={busy || isProtected || (admin.active !== false && lastActive)}
                                      title={admin.active !== false && lastActive ? 'Add another active admin before deactivating the last one.' : (admin.active === false ? 'Activate admin' : 'Deactivate admin')}
                                      aria-label={`${admin.active === false ? 'Activate' : 'Deactivate'} ${admin.name}`}
                                    >
                                      {admin.active === false ? <UserCheck className="h-4 w-4" /> : <UserX className="h-4 w-4" />}
                                    </Button>
                                    <Button
                                      size="icon"
                                      variant="ghost"
                                      className="text-danger-600 hover:text-danger-700"
                                      onClick={() => handleRemoveAdmin(organization, admin)}
                                      disabled={busy || isProtected || lastActive}
                                      title={lastActive ? 'Add another active admin before removing the last one.' : 'Remove admin'}
                                      aria-label={`Remove ${admin.name}`}
                                    >
                                      <Trash2 className="h-4 w-4" />
                                    </Button>
                                  </div>}
                                </div>
                              );
                            }) : (
                              <span className="text-sm text-danger-600">No org admins</span>
                            )}
                          </div>
                        </TableCell>
                        <TableCell className="text-right">
                          {editingId === organization.id ? (
                            <div className="flex justify-end gap-2">
                              <Button size="sm" onClick={handleSaveEdit} disabled={isSavingEdit}>
                                {isSavingEdit ? 'Saving...' : 'Save'}
                              </Button>
                              <Button size="sm" variant="ghost" onClick={handleCloseEdit} disabled={isSavingEdit}>
                                Cancel
                              </Button>
                            </div>
                          ) : (
                            <div className="flex justify-end gap-2">
                              {!supportSession && <>
                                <Button size="sm" variant="outline" onClick={() => handleStartEdit(organization)}>Edit</Button>
                                <Button size="sm" variant="outline" onClick={() => handleStartAdmin(organization)}>Add Admin</Button>
                              </>}
                              <Link to={taxSetupPath(organization.id)} className={TAX_SETUP_LINK_CLASS}>
                                <Landmark aria-hidden="true" className="mr-1.5 h-4 w-4" />Tax setup
                              </Link>
                            </div>
                          )}
                        </TableCell>
                      </TableRow>
                      {editingId === organization.id && (
                        <TableRow>
                          <TableCell colSpan={6} className="bg-neutral-50/70 p-4">
                            {renderAdminManagementSection(organization)}
                          </TableCell>
                        </TableRow>
                      )}
                    </Fragment>
                  ))}
                </TableBody>
              </Table>
              {meta && meta.total_pages > 1 && (
                <div className="flex items-center justify-between border-t border-neutral-200 px-6 py-4">
                  <p className="text-sm text-neutral-500">
                    Showing page {meta.current_page} of {meta.total_pages}
                  </p>
                  <div className="flex items-center gap-2">
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={meta.current_page <= 1 || isLoading}
                      onClick={() => setPage((current) => Math.max(1, current - 1))}
                    >
                      Previous
                    </Button>
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={meta.current_page >= meta.total_pages || isLoading}
                      onClick={() => setPage((current) => current + 1)}
                    >
                      Next
                    </Button>
                  </div>
                </div>
              )}
            </Card>
            {meta && meta.total_pages > 1 && (
              <div className="mt-4 flex items-center justify-between sm:hidden">
                <p className="text-sm text-neutral-500">Page {meta.current_page} of {meta.total_pages}</p>
                <div className="flex items-center gap-2">
                  <Button size="sm" variant="outline" disabled={meta.current_page <= 1 || isLoading} onClick={() => setPage((current) => Math.max(1, current - 1))}>
                    Previous
                  </Button>
                  <Button size="sm" variant="outline" disabled={meta.current_page >= meta.total_pages || isLoading} onClick={() => setPage((current) => current + 1)}>
                    Next
                  </Button>
                </div>
              </div>
            )}
          </>
        )}

        {standaloneEditAdminOrg && (
          <div ref={standaloneAdminFormRef}>
            <Card className="mt-6 p-5">
              <p className="text-xs font-medium uppercase tracking-wide text-neutral-500">{standaloneEditAdminOrg.name}</p>
              {renderAdminInlineEditForm(standaloneEditAdminOrg)}
            </Card>
          </div>
        )}

        {standaloneAddAdminOrg && (
          <div ref={standaloneAdminFormRef}>
            <Card className="mt-6 p-5">
              <p className="text-xs font-medium uppercase tracking-wide text-neutral-500">{standaloneAddAdminOrg.name}</p>
              {renderAddAdminInlineForm(standaloneAddAdminOrg)}
            </Card>
          </div>
        )}
      </div>
    </div>
  );
}
