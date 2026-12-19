import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  dollarsToCents,
  finalPayRehearsalsApi,
  formatIntegerCents,
  guamDateTimeWithOffset,
  integerCentsToDecimalInput,
  parsePositiveSafeIntegerId,
  type FinalPayRehearsal,
  type SeparationPreview,
} from './final-pay-rehearsals';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  post: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  default: {
    get: apiMocks.get,
    post: apiMocks.post,
  },
}));

const samplePreview: SeparationPreview = {
  employee: { id: 12, name: 'Ana Cruz', status: 'active', hire_date: '2026-01-10', termination_date: null },
  separation_kind: 'discharge',
  effective_date: '2026-12-11',
  can_record_separation: true,
  earned_time: {
    through: '2026-12-11',
    day_count: 5,
    hours: '40.0',
    unpaid_day_count: 5,
    after_separation_day_count: 0,
    after_separation_dates: [],
    note: 'Time earned on or before the separation date is still reviewed and paid after separation.',
  },
  open_work: { open_shift_count: 0, open_break_count: 0 },
  pending_reviews: { shift_count: 0, work_dates: [] },
  access_revocation: {
    kiosk_credential: 'active',
    employee_app: 'active',
    note: 'Separating ends kiosk and employee app access.',
  },
  final_pay_deadline: {
    rule_key: 'discharge_next_business_day',
    citation: '22 GCA § 3201(a)',
    summary: 'Due immediately; delivered by the end of the next Guam business day at the latest.',
    deadline_on: '2026-12-14',
    deadline_at: '2026-12-14T13:59:59.999999Z',
    basis: 'next_guam_business_day',
    ruleset_version: 'guam-22gca-3201-2026-12',
  },
  dispute_rule: {
    citation: '22 GCA § 3202',
    summary: 'Pay conceded wages unconditionally and on time.',
  },
  rehearsal_only: true,
};

const sampleRehearsal: FinalPayRehearsal = {
  id: 77,
  employee_id: 12,
  pay_period_id: 404,
  status: 'calculated',
  separation_kind: 'discharge',
  separated_on: '2026-12-11',
  last_worked_on: '2026-12-11',
  notice_given_at: null,
  rehearsal_only: true,
  disburses_money: false,
  deadline: {
    rule_key: 'discharge_next_business_day',
    citation: '22 GCA § 3201(a)',
    ruleset_version: 'guam-22gca-3201-2026-12',
    deadline_on: '2026-12-14',
    deadline_at: '2026-12-14T13:59:59.999999Z',
  },
  calculation: {
    earned_gross_cents: 80000,
    digest: 'a'.repeat(64),
    evidence: {},
  },
  delivery: null,
  events: [],
  created_at: '2026-12-12T00:00:00Z',
};

describe('finalPayRehearsalsApi helpers', () => {
  it('converts valid ungrouped and thousands-grouped dollar strings cleanly to exact integer cents', () => {
    expect(dollarsToCents('0')).toBe(0);
    expect(dollarsToCents('0.00')).toBe(0);
    expect(dollarsToCents('800')).toBe(80000);
    expect(dollarsToCents('1234.56')).toBe(123456);
    expect(dollarsToCents('$1,234.56')).toBe(123456);
    expect(dollarsToCents('$1,234,567.89')).toBe(123456789);
    expect(dollarsToCents('19.99')).toBe(1999);
    expect(dollarsToCents('12.5')).toBe(1250);
    expect(dollarsToCents('90071992547409.91')).toBe(Number.MAX_SAFE_INTEGER);
  });

  it('rejects malformed comma groupings, excess precision, negative values, and unsafe integer overflows', () => {
    expect(dollarsToCents('12,34')).toBeNull();
    expect(dollarsToCents('1,,00')).toBeNull();
    expect(dollarsToCents(',100')).toBeNull();
    expect(dollarsToCents('1,23')).toBeNull();
    expect(dollarsToCents('1234,567')).toBeNull();
    expect(dollarsToCents('1,234,')).toBeNull();
    expect(dollarsToCents('1,234.567')).toBeNull();
    expect(dollarsToCents('-10')).toBeNull();
    expect(dollarsToCents('12.345')).toBeNull();
    expect(dollarsToCents('abc')).toBeNull();
    expect(dollarsToCents('')).toBeNull();
    expect(dollarsToCents('90071992547409.92')).toBeNull();
    expect(dollarsToCents('99999999999999999999')).toBeNull();
  });

  it('formats integer cents exactly without floating-point precision loss', () => {
    expect(formatIntegerCents(0)).toBe('$0.00');
    expect(formatIntegerCents(80000)).toBe('$800.00');
    expect(formatIntegerCents(-2500)).toBe('-$25.00');
    expect(formatIntegerCents(9007199254740991)).toBe('$90,071,992,547,409.91');
    expect(formatIntegerCents(9007199254740990)).toBe('$90,071,992,547,409.90');

    expect(integerCentsToDecimalInput(0)).toBe('0.00');
    expect(integerCentsToDecimalInput(80000)).toBe('800.00');
    expect(integerCentsToDecimalInput(9007199254740991)).toBe('90071992547409.91');
    expect(integerCentsToDecimalInput(9007199254740990)).toBe('90071992547409.90');
  });

  it('validates positive safe-integer IDs strictly without parseInt prefix coercion', () => {
    expect(parsePositiveSafeIntegerId('100')).toBe(100);
    expect(parsePositiveSafeIntegerId(' 42 ')).toBe(42);
    expect(parsePositiveSafeIntegerId('1e2')).toBeNull();
    expect(parsePositiveSafeIntegerId('12abc')).toBeNull();
    expect(parsePositiveSafeIntegerId('0')).toBeNull();
    expect(parsePositiveSafeIntegerId('-5')).toBeNull();
    expect(parsePositiveSafeIntegerId('9007199254740992')).toBeNull();
    expect(parsePositiveSafeIntegerId('')).toBeNull();
  });

  it('appends Guam +10:00 offset to datetime-local strings and preserves existing offsets', () => {
    expect(guamDateTimeWithOffset('2026-12-14T15:30')).toBe('2026-12-14T15:30:00+10:00');
    expect(guamDateTimeWithOffset('2026-12-14T15:30:45')).toBe('2026-12-14T15:30:45+10:00');
    expect(guamDateTimeWithOffset('2026-12-14T15:30:00+10:00')).toBe('2026-12-14T15:30:00+10:00');
    expect(guamDateTimeWithOffset('2026-12-14T05:30:00Z')).toBe('2026-12-14T05:30:00Z');
    expect(guamDateTimeWithOffset('  ')).toBe('');
  });
});

describe('finalPayRehearsalsApi endpoints and payloads', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('requests separation_preview with exact query params and unwraps separation_preview', async () => {
    const controller = new AbortController();
    apiMocks.get.mockResolvedValueOnce({ separation_preview: samplePreview });

    const preview = await finalPayRehearsalsApi.previewSeparation(
      12,
      { effective_date: '2026-12-11', separation_kind: 'discharge' },
      5,
      controller.signal,
    );

    expect(preview).toEqual(samplePreview);
    expect(apiMocks.get).toHaveBeenCalledWith(
      '/admin/employees/12/separation_preview',
      { effective_date: '2026-12-11', separation_kind: 'discharge' },
      { companyId: 5, signal: controller.signal },
    );
  });

  it('lists and fetches final-pay rehearsals from the employee admin namespace', async () => {
    apiMocks.get.mockResolvedValueOnce({ final_pay_rehearsals: [sampleRehearsal] });
    expect(await finalPayRehearsalsApi.list(12, 5)).toEqual([sampleRehearsal]);
    expect(apiMocks.get).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals',
      undefined,
      { companyId: 5, signal: undefined },
    );

    apiMocks.get.mockResolvedValueOnce({ final_pay_rehearsal: sampleRehearsal });
    expect(await finalPayRehearsalsApi.get(12, 77, 5)).toEqual(sampleRehearsal);
    expect(apiMocks.get).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals/77',
      undefined,
      { companyId: 5, signal: undefined },
    );
  });

  it('creates rehearsals and only includes notice_given_at for resignations', async () => {
    apiMocks.post.mockResolvedValue({ replayed: false, final_pay_rehearsal: sampleRehearsal });

    await finalPayRehearsalsApi.create(
      12,
      { pay_period_id: 404, separation_kind: 'discharge', notice_given_at: '2026-12-10T09:00:00+10:00' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals',
      { pay_period_id: 404, separation_kind: 'discharge' },
      { companyId: 5 },
    );

    await finalPayRehearsalsApi.create(
      12,
      { pay_period_id: 404, separation_kind: 'resignation', notice_given_at: '2026-12-10T09:00:00+10:00' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals',
      { pay_period_id: 404, separation_kind: 'resignation', notice_given_at: '2026-12-10T09:00:00+10:00' },
      { companyId: 5 },
    );
  });

  it('records delivery and omits blank proof_reference', async () => {
    apiMocks.post.mockResolvedValue({ final_pay_rehearsal: sampleRehearsal });

    await finalPayRehearsalsApi.recordDelivery(
      12,
      77,
      { method: 'paper_check', delivered_at: '2026-12-14T15:00:00+10:00', reference: ' CHK-1042 ', proof_reference: '   ' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals/77/delivery',
      { method: 'paper_check', delivered_at: '2026-12-14T15:00:00+10:00', reference: 'CHK-1042' },
      { companyId: 5 },
    );

    await finalPayRehearsalsApi.recordDelivery(
      12,
      77,
      { method: 'hand_delivered_check', delivered_at: '2026-12-14T15:00:00+10:00', reference: 'CHK-1043', proof_reference: ' Receipt #9 ' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals/77/delivery',
      { method: 'hand_delivered_check', delivered_at: '2026-12-14T15:00:00+10:00', reference: 'CHK-1043', proof_reference: 'Receipt #9' },
      { companyId: 5 },
    );
  });

  it('sends strict booleans (never null) for openDispute and recordConcededPayment', async () => {
    apiMocks.post.mockResolvedValue({ final_pay_rehearsal: sampleRehearsal });

    await finalPayRehearsalsApi.openDispute(
      12,
      77,
      { total_claimed_cents: 100000, conceded_amount_cents: 80000, unconditional: true, release_required: false },
      5,
    );
    const disputeBody = apiMocks.post.mock.calls[0][1] as Record<string, unknown>;
    expect(apiMocks.post.mock.calls[0][0]).toBe('/admin/employees/12/final_pay_rehearsals/77/dispute');
    expect(disputeBody).toEqual({
      total_claimed_cents: 100000,
      conceded_amount_cents: 80000,
      unconditional: true,
      release_required: false,
    });
    expect(typeof disputeBody.unconditional).toBe('boolean');
    expect(typeof disputeBody.release_required).toBe('boolean');

    await finalPayRehearsalsApi.recordConcededPayment(
      12,
      77,
      {
        amount_cents: 80000,
        method: 'direct_deposit',
        delivered_at: '2026-12-14T12:00:00+10:00',
        reference: 'ACH-2001',
        unconditional: true,
        release_required: false,
        proof_reference: 'Batch #8',
      },
      5,
    );
    const concededBody = apiMocks.post.mock.calls[1][1] as Record<string, unknown>;
    expect(apiMocks.post.mock.calls[1][0]).toBe('/admin/employees/12/final_pay_rehearsals/77/conceded_payment');
    expect(concededBody).toEqual({
      amount_cents: 80000,
      method: 'direct_deposit',
      delivered_at: '2026-12-14T12:00:00+10:00',
      reference: 'ACH-2001',
      unconditional: true,
      release_required: false,
      proof_reference: 'Batch #8',
    });
    expect(typeof concededBody.unconditional).toBe('boolean');
    expect(typeof concededBody.release_required).toBe('boolean');
  });

  it('records notices and dispute resolution against the exact endpoints', async () => {
    apiMocks.post.mockResolvedValue({ final_pay_rehearsal: sampleRehearsal });

    await finalPayRehearsalsApi.recordNotice(
      12,
      77,
      { recipient: 'director_of_labor', recorded_at: '2026-12-14T10:00:00+10:00', reference: ' GDOL-44 ' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals/77/notices',
      { recipient: 'director_of_labor', recorded_at: '2026-12-14T10:00:00+10:00', reference: 'GDOL-44' },
      { companyId: 5 },
    );

    await finalPayRehearsalsApi.resolveDispute(
      12,
      77,
      { resolution_kind: 'paid_in_full', reference: ' Case 55 ', note: ' Remaining wages paid after review ' },
      5,
    );
    expect(apiMocks.post).toHaveBeenLastCalledWith(
      '/admin/employees/12/final_pay_rehearsals/77/resolution',
      { resolution_kind: 'paid_in_full', reference: 'Case 55', note: 'Remaining wages paid after review' },
      { companyId: 5 },
    );
  });
});
