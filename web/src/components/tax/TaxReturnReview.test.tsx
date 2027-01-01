// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { TaxReturnDetail } from '@/services/tax-practice';
import { ReviewDialog } from './TaxReturnReview';

const api = vi.hoisted(() => ({ previewClientEmail: vi.fn(), approveReturn: vi.fn(), sendReturnBack: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: api }));

// Everyone here is fictional.
const version = '2026-12-02T00:00:00.000000Z';
const taxReturn = {
  id: 71, return_type: 'individual', filing_status: null, filed_at: null,
  assigned_to: { id: 10, name: 'Example Preparer' }, reviewed_by: { id: 3, name: 'Example Reviewer' },
  review: {
    expected_updated_at: version, approved_by: null, approved_at: null, before_rule: false, in_review: true,
    can_approve: true, can_send_back: true, next_stage: { id: 5, name: 'Ready to Sign', notify_client: true },
  },
} as unknown as TaxReturnDetail;
const held = { will_email: false, subject: null, skip_reason: 'email_on_hold', skip_label: 'Client emails are on hold for this practice', hold_minutes: null };
const sending = { will_email: true, subject: 'Your return is ready to sign', skip_reason: null, skip_label: null, hold_minutes: 5 };

beforeEach(() => {
  vi.resetAllMocks();
  api.approveReturn.mockResolvedValue({ return: taxReturn });
});
afterEach(cleanup);

async function openApproval() {
  const user = userEvent.setup();
  if (!taxReturn.review) throw new Error('Needs a review');
  render(<ReviewDialog taxReturn={taxReturn} review={taxReturn.review} action="approve" onSaved={vi.fn()} onReload={vi.fn()} onClose={vi.fn()} />);
  return user;
}

async function skipSent(user: ReturnType<typeof userEvent.setup>) {
  const submit = screen.getByRole('button', { name: 'Approve and move to Ready to Sign' }) as HTMLButtonElement;
  await waitFor(() => expect(submit.disabled).toBe(false));
  await user.click(submit);
  await waitFor(() => expect(api.approveReturn).toHaveBeenCalledTimes(1));
  return api.approveReturn.mock.calls[0][1].skip_client_email;
}

describe('What an approval says about the client’s email', () => {
  it('doesn’t say staff skipped an email the practice has on hold', async () => {
    api.previewClientEmail.mockResolvedValue(held);
    const user = await openApproval();
    expect(await screen.findByText(/emails are on hold for this practice/)).toBeTruthy();
    expect(await skipSent(user)).toBe(false);
  });

  it('sends the email unless staff untick it', async () => {
    api.previewClientEmail.mockResolvedValue(sending);
    const user = await openApproval();
    await screen.findByRole('checkbox', { name: /Email the client/ });
    expect(await skipSent(user)).toBe(false);
  });

  it('says staff skipped it when they untick it', async () => {
    api.previewClientEmail.mockResolvedValue(sending);
    const user = await openApproval();
    await user.click(await screen.findByRole('checkbox', { name: /Email the client/ }));
    expect(await skipSent(user)).toBe(true);
  });
});
