// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { PayrollCommitReceiptCard } from './PayrollCommitReceiptCard';
import type { PayrollRunReceipt } from '@/services/api';

const apiMocks = vi.hoisted(() => ({
  staffReceipt: vi.fn(),
  staffReceiptPdf: vi.fn(),
  clientReceipt: vi.fn(),
  clientReceiptPdf: vi.fn(),
}));

vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    payPeriodsApi: {
      ...actual.payPeriodsApi,
      receipt: apiMocks.staffReceipt,
      receiptPdf: apiMocks.staffReceiptPdf,
    },
    clientPayPeriodsApi: {
      ...actual.clientPayPeriodsApi,
      receipt: apiMocks.clientReceipt,
      receiptPdf: apiMocks.clientReceiptPdf,
    },
  };
});

function buildReceipt(overrides: Partial<PayrollRunReceipt> = {}): PayrollRunReceipt {
  return {
    id: 41,
    company_id: 2,
    pay_period_id: 9,
    receipt_number: 'RCP-2026-0001',
    run_kind: 'regular',
    run_kind_label: 'Regular payroll',
    title: 'Commit & Approval Receipt',
    review_revision: 2,
    review_calculation_checksum: 'a'.repeat(64),
    review_checksum_short: 'aaaaaaaaaaaa',
    issued_at: '2026-08-19T02:00:00Z',
    issued_at_chst: 'Aug 19, 2026 12:00 PM Guam time',
    voided: false,
    voided_at: null,
    voided_at_chst: null,
    void_banner: null,
    company: { id: 2, name: 'Harbor Logistics', demo: false },
    pay_period: {
      id: 9,
      start_date: '2026-08-01',
      end_date: '2026-08-14',
      pay_date: '2026-08-19',
      cycle: 'regular',
      run_purpose: 'regular',
      corrects_pay_period_id: null,
    },
    totals: {
      paycheck_count: 2,
      gross_pay: '4000.00',
      non_taxable_pay: '0.00',
      employee_taxes: '700.00',
      other_employee_deductions: '100.00',
      loan_repayments: '50.00',
      tips_paid_out: '0.00',
      net_pay: '3150.00',
      check_count: 1,
      check_disbursement_total: '1500.00',
      direct_deposit_count: 1,
      direct_deposit_disbursement_total: '1650.00',
      non_disbursed_adjustment: '0.00',
      employer_taxes: '306.00',
      employer_contributions: '120.00',
      total_payroll_cost: '4426.00',
    },
    approval: {
      required: true,
      approval_method: 'client_portal',
      approval_method_label: 'Client portal',
      review_revision: 2,
      review_calculation_checksum: 'a'.repeat(64),
      generated_by_name: 'Review Preparer',
      generated_at: '2026-08-18T01:00:00Z',
      generated_at_chst: 'Aug 18, 2026 11:00 AM Guam time',
      approved_by_name: 'Client Approver',
      approval_recorded_by_name: 'Client Approver',
      override_reason: null,
      approval_notes: 'Confirmed ready to pay',
      approval_evidence_reference: null,
      approved_at: '2026-08-18T03:00:00Z',
      approved_at_chst: 'Aug 18, 2026 1:00 PM Guam time',
    },
    lifecycle: {
      calculated: {
        actor_id: 10,
        actor_name: 'Internal Calculator',
        at: '2026-08-18T00:30:00Z',
        at_chst: 'Aug 18, 2026 10:30 AM Guam time',
      },
      staff_approved: {
        actor_id: 11,
        actor_name: 'Internal Approver',
        at: '2026-08-18T01:00:00Z',
        at_chst: 'Aug 18, 2026 11:00 AM Guam time',
      },
      client_approved: {
        approval_method: 'client_portal',
        generated_by_name: 'Review Preparer',
        approved_by_name: 'Client Approver',
        approval_recorded_by_name: 'Client Approver',
        override_reason: null,
        approval_notes: 'Confirmed ready to pay',
        approval_evidence_reference: null,
        at: '2026-08-18T03:00:00Z',
        at_chst: 'Aug 18, 2026 1:00 PM Guam time',
      },
      committed: {
        actor_id: 12,
        actor_name: 'Internal Committer',
        at: '2026-08-19T02:00:00Z',
        at_chst: 'Aug 19, 2026 12:00 PM Guam time',
      },
    },
    ...overrides,
  };
}

describe('PayrollCommitReceiptCard', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.stubGlobal('URL', {
      createObjectURL: vi.fn(() => 'blob:receipt'),
      revokeObjectURL: vi.fn(),
    });
  });

  afterEach(() => {
    cleanup();
    window.history.replaceState(null, '', '/');
    vi.unstubAllGlobals();
  });

  it('renders staff receipt with all lifecycle actors, VOIDED banner, and downloads PDF', async () => {
    apiMocks.staffReceipt.mockResolvedValue({
      receipt: buildReceipt({
        voided: true,
        voided_at: '2026-08-20T04:00:00Z',
        voided_at_chst: 'Aug 20, 2026 2:00 PM Guam time',
        void_banner: 'VOIDED on Aug 20, 2026 2:00 PM Guam time',
      }),
    });
    apiMocks.staffReceiptPdf.mockResolvedValue({
      blob: new Blob(['%PDF-1.4'], { type: 'application/pdf' }),
      filename: 'Harbor_Logistics_RCP-2026-0001.pdf',
    });

    render(<PayrollCommitReceiptCard audience="staff" companyId={2} payPeriodId={9} status="committed" />);

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    expect(screen.getByText('RCP-2026-0001')).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('VOIDED on Aug 20, 2026 2:00 PM Guam time');
    expect(screen.getByText('Internal Calculator')).toBeTruthy();
    expect(screen.getByText('Internal Approver')).toBeTruthy();
    expect(screen.getByText('Internal Committer')).toBeTruthy();
    expect(screen.getByText('$4,000.00')).toBeTruthy();
    expect(screen.getByText('$3,150.00')).toBeTruthy();
    expect(screen.getByText('$4,426.00')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Download Receipt PDF/i }));
    await waitFor(() => {
      expect(apiMocks.staffReceiptPdf).toHaveBeenCalledWith(9, 2);
    });
  });

  it('renders corrective paycheck negative clawback with non-disbursed adjustment', async () => {
    apiMocks.staffReceipt.mockResolvedValue({
      receipt: buildReceipt({
        receipt_number: 'RCP-2026-0002',
        run_kind: 'corrective_paycheck',
        run_kind_label: 'Corrective paycheck',
        title: 'Corrective Paycheck Receipt',
        totals: {
          paycheck_count: 1,
          gross_pay: '-125.00',
          non_taxable_pay: '0.00',
          employee_taxes: '-25.00',
          other_employee_deductions: '0.00',
          loan_repayments: '0.00',
          tips_paid_out: '0.00',
          net_pay: '-100.00',
          check_count: 0,
          check_disbursement_total: '0.00',
          direct_deposit_count: 0,
          direct_deposit_disbursement_total: '0.00',
          non_disbursed_adjustment: '-100.00',
          employer_taxes: '-9.56',
          employer_contributions: '0.00',
          total_payroll_cost: '-134.56',
        },
      }),
    });

    render(<PayrollCommitReceiptCard audience="staff" companyId={2} payPeriodId={9} status="committed" />);

    expect(await screen.findByText('Corrective Paycheck Receipt')).toBeTruthy();
    expect(screen.getByText('Non-disbursed adjustment')).toBeTruthy();
    expect(screen.getByText('Negative clawback / offset')).toBeTruthy();
    expect(screen.getAllByText('-$100.00').length).toBeGreaterThanOrEqual(2);
  });

  it('renders client receipt without internal staff names and downloads client PDF', async () => {
    const clientReceipt = buildReceipt({
      lifecycle: {
        client_approved: {
          approval_method: 'client_portal',
          generated_by_name: 'Review Preparer',
          approved_by_name: 'Client Approver',
          approval_recorded_by_name: 'Client Approver',
          override_reason: null,
          approval_notes: 'Confirmed ready to pay',
          approval_evidence_reference: null,
          at: '2026-08-18T03:00:00Z',
          at_chst: 'Aug 18, 2026 1:00 PM Guam time',
        },
        committed: {
          actor_name: 'Cornerstone Payroll',
          at: '2026-08-19T02:00:00Z',
          at_chst: 'Aug 19, 2026 12:00 PM Guam time',
        },
      },
    });
    apiMocks.clientReceipt.mockResolvedValue({ receipt: clientReceipt });
    apiMocks.clientReceiptPdf.mockResolvedValue({
      blob: new Blob(['%PDF-1.4'], { type: 'application/pdf' }),
      filename: 'Harbor_Logistics_RCP-2026-0001.pdf',
    });

    render(<PayrollCommitReceiptCard audience="client" companyId={2} payPeriodId={9} status="committed" />);

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    expect(screen.getByText('Cornerstone Payroll')).toBeTruthy();
    expect(screen.getByText('Review Preparer')).toBeTruthy();
    expect(screen.getAllByText('Client Approver').length).toBeGreaterThanOrEqual(1);
    expect(screen.queryByText('Internal Calculator')).toBeNull();
    expect(screen.queryByText('Internal Approver')).toBeNull();
    expect(screen.queryByText('Internal Committer')).toBeNull();
    expect(screen.queryByText('Calculated')).toBeNull();
    expect(screen.queryByText('Staff approved')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: /Download Receipt PDF/i }));
    await waitFor(() => {
      expect(apiMocks.clientReceiptPdf).toHaveBeenCalledWith(9, 2);
    });
  });

  it('renders nothing cleanly when receipt endpoint returns 404', async () => {
    apiMocks.clientReceipt.mockRejectedValue(Object.assign(new Error('Not found'), { status: 404 }));

    const { container } = render(
      <PayrollCommitReceiptCard audience="client" companyId={2} payPeriodId={9} status="committed" />,
    );

    await waitFor(() => {
      expect(apiMocks.clientReceipt).toHaveBeenCalledWith(9, 2);
    });
    expect(container.firstChild).toBeNull();
  });

  it('refetches and displays VOIDED banner when correctionStatus or voidedAt updates in-page', async () => {
    apiMocks.staffReceipt
      .mockResolvedValueOnce({ receipt: buildReceipt({ voided: false, void_banner: null }) })
      .mockResolvedValueOnce({
        receipt: buildReceipt({
          voided: true,
          voided_at: '2026-08-21T04:00:00Z',
          voided_at_chst: 'Aug 21, 2026 2:00 PM Guam time',
          void_banner: 'VOIDED on Aug 21, 2026 2:00 PM Guam time',
        }),
      });

    const { rerender } = render(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus={null}
        voidedAt={null}
      />,
    );

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();
    expect(apiMocks.staffReceipt).toHaveBeenCalledTimes(1);

    rerender(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus="voided"
        voidedAt="2026-08-21T04:00:00Z"
      />,
    );

    await waitFor(() => {
      expect(apiMocks.staffReceipt).toHaveBeenCalledTimes(2);
    });
    expect((await screen.findByRole('alert')).textContent).toContain('VOIDED on Aug 21, 2026 2:00 PM Guam time');
  });

  it('keeps #commit-receipt anchor mounted while loading and scrolls into view when hash matches', async () => {
    window.history.replaceState(null, '', '#commit-receipt');
    let resolveReceipt!: (value: { receipt: PayrollRunReceipt }) => void;
    apiMocks.staffReceipt.mockReturnValue(
      new Promise<{ receipt: PayrollRunReceipt }>((resolve) => {
        resolveReceipt = resolve;
      }),
    );

    const scrollIntoViewMock = vi.fn();
    const { container } = render(
      <PayrollCommitReceiptCard audience="staff" companyId={2} payPeriodId={9} status="committed" />,
    );

    const anchorDuringLoad = container.querySelector('#commit-receipt') as HTMLElement | null;
    expect(anchorDuringLoad).not.toBeNull();
    anchorDuringLoad!.scrollIntoView = scrollIntoViewMock;

    resolveReceipt({ receipt: buildReceipt() });

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    await waitFor(() => {
      expect(scrollIntoViewMock).toHaveBeenCalledWith({ block: 'start' });
    });
  });

  it('renders an error alert with working Retry button on HTTP 500 or network error instead of hiding the card', async () => {
    apiMocks.staffReceipt
      .mockRejectedValueOnce(Object.assign(new Error('Internal server error'), { status: 500 }))
      .mockResolvedValueOnce({ receipt: buildReceipt() });

    render(<PayrollCommitReceiptCard audience="staff" companyId={2} payPeriodId={9} status="committed" />);

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Could not load commit receipt');
    expect(alert.textContent).toContain('Internal server error');

    fireEvent.click(screen.getByRole('button', { name: /Retry/i }));

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    expect(apiMocks.staffReceipt).toHaveBeenCalledTimes(2);
  });

  it('keeps the loaded receipt visible with a stale-refresh warning and Retry button if a refresh fails with 500', async () => {
    apiMocks.staffReceipt
      .mockResolvedValueOnce({ receipt: buildReceipt({ voided: false, void_banner: null }) })
      .mockRejectedValueOnce(new Error('Network offline'))
      .mockResolvedValueOnce({
        receipt: buildReceipt({
          voided: true,
          voided_at: '2026-08-21T04:00:00Z',
          voided_at_chst: 'Aug 21, 2026 2:00 PM Guam time',
          void_banner: 'VOIDED on Aug 21, 2026 2:00 PM Guam time',
        }),
      });

    const { rerender } = render(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus={null}
        voidedAt={null}
      />,
    );

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();

    rerender(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus="voided"
        voidedAt="2026-08-21T04:00:00Z"
      />,
    );

    await waitFor(() => {
      expect(screen.getByText('Could not refresh commit receipt')).toBeTruthy();
    });
    expect(screen.getByText('Commit & Approval Receipt')).toBeTruthy();
    expect(screen.getByText(/Network offline/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Retry/i }));

    await waitFor(() => {
      expect(screen.queryByText('Could not refresh commit receipt')).toBeNull();
    });
    expect(screen.getByText('VOIDED on Aug 21, 2026 2:00 PM Guam time')).toBeTruthy();
    expect(apiMocks.staffReceipt).toHaveBeenCalledTimes(3);
  });

  it('immediately displays the VOIDED banner for staff when correctionStatus flips to voided while refetch is still pending', async () => {
    let resolveRefetch!: (value: { receipt: PayrollRunReceipt }) => void;
    apiMocks.staffReceipt
      .mockResolvedValueOnce({ receipt: buildReceipt({ voided: false, void_banner: null, voided_at: null, voided_at_chst: null }) })
      .mockReturnValueOnce(
        new Promise<{ receipt: PayrollRunReceipt }>((resolve) => {
          resolveRefetch = resolve;
        }),
      );

    const { rerender } = render(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus={null}
        voidedAt={null}
      />,
    );

    expect(await screen.findByText('Commit & Approval Receipt')).toBeTruthy();
    expect(screen.queryByRole('alert')).toBeNull();

    rerender(
      <PayrollCommitReceiptCard
        audience="staff"
        companyId={2}
        payPeriodId={9}
        status="committed"
        correctionStatus="voided"
        voidedAt="2026-08-21T04:00:00Z"
      />,
    );

    // Refetch has NOT resolved yet, yet the VOIDED banner must appear immediately
    const pendingAlert = screen.getByRole('alert');
    expect(pendingAlert.textContent).toContain('VOIDED on Aug 21, 2026');
    expect(pendingAlert.textContent).toContain('Guam time');

    resolveRefetch({
      receipt: buildReceipt({
        voided: true,
        voided_at: '2026-08-21T04:00:00Z',
        voided_at_chst: 'Aug 21, 2026 2:00 PM Guam time',
        void_banner: 'VOIDED on Aug 21, 2026 2:00 PM Guam time',
      }),
    });

    await waitFor(() => {
      expect(screen.getByRole('alert').textContent).toContain('VOIDED on Aug 21, 2026 2:00 PM Guam time');
    });
  });
});
