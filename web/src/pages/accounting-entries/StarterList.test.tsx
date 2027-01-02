// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { StarterRow } from './answers';
import { StarterList } from './StarterList';

const row = (overrides: Partial<StarterRow> = {}): StarterRow => ({
  id: 'Reimbursements:null', name: 'Reimbursements', account_type: '', types: ['liability', 'asset'], existing: null, on: true,
  blanks: [{ key: 'phone', part: 'account', label: 'Account for Phone allowance', types: ['liability', 'asset'], suggestion: 'Reimbursements', decidedType: null, likelyType: null }],
  ...overrides,
});
const show = (shown: StarterRow) => {
  const onUse = vi.fn();
  const onEdit = vi.fn();
  render(<StarterList rows={[shown]} lists={{ accounts: [], types: ['liability', 'asset', 'expense'] }} added={[]} onUse={onUse} onEdit={onEdit} onClose={vi.fn()} />);
  return { onUse, onEdit };
};
afterEach(cleanup);

describe('StarterList', () => {
  it('shows a row without a type as not chosen, and lets someone choose any type it takes', () => {
    const { onUse, onEdit } = show(row());
    const type = screen.getByLabelText<HTMLSelectElement>('Account type for Reimbursements');
    expect(type.value).toBe('');
    expect(within(type).getAllByRole('option').map((option) => option.textContent)).toEqual(['Choose a type', 'Liability', 'Asset']);
    fireEvent.click(screen.getByRole('button', { name: 'Use these accounts' }));
    expect(screen.getByRole('alert').textContent).toBe('Choose a type for this account.');
    expect(onUse).not.toHaveBeenCalled();
    fireEvent.change(type, { target: { value: 'liability' } });
    expect(onEdit).toHaveBeenCalledWith('Reimbursements:null', { account_type: 'liability' });
  });

  it('tells a saved account apart from one typed below and not saved yet', () => {
    show(row({ existing: 4, account_type: 'liability' }));
    expect(screen.getByText('You already have this one. Phone allowance')).toBeTruthy();
    cleanup();
    show(row({ existing: 'new-1', account_type: 'liability' }));
    expect(screen.getByText('You typed this one below. It will be added when you save. Phone allowance')).toBeTruthy();
  });
});
