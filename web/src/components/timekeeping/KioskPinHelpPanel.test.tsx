// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { KioskPinHelp, KioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { KioskLockedBanner, KioskPinHelpPanel } from './KioskPinHelpPanel';

// Fictional workers.
const help = (overrides: Partial<KioskPinHelp> = {}): KioskPinHelp => ({
  scope: 'company',
  review_groups_assigned: true,
  module_open: true,
  can_reset: true,
  identification_mode: 'worker_code_and_pin',
  kiosk_pauses: { company_paused: false, paused_device_count: 0, requires_manager: false },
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
  it('reports an unlock failure and a successful unlock as toasts for a time supervisor', async () => {
    const api = fakeApi(help());
    vi.mocked(api.unlock)
      .mockRejectedValueOnce(new ApiError('The server is busy. Try again.', 503))
      .mockResolvedValueOnce({ worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null } });
    render(<FeedbackProvider><KioskPinHelpPanel helpApi={api} audience="supervisor" /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: "Unlock Kai Reyes's number" }));
    await waitFor(() => expect(document.querySelector('[data-feedback-portal] [role="alert"]')?.textContent).toContain('The server is busy. Try again.'));
    fireEvent.click(await screen.findByRole('button', { name: "Unlock Kai Reyes's number" }));
    await waitFor(() => expect(document.querySelector('[data-feedback-portal] [role="status"]')?.textContent).toContain("Kai Reyes's number is unlocked."));
  });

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
    // Unlock on the left, New PIN on the right, both full-size touch targets.
    expect(actions.lastElementChild).toBe(newPin);
    expect(within(row).getByRole('button', { name: "Unlock Kai Reyes's number" })).toBe(actions.firstElementChild);
    expect(newPin.className).toContain('min-h-11');

    fireEvent.click(within(row).getByRole('button', { name: "Unlock Kai Reyes's number" }));
    await waitFor(() => expect(within(row).getByText('Can sign in')).toBeTruthy());
    expect(api.unlock).toHaveBeenCalledWith('7');
    expect(screen.queryByRole('alert')).toBeNull();
    expect(actions.lastElementChild).toBe(newPin);
    expect(actions.children).toHaveLength(1);
  });

  it('asks before a reset, then shows the new PIN once', async () => {
    const api = fakeApi(help());
    vi.mocked(api.reset).mockResolvedValue({
      pin: '902451',
      worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null },
    });
    render(<KioskPinHelpPanel helpApi={api} audience="supervisor" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    expect(screen.getByText('Choose a time clock PIN for Kai Reyes')).toBeTruthy();
    expect(api.reset).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    expect(await screen.findByText('New time clock PIN for Kai Reyes')).toBeTruthy();
    expect(screen.getByText('902 451')).toBeTruthy();
    expect(api.reset).toHaveBeenCalledWith('7', { mode: 'generate' });

    fireEvent.click(screen.getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(screen.queryByText('902 451')).toBeNull());
  });

  it('clears an earlier failure when a reset issues a PIN, and never toasts the PIN', async () => {
    const api = fakeApi(help());
    vi.mocked(api.unlock).mockRejectedValueOnce(new ApiError('The server is busy. Try again.', 503));
    vi.mocked(api.reset).mockResolvedValue({
      pin: '902451',
      worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null },
    });
    render(<FeedbackProvider><KioskPinHelpPanel helpApi={api} audience="supervisor" /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: "Unlock Kai Reyes's number" }));
    await waitFor(() => expect(document.querySelector('[data-feedback-portal] [role="alert"]')?.textContent).toContain('The server is busy. Try again.'));

    fireEvent.click(screen.getByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    expect(await screen.findByText('902 451')).toBeTruthy();
    await waitFor(() => expect(document.querySelector('[data-feedback-portal] [role="alert"]')).toBeNull());
    expect(document.querySelector('[data-feedback-portal]')?.textContent).not.toContain('902');
  });

  it('says a worker can now set their own PIN when the reset asks them to', async () => {
    const api = fakeApi(help());
    vi.mocked(api.reset).mockResolvedValue({
      pin: null,
      mode: 'worker_self_set',
      worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null, pin_self_set_pending: true },
    });
    render(<FeedbackProvider><KioskPinHelpPanel helpApi={api} audience="staff" /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    fireEvent.click(screen.getByRole('radio', { name: 'Let them set it in the app' }));
    fireEvent.click(screen.getByRole('button', { name: 'Ask worker to set PIN' }));
    await waitFor(() => expect(document.querySelector('[data-feedback-portal] [role="status"]')?.textContent).toContain('Kai Reyes can now set their PIN in the employee app.'));
    expect(screen.queryByText('New time clock PIN for Kai Reyes')).toBeNull();
    expect(document.querySelector('[data-feedback-portal]')?.textContent).not.toContain('has a new PIN');
  });

  it('offers a contractor no "Let them set it in the app" choice and starts on a typed PIN, like their Time clock card', async () => {
    const api = fakeApi(help({
      identification_mode: 'pin_only',
      workers: [
        { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: '2026-12-07T23:15:00Z', contractor: true },
        { employee_id: '5', full_name: 'Ana Cruz', worker_code: '1101', locked_until: null, contractor: false },
      ],
    }));
    render(<FeedbackProvider><KioskPinHelpPanel helpApi={api} audience="staff" /></FeedbackProvider>);
    fireEvent.click(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    let dialog = within(screen.getByRole('dialog'));
    expect(dialog.queryByRole('radio', { name: 'Let them set it in the app' })).toBeNull();
    expect((dialog.getByRole('radio', { name: "I'll type one" }) as HTMLInputElement).checked).toBe(true);
    expect(dialog.getByRole('radio', { name: 'Generate one' })).toBeTruthy();
    expect(dialog.getAllByRole('radio')).toHaveLength(2);
    fireEvent.click(dialog.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    // An employee keeps all three choices, with Generate one as before.
    fireEvent.click(screen.getByRole('button', { name: 'Give Ana Cruz a new PIN' }));
    dialog = within(screen.getByRole('dialog'));
    expect(dialog.getByRole('radio', { name: 'Let them set it in the app' })).toBeTruthy();
    expect((dialog.getByRole('radio', { name: 'Generate one' }) as HTMLInputElement).checked).toBe(true);
    expect(dialog.getAllByRole('radio')).toHaveLength(3);
  });

  it('keeps the one-time PIN open on Escape and backdrop click until Done', async () => {
    const api = fakeApi(help());
    vi.mocked(api.reset).mockResolvedValue({
      pin: '902451',
      worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null },
    });
    render(<KioskPinHelpPanel helpApi={api} audience="staff" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Give Kai Reyes a new PIN' }));
    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    expect(await screen.findByText('902 451')).toBeTruthy();

    fireEvent.keyDown(document, { key: 'Escape' });
    fireEvent.click(screen.getByRole('dialog').parentElement as HTMLElement);
    expect(screen.getByText('902 451')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(screen.queryByText('902 451')).toBeNull());
  });

  it('gives a new PIN in PIN-only mode without a worker number, for staff and supervisors', async () => {
    const pinOnly = help({ identification_mode: 'pin_only', locked_count: 0, workers: [help().workers[1]] });
    for (const audience of ['staff', 'supervisor'] as const) {
      const api = fakeApi(pinOnly);
      vi.mocked(api.reset).mockResolvedValue({
        pin: '902451',
        worker: { employee_id: '5', full_name: 'Ana Cruz', worker_code: '1101', locked_until: null },
      });
      render(<KioskPinHelpPanel helpApi={api} audience={audience} />);
      expect(await screen.findByRole('button', { name: 'Give Ana Cruz a new PIN' })).toBeTruthy();
      expect(screen.queryByText(/Site kiosks/)).toBeNull();
      expect(screen.queryByText(/Number/)).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Give Ana Cruz a new PIN' }));
      fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
      expect(await screen.findByText('902 451')).toBeTruthy();
      expect(screen.queryByText(/Worker number/)).toBeNull();
      expect(screen.getByText(/They type just this PIN at the time clock/)).toBeTruthy();
      fireEvent.click(screen.getByRole('button', { name: 'Done' }));
      cleanup();
    }
  });

  it('alerts to a paused time clock in PIN-only mode, naming who unlocks one that needs a manager', async () => {
    const paused = (requiresManager: boolean) => help({
      identification_mode: 'pin_only', locked_count: 0, workers: [help().workers[1]],
      kiosk_pauses: { company_paused: false, paused_device_count: 1, requires_manager: requiresManager },
    });
    render(<KioskPinHelpPanel helpApi={fakeApi(paused(false))} audience="staff" />);
    expect((await screen.findByRole('alert')).textContent).toContain('A time clock is paused after too many wrong PINs. It reopens by itself');
    cleanup();

    render(<KioskPinHelpPanel helpApi={fakeApi(paused(true))} audience="supervisor" />);
    expect((await screen.findByRole('alert')).textContent).toContain('Payroll administrator unlocks it. Tell your administrator.');
    cleanup();

    render(<KioskPinHelpPanel helpApi={fakeApi(paused(true))} audience="staff" />);
    expect((await screen.findByRole('alert')).textContent).toContain('until Payroll unlocks the time clock');
  });

  it('reloads when refreshKey changes', async () => {
    const api = fakeApi(help());
    const { rerender } = render(<KioskPinHelpPanel helpApi={api} audience="staff" refreshKey={0} />);
    await screen.findByText('Kai Reyes');
    rerender(<KioskPinHelpPanel helpApi={api} audience="staff" refreshKey={1} />);
    await waitFor(() => expect(api.getHelp).toHaveBeenCalledTimes(2));
  });

  it('ignores a slow load that finishes after an unlock', async () => {
    const api = fakeApi(help());
    let finishSecond!: (value: KioskPinHelp) => void;
    vi.mocked(api.getHelp)
      .mockResolvedValueOnce(help())
      .mockImplementationOnce(() => new Promise<KioskPinHelp>((resolve) => { finishSecond = resolve; }));
    vi.mocked(api.unlock).mockResolvedValue({ worker: { employee_id: '7', full_name: 'Kai Reyes', worker_code: '1103', locked_until: null } });
    const { rerender } = render(<KioskPinHelpPanel helpApi={api} audience="staff" refreshKey={0} />);
    const unlockButton = await screen.findByRole('button', { name: "Unlock Kai Reyes's number" });
    rerender(<KioskPinHelpPanel helpApi={api} audience="staff" refreshKey={1} />);
    await waitFor(() => expect(api.getHelp).toHaveBeenCalledTimes(2));

    fireEvent.click(unlockButton);
    await waitFor(() => expect(screen.queryByRole('button', { name: "Unlock Kai Reyes's number" })).toBeNull());
    finishSecond(help());
    await Promise.resolve();
    expect(screen.queryByRole('button', { name: "Unlock Kai Reyes's number" })).toBeNull();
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
  it('warns about a paused time clock even with no worker locks (PIN only)', async () => {
    render(
      <MemoryRouter>
        <KioskLockedBanner
          helpApi={fakeApi(help({ identification_mode: 'pin_only', locked_count: 0, workers: [], kiosk_pauses: { company_paused: false, paused_device_count: 2, requires_manager: false } }))}
          to="/supervisor/kiosk-pins"
        />
      </MemoryRouter>,
    );
    expect(await screen.findByText('A time clock is paused after too many wrong PINs.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Help them sign in' })).toBeTruthy();
  });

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
