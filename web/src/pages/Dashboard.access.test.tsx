// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { Dashboard } from './Dashboard';

const mocks = vi.hoisted(() => ({ company: {} as Record<string, unknown>, dashboard: vi.fn(), auth: { isAdmin: false, capabilities: [] as string[], organizationId: 1 as number | undefined } }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { organization_id: mocks.auth.organizationId }, isAdmin: mocks.auth.isAdmin, hasCapability: (capability: string) => mocks.auth.capabilities.includes(capability) }) }));
vi.mock('@/hooks/usePortalCounts', () => ({ usePortalCounts: () => null }));
vi.mock('@/services/clientInbox', () => ({ clientInboxApi: { payPeriodReadiness: () => Promise.resolve({ data: [], meta: { lead_days: 5 } }) } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 11, activeCompany: mocks.company }) }));
vi.mock('@/services/api', () => ({
  reportsApi: { dashboard: mocks.dashboard },
  payScheduleSettingsApi: { get: () => Promise.resolve({ pay_schedule_settings: { pay_schedule: null, upcoming_pay_schedule: null } }) },
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ actions }: { actions: React.ReactNode }) => <div>{actions}</div> }));
beforeEach(() => {
  vi.clearAllMocks();
  mocks.auth = { isAdmin: false, capabilities: [], organizationId: 1 };
  mocks.dashboard.mockResolvedValue({ stats: { active_employees: 1, total_employees: 1, current_pay_period: null, recent_payrolls: [] } });
});
afterEach(cleanup);

it.each([
  { test_workspace: true, workspace_can_write: false },
  { test_workspace: true, workspace_can_write: true, test_workspace_expired: true },
  { test_workspace: true, workspace_can_write: true, test_workspace_archived_at: '2026-10-14T00:00:00Z' },
  { test_workspace: true, workspace_can_write: true, test_workspace_sealed_at: '2026-10-14T00:00:00Z' },
])('offers review destinations instead of mutation prompts for %j', async (access) => {
  mocks.company = { id: 11, ...access };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(await screen.findByText('Review preserved payroll records')).toBeTruthy();
  expect(screen.queryByRole('link', { name: 'Add employee' })).toBeNull();
  expect(screen.queryByRole('link', { name: 'Run payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Create the next pay period' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Process payroll' })).toBeNull();
  expect(screen.getByText('Browse employees')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Browse Pay Periods' })).toBeTruthy();
});

it('keeps the ordinary and authorized operator workflow available', async () => {
  mocks.company = { id: 11, test_workspace: true, workspace_can_write: true };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(await screen.findByRole('button', { name: 'Create the next pay period' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Add employee' })).toBeTruthy();
});

it('does not offer processing of a draft after effective access becomes read-only', async () => {
  mocks.company = { id: 11, test_workspace: true, workspace_can_write: false };
  mocks.dashboard.mockResolvedValue({ stats: { active_employees: 1, total_employees: 1, current_pay_period: { id: 12, status: 'draft', start_date: '2026-10-01', end_date: '2026-10-15', pay_date: '2026-10-20', employee_count: 1, total_gross: 100, total_net: 90 }, recent_payrolls: [] } });
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(await screen.findByRole('button', { name: 'Continue' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Process payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Continue pay cycle' })).toBeNull();
});

 it('leads with the selected period and names its next action without draft money', async () => {
  mocks.company = { id: 11, name: 'Synthetic client' };
  mocks.dashboard.mockResolvedValue({ stats: { active_employees: 2, total_employees: 2,
    current_pay_period: { id: 12, period_description: 'Oct 1–15, 2026', pay_date: '2026-10-31', status: 'draft', run_purpose: 'regular', employee_count: 0, total_gross: 0, total_net: 0,
      next_action: 'Review & add hours', blocker: 'Time tracking hours have not been added.' },
    last_regular_payroll: { id: 9, pay_date: '2026-10-15', total_net: 3200, run_purpose: 'regular' },
    last_adjustment_payroll: { id: 10, pay_date: '2026-10-20', total_net: 92.35, run_purpose: 'adjustment' }, recent_payrolls: [] } });
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(await screen.findByRole('heading', { name: 'Oct 1–15, 2026' })).toBeTruthy();
  expect(screen.getByText('Next: Review & add hours')).toBeTruthy();
  expect(screen.getByText('Last regular payroll')).toBeTruthy();
  expect(screen.getByText('Last adjustment payroll')).toBeTruthy();
  expect(screen.getByText('$92.35')).toBeTruthy();
  expect(screen.getByText('Time tracking hours have not been added.')).toBeTruthy();
  expect(screen.queryByText('Gross pay')).toBeNull();
  expect(screen.queryByText('Net pay')).toBeNull();
  expect(screen.queryByText(/fewer handoffs/)).toBeNull();
});

it('does not reserve Recent payrolls on a return visit when the client had none', async () => {
  mocks.company = { id: 11 };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(await screen.findByText('1 total records')).toBeTruthy();
  cleanup();

  mocks.dashboard.mockReturnValue(new Promise(() => {}));
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  expect(screen.getByText('Loading current pay period…')).toBeTruthy();
  expect(screen.queryByText('Loading recent payrolls')).toBeNull();
});

it.each([
  { label: 'a firm admin who can invite', isAdmin: true, capabilities: ['manage_organization'], writable: true, shown: true },
  { label: 'an admin without the invite capability', isAdmin: true, capabilities: [], writable: true, shown: false },
  { label: 'staff who is not an admin', isAdmin: false, capabilities: ['manage_organization'], writable: true, shown: false },
  { label: 'a firm admin on a read-only workspace', isAdmin: true, capabilities: ['manage_organization'], writable: false, shown: false },
])('offers Invite someone only to $label', async ({ isAdmin, capabilities, writable, shown }) => {
  mocks.auth = { isAdmin, capabilities, organizationId: 1 };
  mocks.company = writable ? { id: 11, organization_id: 1, name: 'Harbor Finch Kitchen' } : { id: 11, organization_id: 1, name: 'Harbor Finch Kitchen', test_workspace: true, workspace_can_write: false };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  await screen.findByRole('heading', { name: 'Current pay period' });
  expect(screen.queryByRole('button', { name: 'Invite someone' }) !== null).toBe(shown);
  if (shown) expect(screen.getByRole('heading', { name: 'Who can sign in for Harbor Finch Kitchen' })).toBeTruthy();
});

it.each([
  { label: 'another firm’s client (super admin)', company: { organization_id: 2 }, shown: false },
  { label: 'a test workspace that isn’t a sandbox copy', company: { organization_id: 1, test_workspace: true, test_workspace_purpose: 'migration_rehearsal', workspace_can_write: true }, shown: false },
  { label: 'a sandbox copy', company: { organization_id: 1, test_workspace: true, test_workspace_purpose: 'sandbox', workspace_can_write: true }, shown: true },
  { label: 'a demo', company: { organization_id: 1, demo: true, test_workspace: false }, shown: true },
])('shows Invite someone on $label only when the server would take it', async ({ company, shown }) => {
  mocks.auth = { isAdmin: true, capabilities: ['manage_organization'], organizationId: 1 };
  mocks.company = { id: 11, name: 'Harbor Finch Kitchen', ...company };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  await screen.findByRole('heading', { name: 'Current pay period' });
  expect(screen.queryByRole('button', { name: 'Invite someone' }) !== null).toBe(shown);
});

it.each([
  { approval: true, label: 'Can send files and approve' },
  { approval: false, label: 'Can send files' },
])('names approving on the invite only when the client approves payroll ($approval)', async ({ approval, label }) => {
  mocks.auth = { isAdmin: true, capabilities: ['manage_organization'], organizationId: 1 };
  mocks.company = { id: 11, organization_id: 1, name: 'Harbor Finch Kitchen', client_payroll_approval_required: approval };
  render(<MemoryRouter><Dashboard /></MemoryRouter>);
  (await screen.findByRole('button', { name: 'Invite someone' })).click();
  expect((await screen.findByRole('radio', { name: new RegExp(`^${label}(?! and)`) }))).toBeTruthy();
});
