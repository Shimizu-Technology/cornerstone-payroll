// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ComplianceFields, ComplianceSummary, type ComplianceDetails } from './HrComplianceFields';

const paper = { first_work_day: '2026-01-02', rehire: false, form_choice: 'new_form' } as const;
const defaultFields = {
  taskId: 1, open: true, action: 'dates', setAction: vi.fn(), loadReportRoster: vi.fn().mockResolvedValue([]),
} as const;

describe('HR compliance fields', () => {
  afterEach(cleanup);

  it('shows the open-ended retention rule until all covered spans have ended', () => {
    const { rerender } = render(<ComplianceSummary taskKey="i9_section_2" details={{
      ...paper, rehire: true, form_choice: 'supplement_b', keep_while_employed: true, retain_until: null,
    }} />);
    expect(screen.getByText('Keep while employed; then the later of 3 years after hire or 1 year after termination')).toBeTruthy();
    expect(screen.queryByText(/Keep the paper form through/)).toBeNull();
    rerender(<ComplianceSummary taskKey="i9_section_2" details={{ ...paper, retain_until: '2029-01-02' }} />);
    expect(screen.queryByText(/Keep while employed/)).toBeNull();
    expect(screen.getByText('Keep the paper form through at least Jan 2, 2029.')).toBeTruthy();
  });

  it('warns against storing identifiers and enables Supplement B only with prior Section 2 completion', async () => {
    const details: ComplianceDetails = {
      ...paper, rehire: true, form_choice: null,
      prior: { first_work_day: '2025-08-03', section1_completed_on: '2025-08-03', section2_completed_on: null },
    };
    const { rerender } = render(<ComplianceFields {...defaultFields} taskKey="i9_section_2" details={details} staff />);
    expect(screen.getByText("Don't record document numbers or SSNs")).toBeTruthy();
    expect(screen.getByRole<HTMLOptionElement>('option', { name: 'Supplement B on the prior form' }).disabled).toBe(true);

    rerender(<ComplianceFields {...defaultFields} taskKey="i9_section_2" staff details={{
      ...details, prior: { first_work_day: '2025-08-03', section1_completed_on: '2025-08-03', section2_completed_on: '2025-08-04' },
    }} />);
    const user = userEvent.setup();
    expect(screen.getByRole<HTMLOptionElement>('option', { name: 'Supplement B on the prior form' }).disabled).toBe(false);
    await user.selectOptions(screen.getByLabelText('Paper form for this rehire'), 'supplement_b');
    expect(screen.getByLabelText('Supplement B completed on')).toBeTruthy();
    expect(screen.queryByLabelText('Completed by')).toBeNull();
  });

  it('labels the estimated separation before confirmed hire dates are entered', () => {
    render(<ComplianceSummary taskKey="csed_new_hire_report" details={{
      first_work_day: null, rehire: true, previous_separation_on: '2026-02-15', days_separated: 13, separation_estimated: true,
    }} />);
    expect(screen.getByText(/Estimated 13 days separated/)).toBeTruthy();
  });
});
