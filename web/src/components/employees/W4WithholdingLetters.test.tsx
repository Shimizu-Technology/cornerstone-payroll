// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { W4WithholdingLetters } from './W4WithholdingLetters';
import { withholdingLettersApi, type WithholdingLetter } from '@/services/w4-withholding-letters';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/services/w4-withholding-letters', () => ({
  withholdingLettersApi: { get: vi.fn(), create: vi.fn() },
}));

const letter: WithholdingLetter = {
  id: 6, agency: 'drt', letter_type: 'lock_in', letter_date: '2026-09-01', received_on: '2026-09-04',
  begin_on: '2026-11-01', effective_on: '2026-11-01', filing_status: 'single', reference: 'W45-TEST',
  outcome: 'current_w4_kept', adjustments: { additional_withholding: '10.00' }, warning: null,
  comparison_grid: { result: 'more', points: [['200', '25', '15']] },
};

describe('W4WithholdingLetters', () => {
  beforeEach(() => { vi.resetAllMocks(); });
  afterEach(cleanup);

  it('displays the retained election and its withholding comparison', async () => {
    vi.mocked(withholdingLettersApi.get).mockResolvedValue({ data: { locked: true, letters: [letter] } });
    render(<W4WithholdingLetters companyId={3} employeeId={8} />);
    expect(await screen.findByText('Locked by tax agency')).toBeTruthy();
    expect(screen.getByText('Current W-4 withholds more and stays in effect.')).toBeTruthy();
    await userEvent.click(screen.getByText('Withholding comparison'));
    const table = within(screen.getByRole('table'));
    expect(table.getByRole('rowheader', { name: '$200.00' })).toBeTruthy();
    expect(table.getByRole('cell', { name: '$25.00' })).toBeTruthy();
  });

  it('keeps the letter form open after a validation error', async () => {
    vi.mocked(withholdingLettersApi.get).mockResolvedValue({ data: { locked: false, letters: [] } });
    vi.mocked(withholdingLettersApi.create).mockRejectedValue(new Error('Enter a valid letter date'));
    render(<W4WithholdingLetters companyId={3} employeeId={8} />);
    await userEvent.click(await screen.findByRole('button', { name: 'Record withholding letter' }));
    await userEvent.type(screen.getByRole('textbox', { name: 'Letter reference (omit SSN)' }), 'W45-NEW');
    await userEvent.click(screen.getByRole('button', { name: 'Save letter' }));
    expect((await screen.findByRole('alert')).textContent).toContain('Enter a valid letter date');
    expect((screen.getByRole('textbox', { name: 'Letter reference (omit SSN)' }) as HTMLInputElement).value).toBe('W45-NEW');
    expect(withholdingLettersApi.create).toHaveBeenCalledWith(3, 8, expect.objectContaining({ reference: 'W45-NEW' }));
  });
  it('keeps Enter inside the letter draft from saving the employee profile', async () => {
    vi.mocked(withholdingLettersApi.get).mockResolvedValue({ data: { locked: false, letters: [] } });
    const saveProfile = vi.fn((event: React.FormEvent) => event.preventDefault());
    render(<form onSubmit={saveProfile}>
      <W4WithholdingLetters companyId={3} employeeId={8} />
      <button type="submit">Save employee</button>
    </form>);
    await userEvent.click(await screen.findByRole('button', { name: 'Record withholding letter' }));
    await userEvent.type(screen.getByRole('textbox', { name: 'Letter reference (omit SSN)' }), 'W45-NEW{Enter}');
    expect(saveProfile).not.toHaveBeenCalled();
    expect(withholdingLettersApi.create).not.toHaveBeenCalled();
  });
});
