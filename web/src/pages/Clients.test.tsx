// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReactNode } from 'react';

import { Clients } from './Clients';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { MigrationPromotionPreview } from '@/services/api';

const apiMocks = vi.hoisted(() => ({
  list: vi.fn(),
  get: vi.fn(),
  create: vi.fn(),
  update: vi.fn(),
  migrationPromotionPreview: vi.fn(),
  createMigrationPromotionBackup: vi.fn(),
  applyMigrationPromotion: vi.fn(),
  migrationRehearsalPreview: vi.fn(),
  createMigrationRehearsal: vi.fn(),
  retryMigrationRehearsal: vi.fn(),
  trainingReplayPreview: vi.fn(),
  createTrainingReplay: vi.fn(),
  retryTrainingReplay: vi.fn(),
  testWorkspacePreview: vi.fn(),
  createTestWorkspace: vi.fn(),
  retryTestWorkspace: vi.fn(),
  archiveTestWorkspace: vi.fn(),
  restoreTestWorkspace: vi.fn(),
  activeCompanyId: 6,
  switchable: [{ id: 6 }, { id: 44 }, { id: 45 }] as Array<{ id: number }>,
  auth: { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' },
}));

const newClientMocks = vi.hoisted(() => ({
  capacity: vi.fn(),
  paydayPreview: vi.fn(),
  create: vi.fn(),
}));

const refreshCompanies = vi.fn();
const switchCompany = vi.fn();
const navigate = vi.fn();
const emptySearchParams = new URLSearchParams();
const setSearchParams = vi.fn();

vi.mock('react-router', () => ({
  useNavigate: () => navigate,
  useLocation: () => ({ hash: window.location.hash, search: window.location.search, key: window.history.state?.key ?? 'test' }),
  useSearchParams: () => [emptySearchParams, setSearchParams],
  Link: ({ to, children, ...rest }: { to: string; children: ReactNode }) => <a href={to} {...rest}>{children}</a>,
}));
vi.mock('@/services/newClient', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/newClient')>();
  return { ...actual, newClientApi: newClientMocks };
});
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ refreshCompanies, switchCompany, activeCompanyId: apiMocks.activeCompanyId, companies: apiMocks.switchable }),
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => apiMocks.auth,
}));
vi.mock('@/services/api', () => ({
  companiesApi: apiMocks,
  ApiError: class ApiError extends Error {
    data: unknown;
    constructor(message: string, data?: unknown) { super(message); this.data = data; }
  },
}));
vi.mock('@/components/client-portal/PortalAlertRecipientsPanel', () => ({
  PortalAlertRecipientsPanel: ({ companyId }: { companyId: number }) => (
    <div data-testid="account-team-panel" data-company-id={companyId}>Cornerstone account team</div>
  ),
}));

function fireDate(input: HTMLElement, value: string) {
  act(() => { fireEvent.change(input, { target: { value } }); });
}

const target = {
  id: 6,
  name: "MoSa's Hotbox, Inc. — Clean Migration",
  active: true,
  active_employees: 57,
  total_employees: 114,
  pay_frequency: 'biweekly',
  historical_payroll_enabled: true,
  payroll_environment: 'live' as const,
};

const rehearsal = {
  id: 7,
  name: "MoSa's Migration Test",
  active: true,
  active_employees: 58,
  total_employees: 58,
  pay_frequency: 'biweekly',
  historical_payroll_enabled: true,
  payroll_environment: 'migration_rehearsal' as const,
  test_workspace: true,
  test_workspace_purpose: 'migration_rehearsal' as const,
  test_workspace_purpose_label: 'Migration rehearsal',
  migration_rehearsal_status: 'ready' as const,
  migration_source_company_id: 6,
  migration_source_company_name: target.name,
  test_workspace_manifest: {},
};

const basePreview: Omit<MigrationPromotionPreview, 'ready_to_back_up' | 'ready_to_apply'> = {
  rehearsal: { id: 7, name: rehearsal.name, status: 'ready' as const, employee_count: 58 },
  target_company: { id: 6, name: target.name, status: null, employee_count: 114 },
  blockers: ['Create and verify a read-only backup before applying rehearsal data'],
  warnings: [],
  employee_mapping: { matched: 57, new: 1, blockers: [] },
  source_periods: [
    { id: 70, start_date: '2026-08-24', end_date: '2026-09-06', pay_date: '2026-09-10', status: 'calculated' as const, employee_count: 58, gross_pay: '74292.10', net_pay: '53209.87' },
    { id: 71, start_date: '2026-09-07', end_date: '2026-09-20', pay_date: '2026-09-24', status: 'approved' as const, employee_count: 58, gross_pay: '73251.36', net_pay: '53557.65' },
  ],
  replaceable_drafts: [
    { id: 60, start_date: '2026-08-24', end_date: '2026-09-06', pay_date: '2026-09-10', status: 'draft' as const, employee_count: 0, gross_pay: 0, net_pay: 0 },
  ],
  backup: null,
};

const generalWorkspacePreview = {
  source_company: { id: target.id, name: target.name },
  ready: true,
  blockers: [],
  warnings: ['The production client stays unchanged.'],
  copy_mode: 'all_committed' as const,
  excluded_payrolls: 0,
  cutoff_pay_period_id: null,
  copy_summary: {
    employees: 114,
    active_employees: 57,
    committed_payrolls_available: 20,
    payrolls_to_copy: 20,
    recent_payrolls_excluded: 0,
    open_payrolls_not_copied: 1,
    other_open_payrolls_not_copied: 1,
  },
  recent_payrolls: [
    { id: 62, start_date: '2026-09-07', end_date: '2026-09-20', pay_date: '2026-09-24', status: 'calculated' as const, employee_count: 57 },
    { id: 61, start_date: '2026-08-24', end_date: '2026-09-06', pay_date: '2026-09-10', status: 'committed' as const, employee_count: 57 },
  ],
  assignable_staff: [{ id: 4, name: 'Training Accountant', email: 'training@example.com', role: 'accountant' as const }],
};

afterEach(() => {
  cleanup();
  setClerkImpersonating(false);
});

describe('Clients migration promotion', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target, rehearsal] });
    apiMocks.testWorkspacePreview.mockResolvedValue({ test_workspace: generalWorkspacePreview });
    refreshCompanies.mockResolvedValue(undefined);
  });

  it('offers no test workspace or archive during Sign in as, and says why once', async () => {
    setClerkImpersonating(true);
    render(<Clients />);
    expect(await screen.findByRole('button', { name: /Add New Client/ })).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Make a practice copy' })).toBeNull();
    expect(screen.queryByRole('button', { name: /^Archive$|^Restore$|Extend 90 days/ })).toBeNull();
  });

  it('edits a client during Sign in as but offers no Active client switch', async () => {
    setClerkImpersonating(true);
    const user = userEvent.setup();
    apiMocks.get.mockResolvedValue({ company: target });
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    expect(await screen.findByRole('heading', { name: 'Edit Client' })).toBeTruthy();
    expect(screen.queryByText('Active client')).toBeNull();
    expect(screen.getByRole('button', { name: /Update Client/ })).toBeTruthy();
  });

  it('offers the Active client switch in a normal session', async () => {
    const user = userEvent.setup();
    apiMocks.get.mockResolvedValue({ company: target });
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    expect(await screen.findByText('Active client')).toBeTruthy();
  });

  it('uses one guided entry point for test workspace creation', async () => {
    const user = userEvent.setup();
    render(<Clients />);

    const createWorkspace = await screen.findByRole('button', { name: 'Make a practice copy' });
    expect(screen.queryByRole('button', { name: 'Migration test' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Training replay' })).toBeNull();

    await user.click(createWorkspace);
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));

    await waitFor(() => expect(apiMocks.testWorkspacePreview).toHaveBeenCalledWith(target.id, expect.objectContaining({ copy_mode: 'all_committed' })));
    expect(await screen.findByText('Setup + committed payroll history')).toBeTruthy();
    expect(screen.getByText('Leave out the latest payrolls')).toBeTruthy();
    expect(await screen.findByText('Access levels')).toBeTruthy();
    expect(screen.getByText('Operator')).toBeTruthy();
    expect(screen.getByText('Reviewer')).toBeTruthy();
    expect(screen.getByText('Workspace admin')).toBeTruthy();
  });

  it('creates an unstructured workspace that leaves the latest two payrolls out', async () => {
    const user = userEvent.setup();
    apiMocks.createTestWorkspace.mockResolvedValue({ company: { id: 20 } });
    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));
    await screen.findByText('Setup + committed payroll history');
    await user.click(screen.getByRole('radio', { name: /Leave out the latest payrolls/i }));
    await user.click(screen.getByRole('checkbox', { name: /Training Accountant/i }));
    await user.click(screen.getByRole('checkbox', { name: /I understand this copy contains protected/i }));
    await user.click(screen.getAllByRole('button', { name: 'Make practice copy' }).at(-1)!);

    await waitFor(() => expect(apiMocks.createTestWorkspace).toHaveBeenCalledWith(target.id, expect.objectContaining({
      copy_mode: 'exclude_recent',
      excluded_payrolls: 2,
      expiration_days: 90,
      acknowledgement: 'CREATE TEST WORKSPACE',
      assignments: [{ user_id: 4, workspace_access_level: 'operator' }],
    })));
  });

  it('offers every supported recent-payroll exclusion count', async () => {
    const user = userEvent.setup();
    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));
    await screen.findByText('Setup + committed payroll history');
    await user.click(screen.getByRole('radio', { name: /Leave out the latest payrolls/i }));

    const selector = screen.getByLabelText('Recent payrolls to leave out');
    expect(within(selector).getByRole('option', { name: '1 payroll' })).toBeTruthy();
    expect(within(selector).getByRole('option', { name: '12 payrolls' })).toBeTruthy();
  });

  it('disables creation while a changed copy option is being previewed', async () => {
    const user = userEvent.setup();
    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));
    await screen.findByText('Setup + committed payroll history');
    await user.click(screen.getByRole('checkbox', { name: /I understand this copy contains protected/i }));
    expect((screen.getAllByRole('button', { name: 'Make practice copy' }).at(-1) as HTMLButtonElement).disabled).toBe(false);

    apiMocks.testWorkspacePreview.mockImplementationOnce(() => new Promise(() => undefined));
    await user.click(screen.getByRole('radio', { name: /Leave out the latest payrolls/i }));

    expect(await screen.findByText('Checking what will be copied…')).toBeTruthy();
    expect((screen.getAllByRole('button', { name: 'Make practice copy' }).at(-1) as HTMLButtonElement).disabled).toBe(true);
  });

  it('routes the guided migration choice into the rehearsal preview', async () => {
    const user = userEvent.setup();
    apiMocks.migrationRehearsalPreview.mockResolvedValue({
      migration_rehearsal: {
        source_company: { id: target.id, name: target.name },
        historical_import_batch_id: 12,
        ready: true,
        blockers: [],
        warnings: ['The live client remains unchanged.'],
        existing_rehearsal: null,
        copy_summary: {
          employees: 114,
          active_employees: 57,
          imported_pay_periods: 2,
          imported_paychecks: 114,
          retained_source_files: 3,
          source_file_bytes: 4096,
        },
      },
    });

    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));
    await screen.findByText('Setup + committed payroll history');
    await user.click(screen.getByRole('button', { name: /Need an exact migration rehearsal/i }));

    await waitFor(() => expect(apiMocks.migrationRehearsalPreview).toHaveBeenCalledWith(target.id));
    expect(await screen.findByRole('heading', { name: 'Create a migration rehearsal' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Make a practice copy' })).toBeNull();
  });

  it('explains workspace types and statuses in the expandable guide', async () => {
    const user = userEvent.setup();
    render(<Clients />);

    await user.click(await screen.findByText('About practice copies'));
    expect(screen.getByText('Your client')).toBeTruthy();
    expect(screen.getByText('Read-only backup')).toBeTruthy();
    expect(screen.getByText('Preparing')).toBeTruthy();
    expect(screen.getByText('Needs attention')).toBeTruthy();
  });

  it('keeps test-workspace creation and its admin guide out of accountant access', async () => {
    apiMocks.auth = { isAdmin: false, isAccountant: true, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target] });

    render(<Clients />);

    expect((await screen.findAllByRole('button', { name: 'Edit' })).length).toBeGreaterThan(0);
    expect(screen.queryByRole('button', { name: 'Make a practice copy' })).toBeNull();
    expect(screen.queryByText('About practice copies')).toBeNull();
  });

  it('explains why test-workspace creation is unavailable without a production client', async () => {
    apiMocks.list.mockResolvedValue({ companies: [rehearsal] });

    render(<Clients />);

    const createWorkspace = await screen.findByRole('button', { name: 'Make a practice copy' });
    expect((createWorkspace as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('Add a client first. A practice copy is made from one.')).toBeTruthy();
  });

  it('closes the workspace builder before opening client editing', async () => {
    const user = userEvent.setup();
    apiMocks.get.mockResolvedValue({ company: target });
    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    expect(screen.getByRole('heading', { name: 'Make a practice copy' })).toBeTruthy();
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);

    expect(await screen.findByRole('heading', { name: 'Edit Client' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Make a practice copy' })).toBeNull();
  });

  it('lists a demo company like any client and names its type only in the admin edit form', async () => {
    const user = userEvent.setup();
    const demo = { ...target, id: 9, name: 'Harbor Finch Kitchen' };
    apiMocks.list.mockResolvedValue({ companies: [demo] });
    apiMocks.get.mockResolvedValue({ company: { ...demo, company_type: 'demo' } });
    render(<Clients />);

    expect((await screen.findAllByText('Harbor Finch Kitchen')).length).toBeGreaterThan(0);
    expect(screen.queryByText('Company type')).toBeNull();
    expect(screen.queryByText(/Demo company|Test workspace ·/)).toBeNull();
    await user.click(screen.getAllByRole('button', { name: 'Edit' })[0]);

    expect(await screen.findByRole('heading', { name: 'Edit Client' })).toBeTruthy();
    expect(apiMocks.get).toHaveBeenCalledWith(9);
    expect(screen.getByText('Company type')).toBeTruthy();
    expect(screen.getByText('Demo')).toBeTruthy();
  });

  it('shows no company type for an ordinary client', async () => {
    const user = userEvent.setup();
    apiMocks.list.mockResolvedValue({ companies: [target] });
    apiMocks.get.mockResolvedValue({ company: { ...target, company_type: 'client' } });
    render(<Clients />);

    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    expect(await screen.findByRole('heading', { name: 'Edit Client' })).toBeTruthy();
    expect(screen.queryByText('Company type')).toBeNull();
  });

  it('closes an open workspace preview before editing a client', async () => {
    const user = userEvent.setup();
    apiMocks.get.mockResolvedValue({ company: target });
    apiMocks.migrationRehearsalPreview.mockResolvedValue({
      migration_rehearsal: {
        source_company: { id: target.id, name: target.name },
        historical_import_batch_id: 12,
        ready: true,
        blockers: [],
        warnings: [],
        existing_rehearsal: null,
        copy_summary: { employees: 114, imported_pay_periods: 2 },
      },
    });
    render(<Clients />);

    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    await user.selectOptions(screen.getByLabelText('Client to copy'), String(target.id));
    await screen.findByText('Setup + committed payroll history');
    await user.click(screen.getByRole('button', { name: /Need an exact migration rehearsal/i }));
    expect(await screen.findByRole('heading', { name: 'Create a migration rehearsal' })).toBeTruthy();

    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    expect(await screen.findByRole('heading', { name: 'Edit Client' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Create a migration rehearsal' })).toBeNull();
  });

  it('guides an admin through the backup gate before live application', async () => {
    const user = userEvent.setup();
    apiMocks.migrationPromotionPreview.mockResolvedValue({
      migration_promotion: { ...basePreview, ready_to_back_up: true, ready_to_apply: false },
    });
    apiMocks.createMigrationPromotionBackup.mockResolvedValue({ company: { id: 8 } });

    render(<Clients />);
    await user.click(await screen.findByRole('button', { name: 'Make a practice copy' }));
    expect(screen.getByRole('heading', { name: 'Make a practice copy' })).toBeTruthy();
    await user.click((await screen.findAllByRole('button', { name: `More for ${rehearsal.name}` }))[0]);
    await user.click(screen.getByRole('menuitem', { name: /promote rehearsal/i }));

    expect(await screen.findByText('Move rehearsal results to the clean client')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Make a practice copy' })).toBeNull();
    expect(screen.getAllByText('57').length).toBeGreaterThan(0);
    const newEmployeeSummary = screen.getByText('New employees to add').parentElement;
    expect(newEmployeeSummary).not.toBeNull();
    expect(within(newEmployeeSummary as HTMLElement).getByText('1')).toBeTruthy();
    expect(screen.getByText('$74,292.10')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /apply to clean client/i })).toBeNull();

    await user.click(screen.getByRole('checkbox'));
    await user.click(screen.getByRole('button', { name: /create read-only backup/i }));

    expect(apiMocks.createMigrationPromotionBackup).toHaveBeenCalledWith(7, 'CREATE READ-ONLY BACKUP');
  });

  it('uses a second explicit confirmation to apply a current verified backup', async () => {
    const user = userEvent.setup();
    apiMocks.migrationPromotionPreview.mockResolvedValue({
      migration_promotion: {
        ...basePreview,
        ready_to_back_up: false,
        ready_to_apply: true,
        blockers: [],
        backup: { id: 8, name: 'Clean Migration — Backup', status: 'ready', employee_count: 114, current: true },
      },
    });
    apiMocks.applyMigrationPromotion.mockResolvedValue({
      company: target,
      promoted_pay_period_ids: [80, 81],
    });

    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: `More for ${rehearsal.name}` }))[0]);
    await user.click(screen.getByRole('menuitem', { name: /promote rehearsal/i }));
    await screen.findByText(/is verified and read only/i);
    expect(screen.getByText(/Choose a payment status for every payroll/)).toBeTruthy();
    expect((screen.getByRole('button', { name: /apply to clean client/i }) as HTMLButtonElement).disabled).toBe(true);
    const recordOnlyChoices = screen.getAllByRole('radio', { name: /Already paid elsewhere/i });
    const processChoices = screen.getAllByRole('radio', { name: /Unpaid — process in Cornerstone/i });
    await user.click(recordOnlyChoices[0]);
    await user.click(processChoices[1]);
    await user.click(screen.getByRole('checkbox'));
    await user.click(screen.getByRole('button', { name: /apply to clean client/i }));

    await waitFor(() => expect(apiMocks.applyMigrationPromotion).toHaveBeenCalledWith(
      7,
      'APPLY REHEARSAL TO LIVE CLIENT',
      { 70: 'record_only', 71: 'process_in_cornerstone' },
    ));
    expect(await screen.findByText(/now has the verified rehearsal setup and both migrated payrolls/i)).toBeTruthy();
  });

  it('presents a sealed rehearsal as read-only and does not offer promotion again', async () => {
    apiMocks.list.mockResolvedValue({
      companies: [
        target,
        {
          ...rehearsal,
          test_workspace_sealed_at: '2026-09-22T07:30:00Z',
          test_workspace_manifest: {},
        },
      ],
    });

    render(<Clients />);

    expect((await screen.findAllByRole('button', { name: /open read-only/i })).length).toBeGreaterThan(0);
    // Renaming, archiving and promoting all sit under More; a locked copy offers none of them.
    for (const more of screen.queryAllByRole('button', { name: `More for ${rehearsal.name}` })) {
      await userEvent.click(more);
      expect(screen.queryByRole('menuitem', { name: /promote rehearsal/i })).toBeNull();
      await userEvent.click(more);
    }
  });
});


describe('Clients name-only rename', () => {
  afterEach(() => vi.restoreAllMocks());
  beforeEach(() => {
    vi.clearAllMocks();
    // jsdom reports no rendered offsetParent; finish dialog focus before typing.
    vi.spyOn(window, 'requestAnimationFrame').mockImplementation(callback => { callback(0); return 0; });
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target] });
    apiMocks.update.mockResolvedValue({ company: target });
    refreshCompanies.mockResolvedValue(undefined);
  });
  const renderClients = () => render(<FeedbackProvider scopeKey="rename-test"><Clients /></FeedbackProvider>);
  const openRename = async (user: ReturnType<typeof userEvent.setup>) => {
    const actions = await screen.findAllByRole('button', { name: `More for ${target.name}` });
    expect(actions).toHaveLength(2); // Mobile card and desktop table.
    await user.click(actions[0]);
    await user.click(screen.getByRole('menuitem', { name: `Rename ${target.name}` }));
    return screen.getByRole('dialog', { name: 'Rename client' });
  };
  const changeName = async (user: ReturnType<typeof userEvent.setup>, dialog: HTMLElement, name = 'Updated employer') => {
    await user.clear(within(dialog).getByLabelText('Client name'));
    await user.type(within(dialog).getByLabelText('Client name'), name);
    await user.click(within(dialog).getByRole('button', { name: 'Save client name' }));
  };

  it('saves only a trimmed name and publishes success before refresh completes', async () => {
    const user = userEvent.setup();
    let resolveRefresh!: () => void;
    refreshCompanies.mockImplementation(() => new Promise<void>(resolve => { resolveRefresh = resolve; }));
    renderClients();
    const dialog = await openRename(user);
    expect((within(dialog).getByLabelText('Client name') as HTMLInputElement).value).toBe(target.name);
    await changeName(user, dialog, "  MoSa's Hotbox, Inc.  ");
    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(6, { name: "MoSa's Hotbox, Inc." }));
    expect(apiMocks.update).toHaveBeenCalledTimes(1);
    expect(await screen.findByText('Client name updated.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Rename client' })).toBeNull());
    resolveRefresh();
  });

  it('rejects blank names and closes unchanged names without a request', async () => {
    const user = userEvent.setup();
    renderClients();
    let dialog = await openRename(user);
    await changeName(user, dialog, '   ');
    expect(await screen.findByText('Enter a client name. This name appears on reports and earnings statements.')).toBeTruthy();
    expect(apiMocks.update).not.toHaveBeenCalled();
    await user.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    dialog = await openRename(user);
    await user.click(within(dialog).getByRole('button', { name: 'Save client name' }));
    expect(apiMocks.update).not.toHaveBeenCalled();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('keeps failed saves available without reporting success', async () => {
    const user = userEvent.setup();
    apiMocks.update.mockRejectedValue(new Error('Client name cannot be saved.'));
    renderClients();
    await changeName(user, await openRename(user));
    expect(await screen.findByText('Client name cannot be saved.')).toBeTruthy();
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(screen.queryByText('Client name updated.')).toBeNull();
    expect(refreshCompanies).not.toHaveBeenCalled();
  });

  it('warns about failed refresh separately from the successful save', async () => {
    const user = userEvent.setup();
    renderClients();
    const dialog = await openRename(user);
    apiMocks.list.mockRejectedValueOnce(new Error('List unavailable'));
    await changeName(user, dialog);
    expect(await screen.findByText('Client name updated.')).toBeTruthy();
    expect(await screen.findByText('The client name was saved, but the client list could not fully refresh. Refresh the page before opening a report.')).toBeTruthy();
    expect(screen.getAllByText('Updated employer')).toHaveLength(2);
    expect(apiMocks.update).toHaveBeenCalledTimes(1);
  });

  it('blocks duplicate submission and dismissal during save', async () => {
    const user = userEvent.setup();
    let resolveSave!: () => void;
    apiMocks.update.mockImplementation(() => new Promise<void>(resolve => { resolveSave = resolve; }));
    renderClients();
    const dialog = await openRename(user);
    await changeName(user, dialog);
    expect((within(dialog).getByRole('button', { name: 'Saving…' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(dialog).getByRole('button', { name: 'Cancel' }) as HTMLButtonElement).disabled).toBe(true);
    await user.keyboard('{Escape}');
    expect(screen.getByRole('dialog')).toBeTruthy();
    expect(apiMocks.update).toHaveBeenCalledTimes(1);
    resolveSave();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('ignores pending save after unmount', async () => {
    const user = userEvent.setup();
    let resolveSave!: () => void;
    apiMocks.update.mockImplementation(() => new Promise<void>(resolve => { resolveSave = resolve; }));
    const rendered = renderClients();
    await changeName(user, await openRename(user));
    rendered.unmount();
    resolveSave();
    await new Promise(resolve => setTimeout(resolve, 0));
    expect(refreshCompanies).not.toHaveBeenCalled();
    expect(apiMocks.list).toHaveBeenCalledTimes(1);
  });

  it('refreshes a saved rename after an administrator switches clients', async () => {
    const user = userEvent.setup();
    apiMocks.activeCompanyId = 6;
    let resolveSave!: () => void;
    apiMocks.update.mockImplementation(() => new Promise<void>(resolve => { resolveSave = resolve; }));
    const rendered = renderClients();
    await changeName(user, await openRename(user));
    apiMocks.activeCompanyId = 4;
    rendered.rerender(<FeedbackProvider scopeKey="rename-test"><Clients /></FeedbackProvider>);
    await act(async () => { resolveSave(); });
    await waitFor(() => expect(refreshCompanies).toHaveBeenCalledOnce());
    expect(apiMocks.list).toHaveBeenCalledTimes(2);
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.queryByText('Client name updated.')).toBeNull();
    apiMocks.activeCompanyId = 6;
  });
  it('ignores completion after the admin scope changes', async () => {
    const user = userEvent.setup();
    let resolveSave!: () => void;
    apiMocks.update.mockImplementation(() => new Promise<void>(resolve => { resolveSave = resolve; }));
    const rendered = renderClients();
    await changeName(user, await openRename(user));
    apiMocks.auth = { isAdmin: false, isAccountant: true, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    rendered.rerender(<FeedbackProvider scopeKey="rename-test"><Clients /></FeedbackProvider>);
    resolveSave();
    await new Promise(resolve => setTimeout(resolve, 0));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.queryByText('Client name updated.')).toBeNull();
    expect(refreshCompanies).not.toHaveBeenCalled();
    expect(apiMocks.list).toHaveBeenCalledTimes(1);
  });

  const moreItems = async (name: string): Promise<string[]> => {
    const button = screen.queryAllByRole('button', { name: `More for ${name}` })[0];
    if (!button) return [];
    await userEvent.click(button);
    const labels = within(screen.getByRole('menu', { name: `More for ${name}` })).getAllByRole('menuitem').map((item) => item.textContent ?? '');
    await userEvent.click(button);
    return labels;
  };

  it('hides rename from non-admin staff and read-only workspaces', async () => {
    apiMocks.auth = { isAdmin: false, isAccountant: true, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    const rendered = renderClients();
    await screen.findAllByText(target.name);
    expect(await moreItems(target.name)).toEqual(['Payroll from the previous provider']);
    rendered.unmount();
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [{ ...rehearsal, test_workspace_sealed_at: '2026-10-07T00:00:00Z' }] });
    renderClients();
    await screen.findAllByText(rehearsal.name);
    expect(await moreItems(rehearsal.name)).not.toContain('Rename');
  });

  it('offers rename to a manager on a live client they administer, but not on a test workspace', async () => {
    apiMocks.auth = { isAdmin: false, isAccountant: false, isManager: true, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [
      { ...target, client_capabilities: ['manage_client_administration'] },
      { ...rehearsal, client_capabilities: ['manage_client_administration'] },
    ] });
    renderClients();
    await screen.findAllByText(target.name);
    expect(await moreItems(target.name)).toContain('Rename');
    expect(await moreItems(rehearsal.name)).not.toContain('Rename');
  });

  it('gives each client Open, Edit and one More menu, and keeps rare actions in the menu', async () => {
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target, rehearsal] });
    renderClients();
    const row = (await screen.findAllByText(target.name)).map((name) => name.closest('tr')).find(Boolean) as HTMLElement;
    expect(within(row).getAllByRole('button').map((button) => button.getAttribute('aria-label') ?? button.textContent))
      .toEqual([`Open ${target.name}`, 'Edit', `More for ${target.name}`]);
    expect(await moreItems(target.name)).toEqual(['Rename', 'Payroll from the previous provider', 'Time tracking']);
    expect(screen.queryByText('Creator not recorded')).toBeNull();
    expect(screen.getAllByText('Your clients').length).toBeGreaterThan(0);
    expect(screen.getAllByText('Practice clients').length).toBeGreaterThan(0);
  });
});


const underLimit = {
  count: 9, limit: 10, unlimited: false, remaining: 1, at_limit: false, can_raise_limit: false,
  message: 'Your firm has 9 of 10 clients. You can add 1 more.', next_step: null,
};
const atLimit = {
  count: 10, limit: 10, unlimited: false, remaining: 0, at_limit: true, can_raise_limit: false,
  message: 'Client limit reached: your firm has 10 of 10 clients, the most its plan allows.',
  next_step: 'Shimizu Technology, your platform administrator, sets your firm’s client limit: ask them to raise it.',
};
const preview = {
  summary: 'Every two weeks, pay periods ending every other Saturday, paid 6 days after the pay period ends.',
  first_period_start: '2026-12-27',
  paydays: [
    { period_start: '2026-12-27', period_end: '2027-01-09', pay_date: '2027-01-15', scheduled_on: '2027-01-15', moved: false, needs_decision: false, reason: null },
    { period_start: '2027-01-10', period_end: '2027-01-23', pay_date: '2027-01-29', scheduled_on: '2027-01-29', moved: false, needs_decision: false, reason: null },
    { period_start: '2027-01-24', period_end: '2027-02-06', pay_date: '2027-02-12', scheduled_on: '2027-02-12', moved: false, needs_decision: false, reason: null },
  ],
};

describe('Client create/edit field labels', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target] });
    apiMocks.get.mockResolvedValue({ company: { ...target, phone: '(671) 555-0100' } });
    apiMocks.create.mockResolvedValue({ company: target });
    newClientMocks.capacity.mockResolvedValue({ client_capacity: underLimit });
    newClientMocks.paydayPreview.mockResolvedValue({ payday_preview: preview });
    apiMocks.switchable = [{ id: 6 }, { id: 44 }, { id: 45 }];
    switchCompany.mockReturnValue(true);
    newClientMocks.create.mockImplementation((_company: unknown, schedule: unknown) => Promise.resolve({
      company: { ...target, id: 44, name: 'Synthetic labelled client' },
      pay_schedule: schedule ? { frequency: 'biweekly', first_period_start: preview.first_period_start, paydays: preview.paydays } : null,
    }));
    refreshCompanies.mockResolvedValue(undefined);
  });

  const expectNamedFields = (payFrequencyLabel: string | RegExp = 'Pay Frequency') => {
    const fields = [
      screen.getByRole('textbox', { name: /^Client Name/ }),
      ...['EIN', 'Phone', 'Email', 'Address Line 1', 'Address Line 2', 'City', 'State', 'ZIP', 'Bank Name', 'Bank Address', 'Next Check Number']
        .map(name => screen.getByRole('textbox', { name })),
      screen.getByRole('combobox', { name: payFrequencyLabel }),
      screen.getByRole('combobox', { name: 'Check Stock Type' }),
    ];
    expect(fields.every(field => field.id !== '')).toBe(true);
    expect(new Set(fields.map(field => field.id)).size).toBe(14);
  };

  it('opens a named create form, focuses Client Name from its label and preserves normal create values', async () => {
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-label-create"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    expect(await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.')).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    expectNamedFields('How often are they paid? (if you know)');
    const name = screen.getByRole('textbox', { name: /^Client Name/ });
    await user.click(screen.getByText(/Client Name/, { selector: 'label' }));
    expect(document.activeElement).toBe(name);
    await user.type(name, 'Synthetic labelled client');
    await user.type(screen.getByRole('textbox', { name: 'EIN' }), '123456789');
    await user.selectOptions(screen.getByRole('combobox', { name: 'How often are they paid? (if you know)' }), 'monthly');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Check Stock Type' }), 'bottom_check');
    const number = screen.getByRole('textbox', { name: 'Next Check Number' });
    await user.clear(number);
    await user.type(number, '5001');
    expect(screen.getByRole('switch', { name: 'Simple payroll register Excel format' })).toBeTruthy();
    expect(screen.getByRole('switch', { name: 'Payroll from the previous provider' })).toBeTruthy();
    expect(screen.getByRole('switch', { name: 'Require client approval before payroll commit' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    await waitFor(() => expect(newClientMocks.create).toHaveBeenCalledTimes(1));
    expect(newClientMocks.create).toHaveBeenCalledWith(expect.objectContaining({
      name: 'Synthetic labelled client', ein: '12-3456789', pay_frequency: 'monthly',
      check_stock_type: 'bottom_check', next_check_number: 5001,
      simple_payroll_register_enabled: false, historical_payroll_enabled: false, client_payroll_approval_required: false,
    }), null, expect.any(String));
    expect(await screen.findByText(/Paydays are still to do/)).toBeTruthy();
    expect(apiMocks.update).not.toHaveBeenCalled();
    expect(apiMocks.create).not.toHaveBeenCalled();
  });

  it('adds a client with its paydays in one save and shows the same first three paydays after', async () => {
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-paydays-create"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    expect(screen.queryByRole('combobox', { name: /Pay Frequency|if you know/ })).toBeNull();
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic payday client');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    expect(await screen.findByText('Enter the first payday, or choose “I don’t know yet”.')).toBeTruthy();
    expect(newClientMocks.create).not.toHaveBeenCalled();

    fireDate(screen.getByLabelText('First payday'), '2027-01-15');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Payday falls' }), '6');
    const shown = await screen.findByRole('region', { name: 'First three paydays' });
    expect(within(shown).getAllByRole('listitem')).toHaveLength(3);
    expect(newClientMocks.paydayPreview).toHaveBeenLastCalledWith(
      { frequency: 'biweekly', first_pay_date: '2027-01-15', pay_date_offset_days: 6 }, expect.anything(),
    );
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    await waitFor(() => expect(newClientMocks.create).toHaveBeenCalledWith(
      expect.objectContaining({ name: 'Synthetic payday client' }),
      { frequency: 'biweekly', first_pay_date: '2027-01-15', pay_date_offset_days: 6 },
      expect.any(String),
    ));
    expect(await screen.findByText('First paydays: Jan 15, 2027, Jan 29, 2027, Feb 12, 2027.')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Open Synthetic labelled client' }));
    expect(switchCompany).toHaveBeenCalledWith(44);
    expect(navigate).toHaveBeenCalledWith('/app');
  });

  it('says what the server saved when Save comes before the preview has loaded', async () => {
    newClientMocks.paydayPreview.mockReturnValue(new Promise(() => {}));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-save-before-preview"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic quick client');
    fireDate(screen.getByLabelText('First payday'), '2027-01-15');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    expect(await screen.findByText('First paydays: Jan 15, 2027, Jan 29, 2027, Feb 12, 2027.')).toBeTruthy();
    expect(screen.queryByText(/Paydays are still to do/)).toBeNull();
  });

  it('a double click on Create Client sends one Create, with the form’s request key', async () => {
    let finish!: (value: unknown) => void;
    newClientMocks.create.mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-double-click"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic double client');
    const create = screen.getByRole('button', { name: 'Create Client' });
    act(() => { fireEvent.click(create); fireEvent.click(create); });
    expect(newClientMocks.create).toHaveBeenCalledTimes(1);
    const key = newClientMocks.create.mock.calls[0][2];
    expect(typeof key).toBe('string');
    expect(key.length).toBeGreaterThanOrEqual(8);
    await act(async () => { finish({ company: { ...target, id: 45, name: 'Synthetic double client' }, pay_schedule: null }); });
    expect(await screen.findByText('Synthetic double client added')).toBeTruthy();
  });

  it('keeps the same request key when Create is retried in the same form, and a new one for the next form', async () => {
    const { ApiError } = await import('@/services/api');
    newClientMocks.create.mockRejectedValueOnce(new (ApiError as unknown as new (message: string, data: unknown) => Error)('Network trouble', {}));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-retry-key"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic retry client');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    expect(await screen.findByText('Network trouble')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    await waitFor(() => expect(newClientMocks.create).toHaveBeenCalledTimes(2));
    expect(newClientMocks.create.mock.calls[1][2]).toBe(newClientMocks.create.mock.calls[0][2]);

    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic next client');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    await waitFor(() => expect(newClientMocks.create).toHaveBeenCalledTimes(3));
    expect(newClientMocks.create.mock.calls[2][2]).not.toBe(newClientMocks.create.mock.calls[0][2]);
  });

  it('keeps the form and shows the added client in the list when an earlier try already saved it', async () => {
    const { ApiError } = await import('@/services/api');
    const already = '“Synthetic first try” was already added on your first try, but what you changed after that wasn\'t saved.';
    newClientMocks.create.mockRejectedValueOnce(new (ApiError as unknown as new (message: string, data: unknown) => Error)(already, { code: 'client_already_added', company_id: 44 }));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-already-added"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic second try');
    const listsBefore = apiMocks.list.mock.calls.length;
    await user.click(screen.getByRole('button', { name: 'Create Client' }));

    expect(await screen.findByText(already)).toBeTruthy();
    expect((screen.getByRole('textbox', { name: /^Client Name/ }) as HTMLInputElement).value).toBe('Synthetic second try');
    await waitFor(() => expect(apiMocks.list.mock.calls.length).toBeGreaterThan(listsBefore));
    expect(screen.queryByText(/ added$/)).toBeNull();
  });

  it('enables Open only once the new client can be selected, and stays put if switching fails', async () => {
    apiMocks.switchable = [{ id: 6 }];
    const user = userEvent.setup();
    const view = render(<FeedbackProvider scopeKey="client-open-wait"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic waiting client');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    const open = await screen.findByRole('button', { name: 'Open Synthetic labelled client' });
    expect(open.hasAttribute('disabled')).toBe(true);

    apiMocks.switchable = [{ id: 6 }, { id: 44 }];
    switchCompany.mockReturnValue(false);
    view.rerender(<FeedbackProvider scopeKey="client-open-wait"><Clients /></FeedbackProvider>);
    expect(screen.getByRole('button', { name: 'Open Synthetic labelled client' }).hasAttribute('disabled')).toBe(false);
    await user.click(screen.getByRole('button', { name: 'Open Synthetic labelled client' }));
    expect(switchCompany).toHaveBeenCalledWith(44);
    expect(navigate).not.toHaveBeenCalledWith('/app');
  });

  it('says the firm is at its limit and who to ask before anything is typed', async () => {
    newClientMocks.capacity.mockResolvedValue({ client_capacity: atLimit });
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-at-limit"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    const alert = await screen.findByRole('alert');
    expect(within(alert).getByText('10 of 10 clients')).toBeTruthy();
    expect(within(alert).getByText(/Shimizu Technology, your platform administrator/)).toBeTruthy();
    expect(within(alert).queryByRole('link', { name: 'Open Organizations' })).toBeNull();
    expect(screen.queryByRole('textbox', { name: /^Client Name/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Create Client' })).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Close' }));
    expect(screen.queryByText('10 of 10 clients')).toBeNull();
  });

  it('keeps everything typed when the limit is reached while the form is open', async () => {
    const { ApiError } = await import('@/services/api');
    newClientMocks.create.mockRejectedValue(new (ApiError as unknown as new (message: string, data: unknown) => Error)(`${atLimit.message} ${atLimit.next_step}`, {
      code: 'client_limit_reached', client_capacity: atLimit,
    }));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-limit-race"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    await screen.findByText('Your firm has 9 of 10 clients. You can add 1 more.');
    await user.click(screen.getByRole('radio', { name: 'I don’t know yet' }));
    await user.type(screen.getByRole('textbox', { name: /^Client Name/ }), 'Synthetic late client');
    await user.type(screen.getByRole('textbox', { name: 'City' }), 'Hagatna');
    await user.click(screen.getByRole('button', { name: 'Create Client' }));
    expect(await screen.findByText('10 of 10 clients')).toBeTruthy();
    expect((screen.getByRole('textbox', { name: /^Client Name/ }) as HTMLInputElement).value).toBe('Synthetic late client');
    expect((screen.getByRole('textbox', { name: 'City' }) as HTMLInputElement).value).toBe('Hagatna');
    expect(screen.getByRole('radio', { name: 'I don’t know yet' })).toHaveProperty('checked', true);
  });

  it('still opens the form when the client count cannot be read', async () => {
    newClientMocks.capacity.mockRejectedValue(new Error('offline'));
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-capacity-unavailable"><Clients /></FeedbackProvider>);
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    expect(await screen.findByText(/We couldn’t check your firm’s client limit just now/)).toBeTruthy();
    expect(screen.getByRole('textbox', { name: /^Client Name/ })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Create Client' }).hasAttribute('disabled')).toBe(false);
  });

  it('associates the loaded edit fields and cancels contact edits without updating the client', async () => {
    const user = userEvent.setup();
    render(<FeedbackProvider scopeKey="client-label-edit"><Clients /></FeedbackProvider>);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    await screen.findByRole('heading', { name: 'Edit Client' });
    expectNamedFields();
    expect(apiMocks.get).toHaveBeenCalledWith(target.id);
    expect((screen.getByRole('textbox', { name: /^Client Name/ }) as HTMLInputElement).value).toBe(target.name);
    const phone = screen.getByRole('textbox', { name: 'Phone' }) as HTMLInputElement;
    expect(phone.value).toBe('(671) 555-0100');
    await user.click(screen.getByText('Phone', { selector: 'label', exact: true }));
    expect(document.activeElement).toBe(phone);
    await user.clear(phone);
    await user.type(phone, '(671) 555-0199');
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByRole('heading', { name: 'Edit Client' })).toBeNull();
    expect(apiMocks.update).not.toHaveBeenCalled();
    expect(apiMocks.create).not.toHaveBeenCalled();
  });
  it('uses the client-specific editable fields for a delegated accountant and sends only those fields', async () => {
    const user = userEvent.setup();
    apiMocks.auth = { isAdmin: false, isAccountant: true, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.get.mockResolvedValue({ company: { ...target, editable_fields: ['name', 'ein', 'phone'] } });
    apiMocks.update.mockResolvedValue({ company: target });
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    const name = await screen.findByRole('textbox', { name: /Client Name/ });
    expect(name.hasAttribute('disabled')).toBe(false);
    expect(screen.getByRole('combobox', { name: 'Pay Frequency' }).hasAttribute('disabled')).toBe(true);
    await user.clear(name);
    await user.type(name, 'Delegated client name');
    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(target.id, {
      name: 'Delegated client name', ein: '', phone: '',
    }));
    expect(screen.queryByRole('button', { name: 'Make a practice copy' })).toBeNull();
  });
  it('lets a manager require client approval and asks for a client name before saving', async () => {
    // The server sends managers the full client edit (ADMIN_EDITABLE_COMPANY_FIELDS).
    const managerFields = ['name', 'ein', 'pay_frequency', 'active', 'address_line1', 'address_line2', 'city', 'state', 'zip', 'phone', 'email',
      'bank_name', 'bank_address', 'check_stock_type', 'next_check_number', 'simple_payroll_register_enabled', 'historical_payroll_enabled',
      'client_payroll_approval_required'];
    const user = userEvent.setup();
    apiMocks.auth = { isAdmin: false, isAccountant: false, isManager: true, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.get.mockResolvedValue({ company: { ...target, editable_fields: managerFields } });
    apiMocks.update.mockResolvedValue({ company: target });
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    const approval = await screen.findByRole('switch', { name: 'Require client approval before payroll commit' });
    expect(approval.hasAttribute('disabled')).toBe(false);
    await user.click(approval);
    const name = screen.getByRole('textbox', { name: /Client Name/ });
    const savedName = (name as HTMLInputElement).value;
    await user.clear(name);
    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    expect(await screen.findByText('Client name is required')).toBeTruthy();
    expect(apiMocks.update).not.toHaveBeenCalled();
    await user.type(name, savedName);
    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(target.id, expect.objectContaining({
      name: savedName, client_payroll_approval_required: true,
    })));
  });

  it('shows the Cornerstone account team panel when editing a client as admin and hides it on create or non-delegated accountant edit', async () => {
    const user = userEvent.setup();
    render(<Clients />);

    // Creating a new client does not render the account team panel yet.
    await user.click(await screen.findByRole('button', { name: 'Add New Client' }));
    expect(screen.queryByTestId('account-team-panel')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));

    // Editing an existing client as admin renders the account team panel for that client.
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    const panel = await screen.findByTestId('account-team-panel');
    expect(panel.getAttribute('data-company-id')).toBe(String(target.id));

    cleanup();
    // Non-delegated accountant cannot administer the client, so the account team panel is hidden.
    apiMocks.auth = { isAdmin: false, isAccountant: true, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.get.mockResolvedValue({ company: { ...target, client_capabilities: [], editable_fields: ['phone'] } });
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    await screen.findByRole('heading', { name: 'Edit Client' });
    expect(screen.queryByTestId('account-team-panel')).toBeNull();
  });

});

describe('Client payroll file formats', () => {
  const details = {
    ...target,
    payroll_file_format_options: [
      { key: 'mosa_revel', label: 'Revel hours + change workbook', portal_submittable: true },
      { key: 'cornerstone_workbook', label: 'Cornerstone payroll workbook', portal_submittable: true },
      { key: 'spike_email', label: 'Spike email', portal_submittable: false },
    ],
    payroll_intake_source_types: ['mosa_revel'],
    payroll_intake_primary_portal_source: 'mosa_revel',
  };

  beforeEach(() => {
    vi.clearAllMocks();
    apiMocks.auth = { isAdmin: true, isAccountant: false, isManager: false, hasCapability: (capability: string) => capability === 'staff_workspace' };
    apiMocks.list.mockResolvedValue({ companies: [target] });
    apiMocks.get.mockResolvedValue({ company: details });
    apiMocks.update.mockResolvedValue({ company: target });
  });

  async function openEditor(): Promise<{ user: ReturnType<typeof userEvent.setup>; formats: ReturnType<typeof within> }> {
    const user = userEvent.setup();
    render(<Clients />);
    await user.click((await screen.findAllByRole('button', { name: 'Edit' }))[0]);
    return { user, formats: within(await screen.findByRole('group', { name: 'Payroll file formats' })) };
  }

  describe('opening an editor', () => {
    const second = { ...target, id: 44, name: 'Other Example Client' };

    function editButton(name: string): HTMLElement {
      return within(screen.getByRole('row', { name: new RegExp(name) })).getByRole('button', { name: 'Edit' });
    }

    beforeEach(() => {
      apiMocks.list.mockResolvedValue({ companies: [target, second] });
    });

    it.each([false, true])('keeps the latest client when the older edit settles last (failed: %s)', async failed => {
      let finishFirst!: () => void;
      let finishSecond!: () => void;
      apiMocks.get.mockImplementationOnce(() => new Promise((resolve, reject) => {
        finishFirst = () => {
          if (failed) reject(new Error('Old edit failed'));
          else resolve({ company: details });
        };
      })).mockImplementationOnce(() => new Promise(resolve => {
        finishSecond = () => resolve({ company: { ...details, ...second } });
      }));
      render(<Clients />);
      await screen.findByRole('row', { name: new RegExp(target.name) });
      fireEvent.click(editButton(target.name));
      fireEvent.click(editButton(second.name));

      await act(async () => finishSecond());
      expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', second.name);
      await act(async () => finishFirst());
      expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', second.name);
      expect(screen.queryByText('Old edit failed')).toBeNull();
    });

    it.each([false, true])('saving drops another edit still loading and starts no new one (refused: %s)', async refused => {
      let finishOther!: () => void;
      let finishSave!: () => void;
      apiMocks.get.mockResolvedValueOnce({ company: details })
        .mockReturnValueOnce(new Promise(resolve => { finishOther = () => resolve({ company: { ...details, ...second } }); }));
      apiMocks.update.mockReturnValueOnce(new Promise((resolve, reject) => {
        finishSave = () => refused ? reject(new Error('Name is taken')) : resolve({ company: target });
      }));
      render(<Clients />);
      await screen.findByRole('row', { name: new RegExp(target.name) });
      fireEvent.click(editButton(target.name));
      await screen.findByRole('heading', { name: 'Edit Client' });
      fireEvent.click(editButton(second.name));
      fireEvent.click(screen.getByRole('button', { name: 'Update Client' }));
      expect(editButton(second.name)).toHaveProperty('disabled', true);

      await act(async () => finishOther());
      expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', target.name);
      await act(async () => finishSave());
      if (refused) {
        expect(screen.getByText('Name is taken')).toBeTruthy();
        expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', target.name);
      } else {
        await waitFor(() => expect(screen.queryByRole('heading', { name: 'Edit Client' })).toBeNull());
      }
      expect(apiMocks.get).toHaveBeenCalledTimes(2);
    });

    it('ignores the cancelled edit and leaves a newer request loading', async () => {
      let finishCancelled!: (result: { company: typeof details }) => void;
      let finishNew!: (result: { company: typeof details }) => void;
      apiMocks.get.mockResolvedValueOnce({ company: details })
        .mockReturnValueOnce(new Promise(resolve => { finishCancelled = resolve; }))
        .mockReturnValueOnce(new Promise(resolve => { finishNew = resolve; }));
      render(<Clients />);
      await screen.findByRole('row', { name: new RegExp(target.name) });
      fireEvent.click(editButton(target.name));
      await screen.findByRole('heading', { name: 'Edit Client' });
      fireEvent.click(editButton(second.name));
      fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
      fireEvent.click(editButton(target.name));

      await act(async () => finishCancelled({ company: { ...details, ...second } }));
      expect(screen.queryByRole('heading', { name: 'Edit Client' })).toBeNull();
      const row = screen.getByRole('row', { name: new RegExp(target.name) });
      expect(within(row).getByRole('button', { name: 'Loading...' })).toHaveProperty('disabled', true);
      await act(async () => finishNew({ company: details }));
      expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', target.name);
    });

    it.each([false, true])('does not open on refresh after the linked client was unavailable (read-only: %s)', async readOnly => {
      const url = window.location.href;
      window.history.replaceState({}, '', `?edit=${target.id}`);
      vi.useFakeTimers();
      try {
        const pending = { ...rehearsal, migration_rehearsal_status: 'pending' };
        apiMocks.list.mockResolvedValueOnce({ companies: readOnly ? [{ ...target, test_workspace_read_only: true }, pending] : [pending] })
          .mockResolvedValue({ companies: [target] });
        render(<Clients />);
        await act(async () => {});
        await act(async () => vi.advanceTimersByTimeAsync(3000));

        expect(editButton(target.name)).toBeTruthy();
        expect(apiMocks.list).toHaveBeenCalledTimes(2);
        expect(apiMocks.get).not.toHaveBeenCalled();
      } finally {
        vi.useRealTimers();
        window.history.replaceState({}, '', url);
      }
    });

    it.each([['the client list', ''], ['a client that can’t be edited', '?edit=45']])('drops a loading edit when the page moves to %s', async (_name, next) => {
      const url = window.location.href;
      let finish!: () => void;
      apiMocks.list.mockResolvedValue({ companies: [target, { ...second, id: 45, test_workspace_read_only: true }] });
      apiMocks.get.mockReturnValueOnce(new Promise(resolve => { finish = () => resolve({ company: details }); }));
      window.history.replaceState({ key: 'edit-link' }, '', `?edit=${target.id}`);
      try {
        const { rerender } = render(<Clients />);
        const row = await screen.findByRole('row', { name: new RegExp(target.name) });
        expect(await within(row).findByRole('button', { name: 'Loading...' })).toBeTruthy();
        window.history.replaceState({ key: 'moved-on' }, '', next || window.location.pathname);
        rerender(<Clients />);
        expect(editButton(target.name)).toHaveProperty('disabled', false);
        await act(async () => finish());
        expect(screen.queryByRole('heading', { name: 'Edit Client' })).toBeNull();
        expect(apiMocks.get).toHaveBeenCalledTimes(1);
      } finally {
        window.history.replaceState({}, '', url);
      }
    });

    it('drops an edit still loading over an open form when the page moves on', async () => {
      const url = window.location.href;
      let finishOther!: () => void;
      apiMocks.get.mockResolvedValueOnce({ company: details })
        .mockReturnValueOnce(new Promise(resolve => { finishOther = () => resolve({ company: { ...details, ...second } }); }));
      try {
        const { rerender } = render(<Clients />);
        await screen.findByRole('row', { name: new RegExp(target.name) });
        fireEvent.click(editButton(target.name));
        await screen.findByRole('heading', { name: 'Edit Client' });
        fireEvent.click(editButton(second.name));
        window.history.replaceState({ key: 'moved-on' }, '', '?view=list');
        rerender(<Clients />);
        await act(async () => finishOther());
        expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', target.name);
        expect(editButton(second.name)).toHaveProperty('disabled', false);
      } finally {
        window.history.replaceState({}, '', url);
      }
    });

    it('opens an edit clicked the moment the list shows', async () => {
      const observer = new MutationObserver(() => {
        if (!screen.queryByRole('row', { name: new RegExp(target.name) })) return;
        observer.disconnect();
        editButton(target.name).click();
      });
      observer.observe(document.body, { childList: true, subtree: true });
      try {
        render(<Clients />);
        expect(await screen.findByRole('textbox', { name: /client name/i })).toHaveProperty('value', target.name);
      } finally {
        observer.disconnect();
      }
    });

    it('keeps the typed form when Back returns to an edit link', async () => {
      const url = window.location.href;
      window.history.replaceState({ key: 'edit-link' }, '', `?edit=${second.id}#payroll-file-formats`);
      window.history.pushState({ key: 'client-list' }, '', url);
      try {
        const { rerender } = render(<Clients />);
        await screen.findByRole('row', { name: new RegExp(target.name) });
        fireEvent.click(editButton(target.name));
        const name = await screen.findByRole('textbox', { name: /client name/i });
        fireEvent.change(name, { target: { value: 'Typed client name' } });

        await act(async () => new Promise<void>(resolve => {
          window.addEventListener('popstate', () => resolve(), { once: true });
          window.history.back();
        }));
        rerender(<Clients />);
        expect(window.location.search).toBe(`?edit=${second.id}`);
        expect(screen.getByRole('textbox', { name: /client name/i })).toHaveProperty('value', 'Typed client name');
        expect(apiMocks.get).toHaveBeenCalledExactlyOnceWith(target.id);
        fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
        expect(screen.queryByRole('heading', { name: 'Edit Client' })).toBeNull();
        expect(apiMocks.get).toHaveBeenCalledTimes(1);
      } finally {
        window.history.replaceState({}, '', url);
      }
    });
  });

  it('focuses a client-upload checkbox from the file formats link when no format is selected', async () => {
    const url = window.location.href;
    window.history.replaceState({}, '', `?edit=${target.id}#payroll-file-formats`);
    apiMocks.get.mockResolvedValue({ company: {
      ...details, payroll_intake_source_types: [], payroll_intake_primary_portal_source: null,
    } });
    try {
      render(<Clients />);
      const option = await screen.findByRole('checkbox', { name: 'Revel hours + change workbook' });
      // The jump follows the form in an effect, a moment later on a busy machine.
      await waitFor(() => expect(document.activeElement).toBe(option));
      expect(option).toHaveProperty('checked', false);
    } finally {
      window.history.replaceState({}, '', url);
    }
  });

  it.each([
    ['name', /client name/i],
    ['ein', /^EIN$/],
    ['address_line1', /^Address Line 1$/],
  ] as const)('focuses the %s field linked from employer details', async (field, label) => {
    const url = window.location.href;
    window.history.replaceState({}, '', `?edit=${target.id}#${field}`);
    apiMocks.get.mockResolvedValue({ company: { ...details, editable_fields: ['name', 'ein', 'address_line1'] } });
    try {
      render(<Clients />);
      const input = await screen.findByRole('textbox', { name: label });
      await waitFor(() => expect(document.activeElement).toBe(input));
    } finally {
      window.history.replaceState({}, '', url);
    }
  });

  it.each(['Cancel', 'Update Client'])('only jumps once after %s and when manually opening another client', async (action) => {
    const url = window.location.href;
    const second = { ...target, id: 44, name: 'Other Example Client' };
    apiMocks.list.mockResolvedValue({ companies: [target, second] });
    apiMocks.get.mockImplementation(async id => ({ company: { ...details, ...(id === second.id ? second : target) } }));
    window.history.replaceState({}, '', `?edit=${target.id}#payroll-file-formats`);
    const scroll = vi.fn();
    const original = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = scroll;
    try {
      const user = userEvent.setup();
      render(<Clients />);
      await screen.findByRole('group', { name: 'Payroll file formats' });
      // The jump follows the form in an effect, a moment later on a busy machine.
      await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('combobox', { name: 'Primary portal format' })));
      expect(scroll).toHaveBeenCalledTimes(1);
      await user.click(screen.getByRole('button', { name: action }));
      await waitFor(() => expect(screen.queryByRole('group', { name: 'Payroll file formats' })).toBeNull());

      for (const client of [second, target]) {
        const row = screen.getByRole('row', { name: new RegExp(client.name) });
        await user.click(within(row).getByRole('button', { name: 'Edit' }));
        await screen.findByRole('group', { name: 'Payroll file formats' });
        expect(document.activeElement).not.toBe(screen.getByRole('combobox', { name: 'Primary portal format' }));
        expect(scroll).toHaveBeenCalledTimes(1);
        await user.click(screen.getByRole('button', { name: 'Cancel' }));
      }
    } finally {
      HTMLElement.prototype.scrollIntoView = original;
      window.history.replaceState({}, '', url);
    }
  });

  it('automatically selects the only remaining portal format when staff replaces Revel', async () => {
    const { user, formats } = await openEditor();
    const primary = formats.getByRole('combobox', { name: 'Primary portal format' });
    expect(primary).toHaveProperty('value', 'mosa_revel');
    await user.click(formats.getByRole('checkbox', { name: 'Cornerstone payroll workbook' }));
    await user.click(formats.getByRole('checkbox', { name: 'Revel hours + change workbook' }));
    await user.click(formats.getByRole('checkbox', { name: /Spike email.*staff only/ }));
    expect(primary).toHaveProperty('value', 'cornerstone_workbook');
    expect(within(primary).queryByRole('option', { name: /Spike email/ })).toBeNull();

    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    expect(apiMocks.update).toHaveBeenCalledWith(target.id, expect.objectContaining({
      payroll_intake_source_types: ['cornerstone_workbook', 'spike_email'],
      payroll_intake_primary_portal_source: 'cornerstone_workbook',
    }));
    await waitFor(() => expect(screen.queryByRole('group', { name: 'Payroll file formats' })).toBeNull());
  });

  it('requires a choice when changed settings have multiple portal formats and no primary', async () => {
    apiMocks.get.mockResolvedValue({ company: {
      ...details,
      payroll_intake_source_types: ['mosa_revel', 'cornerstone_workbook'],
      payroll_intake_primary_portal_source: null,
    } });
    const { user, formats } = await openEditor();
    await user.click(formats.getByRole('checkbox', { name: /Spike email.*staff only/ }));
    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    expect(await screen.findByText('Choose the format clients should see in Pay period files.')).toBeTruthy();
    expect(apiMocks.update).not.toHaveBeenCalled();

    await user.selectOptions(formats.getByRole('combobox', { name: 'Primary portal format' }), 'cornerstone_workbook');
    await user.click(screen.getByRole('button', { name: 'Update Client' }));
    expect(apiMocks.update).toHaveBeenCalledWith(target.id, expect.objectContaining({
      payroll_intake_primary_portal_source: 'cornerstone_workbook',
    }));
  });

  it('omits both format settings when staff keeps the current selection', async () => {
    const { user } = await openEditor();
    await user.type(screen.getByRole('textbox', { name: 'Phone' }), '6715550100');
    await user.click(screen.getByRole('button', { name: 'Update Client' }));

    expect(apiMocks.update).toHaveBeenCalledOnce();
    const payload = apiMocks.update.mock.calls[0][1];
    expect(payload).not.toHaveProperty('payroll_intake_source_types');
    expect(payload).not.toHaveProperty('payroll_intake_primary_portal_source');
  });
});
