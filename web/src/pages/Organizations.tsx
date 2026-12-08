import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { invitationNotSent, invitationOutcomeMessage } from '@/lib/invitationOutcome';
import { useCallback, useEffect, useState } from 'react';
import { Link } from 'react-router';
import { AlertCircle, Building2, Check, Landmark, Mail, MailX, Pencil, Plus, RefreshCw, ShieldCheck, Trash2, UserCheck, UserX, X } from 'lucide-react';
import { DemoBadge } from '@/components/ui/demo-badge';
import { readStepUpResponse, stepUpThrownMessage } from '@/components/tax-setup/stepUp';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { taxSetupPath } from '@/lib/tax-practice';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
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
import { ApiError, organizationsApi, usersApi, type OrganizationAdminSummary, type OrganizationCompanyTransferPreview, type OrganizationCreatePayload, type OrganizationCreateResponse, type OrganizationSummary } from '@/services/api';
import type { PaginationMeta } from '@/types';

const TAX_SETUP_LINK_CLASS = 'inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full border border-neutral-300 bg-white/80 px-3.5 text-xs font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9';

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
  const [isSavingNew, setIsSavingNew] = useState(false);
  const [newName, setNewName] = useState('');
  const [newSlug, setNewSlug] = useState('');
  const [newPrimaryCompanyName, setNewPrimaryCompanyName] = useState('');
  const [newClientLimit, setNewClientLimit] = useState('3');
  const [newUnlimitedClients, setNewUnlimitedClients] = useState(false);
  const [newAdminName, setNewAdminName] = useState('');
  const [newAdminEmail, setNewAdminEmail] = useState('');
  const [newDemo, setNewDemo] = useState(false);
  const createWithStepUp = useOptionalStepUpRequest(useCallback(
    (token: string, payload: OrganizationCreatePayload) => organizationsApi.createWithToken(token, payload), []),
  { notifyMfaRequired: false });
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
  const [adminActionId, setAdminActionId] = useState<number | null>(null);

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
      const payload: OrganizationCreatePayload = {
        name: newName.trim(),
        slug: newSlug.trim() || undefined,
        client_limit: newUnlimitedClients ? null : parseClientLimit(newClientLimit),
        unlimited_clients: newUnlimitedClients,
        primary_company_name: newPrimaryCompanyName.trim(),
        admin: newAdminEmail.trim() ? {
          email: newAdminEmail.trim(),
          name: newAdminName.trim() || undefined,
        } : undefined,
      };
      let response: OrganizationCreateResponse;
      if (newDemo) {
        // A demo organization needs a fresh sign-in check (#970).
        const result = await readStepUpResponse<OrganizationCreateResponse>(
          await createWithStepUp({ ...payload, demo: true }), 'Failed to create organization');
        if (!result.ok) {
          setNewError(result.failure.message);
          return;
        }
        response = result.body;
      } else {
        response = await organizationsApi.create(payload);
      }

      showSuccess(`Organization created. ${invitationOutcomeMessage(response)}`.trim(), invitationNotSent(response) ? 'warning' : 'success');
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
      showSuccess('Organization updated');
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
  };

  const handleCreateAdmin = async () => {
    if (!adminOrgId) return;
    if (!adminEmail.trim()) {
      setAdminError('Admin email is required');
      return;
    }

    setIsSavingAdmin(true);
    setAdminError(null);
    try {
      const response = await organizationsApi.createAdminUser(adminOrgId, {
        email: adminEmail.trim(),
        name: adminName.trim() || undefined,
      });
      showSuccess(`Organization admin created. ${invitationOutcomeMessage(response)}`.trim(), invitationNotSent(response) ? 'warning' : 'success');
      setAdminOrgId(null);
      await fetchOrganizations();
    } catch (err) {
      setAdminError(err instanceof ApiError ? err.message : 'Failed to create organization admin');
    } finally {
      setIsSavingAdmin(false);
    }
  };

  const handleRenameAdmin = async (admin: OrganizationAdminSummary) => {
    const nextName = window.prompt('Admin name', admin.name);
    if (nextName === null) return;
    const trimmed = nextName.trim();
    if (!trimmed || trimmed === admin.name) return;

    setAdminActionId(admin.id);
    setError(null);
    try {
      await usersApi.update(admin.id, { name: trimmed });
      showSuccess('Organization admin updated');
      await fetchOrganizations();
    } catch (err) {
      setError(err instanceof ApiError ? err.message : 'Failed to update organization admin');
    } finally {
      setAdminActionId(null);
    }
  };

  const handleToggleAdminActive = async (admin: OrganizationAdminSummary) => {
    setAdminActionId(admin.id);
    setError(null);
    try {
      if (admin.active === false) {
        await usersApi.activate(admin.id);
        showSuccess('Organization admin activated');
      } else {
        await usersApi.deactivate(admin.id);
        showSuccess('Organization admin deactivated');
      }
      await fetchOrganizations();
    } catch (err) {
      setError(err instanceof ApiError ? err.message : 'Failed to update organization admin');
    } finally {
      setAdminActionId(null);
    }
  };

  const handleDeleteAdmin = async (admin: OrganizationAdminSummary) => {
    if (!window.confirm(`Delete ${admin.email}?`)) return;

    setAdminActionId(admin.id);
    setError(null);
    try {
      await usersApi.delete(admin.id);
      showSuccess('Organization admin deleted');
      await fetchOrganizations();
    } catch (err) {
      setError(err instanceof ApiError ? err.message : 'Failed to delete organization admin');
    } finally {
      setAdminActionId(null);
    }
  };

  const activeCount = organizations.filter((org) => org.status === 'active').length;
  const totalCompanies = organizations.reduce((sum, org) => sum + org.companies_count, 0);
  const totalUsers = organizations.reduce((sum, org) => sum + org.users_count, 0);
  const totalOrganizations = meta?.total_count ?? organizations.length;

  return (
    <div>
      <Header
        title="Organizations"
        organizationWide
        description="Manage accounting firm workspaces and their administrators"
        actions={<div className="flex flex-wrap gap-2">
          <Button variant="outline" onClick={() => setIsTransferring(true)} disabled={isTransferring}>Move existing client</Button>
          <Button onClick={() => setIsAdding(true)} disabled={isAdding}><Plus className="mr-2 h-4 w-4" />New Organization</Button>
        </div>}
      />

      <div className="p-4 sm:p-6 lg:p-8">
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
          <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error}><AlertCircle className="mt-0.5 h-5 w-5 shrink-0 text-danger-600" />
            <p className="text-danger-700">{error}</p></ActionFeedback>
        )}

        {successMessage && (successTone === 'warning' ? (
          <ActionFeedback tone="warning" message={successMessage}><MailX className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" aria-hidden="true" />
            <p className="text-amber-900">{successMessage}</p></ActionFeedback>
        ) : (
          <ActionFeedback tone="success" message={successMessage}><Mail className="mt-0.5 h-5 w-5 shrink-0 text-green-600" />
            <p className="text-green-700">{successMessage}</p></ActionFeedback>
        ))}

        {isTransferring && (
          <Card className="mb-6 space-y-4 p-5">
            <div className="flex items-start justify-between gap-4">
              <div>
                <h3 className="text-base font-semibold text-neutral-900">Move an existing client into its own organization</h3>
                <p className="mt-1 text-sm text-neutral-600">The company keeps its payroll history and ID. The selected invoice sender and its invoices move with it. Review the affected records before continuing.</p>
              </div>
              <Button variant="ghost" size="sm" aria-label="Close transfer form" disabled={transferBusy} onClick={() => setIsTransferring(false)}><X className="h-4 w-4" /></Button>
            </div>
            <div className="grid gap-3 md:grid-cols-3">
              <label className="space-y-1 text-sm font-medium text-neutral-700">Existing company ID
                <Input type="number" min={1} value={transferCompanyId} onChange={(event) => { setTransferCompanyId(event.target.value); setTransferPreview(null); }} />
              </label>
              <label className="space-y-1 text-sm font-medium text-neutral-700">Invoice sender to move
                <Select value={transferProfileId} onChange={(event) => { setTransferProfileId(event.target.value); setTransferPreview(null); }}>
                  <option value="">No invoice sender</option>
                  {transferPreview?.billing_profiles.map((profile) => <option key={profile.id} value={profile.id}>{profile.name} · {profile.invoice_count} invoices</option>)}
                </Select>
              </label>
              <div className="flex items-end"><Button variant="outline" onClick={reviewTransfer} disabled={transferBusy}>{transferBusy ? 'Checking...' : 'Review transfer'}</Button></div>
            </div>
            {transferPreview && <div className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4 text-sm">
              <p className="font-semibold text-neutral-900">{transferPreview.company.name} from {transferPreview.source_organization.name}</p>
              <p className="text-neutral-700">{transferPreview.employee_count} employees · {transferPreview.payroll_periods} pay periods · {transferPreview.selected_invoice_count} selected invoices · {transferPreview.home_users_to_move} client users move · {transferPreview.staff_home_users_to_rehome} staff users return to the source company · {transferPreview.assignments_to_remove} staff assignments removed</p>
              {transferPreview.billing_profiles.length > 0 && !transferProfileId && <p className="text-amber-800">No sender selected. Invoices under an organization sender will remain in the source workspace.</p>}
              {transferPreview.selected_invoice_numbers.length > 0 && <p className="text-neutral-600">Invoices: {transferPreview.selected_invoice_numbers.join(', ')}</p>}
              {transferPreview.source_invoice_numbers_to_unlink.length > 0 && <p className="text-neutral-600">Invoices staying with {transferPreview.source_organization.name}: {transferPreview.source_invoice_numbers_to_unlink.join(', ')}. Their old payroll client link will be removed.</p>}
              {(transferPreview.assistant_sessions_to_move > 0 || transferPreview.assistant_sessions_to_unlink > 0) && <p className="text-neutral-600">Invoice assistant sessions: {transferPreview.assistant_sessions_to_move} move with selected invoices; {transferPreview.assistant_sessions_to_unlink} stay with {transferPreview.source_organization.name} and lose the old payroll client link.</p>}
              {transferPreview.blockers.map((blocker) => <p key={blocker} className="text-danger-700">{blocker}</p>)}
              <div className="grid gap-3 md:grid-cols-2">
                <label className="space-y-1 font-medium text-neutral-700">New organization name<Input value={transferName} onChange={(event) => setTransferName(event.target.value)} /></label>
                <label className="space-y-1 font-medium text-neutral-700">New organization slug<Input value={transferSlug} onChange={(event) => setTransferSlug(event.target.value)} /></label>
                {transferProfileId && <label className="space-y-1 font-medium text-neutral-700">Legal invoice issuer<Input value={transferIssuer} onChange={(event) => setTransferIssuer(event.target.value)} /></label>}
              </div>
              <Button onClick={executeTransfer} disabled={transferBusy || transferPreview.blockers.length > 0 || !transferName.trim() || !transferSlug.trim() || (transferProfileId !== '' && !transferIssuer.trim())}>{transferBusy ? 'Moving...' : 'Move company and selected invoices'}</Button>
            </div>}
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
              <Input placeholder="First admin email (optional)" type="email" value={newAdminEmail} onChange={(event) => setNewAdminEmail(event.target.value)} />
              <Input placeholder="First admin name (optional)" value={newAdminName} onChange={(event) => setNewAdminName(event.target.value)} disabled={!newAdminEmail.trim()} />
              <p className="text-xs leading-5 text-neutral-600">A first admin is optional. The platform owner can manage invoices for this organization by selecting its primary company, then opening Invoice Center.</p>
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
                <span className="mt-0.5 block text-xs leading-5 text-neutral-600">For practice and training with made-up people. Tax Practice can be tried here without counsel clearance, and real client records can’t be moved in.</span>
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
                    <div className="space-y-3">
                      <Input value={editName} onChange={(event) => setEditName(event.target.value)} />
                      <Input value={editSlug} onChange={(event) => setEditSlug(event.target.value)} />
                      <Select value={editStatus} onChange={(event) => setEditStatus(event.target.value as 'active' | 'inactive')}>
                        <option value="active">Active</option>
                        <option value="inactive">Inactive</option>
                      </Select>
                      <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
                        <Input type="number" min={1} value={editClientLimit} onChange={(event) => setEditClientLimit(event.target.value)} disabled={editUnlimitedClients} />
                        <label className="flex shrink-0 items-center gap-2 text-sm text-neutral-700">
                          <input type="checkbox" className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500" checked={editUnlimitedClients} onChange={(event) => setEditUnlimitedClients(event.target.checked)} />
                          Unlimited
                        </label>
                      </div>
                      {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
                      <MobileCardActions className="mt-0 grid grid-cols-2">
                        <Button size="sm" onClick={handleSaveEdit} disabled={isSavingEdit}>{isSavingEdit ? 'Saving...' : 'Save'}</Button>
                        <Button size="sm" variant="outline" onClick={() => setEditingId(null)} disabled={isSavingEdit}>Cancel</Button>
                      </MobileCardActions>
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
                              <p className="flex flex-wrap items-center gap-2 break-words font-semibold text-neutral-950">{organization.name}{organization.demo && <DemoBadge />}</p>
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
                              {organization.org_admins.map((admin) => (
                                <div key={admin.id} className="flex flex-wrap items-center justify-between gap-2 text-sm">
                                  <div className="min-w-0">
                                    <p className="break-words font-medium text-neutral-800">{admin.name}</p>
                                    <p className="break-all text-xs text-neutral-500">{admin.email}</p>
                                  </div>
                                  <div className="flex shrink-0 items-center gap-1">
                                    <Button size="sm" variant="ghost" className="h-11 w-11 p-0" onClick={() => handleRenameAdmin(admin)} disabled={adminActionId === admin.id} aria-label={`Rename ${admin.name}`}><Pencil className="h-4 w-4" /></Button>
                                    <Button size="sm" variant="ghost" className="h-11 w-11 p-0" onClick={() => handleToggleAdminActive(admin)} disabled={adminActionId === admin.id} aria-label={`${admin.active === false ? 'Activate' : 'Deactivate'} ${admin.name}`}>{admin.active === false ? <UserCheck className="h-4 w-4" /> : <UserX className="h-4 w-4" />}</Button>
                                    <Button size="sm" variant="ghost" className="h-11 w-11 p-0 text-danger-600 hover:text-danger-700" onClick={() => handleDeleteAdmin(admin)} disabled={adminActionId === admin.id} aria-label={`Delete ${admin.name}`}><Trash2 className="h-4 w-4" /></Button>
                                  </div>
                                </div>
                              ))}
                            </div>
                          )}
                          <MobileCardActions>
                            <Button size="sm" variant="outline" onClick={() => handleStartEdit(organization)}>Edit</Button>
                            <Button size="sm" variant="outline" onClick={() => handleStartAdmin(organization)}>Add Admin</Button>
                            <Link to={taxSetupPath(organization.id)} className={TAX_SETUP_LINK_CLASS}><Landmark aria-hidden="true" className="mr-1.5 h-4 w-4" />Tax setup</Link>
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
                  <TableHead className="w-[170px]">Status</TableHead>
                  <TableHead className="w-[220px]">Clients</TableHead>
                  <TableHead className="w-[110px]">Users</TableHead>
                  <TableHead className="w-[360px]">Org Admins</TableHead>
                  <TableHead className="w-[260px] text-right">Actions</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {organizations.map((organization) => (
                  <TableRow key={organization.id}>
                    <TableCell>
                      {editingId === organization.id ? (
                        <div className="space-y-2">
                          <Input className="w-64" value={editName} onChange={(event) => setEditName(event.target.value)} />
                          <Input className="w-64" value={editSlug} onChange={(event) => setEditSlug(event.target.value)} />
                          {editError && <ActionFeedback retryKey={editErrorFeedbackAttempt} tone="error" message={editError} />}
                        </div>
                      ) : (
                        <div>
                          <p className="flex items-center gap-2 font-medium text-neutral-900">{organization.name}{organization.demo && <DemoBadge />}</p>
                          <p className="text-xs text-neutral-500">{organization.slug}</p>
                        </div>
                      )}
                    </TableCell>
                    <TableCell>
                      {editingId === organization.id ? (
                        <Select value={editStatus} onChange={(event) => setEditStatus(event.target.value as 'active' | 'inactive')}>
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
                        {organization.org_admins.length > 0 ? organization.org_admins.map((admin) => (
                          <div key={admin.id} className="flex items-center justify-between gap-2 text-sm">
                            <div className="min-w-0">
                              <p className="truncate font-medium text-neutral-800">
                                {admin.name}
                                {admin.active === false && <span className="ml-2 text-xs font-normal text-neutral-500">Inactive</span>}
                              </p>
                              <p className="truncate text-xs text-neutral-500">{admin.email}</p>
                            </div>
                            <div className="flex shrink-0 items-center gap-1">
                              <Button
                                size="sm"
                                variant="ghost"
                                className="h-8 w-8 p-0"
                                onClick={() => handleRenameAdmin(admin)}
                                disabled={adminActionId === admin.id}
                                title="Rename admin"
                              >
                                <Pencil className="h-4 w-4" />
                              </Button>
                              <Button
                                size="sm"
                                variant="ghost"
                                className="h-8 w-8 p-0"
                                onClick={() => handleToggleAdminActive(admin)}
                                disabled={adminActionId === admin.id}
                                title={admin.active === false ? 'Activate admin' : 'Deactivate admin'}
                              >
                                {admin.active === false ? <UserCheck className="h-4 w-4" /> : <UserX className="h-4 w-4" />}
                              </Button>
                              <Button
                                size="sm"
                                variant="ghost"
                                className="h-8 w-8 p-0 text-danger-600 hover:text-danger-700"
                                onClick={() => handleDeleteAdmin(admin)}
                                disabled={adminActionId === admin.id}
                                title="Delete admin"
                              >
                                <Trash2 className="h-4 w-4" />
                              </Button>
                            </div>
                          </div>
                        )) : (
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
                          <Button size="sm" variant="ghost" onClick={() => setEditingId(null)} disabled={isSavingEdit}>
                            Cancel
                          </Button>
                        </div>
                      ) : (
                        <div className="flex justify-end gap-2">
                          <Button size="sm" variant="outline" onClick={() => handleStartEdit(organization)}>Edit</Button>
                          <Button size="sm" variant="outline" onClick={() => handleStartAdmin(organization)}>Add Admin</Button>
                          <Link to={taxSetupPath(organization.id)} className={TAX_SETUP_LINK_CLASS}><Landmark aria-hidden="true" className="mr-1.5 h-4 w-4" />Tax setup</Link>
                        </div>
                      )}
                    </TableCell>
                  </TableRow>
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
                  <Button size="sm" variant="outline" disabled={meta.current_page <= 1 || isLoading} onClick={() => setPage((current) => Math.max(1, current - 1))}>Previous</Button>
                  <Button size="sm" variant="outline" disabled={meta.current_page >= meta.total_pages || isLoading} onClick={() => setPage((current) => current + 1)}>Next</Button>
                </div>
              </div>
            )}
          </>
        )}

        {adminOrgId && (
          <Card className="mt-6 p-5">
            <div className="mb-4 flex items-start justify-between gap-4">
              <div>
                <h3 className="text-sm font-semibold text-neutral-900">Add Organization Admin</h3>
                <p className="mt-1 text-xs text-neutral-500">
                  The new admin will be created under the organization&apos;s primary company.
                </p>
              </div>
              <Button variant="ghost" size="sm" onClick={() => setAdminOrgId(null)} disabled={isSavingAdmin}>
                <X className="h-4 w-4" />
              </Button>
            </div>
            {adminError && (
              <ActionFeedback retryKey={adminErrorFeedbackAttempt} tone="error" message={adminError} />
            )}
            <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
              <Input placeholder="Admin email *" type="email" value={adminEmail} onChange={(event) => setAdminEmail(event.target.value)} />
              <Input placeholder="Admin name (optional)" value={adminName} onChange={(event) => setAdminName(event.target.value)} />
            </div>
            <div className="mt-4 flex gap-2">
              <Button onClick={handleCreateAdmin} disabled={isSavingAdmin}>
                {isSavingAdmin ? 'Creating...' : 'Create Admin'}
              </Button>
              <Button variant="ghost" onClick={() => setAdminOrgId(null)} disabled={isSavingAdmin}>Cancel</Button>
            </div>
          </Card>
        )}
      </div>
    </div>
  );
}
