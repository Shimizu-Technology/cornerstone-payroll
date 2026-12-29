// @vitest-environment jsdom
import { cleanup, render, screen, fireEvent, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { FilingSubmitterCard } from './FilingSubmitterCard';
const mocks = vi.hoisted(() => ({ get: vi.fn(), update: vi.fn() }));
vi.mock('@/services/api', () => ({ filingSubmitterApi: mocks }));
afterEach(cleanup);
beforeEach(() => {
  vi.clearAllMocks();
  mocks.get.mockResolvedValue({ exists: true, profile: {}, missing_fields: [], can_edit: true });
  mocks.update.mockResolvedValue({});
});
it('shows the DRT question and saves an optional TCC', async () => {
  render(<FilingSubmitterCard />);
  expect(await screen.findByText(/Add the transmitter control code/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'View submitter profile' }));
  fireEvent.change(screen.getByLabelText(/Transmitter control code/), { target: { value: 'ABCDE' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save submitter profile' }));
  await waitFor(() => expect(mocks.update).toHaveBeenCalledWith({ tcc: 'ABCDE' }));
});
it('keeps TCC read only for staff', async () => {
  mocks.get.mockResolvedValue({ exists: true, profile: { tcc: 'ABCDE' }, missing_fields: [], can_edit: false });
  render(<FilingSubmitterCard />);
  await screen.findByText('E-file details complete.');
  fireEvent.click(screen.getByRole('button', { name: 'View submitter profile' }));
  expect(screen.queryByLabelText(/Transmitter control code/)).toBeNull();
  expect(screen.getByText(/Transmitter control code.*ABCDE\./)).toBeTruthy();
});

it('treats a whitespace-only TCC as missing', async () => {
  mocks.get.mockResolvedValue({ exists: true, profile: { tcc: '     ' }, missing_fields: [], can_edit: true });
  render(<FilingSubmitterCard />);
  expect(await screen.findByText(/Add the transmitter control code \(TCC\) from DRT to download the final 1099 e-file\./)).toBeTruthy();
});

it('says where the draft 1099 e-file is while the TCC is missing', async () => {
  render(<FilingSubmitterCard />);
  expect(await screen.findByText(/Until then, open a client below and download a draft 1099 e-file in its Print and file step, before its 1099s are marked ready\./)).toBeTruthy();
  expect(screen.queryByText(/Drafts work without it/)).toBeNull();
});

it('tells organization admins in a contained demo company to switch to a live client', async () => {
  mocks.get.mockResolvedValue({
    exists: false,
    profile: {},
    missing_fields: ['ein'],
    can_edit: false,
    contained_company: true,
    can_manage_organization: true,
  });
  render(<FilingSubmitterCard />);
  await screen.findByText(/Not set up yet/);
  fireEvent.click(screen.getByRole('button', { name: 'View submitter profile' }));
  expect(screen.getByText("Switch to a live client company to edit your payroll firm's organization-wide e-file details.")).toBeTruthy();
  expect(screen.queryByText('An organization admin can edit this profile.')).toBeNull();
});
