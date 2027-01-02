// @vitest-environment jsdom

import { act, cleanup, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PayPeriod, PayrollReviewPackage } from '@/types';
import { useClientApprovalWatch, waitingOnClientAnswer } from './useClientApprovalWatch';

const clientReview = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ payPeriodsApi: { clientReview } }));

const sent = { id: 9, revision: 1, status: 'pending', published_at: '2027-01-09T01:00:00Z', change_request_open: false } as PayrollReviewPackage;
const asked = { ...sent, status: 'changes_requested', change_request_open: true } as PayrollReviewPackage;
const approved = { ...sent, status: 'approved' } as PayrollReviewPackage;
const payday = (review: PayrollReviewPackage | null, extra: Partial<PayPeriod> = {}) =>
  ({ id: 12, company_id: 7, status: 'approved', client_payroll_approval_required: true, payroll_review: review, ...extra }) as PayPeriod;

// What the page shows after the reload.
const loads = (review: PayrollReviewPackage | null) => reload.mockImplementation(async () => payday(review));
const reload = vi.fn(async (): Promise<PayPeriod | null> => null);
const onAnswer = vi.fn();
const render = (payPeriod: PayPeriod | null, paused = false) => renderHook(
  (props: { payPeriod: PayPeriod | null; paused: boolean }) => useClientApprovalWatch({ ...props, companyId: 7, enabled: true, reload, onAnswer }),
  { initialProps: { payPeriod, paused } },
);
const tenSeconds = () => act(async () => { await vi.advanceTimersByTimeAsync(10_000); });

beforeEach(() => { vi.useFakeTimers(); });
afterEach(() => { cleanup(); vi.useRealTimers(); vi.clearAllMocks(); reload.mockReset(); });

describe('useClientApprovalWatch', () => {
  it('waits only on a payday the client can still answer', () => {
    expect(waitingOnClientAnswer(payday(sent))).toBe(true);
    expect(waitingOnClientAnswer(payday(asked))).toBe(true);
    for (const settled of [payday(approved), payday(null), payday({ ...sent, published_at: null }), null,
      payday(sent, { status: 'committed' }), payday(sent, { client_payroll_approval_required: false }), payday(sent, { correction_status: 'voided' })]) {
      expect(waitingOnClientAnswer(settled)).toBe(false);
    }
  });

  it('leaves the page alone until the client answers, then reloads once and says so', async () => {
    clientReview.mockResolvedValue({ payroll_review: sent });
    const { rerender } = render(payday(sent));
    await tenSeconds();
    expect(clientReview).toHaveBeenCalledWith(12, 7);
    expect(reload).not.toHaveBeenCalled();

    clientReview.mockResolvedValue({ payroll_review: approved });
    loads(approved);
    await tenSeconds();
    expect(reload).toHaveBeenCalledTimes(1);
    expect(onAnswer).toHaveBeenCalledWith(approved);

    rerender({ payPeriod: payday(approved), paused: false });
    const asks = clientReview.mock.calls.length;
    await tenSeconds();
    expect(clientReview).toHaveBeenCalledTimes(asks);
  });

  it.each([['asks for changes', sent, asked], ['takes the request back', asked, sent]])('notices when the client %s', async (_what, before, after) => {
    clientReview.mockResolvedValue({ payroll_review: after });
    loads(after);
    render(payday(before));
    await tenSeconds();
    expect(onAnswer).toHaveBeenCalledWith(after);
  });

  it('reloads without an announcement when the payroll sent to the client is gone', async () => {
    clientReview.mockResolvedValue({ payroll_review: null });
    loads(null);
    render(payday(sent));
    await tenSeconds();
    expect(reload).toHaveBeenCalledTimes(1);
    expect(onAnswer).not.toHaveBeenCalled();
  });

  it('says what the page shows when the client answers again during the reload', async () => {
    const takenBack = { ...sent, id: 10, revision: 2 } as PayrollReviewPackage;
    clientReview.mockResolvedValue({ payroll_review: asked });
    loads(takenBack);
    render(payday(sent));
    await tenSeconds();
    expect(onAnswer.mock.calls).toEqual([[takenBack]]);
  });

  it('tries the reload again after it fails, and not again once it has worked', async () => {
    clientReview.mockResolvedValue({ payroll_review: approved });
    loads(approved);
    reload.mockResolvedValueOnce(null);
    render(payday(sent));
    await tenSeconds();
    expect(onAnswer).not.toHaveBeenCalled();
    await tenSeconds();
    await tenSeconds();
    expect(reload).toHaveBeenCalledTimes(2);
    expect(onAnswer).toHaveBeenCalledTimes(1);
  });

  it('asks nothing while something is open or being saved, and drops an answer that arrives then', async () => {
    let arrive!: (value: unknown) => void;
    clientReview.mockReturnValue(new Promise(resolve => { arrive = resolve; }));
    const { rerender } = render(payday(sent));
    await tenSeconds();
    rerender({ payPeriod: payday(sent), paused: true });
    await act(async () => { arrive({ payroll_review: approved }); });
    await tenSeconds();
    expect(clientReview).toHaveBeenCalledTimes(1);
    expect(reload).not.toHaveBeenCalled();
  });
});
