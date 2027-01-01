// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { EmployeeIntakeSettingsPanel } from './EmployeeIntakeSettingsPanel';

const mocks = vi.hoisted(() => ({ settings: vi.fn(), update: vi.fn(), activeCompany: null as import('@/services/api').CompanyListItem | null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: { id: 4, client_capabilities: ['manage_client_administration'], ...mocks.activeCompany }, activeCompanyId: 4 }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({}) }));
vi.mock('@/services/employee-intake-api', () => ({ employeeIntakeApi: { settings: mocks.settings, updateSettings: mocks.update } }));
const strict = { enabled: false, can_manage: true, expires_at: null, reason: null, enabled_by_name: null };

describe('Company-scoped incomplete entry window', () => {
  afterEach(cleanup);
  beforeEach(() => { vi.restoreAllMocks(); vi.clearAllMocks(); mocks.activeCompany = null; mocks.settings.mockResolvedValue({ data: strict }); mocks.update.mockResolvedValue({ data: strict }); });

  it('requires effective client administration permission even when the global settings response allows management', async () => {
    mocks.activeCompany = { test_workspace: true, workspace_can_write: true, workspace_write_permissions: { manage_client_administration: false } } as unknown as import('@/services/api').CompanyListItem;
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    await screen.findByText('Full employee details required');
    expect(screen.queryByRole('button', { name: 'Allow incomplete entry temporarily' })).toBeNull();
    expect(mocks.update).not.toHaveBeenCalled();
  });
  it('requires a reason and submits an expiring window for the selected company', async () => {
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Allow incomplete entry temporarily' }));
    const enable = await screen.findByRole('button', { name: 'Allow it' });
    expect(enable.hasAttribute('disabled')).toBe(true);
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Employer information pending' } });
    fireEvent.click(enable);
    await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(4, expect.objectContaining({ enabled: true, reason: 'Employer information pending' })));
    expect(mocks.update.mock.calls[0][1]).toMatchObject({ duration_hours: 1 });
    expect(mocks.update.mock.calls[0][1]).not.toHaveProperty('expires_at');
  });

  it.each([1, 4, 24])('submits %s hours without a browser clock-derived expiration', async (hours) => {
    vi.spyOn(Date, 'now').mockReturnValue(new Date('2030-01-01T00:00:00Z').getTime());
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    fireEvent.click(await screen.findByRole('button', { name: 'Allow incomplete entry temporarily' }));
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Employer information pending' } });
    fireEvent.change(screen.getByLabelText('Go back to full details after'), { target: { value: String(hours) } });
    fireEvent.click(screen.getByRole('button', { name: 'Allow it' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(4, { enabled: true, reason: 'Employer information pending', duration_hours: hours }));
  });

  it('fails closed when entry settings cannot be loaded', async () => {
    mocks.settings.mockRejectedValue(new Error('Unavailable'));
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    expect(await screen.findByRole('button', { name: 'Retry entry settings' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Allow it' })).toBeNull();
  });

  it('does not offer the toggle to an operator', async () => {
    mocks.settings.mockResolvedValue({ data: { ...strict, can_manage: false } });
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    await screen.findByText('Full employee details required');
    expect(screen.queryByText('Allow incomplete entry temporarily')).toBeNull();
  });

  it('shows plain-language client requirements text for clients and keeps staff copy for staff', async () => {
    const view = render(<EmployeeIntakeSettingsPanel companyId={4} isClient={true} />);
    expect(await screen.findByText('Each new employee needs a Social Security number, date of birth, and address before your payroll firm can pay them.')).toBeTruthy();
    expect(screen.queryByText(/An administrator or an accountant with Client management/)).toBeNull();

    view.rerender(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    expect(await screen.findByText('An administrator or an accountant with Client management can temporarily allow missing personal details for this client.')).toBeTruthy();
  });

  it('never carries another company’s enabled settings into the new company', async () => {
    let resolve!: (value: { data: typeof strict }) => void;
    mocks.settings.mockImplementation((id: number) => id === 4 ? Promise.resolve({ data: { ...strict, enabled: true, expires_at: new Date(Date.now() + 3_600_000).toISOString() } }) : new Promise((done) => { resolve = done; }));
    const view = render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} />);
    await screen.findByText('Incomplete employee entry is temporarily enabled');
    view.rerender(<EmployeeIntakeSettingsPanel companyId={5} isClient={false} />);
    expect(screen.queryByText('Incomplete employee entry is temporarily enabled')).toBeNull();
    resolve({ data: strict });
    await screen.findByText('Full employee details required');
  });

  it('stays out of the way while the normal rule applies, and always shows a temporary exception', async () => {
    const quiet = render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} quiet />);
    await waitFor(() => expect(mocks.settings).toHaveBeenCalled());
    await waitFor(() => expect(quiet.container.textContent).toBe(''));
    quiet.unmount();
    mocks.settings.mockResolvedValue({ data: { ...strict, enabled: true, expires_at: '2030-01-01T00:00:00Z', reason: 'Waiting on the employer' } });
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} quiet />);
    expect(await screen.findByText('Incomplete employee entry is temporarily enabled')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Require full details again' })).toBeTruthy();
  });

  it('opens ready to fill in when it is chosen from a menu, and can be closed', async () => {
    const onClose = vi.fn();
    render(<EmployeeIntakeSettingsPanel companyId={4} isClient={false} startOpen onClose={onClose} />);
    expect(await screen.findByLabelText('Reason')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Close' }));
    expect(onClose).toHaveBeenCalled();
  });
});
