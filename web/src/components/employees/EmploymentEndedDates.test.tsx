// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { EmploymentEndedDates } from './EmploymentEndedDates';

afterEach(cleanup);

describe('EmploymentEndedDates', () => {
  it('shows when employment ended and an earlier last day worked', () => {
    render(<EmploymentEndedDates employee={{ status: 'terminated', termination_date: '2026-11-27', last_worked_on: '2026-11-24' }} />);
    expect(screen.getByText(/Employment ended/).textContent).toContain('Nov 27, 2026');
    expect(screen.getByText(/Last day worked/).textContent).toContain('Nov 24, 2026');
  });

  it('shows one date when the last day worked is the same', () => {
    render(<EmploymentEndedDates employee={{ status: 'terminated', termination_date: '2026-11-27', last_worked_on: '2026-11-27' }} />);
    expect(screen.getByText(/Employment ended/)).toBeTruthy();
    expect(screen.queryByText(/Last day worked/)).toBeNull();
  });

  it('shows nothing for someone still working', () => {
    const { container } = render(<EmploymentEndedDates employee={{ status: 'active', termination_date: undefined, last_worked_on: null }} />);
    expect(container.textContent).toBe('');
  });
});
