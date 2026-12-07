// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { KioskPinHelp, KioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import { KioskLockedBanner, KioskPinHelpPanel } from './KioskPinHelpPanel';

// Fictional workers.
const help = (overrides: Partial<KioskPinHelp> = {}): KioskPinHelp => ({
  scope: 'company',
  review_groups_assigned: true,
  module_open: true,
  can_reset: true,
  locked_count: 1,
  workers: [
    { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: '2026-12-07T23:15:00Z' },
    { employee_id: '5', full_name: 'Ana Cruz', worker_code: '1101', locked_until: null },
  ],
  ...overrides,
});

function fakeApi(data: KioskPinHelp): KioskPinHelpApi {
  return {
    getHelp: vi.fn().mockResolvedValue(data),
    unlock: vi.fn(),
    reset: vi.fn(),
  };
}

afterEach(cleanup);

describe('KioskPinHelpPanel', () => {
  it('alerts staff to locked workers and lists each worker with its state', async () => {
    render(<KioskPinHelpPanel helpApi={fakeApi(help())} audience="staff" />);
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('1 worker is locked out of the time clock');
    expect(alert.textContent).toContain('Kai Reyes');
    expect(screen.getByText('Locked until 9:15 AM')).toBeTruthy();
    expect(screen.getByText('Can sign in')).toBeTruthy();
    expect(screen.queryByRole('button', { name: "Unlock Ana Cruz's number" })).toBeNull();
  });

  it('unlocks in place, keeping New PIN where it was', async () => {
    const api = fakeApi(help());
    vi.mocked(api.unlock).mockResolvedValue({ worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null } });
    render(<KioskPinHelpPanel helpApi={api} audience="staff" />);
    const newPin = await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' });
    const row = newPin.closest('li') as HTMLElement;
    const actions = newPin.parentElement as HTMLElement;
    expect(actions.firstElementChild).toBe(newPin);

    fireEvent.click(within(row).getByRole('button', { name: "Unlock Kai Reyes's number" }));
    await waitFor(() => expect(within(row).getByText('Can sign in')).toBeTruthy());
    expect(api.unlock).toHaveBeenCalledWith('7');
    expect(screen.queryByRole('alert')).toBeNull();
    expect(actions.firstElementChild).toBe(newPin);
  });

  it('asks before a reset, then shows the new PIN once', async () => {
    const api = fakeApi(help());
    vi.mocked(api.reset).mockResolvedValue({
      pin: '902451',
      worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null },
    });
    render(<KioskPinHelpPanel helpApi={api} audience="supervisor" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    expect(screen.getByText('Give Kai Reyes a new PIN?')).toBeTruthy();
    expect(api.reset).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Give new PIN' }));
    expect(await screen.findByText('New time clock PIN for Kai Reyes')).toBeTruthy();
    expect(screen.getByText('902 451')).toBeTruthy();
    expect(api.reset).toHaveBeenCalledWith('7');

    fireEvent.click(screen.getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(screen.queryByText('902 451')).toBeNull());
  });

  it('explains an empty supervisor list and a paused clock', async () => {
    render(<KioskPinHelpPanel helpApi={fakeApi(help({ scope: 'review_groups', review_groups_assigned: false, locked_count: 0, workers: [] }))} audience="supervisor" />);
    expect(await screen.findByText(/aren't a reviewer on any review group/)).toBeTruthy();
    cleanup();

    render(<KioskPinHelpPanel helpApi={fakeApi(help({ module_open: false, can_reset: false }))} audience="staff" />);
    expect(await screen.findByText(/phone clock is paused/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Give Kai Reyes a new PIN' })).toBeNull();
    expect(screen.getByRole('button', { name: "Unlock Kai Reyes's number" })).toBeTruthy();
  });

  it('renders nothing when the phone clock is off for the company', async () => {
    const api = fakeApi(help());
    vi.mocked(api.getHelp).mockRejectedValue(new ApiError('Phone clock is switched off', 404));
    const { container } = render(<KioskPinHelpPanel helpApi={api} audience="staff" />);
    await waitFor(() => expect(api.getHelp).toHaveBeenCalled());
    await waitFor(() => expect(container.textContent).toBe(''));
  });
});

describe('KioskLockedBanner', () => {
  it('names the locked worker and links to PIN help, and is silent otherwise', async () => {
    render(<MemoryRouter><KioskLockedBanner helpApi={fakeApi(help())} to="/supervisor/kiosk-pins" /></MemoryRouter>);
    expect(await screen.findByText('Kai Reyes is locked out of the time clock.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Help them sign in' }).getAttribute('href')).toBe('/supervisor/kiosk-pins');
    cleanup();

    const { container } = render(
      <MemoryRouter><KioskLockedBanner helpApi={fakeApi(help({ locked_count: 0, workers: [] }))} to="/supervisor/kiosk-pins" /></MemoryRouter>,
    );
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(container.textContent).toBe('');
  });
});
