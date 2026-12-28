// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { QuickPrinterSetup } from './QuickPrinterSetup';
import { saveQuickPrinter } from './saveQuickPrinter';

const mocks = vi.hoisted(() => ({ create: vi.fn(), list: vi.fn() }));
vi.mock('@/services/api', () => ({ printerProfilesApi: mocks }));
const authMocks = vi.hoisted(() => ({ capabilities: null as Set<string> | null }));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => (authMocks.capabilities ? { hasCapability: (capability: string) => authMocks.capabilities!.has(capability) } : null),
}));

const saved = {
  id: 31, organization_id: 2, name: 'Office printer (bottom check)', description: null, notes: null,
  check_stock_type: 'bottom_check' as const, check_offset_x: 0, check_offset_y: 0, check_layout_config: {},
  lock_version: 0,
};

function apiError(message: string, status: number): Error {
  return Object.assign(new Error(message), { status });
}

beforeEach(() => {
  mocks.create.mockReset();
  mocks.list.mockReset();
  authMocks.capabilities = new Set(['create_printer_profiles', 'use_printer_profiles']);
});
afterEach(cleanup);

it.each([
  ['bottom_check', 'Office printer (bottom check)'],
  ['top_check', 'Office printer (top check)'],
  ['first_hawaiian_4up', 'Office printer (First Hawaiian 4-up)'],
] as const)('names the paper in the default for %s, since printer names are shared across papers', (stockType, name) => {
  render(<QuickPrinterSetup stockType={stockType} onCreated={vi.fn()} />);
  expect((screen.getByLabelText('Printer name') as HTMLInputElement).value).toBe(name);
});

it('sets up a printer with standard alignment and hands it back once', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockResolvedValue({ printer_profile: saved });
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  expect((screen.getByLabelText('Printer name') as HTMLInputElement).value).toBe('Office printer (bottom check)');
  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));

  await waitFor(() => expect(onCreated).toHaveBeenCalledWith(saved));
  expect(onCreated).toHaveBeenCalledTimes(1);
  expect(mocks.create).toHaveBeenCalledWith({
    name: 'Office printer (bottom check)', check_stock_type: 'bottom_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {},
  });
});

it('says plainly when the name is taken, and saves nothing', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockRejectedValue(apiError('Name has already been taken', 422));
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  expect((await screen.findByRole('alert')).textContent).toBe('A printer called “Office printer (bottom check)” already exists. Give this one another name.');
  expect(onCreated).not.toHaveBeenCalled();
  expect(mocks.list).toHaveBeenCalledOnce();
});

it('uses a matching printer already saved under the same name', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockRejectedValue(apiError('Name has already been taken', 422));
  mocks.list.mockResolvedValue({ printer_profiles: [saved] });
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  await waitFor(() => expect(onCreated).toHaveBeenCalledWith(saved));
  expect(mocks.create).toHaveBeenCalledOnce();
});

it('asks for a name rather than sending an empty one', async () => {
  const user = userEvent.setup();
  render(<QuickPrinterSetup stockType="top_check" onCreated={vi.fn()} />);
  await user.clear(screen.getByLabelText('Printer name'));
  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  expect(screen.getByRole('alert').textContent).toBe('Give the printer a name.');
  expect(mocks.create).not.toHaveBeenCalled();
});

it('with no answer, uses the printer if it was saved, and never sends the save twice', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockRejectedValue(apiError('Network error', 0));
  mocks.list.mockResolvedValue({ printer_profiles: [saved], selections: [], active_printer_profile_id: null });
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  await waitFor(() => expect(onCreated).toHaveBeenCalledWith(saved));
  expect(mocks.create).toHaveBeenCalledTimes(1);
});

it('with no answer and nothing saved yet, says the save may still finish and never sends it twice', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockRejectedValue(apiError('Server error', 504));
  mocks.list.mockResolvedValue({ printer_profiles: [], selections: [], active_printer_profile_id: null });
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  const message = (await screen.findByRole('alert')).textContent;
  expect(message).toContain('it may still finish saving');
  expect(message).toContain('close Print checks and open it again');
  expect(mocks.create).toHaveBeenCalledTimes(1);
  expect(onCreated).not.toHaveBeenCalled();
});

it('with no answer, never takes a same-named printer with other alignment as this one', async () => {
  const user = userEvent.setup();
  const onCreated = vi.fn();
  mocks.create.mockRejectedValue(apiError('Network error', 0));
  mocks.list.mockResolvedValue({ printer_profiles: [{ ...saved, check_offset_x: 0.125 }], selections: [], active_printer_profile_id: null });
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={onCreated} />);

  await user.click(screen.getByRole('button', { name: 'Set up this printer' }));
  expect((await screen.findByRole('alert')).textContent).toContain('already exists. Give this one another name');
  expect(onCreated).not.toHaveBeenCalled();
});

it('offers no setup to someone who cannot add printers, and points them to who can', () => {
  authMocks.capabilities = new Set(['use_printer_profiles']);
  render(<QuickPrinterSetup stockType="bottom_check" onCreated={vi.fn()} />);
  expect(screen.queryByRole('button', { name: 'Set up this printer' })).toBeNull();
  expect(screen.getByText(/Ask someone who sets up printers/)).toBeTruthy();
});

it('waits while the print window is busy', () => {
  render(<QuickPrinterSetup stockType="bottom_check" disabled onCreated={vi.fn()} />);
  expect((screen.getByRole('button', { name: 'Set up this printer' }) as HTMLButtonElement).disabled).toBe(true);
});

it('stops waiting when neither the save nor the check gets an answer, and says it is unsure', async () => {
  vi.useFakeTimers();
  try {
    mocks.create.mockReturnValue(new Promise(() => undefined));
    mocks.list.mockReturnValue(new Promise(() => undefined));
    const outcome = saveQuickPrinter('bottom_check', 'Office printer (bottom check)').catch((err: Error) => err.message);
    await vi.advanceTimersByTimeAsync(40_000);
    expect(await outcome).toContain("couldn't check your printers");
    expect(mocks.create).toHaveBeenCalledTimes(1);
  } finally {
    vi.useRealTimers();
  }
});

it('says a slow save may still finish, rather than that nothing was saved', async () => {
  vi.useFakeTimers();
  try {
    mocks.create.mockReturnValue(new Promise(() => undefined));
    mocks.list.mockResolvedValue({ printer_profiles: [], selections: [], active_printer_profile_id: null });
    const outcome = saveQuickPrinter('bottom_check', 'Office printer (bottom check)').catch((err: Error) => err.message);
    await vi.advanceTimersByTimeAsync(20_000);
    const message = await outcome;
    expect(message).toContain('it may still finish saving');
  } finally {
    vi.useRealTimers();
  }
});
