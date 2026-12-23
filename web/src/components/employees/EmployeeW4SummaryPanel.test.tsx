// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { EmployeeW4Summary } from '@/services/w4-summary';
import { EmployeeW4SummaryPanel } from './EmployeeW4SummaryPanel';

const mocks = vi.hoisted(() => ({
  getW4Summary: vi.fn(),
  adminDownload: vi.fn(),
  clientDownload: vi.fn(),
  listSignedUploads: vi.fn(),
}));

vi.mock('@/services/w4-summary', () => ({
  w4SummaryApi: {
    get: mocks.getW4Summary,
  },
}));

vi.mock('@/services/signed-form-uploads', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/signed-form-uploads')>();
  return {
    ...actual,
    signedFormUploadsApi: {
      ...actual.signedFormUploadsApi,
      list: mocks.listSignedUploads,
    },
  };
});

vi.mock('@/services/api', () => ({
  adminClientDocumentsApi: { download: mocks.adminDownload },
  clientDocumentsApi: { download: mocks.clientDownload },
}));

const baseSummary: EmployeeW4Summary = {
  applicable: true,
  audience: 'staff',
  as_of_pay_date: '2026-06-15',
  guam_today: '2026-06-15',
  default_pay_date: '2026-06-15',
  default_pay_date_source: 'today',
  default_pay_date_label: 'Today',
  company: { id: 1, name: 'Harbor Example Co' },
  employee: {
    id: 2,
    full_name: 'Taylor Sample',
    status: 'active',
    employment_type: 'hourly',
    hire_date: '2025-01-10',
    department_name: 'Operations',
    ssn_last_four: '3456',
    ssn_masked: '***-**-3456',
  },
  effective_election: {
    id: 102,
    effective_on: '2026-01-15',
    in_effect_for_pay_date: true,
    used_by_payroll: false,
    status_for_pay_date: 'active',
    filing_status: 'single',
    w4_form_version: 2026,
    w4_signed_on: '2026-01-10',
    signed_by_label: 'Employee (on paper)',
    w4_step2_multiple_jobs: false,
    w4_dependent_credit: 2000.5,
    w4_step4a_other_income: 0,
    w4_step4b_deductions: 0,
    additional_withholding: 15,
    allowances: 0,
    source: 'client_approved',
    source_label: 'Client request (approved)',
    w4_source_reference: 'Paper W-4 2026 Exempt (***-**-3456)',
    reason: '2026 exempt election on paper',
    created_at: '2026-01-11T02:00:00Z',
    entered_by_name: 'Pat Manager',
    approved_by_name: 'Dana Staff',
    approved_at: '2026-01-11T03:00:00Z',
    approval_status: 'approved',
    approval_status_label: 'Approved by Cornerstone',
    exempt_claim: {
      claimed: true,
      exempt_year: 2026,
      renewal_year: 2027,
      renewal_due_on: '2027-02-15',
      renewal_status: 'renewal_required',
      notice: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
    },
    completeness_hints: [
      {
        code: 'step3_not_whole_dollars',
        severity: 'warning',
        message: 'Step 3 dependent credit ($2000.50) includes cents. Form W-4 Step 3 is entered in whole dollars; verify against the paper form.',
      },
      {
        code: 'exempt_renewal_required',
        severity: 'warning',
        message: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027.',
      },
    ],
  },
  upcoming_election: {
    id: 103,
    effective_on: '2026-09-01',
    in_effect_for_pay_date: false,
    used_by_payroll: false,
    status_for_pay_date: 'upcoming',
    filing_status: 'married',
    w4_form_version: 2026,
    w4_signed_on: '2026-06-10',
    signed_by_label: 'Employee (on paper)',
    w4_step2_multiple_jobs: true,
    w4_dependent_credit: 2200,
    w4_step4a_other_income: 500,
    w4_step4b_deductions: 0,
    additional_withholding: 25,
    allowances: 0,
    source: 'staff',
    source_label: 'Staff entry',
    w4_source_reference: 'Scheduled 2026 W-4',
    reason: 'Upcoming status change',
    created_at: '2026-06-10T05:00:00Z',
    entered_by_name: 'Dana Staff',
    approved_by_name: 'Dana Staff',
    approved_at: '2026-06-10T05:00:00Z',
    approval_status: 'staff_recorded',
    approval_status_label: 'Entered by Cornerstone staff',
    exempt_claim: {
      claimed: false,
      exempt_year: null,
      renewal_year: null,
      renewal_due_on: null,
      renewal_status: 'none',
      notice: null,
    },
    completeness_hints: [],
  },
  elections: [],
  payroll_usage: {
    has_payroll_item: false,
    pay_period_id: null,
    pay_period_status: null,
    payroll_item_id: null,
    used_election_id: null,
    current_history_election_id: null,
    differs_from_current_history: false,
    summary_label: null,
    warning: null,
  },
  exempt_renewal: {
    flagged: true,
    possible_exempt: false,
    election_id: 102,
    exempt_year: 2026,
    renewal_year: 2027,
    renewal_due_on: '2027-02-15',
    status: 'renewal_required',
    paper_only: true,
    notice: '2026 exempt election requires a new signed paper Form W-4 by Feb 15, 2027. Confirm Feb 15 vs Feb 16 holiday rule with DRT. 2027 exempt renewals stay on paper.',
  },
  completeness_hints: [
    {
      code: 'step3_not_whole_dollars',
      severity: 'warning',
      message: 'Step 3 dependent credit ($2000.50) includes cents. Form W-4 Step 3 is entered in whole dollars; verify against the paper form.',
    },
  ],
  linked_documents: [
    {
      id: 77,
      title: 'Signed 2026 Paper W-4',
      file_name: 'w4-2026.pdf',
      category: 'employee_onboarding',
      created_at: '2026-01-10T04:00:00Z',
      uploaded_by_name: 'Pat Manager',
      visible_to_client: true,
      archived: false,
      preview_available: true,
      linked_to_requirement: true,
    },
  ],
  withholding_requirement: {
    id: 9,
    status: 'verified',
    label: 'Signed withholding election',
    reviewed_at: '2026-01-11T04:00:00Z',
    reviewed_by_name: 'Dana Staff',
    client_document_id: 77,
    document_title: 'Signed 2026 Paper W-4',
  },
};

baseSummary.elections = [baseSummary.upcoming_election!, baseSummary.effective_election!];

describe('EmployeeW4SummaryPanel', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.getW4Summary.mockResolvedValue({ data: baseSummary });
  });

  afterEach(() => {
    cleanup();
  });

  it('renders effective election, 2027 exempt renewal flag, completeness hints, masked SSN, linked file, and printable dialog with history statuses', async () => {
    const printSpy = vi.spyOn(window, 'print').mockImplementation(() => {});
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('heading', { name: 'Paper W-4 summary' })).toBeTruthy();
    expect(await screen.findByText('***-**-3456')).toBeTruthy();
    expect(screen.getByText(/Default: Today/i)).toBeTruthy();
    expect(screen.getByText(/2027 exempt-status renewal required/i)).toBeTruthy();
    expect(screen.getByText(/Exempt detection relies on exempt status being recorded/i)).toBeTruthy();
    expect(screen.getByText(/Step 3 dependent credit \(\$2000\.50\) includes cents/i)).toBeTruthy();
    expect(screen.getByText('Signed 2026 Paper W-4')).toBeTruthy();
    expect(screen.getByText('Paper source reference')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open Documents tab' }).getAttribute('href')).toBe('/companies/1/employees/2/documents');

    fireEvent.click(screen.getByRole('button', { name: 'Print W-4 summary' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Paper Form W-4 Evidence Summary · Read-only')).toBeTruthy();
    expect(within(dialog).getByText('***-**-3456')).toBeTruthy();
    expect(within(dialog).getByText(/2027 Exempt-Status Renewal Flag/i)).toBeTruthy();
    expect(within(dialog).getByRole('columnheader', { name: 'Status' })).toBeTruthy();
    expect(within(dialog).getAllByText('In effect').length).toBeGreaterThanOrEqual(1);
    expect(within(dialog).getByText('Upcoming')).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Print' }));
    expect(printSpy).toHaveBeenCalledTimes(1);
    printSpy.mockRestore();
  });

  it('prints an online-signed W-4 as signed online, with the payroll staff applied it to', async () => {
    const esigned = {
      ...baseSummary.effective_election!, source: 'employee_esigned', source_label: 'Employee e-signed',
      signed_by_label: 'Employee (electronic)', effective_on: '2026-12-23', w4_signed_on: '2026-12-23',
      signing_channel: 'Signed online through an emailed link', first_pay_date: '2027-01-05',
    };
    mocks.getW4Summary.mockResolvedValue({ data: { ...baseSummary, effective_election: esigned, elections: [esigned] } });
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel companyId={1} employeeId={2} audience="admin" documentsHref="/companies/1/employees/2/documents" />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('heading', { name: 'W-4 summary' })).toBeTruthy();
    const howTile = screen.getByText('How it came in').closest('div')!;
    expect(within(howTile).getByText('Signed online through an emailed link')).toBeTruthy();
    expect(screen.queryByText('Paper source reference')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Print W-4 summary' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Form W-4 Summary · Signed online · Read-only')).toBeTruthy();
    expect(within(dialog).queryByText(/Paper Form W-4/)).toBeNull();
    expect(within(dialog).queryByText(/original signed paper Form W-4/)).toBeNull();
    expect(within(dialog).getByText('Signed online through an emailed link')).toBeTruthy();
    expect(within(dialog).getByText('Dec 23, 2026 · first payroll Jan 5, 2027')).toBeTruthy();
  });

  it.each([
    ['client', 'Signed online through an emailed link', true],
    ['client', 'Paper form', false],
    ['client', undefined, false],
    ['admin', 'Paper form', true],
  ] as const)('sizes the metadata grid to its tiles (%s, %s)', async (audience, channel, threeColumns) => {
    const election = { ...baseSummary.effective_election!, signing_channel: channel };
    mocks.getW4Summary.mockResolvedValue({ data: { ...baseSummary, audience: audience === 'client' ? 'client' : 'staff', effective_election: election, elections: [election] } });
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel companyId={1} employeeId={2} audience={audience} documentsHref="/companies/1/employees/2/documents" />
      </MemoryRouter>,
    );

    const grid = (await screen.findByText('Entered by')).closest('dl')!;
    expect(grid.className.includes('lg:grid-cols-3')).toBe(threeColumns);
    expect(grid.querySelectorAll('dt').length).toBe(threeColumns ? 3 : 2);
  });

  it('hides internal source reference and change reason in client audience on screen and in print view', async () => {
    const clientSummary: EmployeeW4Summary = {
      ...baseSummary,
      audience: 'client',
      default_pay_date: '2026-06-19',
      default_pay_date_source: 'next_open_pay_period',
      default_pay_date_label: 'Next open pay period',
      as_of_pay_date: '2026-06-19',
      effective_election: {
        ...baseSummary.effective_election!,
        w4_source_reference: undefined,
        reason: undefined,
        entered_by_name: 'You',
        approved_by_name: 'Cornerstone',
      },
      elections: [
        {
          ...baseSummary.upcoming_election!,
          w4_source_reference: undefined,
          reason: undefined,
          entered_by_name: 'Cornerstone',
          approved_by_name: 'Cornerstone',
        },
        {
          ...baseSummary.effective_election!,
          w4_source_reference: undefined,
          reason: undefined,
          entered_by_name: 'You',
          approved_by_name: 'Cornerstone',
        },
      ],
    };
    mocks.getW4Summary.mockResolvedValueOnce({ data: clientSummary });

    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="client"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(await screen.findByText(/Default: Next open pay period/i)).toBeTruthy();
    expect(screen.queryByText('Paper source reference')).toBeNull();
    expect(screen.queryByText(/Dana Staff/)).toBeNull();
    expect(screen.getAllByText(/You/).length).toBeGreaterThanOrEqual(1);
    expect(screen.getAllByText(/Employee \(on paper\)/).length).toBeGreaterThanOrEqual(1);

    fireEvent.click(screen.getByRole('button', { name: 'Print W-4 summary' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).queryByText('Source reference')).toBeNull();
    expect(within(dialog).queryByText('Change reason')).toBeNull();
  });

  it('displays payroll-used election warning and Used by payroll status when a backdated record was entered later', async () => {
    const usedElection = {
      ...baseSummary.effective_election!,
      id: 102,
      used_by_payroll: true,
      status_for_pay_date: 'used_by_payroll' as const,
    };
    const laterElection = {
      ...baseSummary.upcoming_election!,
      id: 104,
      effective_on: '2026-06-01',
      in_effect_for_pay_date: false,
      used_by_payroll: false,
      status_for_pay_date: 'entered_after_payroll' as const,
    };
    const divergedSummary: EmployeeW4Summary = {
      ...baseSummary,
      effective_election: usedElection,
      upcoming_election: null,
      elections: [laterElection, usedElection],
      payroll_usage: {
        has_payroll_item: true,
        pay_period_id: 55,
        pay_period_status: 'committed',
        payroll_item_id: 99,
        used_election_id: 102,
        current_history_election_id: 104,
        differs_from_current_history: true,
        summary_label: 'Payroll used election #102 for this pay date',
        warning: 'Payroll used election #102 (effective 2026-01-15) for pay date 2026-06-15. A different record (election #104, effective 2026-06-01) was entered later and now matches this pay date in W-4 history.',
      },
      exempt_renewal: {
        flagged: true,
        possible_exempt: true,
        election_id: 102,
        exempt_year: 2026,
        renewal_year: 2027,
        renewal_due_on: '2027-02-15',
        status: 'possible_exempt',
        paper_only: true,
        notice: 'Possible exempt, confirm against the signed paper Form W-4.',
      },
    };
    mocks.getW4Summary.mockResolvedValueOnce({ data: divergedSummary });

    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(await screen.findByText('Payroll used election #102 for this pay date')).toBeTruthy();
    expect(screen.getByText(/A different record \(election #104/i)).toBeTruthy();
    expect(screen.getByText(/Possible exempt status — confirm on paper Form W-4/i)).toBeTruthy();
    expect(screen.getAllByText('Used by payroll').length).toBeGreaterThanOrEqual(1);

    fireEvent.click(screen.getByRole('button', { name: 'Print W-4 summary' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Payroll used election #102 for this pay date')).toBeTruthy();
    expect(within(dialog).getAllByText('Used by payroll').length).toBeGreaterThanOrEqual(1);
    expect(within(dialog).getByText('Entered after payroll')).toBeTruthy();
  });

  it('labels calculated-not-committed items as Calculated, not committed and renders legacy snapshot and other-runs notes', async () => {
    const calcElection = {
      ...baseSummary.effective_election!,
      id: 102,
      used_by_payroll: false,
      status_for_pay_date: 'calculated_not_committed' as const,
    };
    const calculatedSummary: EmployeeW4Summary = {
      ...baseSummary,
      effective_election: calcElection,
      upcoming_election: null,
      elections: [calcElection],
      payroll_usage: {
        has_payroll_item: true,
        pay_period_id: 56,
        pay_period_status: 'calculated',
        payroll_item_id: 101,
        election_id_recorded: true,
        used_election_id: 102,
        current_history_election_id: 102,
        differs_from_current_history: false,
        summary_label: 'Calculated, not committed — election #102 for this pay date',
        warning: null,
        note: null,
        other_runs_differ: true,
        other_runs_note: 'Another payroll run on 2026-06-15 used a different W-4 election (election #99).',
      },
    };
    mocks.getW4Summary.mockResolvedValueOnce({ data: calculatedSummary });

    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(await screen.findByText(/Calculated, not committed — election #102 for this pay date/i)).toBeTruthy();
    expect(screen.getAllByText('Calculated, not committed').length).toBeGreaterThanOrEqual(1);
    expect(screen.queryByText(/Payroll used/i)).toBeNull();
    expect(screen.queryByText('Used by payroll')).toBeNull();
    expect(screen.getByText(/Another payroll run on 2026-06-15 used a different W-4 election/i)).toBeTruthy();
  });

  it('keeps eyebrow label, heading, and print text in agreement when snapshot names a missing election id', async () => {
    const missingSummary: EmployeeW4Summary = {
      ...baseSummary,
      effective_election: null,
      upcoming_election: null,
      elections: [],
      payroll_usage: {
        has_payroll_item: true,
        pay_period_id: 55,
        pay_period_status: 'committed',
        payroll_item_id: 99,
        election_id_recorded: true,
        used_election_id: 999,
        current_history_election_id: null,
        differs_from_current_history: true,
        summary_label: 'Payroll used election #999 (no longer on record)',
        warning: 'Payroll used election #999 (no longer on record) for pay date 2026-06-15. Election #999 is no longer on record in W-4 history for this pay date.',
        note: null,
        other_runs_differ: false,
        other_runs_note: null,
      },
      exempt_renewal: {
        flagged: false,
        possible_exempt: false,
        election_id: null,
        exempt_year: null,
        renewal_year: null,
        renewal_due_on: null,
        status: 'none',
        paper_only: true,
        notice: null,
      },
      completeness_hints: [],
    };
    mocks.getW4Summary.mockResolvedValueOnce({ data: missingSummary });

    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(
      await screen.findByRole('heading', { name: 'Payroll used election #999 (no longer on record)' }),
    ).toBeTruthy();
    expect(screen.queryByText(/default withholding/i)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Print W-4 summary' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getAllByText(/Payroll used election #999 \(no longer on record\)/i).length).toBeGreaterThanOrEqual(1);
    expect(within(dialog).queryByText(/default withholding/i)).toBeNull();
  });

  it('shows the pre-Sep-8 fallback note when election_id was not recorded on the paycheck snapshot', async () => {
    const legacySummary: EmployeeW4Summary = {
      ...baseSummary,
      payroll_usage: {
        has_payroll_item: true,
        pay_period_id: 40,
        pay_period_status: 'committed',
        payroll_item_id: 71,
        election_id_recorded: false,
        used_election_id: null,
        current_history_election_id: 102,
        differs_from_current_history: false,
        summary_label: null,
        warning: null,
        note: 'This paycheck was calculated before Payroll recorded which W-4 it used; showing the W-4 on record for that date.',
        other_runs_differ: false,
        other_runs_note: null,
      },
    };
    mocks.getW4Summary.mockResolvedValueOnce({ data: legacySummary });

    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(
      await screen.findByText(/This paycheck was calculated before Payroll recorded which W-4 it used/i),
    ).toBeTruthy();
    expect(screen.getByText(/Election in effect for Jun 15, 2026/i)).toBeTruthy();
    expect(screen.queryByText('Entered after payroll')).toBeNull();
  });

  it('queries the API when the pay date changes', async () => {
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="client"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    const input = await screen.findByLabelText('Effective on pay date');
    fireEvent.change(input, { target: { value: '2026-09-15' } });

    await waitFor(() => {
      expect(mocks.getW4Summary).toHaveBeenCalledWith(expect.objectContaining({
        employeeId: 2,
        audience: 'client',
        companyId: 1,
        payDate: '2026-09-15',
      }));
    });
  });

  it('shows a retry control if loading fails', async () => {
    mocks.getW4Summary.mockRejectedValueOnce(new Error('W-4 summary temporarily unavailable'));
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect((await screen.findByRole('alert')).textContent).toContain('W-4 summary temporarily unavailable');
    mocks.getW4Summary.mockResolvedValueOnce({ data: baseSummary });
    fireEvent.click(screen.getByRole('button', { name: 'Retry W-4 summary' }));
    expect(await screen.findByText('Signed 2026 Paper W-4')).toBeTruthy();
  });

  it('hides signed W-4 uploads when signed_form_uploads_enabled is off and renders them when on', async () => {
    mocks.listSignedUploads.mockResolvedValue({
      data: [],
      meta: { can_upload: true, can_download: true, paper_retention_notice: 'Supplemental copy only.' },
    });

    mocks.getW4Summary.mockResolvedValueOnce({ data: { ...baseSummary, signed_form_uploads_enabled: false } });
    const { unmount } = render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    await screen.findByText('Signed 2026 Paper W-4');
    expect(screen.queryByRole('region', { name: /Uploaded signed paper W-4 copies/i })).toBeNull();
    expect(mocks.listSignedUploads).not.toHaveBeenCalled();
    unmount();

    mocks.getW4Summary.mockResolvedValueOnce({ data: { ...baseSummary, signed_form_uploads_enabled: true } });
    render(
      <MemoryRouter>
        <EmployeeW4SummaryPanel
          companyId={1}
          employeeId={2}
          audience="admin"
          documentsHref="/companies/1/employees/2/documents"
        />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('region', { name: /Uploaded signed paper W-4 copies/i })).toBeTruthy();
    await waitFor(() => expect(mocks.listSignedUploads).toHaveBeenCalledTimes(1));
  });
});
