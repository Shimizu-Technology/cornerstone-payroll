// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { lookupPhoneNumber } from '@/services/two-step-reset';
import type { User } from '@/types';
import { PhoneNumberLookupCard } from './PhoneNumberLookupCard';

vi.mock('@/services/two-step-reset', () => ({ lookupPhoneNumber: vi.fn() }));

const sampleUser: User = {
  id: 25,
  email: 'client@example.test',
  name: 'Client User',
  role: 'client',
  active: true,
  can_reset_two_step: true,
  created_at: '2026-12-01T00:00:00Z',
  updated_at: '2026-12-01T00:00:00Z',
};

describe('PhoneNumberLookupCard', () => {
  beforeEach(() => {
    vi.resetAllMocks();
  });
  afterEach(() => { cleanup(); window.history.replaceState(null, '', '/'); });

  it.each([ true, false ])('opens and takes focus only when someone came for sign-in help (%s)', (asked) => {
    window.history.replaceState(null, '', asked ? '/settings/users#sign-in-help' : '/settings/users');
    render(<PhoneNumberLookupCard users={[sampleUser]} onResetTwoStep={vi.fn()} />);
    const summary = screen.getByText('Find which login holds a phone number').closest('summary')!;
    expect(summary.closest('details')?.open).toBe(asked);
    expect(document.activeElement === summary).toBe(asked);
  });

  it('finds the login holding a phone number and opens Reset two-step sign-in directly', async () => {
    const user = userEvent.setup();
    const onReset = vi.fn();
    vi.mocked(lookupPhoneNumber).mockResolvedValueOnce({
      data: {
        phone_number: '+16715550108',
        matches: [{
          in_payroll: true,
          outside_scope: false,
          id: 25,
          name: 'Client User',
          email: 'client@example.test',
          role: 'client',
          active: true,
          can_reset_two_step: true,
          reserved_for_second_factor: false,
        }],
      },
    });

    render(<PhoneNumberLookupCard users={[sampleUser]} onResetTwoStep={onReset} />);
    await user.click(screen.getByText('Find which login holds a phone number'));
    await user.type(screen.getByLabelText('Phone number'), '671-555-0108');
    await user.click(screen.getByRole('button', { name: 'Find login' }));

    expect(lookupPhoneNumber).toHaveBeenCalledWith('671-555-0108');
    expect(await screen.findByText(/Client User/)).toBeTruthy();
    expect(screen.getByText(/Text codes off, phone still attached/)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Reset two-step sign-in' }));
    expect(onReset).toHaveBeenCalledWith(sampleUser);
  });

  it('shows neutral outside-scope notice without leaking account identity', async () => {
    const user = userEvent.setup();
    vi.mocked(lookupPhoneNumber).mockResolvedValueOnce({
      data: {
        phone_number: '+16715550199',
        matches: [{ in_payroll: false, outside_scope: true }],
      },
    });

    render(<PhoneNumberLookupCard users={[]} onResetTwoStep={vi.fn()} />);
    await user.click(screen.getByText('Find which login holds a phone number'));
    await user.type(screen.getByLabelText('Phone number'), '671-555-0199');
    await user.click(screen.getByRole('button', { name: 'Find login' }));

    expect(await screen.findByText(/Used by another sign-in outside the users you manage/)).toBeTruthy();
  });
});
