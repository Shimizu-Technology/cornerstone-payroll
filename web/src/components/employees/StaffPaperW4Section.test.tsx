// @vitest-environment jsdom
import { useState } from 'react';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { StaffPaperW4Section } from './StaffPaperW4Section';
import {
  initialStaffPaperW4Value,
  w4PaperEntryApi,
  type StaffPaperW4Value,
  type W4TimingResponse,
} from '@/services/w4-paper-entry';
import type { EmployeeW4Election } from '@/types';

vi.mock('@/services/w4-paper-entry', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/w4-paper-entry')>();
  return {
    ...actual,
    w4PaperEntryApi: {
      ...actual.w4PaperEntryApi,
      timing: vi.fn(),
    },
  };
});

const timingFixture: W4TimingResponse = {
  first_w4: false,
  fixed_effective_on: false,
  predictable: true,
  received_on: '2026-06-12',
  signed_on: '2026-06-11',
  due_on: '2026-07-12',
  apply_by: {
    pay_date: '2026-07-17',
    effective_on: '2026-07-04',
    recalculation_needed: false,
    all_open_drafts: true,
    runs: [
      {
        id: null,
        start_date: '2026-06-29',
        end_date: '2026-07-12',
        pay_date: '2026-07-17',
        status: 'predicted',
        run_purpose: 'regular',
        predicted: true,
      },
    ],
  },
  default_effective_on: '2026-06-20',
  targets: [
    {
      pay_date: '2026-06-19',
      effective_on: '2026-06-12',
      recalculation_needed: true,
      all_open_drafts: false,
      runs: [
        {
          id: 101,
          start_date: '2026-06-01',
          end_date: '2026-06-14',
          pay_date: '2026-06-19',
          status: 'calculated',
          run_purpose: 'regular',
          predicted: false,
        },
      ],
    },
    {
      pay_date: '2026-07-03',
      effective_on: '2026-06-20',
      recalculation_needed: false,
      all_open_drafts: true,
      runs: [
        {
          id: 102,
          start_date: '2026-06-15',
          end_date: '2026-06-28',
          pay_date: '2026-07-03',
          status: 'draft',
          run_purpose: 'regular',
          predicted: false,
        },
      ],
    },
  ],
  conflict: null,
  editions: [
    {
      year: 2026,
      available_on: '2026-01-01',
      exempt_renewal_deadline: '2027-02-16',
      step3_child_amount: 2200,
      source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf',
    },
  ],
  original_holders: [
    { value: 'client_office', label: 'Client office' },
    { value: 'cornerstone_file', label: 'Cornerstone file' },
  ],
};

function Harness({
  initial,
  elections = [],
}: {
  initial?: Partial<StaffPaperW4Value>;
  elections?: EmployeeW4Election[];
}) {
  const [value, setValue] = useState<StaffPaperW4Value>(() => ({
    ...initialStaffPaperW4Value(),
    received_on: '2026-06-12',
    w4_signed_on: '2026-06-11',
    ...initial,
  }));
  return (
    <StaffPaperW4Section
      companyId={7}
      employeeId={42}
      isEditing={true}
      elections={elections}
      value={value}
      onChange={setValue}
      errors={{}}
    />
  );
}

describe('StaffPaperW4Section', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.mocked(w4PaperEntryApi.timing).mockResolvedValue({ data: timingFixture });
  });
  afterEach(cleanup);

  it('defaults to the current Guam year with the next paper edition available in December', () => {
    const editions = [
      ...timingFixture.editions,
      { year: 2027, available_on: '2026-12-01', exempt_renewal_deadline: '2028-02-15',
        step3_child_amount: 2300, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' },
    ];
    vi.useFakeTimers({ toFake: ['Date'] });
    try {
      vi.setSystemTime(new Date('2026-12-31T13:59:00Z'));
      expect(initialStaffPaperW4Value(editions)).toMatchObject({ received_on: '2026-12-31', w4_form_version: 2026 });

      vi.setSystemTime(new Date('2026-12-31T14:00:00Z'));
      expect(initialStaffPaperW4Value(editions)).toMatchObject({ received_on: '2027-01-01', w4_form_version: 2027 });
    } finally {
      vi.useRealTimers();
    }
  });

  it('says on the unchecked box itself why saving stopped', () => {
    render(<StaffPaperW4Section companyId={7} value={initialStaffPaperW4Value()} onChange={() => {}} isEditing={false}
      errors={{ w4_effective_on: ['Record the signed paper Form W-4 before saving.'] }} />);
    const box = screen.getByRole('checkbox', { name: 'Record a paper Form W-4 with this hire' });
    expect(box.getAttribute('aria-invalid')).toBe('true');
    expect(document.getElementById(box.getAttribute('aria-describedby') ?? '')?.textContent).toBe('Record the signed paper Form W-4 before saving.');
  });

  it('shows W4Timing pay-date radio choices and never renders a raw date picker for effective_on', async () => {
    const user = userEvent.setup();
    render(<Harness />);

    await user.click(screen.getByRole('checkbox', { name: /Record a new paper Form W-4/i }));

    await waitFor(() => {
      expect(screen.getByText(/Pay date Jun 19, 2026/i)).toBeTruthy();
      expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy();
    });

    expect(screen.getByText('Recalculation needed')).toBeTruthy();
    expect(document.querySelector('input[type="date"][name="w4_effective_on"]')).toBeNull();
    const radios = screen.getAllByRole('radio');
    expect(radios).toHaveLength(2);
    expect((radios[1] as HTMLInputElement).checked).toBe(true);
  });

  it('clears and locks Steps 1(c)-4 when Exempt is checked, and restricts filing status when NRA is checked', async () => {
    const user = userEvent.setup();
    render(<Harness initial={{ active: true, filing_status: 'married', w4_dependent_credit: '2200' }} />);

    await waitFor(() => expect(w4PaperEntryApi.timing).toHaveBeenCalled());

    const exemptBox = screen.getByRole('checkbox', { name: /Exempt from income tax withholding/i });
    const nraBox = screen.getByRole('checkbox', { name: /Nonresident alien/i });
    const filingSelect = screen.getByLabelText(/Step 1\(c\) Filing status/i) as HTMLSelectElement;

    await user.click(exemptBox);
    expect(filingSelect.disabled).toBe(true);
    expect(filingSelect.value).toBe('single');
    expect((nraBox as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByLabelText(/Exempt tax year/i) as HTMLInputElement).value).toBe('2026');
    expect(screen.getByText(/Expires Feb 16, 2027/i)).toBeTruthy();

    await user.click(exemptBox);
    expect(filingSelect.disabled).toBe(false);
    expect((nraBox as HTMLInputElement).disabled).toBe(false);

    await user.click(nraBox);
    expect((exemptBox as HTMLInputElement).disabled).toBe(true);
    expect(screen.queryByRole('option', { name: 'Married filing jointly' })).toBeNull();
    expect(screen.getByRole('option', { name: 'Married filing separately' })).toBeTruthy();
  });

  it('offers Correct paper entry on paper elections and never on employee e-signed elections', () => {
    const elections: EmployeeW4Election[] = [
      {
        id: 11,
        employee_id: 42,
        company_id: 7,
        effective_on: '2026-03-01',
        filing_status: 'single',
        allowances: 0,
        additional_withholding: 0,
        w4_dependent_credit: 0,
        w4_step2_multiple_jobs: false,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        w4_form_version: 2026,
        w4_signed_on: '2026-02-20',
        received_on: '2026-02-21',
        w4_source_reference: 'Client office: Drawer 1',
        source: 'paper',
        reason: 'Paper W-4',
        created_at: '2026-02-21T00:00:00Z',
      },
      {
        id: 12,
        employee_id: 42,
        company_id: 7,
        effective_on: '2026-04-01',
        filing_status: 'married',
        allowances: 0,
        additional_withholding: 0,
        w4_dependent_credit: 0,
        w4_step2_multiple_jobs: false,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        w4_form_version: 2026,
        w4_signed_on: '2026-03-20',
        received_on: '2026-03-20',
        source: 'employee_esigned',
        reason: 'E-signed W-4',
        created_at: '2026-03-20T00:00:00Z',
      },
    ];

    render(<Harness elections={elections} />);
    const buttons = screen.getAllByRole('button', { name: /Correct paper entry/i });
    expect(buttons).toHaveLength(1);
  });

  it('preserves user form edits made while a slow timing response is still pending', async () => {
    let resolveTiming!: (value: { data: W4TimingResponse }) => void;
    const pendingTiming = new Promise<{ data: W4TimingResponse }>((resolve) => {
      resolveTiming = resolve;
    });
    vi.mocked(w4PaperEntryApi.timing).mockReturnValueOnce(pendingTiming);

    const user = userEvent.setup();
    render(<Harness initial={{ active: true }} />);

    // While timing is still pending, staff fills custodian, filing location, and reason
    await user.selectOptions(screen.getByLabelText(/Who keeps the signed paper/i), 'client_office');
    await user.type(screen.getByLabelText(/Where it.s kept/i), 'Cabinet C binder 4');
    await user.type(screen.getByLabelText(/Reason for this W-4 entry/i), 'Updated paper W-4');

    // Now the slow timing response resolves
    resolveTiming({ data: timingFixture });

    await waitFor(() => {
      expect(screen.getByText(/Pay date Jul 3, 2026/i)).toBeTruthy();
    });

    // Timing defaulted effective_on AND all concurrent form edits were preserved
    const radios = screen.getAllByRole('radio') as HTMLInputElement[];
    expect(radios[1].checked).toBe(true);
    expect((screen.getByLabelText(/Who keeps the signed paper/i) as HTMLSelectElement).value).toBe('client_office');
    expect((screen.getByLabelText(/Where it.s kept/i) as HTMLInputElement).value).toBe('Cabinet C binder 4');
    expect((screen.getByLabelText(/Reason for this W-4 entry/i) as HTMLInputElement).value).toBe('Updated paper W-4');
  });

  it('clears timingLoading and stale timing errors when Date received is cleared during a pending request', async () => {
    const neverResolving = new Promise<{ data: W4TimingResponse }>(() => {});
    vi.mocked(w4PaperEntryApi.timing).mockReturnValueOnce(neverResolving);

    const user = userEvent.setup();
    render(<Harness initial={{ active: true }} />);

    await waitFor(() => {
      expect(screen.getByText(/Checking eligible pay dates/i)).toBeTruthy();
    });

    await user.clear(screen.getByLabelText(/Date received/i));

    await waitFor(() => {
      expect(screen.queryByText(/Checking eligible pay dates/i)).toBeNull();
    });
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('clears a previously selected w4_effective_on when a subsequent timing request fails', async () => {
    vi.mocked(w4PaperEntryApi.timing)
      .mockResolvedValueOnce({ data: timingFixture })
      .mockRejectedValueOnce(new Error('Timing lookup failed'));

    const user = userEvent.setup();
    const stateRef: { current: StaffPaperW4Value | null } = { current: null };
    function ObservedHarness() {
      const [value, setValue] = useState<StaffPaperW4Value>(() => ({
        ...initialStaffPaperW4Value(),
        active: true,
        received_on: '2026-06-12',
        w4_signed_on: '2026-06-11',
      }));
      stateRef.current = value;
      return (
        <StaffPaperW4Section
          companyId={7}
          employeeId={42}
          isEditing={true}
          elections={[]}
          value={value}
          onChange={setValue}
          errors={{}}
        />
      );
    }

    render(<ObservedHarness />);
    await waitFor(() => expect(stateRef.current?.w4_effective_on).toBe('2026-06-20'));

    const receivedInput = screen.getByLabelText(/Date received/i);
    await user.clear(receivedInput);
    await user.type(receivedInput, '2026-06-14');

    await waitFor(() => expect(screen.getByText(/Timing lookup failed/i)).toBeTruthy());
    expect(stateRef.current?.w4_effective_on).toBe('');
  });

  it('clears the selected w4_effective_on when the timing lookup for a changed receipt date is rejected', async () => {
    let rejectTiming!: (reason: Error) => void;
    const deferredTiming = new Promise<{ data: W4TimingResponse }>((_resolve, reject) => {
      rejectTiming = reject;
    });
    vi.mocked(w4PaperEntryApi.timing)
      .mockResolvedValueOnce({ data: timingFixture })
      .mockReturnValueOnce(deferredTiming);

    const stateRef: { current: StaffPaperW4Value | null } = { current: null };
    function ObservedHarness() {
      const [value, setValue] = useState<StaffPaperW4Value>(() => ({
        ...initialStaffPaperW4Value(),
        active: true,
        received_on: '2026-06-12',
        w4_signed_on: '2026-06-11',
      }));
      stateRef.current = value;
      return (
        <StaffPaperW4Section
          companyId={7}
          employeeId={42}
          isEditing={true}
          elections={[]}
          value={value}
          onChange={setValue}
          errors={{}}
        />
      );
    }

    render(<ObservedHarness />);
    await waitFor(() => expect(stateRef.current?.w4_effective_on).toBe('2026-06-20'));

    // One valid receipt date to another, never empty: only the failed lookup can reset the choice.
    fireEvent.change(screen.getByLabelText(/Date received/i), { target: { value: '2026-06-14' } });
    await waitFor(() => expect(w4PaperEntryApi.timing).toHaveBeenCalledTimes(2));
    expect(stateRef.current?.received_on).toBe('2026-06-14');
    expect(stateRef.current?.w4_effective_on).toBe('2026-06-20');

    rejectTiming(new Error('Timing lookup failed'));

    await waitFor(() => expect(screen.getByText(/Timing lookup failed/i)).toBeTruthy());
    expect(stateRef.current?.w4_effective_on).toBe('');
  });

  it('explains the exempt deadline on a next-created payroll target', async () => {
    vi.mocked(w4PaperEntryApi.timing).mockResolvedValueOnce({
      data: {
        ...timingFixture,
        default_effective_on: '2027-02-16',
        targets: [
          {
            pay_date: null,
            effective_on: '2027-02-16',
            recalculation_needed: false,
            all_open_drafts: true,
            runs: [],
            must_pay_on_or_before: '2027-02-16',
          },
        ],
      },
    });

    render(<Harness initial={{ active: true, withholding_exempt: true, exempt_tax_year: 2026, received_on: '2027-02-16', w4_signed_on: '2027-02-16' }} />);
    await waitFor(() => {
      expect(screen.getByText(/on or before Feb 16, 2027/i)).toBeTruthy();
    });
  });
});

describe('StaffPaperW4Section edition defaults', () => {
  const editions2027 = [
    ...timingFixture.editions,
    { year: 2027, available_on: '2026-12-19', exempt_renewal_deadline: '2028-02-15',
      step3_child_amount: 2300, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' },
  ];

  function EditionHarness({
    entryMode,
    editions,
    initial,
  }: {
    entryMode: 'staff' | 'client-review' | 'client-direct';
    editions?: typeof editions2027;
    initial?: Partial<StaffPaperW4Value>;
  }) {
    // A new hire starts from the plain default, before any edition list has loaded.
    const [value, setValue] = useState<StaffPaperW4Value>(() => ({ ...initialStaffPaperW4Value(), ...initial }));
    return (
      <>
        <output data-testid="form-version">{value.w4_form_version}</output>
        <output data-testid="exempt-year">{String(value.exempt_tax_year)}</output>
        <StaffPaperW4Section
          companyId={7}
          entryMode={entryMode}
          isEditing={false}
          hireDate="2026-12-21"
          editions={editions}
          value={value}
          onChange={setValue}
          errors={{}}
        />
      </>
    );
  }

  function editionOptions(): string[] {
    const select = screen.getByLabelText(/Form edition year/i) as HTMLSelectElement;
    return Array.from(select.options).map((option) => option.textContent ?? '');
  }

  beforeEach(() => {
    vi.clearAllMocks();
    vi.useFakeTimers({ toFake: ['Date'] });
  });
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
  });

  it('lets a client manager in review mode pick Form W-4 (2027) on December 20, 2026 while 2026 stays the default', async () => {
    vi.setSystemTime(new Date('2026-12-20T02:00:00Z')); // December 20, 2026 in Guam
    render(<EditionHarness entryMode="client-review" editions={editions2027} initial={{ active: true }} />);

    expect(editionOptions()).toEqual(['Form W-4 (2026)', 'Form W-4 (2027)']);
    expect(screen.getByTestId('form-version').textContent).toBe('2026');
    expect(w4PaperEntryApi.timing).not.toHaveBeenCalled();

    fireEvent.change(screen.getByLabelText(/Form edition year/i), { target: { value: '2027' } });
    expect(screen.getByTestId('form-version').textContent).toBe('2027');
  });

  it('defaults a client-review entry to Form W-4 (2027) from January 1, 2027 in Guam', async () => {
    vi.setSystemTime(new Date('2027-01-02T02:00:00Z')); // January 2, 2027 in Guam
    render(<EditionHarness entryMode="client-review" editions={editions2027} initial={{ active: true, w4_form_version: 2026 }} />);

    await waitFor(() => expect(screen.getByTestId('form-version').textContent).toBe('2027'));
    expect(editionOptions()).toEqual(['Form W-4 (2026)', 'Form W-4 (2027)']);
    expect(w4PaperEntryApi.timing).not.toHaveBeenCalled();
  });

  it('re-defaults a new hire to the 2027 edition when the timing editions arrive after the Guam new year', async () => {
    vi.setSystemTime(new Date('2027-01-02T02:00:00Z'));
    vi.mocked(w4PaperEntryApi.timing).mockResolvedValue({ data: { ...timingFixture, editions: editions2027 } });
    render(
      <EditionHarness
        entryMode="staff"
        initial={{ active: true, w4_form_version: 2026, withholding_exempt: true, exempt_tax_year: 2026,
          received_on: '2027-01-02', w4_signed_on: '2027-01-02' }}
      />,
    );

    await waitFor(() => expect(screen.getByTestId('form-version').textContent).toBe('2027'));
    expect(screen.getByTestId('exempt-year').textContent).toBe('2027');
  });

  it('keeps 2026 as the new-hire default on December 20, 2026 when both editions are offered', async () => {
    vi.setSystemTime(new Date('2026-12-20T02:00:00Z'));
    vi.mocked(w4PaperEntryApi.timing).mockResolvedValue({ data: { ...timingFixture, editions: editions2027 } });
    render(<EditionHarness entryMode="client-direct" initial={{ active: true, received_on: '2026-12-20', w4_signed_on: '2026-12-20' }} />);

    await waitFor(() => expect(editionOptions()).toEqual(['Form W-4 (2026)', 'Form W-4 (2027)']));
    expect(screen.getByTestId('form-version').textContent).toBe('2026');
    expect(initialStaffPaperW4Value(editions2027).w4_form_version).toBe(2026);
  });

  it('does not override an edition someone already picked', async () => {
    vi.setSystemTime(new Date('2027-01-02T02:00:00Z'));
    const { rerender } = render(<EditionHarness entryMode="client-review" editions={editions2027} initial={{ active: true }} />);
    await waitFor(() => expect(screen.getByTestId('form-version').textContent).toBe('2027'));

    fireEvent.change(screen.getByLabelText(/Form edition year/i), { target: { value: '2026' } });
    expect(screen.getByTestId('form-version').textContent).toBe('2026');

    const laterList = [...editions2027, { ...editions2027[1], year: 2028, available_on: '2027-12-18' }];
    rerender(<EditionHarness entryMode="client-review" editions={laterList} initial={{ active: true }} />);
    expect(screen.getByTestId('form-version').textContent).toBe('2026');
  });
});
