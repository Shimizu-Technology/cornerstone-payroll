// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { ClientSetupChecklist } from './ClientSetupChecklist';

const mocks = vi.hoisted(() => ({
  get: vi.fn(),
  canConfigure: true,
  company: { id: 44, name: 'Synthetic Bakery', workspace_can_write: true } as Record<string, unknown>,
}));
vi.mock('@/services/api', () => ({ payScheduleSettingsApi: { get: mocks.get } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: mocks.company, activeCompanyId: 44 }) }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => mocks.canConfigure }));

const confirmed = { confirmation_status: 'confirmed', period_rule: 'biweekly', pay_date_rule: 'days_after_period_end' };
const settings = (pay_schedule: unknown, upcoming_pay_schedule: unknown = null) => ({
  pay_schedule_settings: { pay_schedule, upcoming_pay_schedule },
});

const renderChecklist = (props: Partial<Parameters<typeof ClientSetupChecklist>[0]> = {}) => render(
  <MemoryRouter>
    <ClientSetupChecklist companyId={44} companyName="Synthetic Bakery" employeeCount={0} hasPayroll={false} {...props} />
  </MemoryRouter>,
);

describe('ClientSetupChecklist', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.canConfigure = true;
    mocks.company = { id: 44, name: 'Synthetic Bakery', workspace_can_write: true };
  });
  afterEach(cleanup);

  it('lists paydays as still to do for a client saved with “I don’t know yet”', async () => {
    mocks.get.mockResolvedValue(settings(null));
    renderChecklist();
    expect(await screen.findByRole('heading', { name: 'Finish setting up Synthetic Bakery' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Set up paydays' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Add an employee' })).toBeTruthy();
    expect(screen.getAllByText('Still to do')).toHaveLength(2);
  });

  it('marks paydays done when a schedule starting later was set in the New client form', async () => {
    mocks.get.mockResolvedValue(settings(null, confirmed));
    renderChecklist();
    expect(await screen.findByText('Done')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Set up paydays' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Add an employee' })).toBeTruthy();
  });

  it('counts a confirmed schedule with hand-set dates (monthly, 2nd and 4th Friday) as done', async () => {
    mocks.get.mockResolvedValue(settings({ ...confirmed, period_rule: 'manual', pay_date_rule: 'manual', frequency: 'monthly' }));
    renderChecklist();
    expect(await screen.findByText('Done')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Set up paydays' })).toBeNull();
  });

  it('treats an unconfirmed schedule as paydays still to do', async () => {
    mocks.get.mockResolvedValue(settings(null, { ...confirmed, confirmation_status: 'draft' }));
    renderChecklist({ employeeCount: 3 });
    expect(await screen.findByRole('link', { name: 'Set up paydays' })).toBeTruthy();
  });

  it('shows who does each step to someone who cannot do it, with no link', async () => {
    mocks.canConfigure = false;
    mocks.company = { id: 44, name: 'Synthetic Bakery', workspace_can_write: false };
    mocks.get.mockResolvedValue(settings(null));
    renderChecklist();
    expect(await screen.findByText('A firm owner, admin or manager sets these on Pay schedule.')).toBeTruthy();
    expect(screen.getByText(/someone with write access adds employees/)).toBeTruthy();
    expect(screen.queryByRole('link')).toBeNull();
    expect(screen.getAllByText('Still to do')).toHaveLength(2);
  });

  it('hides itself when everything is done or a payroll already ran', async () => {
    mocks.get.mockResolvedValue(settings(confirmed));
    const { container } = renderChecklist({ employeeCount: 2 });
    await vi.waitFor(() => expect(mocks.get).toHaveBeenCalled());
    await Promise.resolve();
    expect(container.textContent).toBe('');
    cleanup();
    vi.clearAllMocks();
    renderChecklist({ hasPayroll: true });
    expect(mocks.get).not.toHaveBeenCalled();
  });
});
