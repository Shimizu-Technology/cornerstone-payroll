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

async function openApproval(onSaved = vi.fn()) {
  const user = userEvent.setup();
  if (!taxReturn.review) throw new Error('Needs a review');
  render(<ReviewDialog taxReturn={taxReturn} review={taxReturn.review} action="approve" onSaved={onSaved} onReload={vi.fn()} onClose={vi.fn()} />);
  return user;
}

/** What was sent about the client's email. */
async function skipSent(user: ReturnType<typeof userEvent.setup>) {
  const submit = screen.getByRole('button', { name: 'Approve and move to Ready to Sign' }) as HTMLButtonElement;
  await waitFor(() => expect(submit.disabled).toBe(false));
  await user.click(submit);
  await waitFor(() => expect(api.approveReturn).toHaveBeenCalledTimes(1));
  return api.approveReturn.mock.calls[0][2];
}

describe('What an approval says about the client’s email', () => {
  it('doesn’t say staff skipped an email the practice has on hold', async () => {
    api.previewClientEmail.mockResolvedValue(held);
    const user = await openApproval();
    expect(await screen.findByText(/emails are on hold for this practice/)).toBeTruthy();
    // The server records the real reason before staff's choice.
    expect(await skipSent(user)).toEqual({ skipClientEmail: true, realSkipReason: true });
  });

  it('sends the email unless staff untick it', async () => {
    api.previewClientEmail.mockResolvedValue(sending);
    const user = await openApproval();
    await screen.findByRole('checkbox', { name: /Email the client/ });
    expect(await skipSent(user)).toEqual({});
  });

  it('says staff skipped it when they untick it', async () => {
    api.previewClientEmail.mockResolvedValue(sending);
    const user = await openApproval();
    await user.click(await screen.findByRole('checkbox', { name: /Email the client/ }));
    expect(await skipSent(user)).toEqual({ skipClientEmail: true, realSkipReason: true });
  });

  it('sends nothing when the stage began emailing after the page loaded, and says so', async () => {
    const quiet = { ...taxReturn, review: { ...taxReturn.review, next_stage: { id: 5, name: 'Ready to Sign', notify_client: false } } } as TaxReturnDetail;
    const onSaved = vi.fn();
    const onStagesOld = vi.fn();
    api.approveReturn.mockResolvedValue({ return: quiet, message: null, client_email: { id: 4, status: 'skipped', skip_reason: 'staff_skipped', skip_label: 'Staff chose not to email the client', created_at: version, deliver_after: null } });
    if (!quiet.review) throw new Error('Needs a review');
    render(<ReviewDialog taxReturn={quiet} review={quiet.review} action="approve" onSaved={onSaved} onReload={vi.fn()} onStagesOld={onStagesOld} onClose={vi.fn()} />);
    expect(await skipSent(userEvent.setup())).toEqual({ skipClientEmail: true, realSkipReason: true });
    await waitFor(() => expect(onSaved).toHaveBeenCalledWith(quiet, 'Return approved. This stage emails clients now, and the client wasn’t emailed.'));
    expect(onStagesOld).toHaveBeenCalledTimes(1);
  });
});
