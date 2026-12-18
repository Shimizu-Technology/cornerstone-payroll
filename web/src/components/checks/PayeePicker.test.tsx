// @vitest-environment jsdom
import { useState } from 'react';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { PayeePicker, type PickedPayee } from './PayeePicker';

const mocks = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn() }));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPayeesApi: { list: mocks.list, create: mocks.create },
}));

const payee = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, default_check_type: null, active: true, deactivated_at: null,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});

function Harness({ onChange = vi.fn() }: { onChange?: (value: PickedPayee | null) => void }) {
  const [value, setValue] = useState<PickedPayee | null>(null);
  return (
    <>
      <PayeePicker value={value} onChange={(next) => { setValue(next); onChange(next); }} newPayeeCheckType="vendor" />
      <output data-testid="picked">{value ? `${value.id}:${value.name}` : 'none'}</output>
    </>
  );
}

beforeEach(() => {
  vi.clearAllMocks();
  mocks.list.mockResolvedValue({
    check_payees: [payee(1, 'Treasurer of Guam', { default_check_type: 'grt' }), payee(2, 'Island Power Co')],
    can_manage: true,
  });
});
afterEach(cleanup);

const field = () => screen.getByRole('combobox', { name: 'Payable to' });

describe('PayeePicker', () => {
  it('searches saved payees and picks one with the keyboard', async () => {
    const onChange = vi.fn();
    render(<Harness onChange={onChange} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'power' } });
    expect(screen.getAllByRole('option').map((option) => option.textContent)).toEqual(['Island Power Co', 'Add “power” as a new payee']);
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(onChange).toHaveBeenLastCalledWith({ id: 2, name: 'Island Power Co', default_check_type: null });
    expect(screen.getByTestId('picked').textContent).toBe('2:Island Power Co');
    expect(screen.queryByRole('listbox')).toBeNull();
    expect(mocks.create).not.toHaveBeenCalled();
  });

  it('clears the choice when the name is edited away from it', async () => {
    const onChange = vi.fn();
    render(<Harness onChange={onChange} />);
    fireEvent.focus(field());
    fireEvent.click(await screen.findByRole('option', { name: /Treasurer of Guam/ }));
    fireEvent.change(field(), { target: { value: 'Treasurer' } });
    expect(onChange).toHaveBeenLastCalledWith(null);
  });

  it('adds a new payee inline with the form type', async () => {
    mocks.create.mockResolvedValue({ check_payee: payee(9, 'Harbor Supply'), existing: false });
    render(<Harness />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: '  Harbor   Supply ' } });
    fireEvent.click(screen.getByRole('option', { name: 'Add “Harbor Supply” as a new payee' }));
    await waitFor(() => expect(mocks.create).toHaveBeenCalledWith({ name: 'Harbor Supply', default_check_type: 'vendor' }));
    expect(await screen.findByText('Added “Harbor Supply” to saved payees.')).toBeTruthy();
    expect(screen.getByTestId('picked').textContent).toBe('9:Harbor Supply');
  });

  it('selects the existing payee with a short note when the new name is already saved', async () => {
    // The list loaded before someone else saved it, so the field still offers "Add new".
    mocks.create.mockResolvedValue({ check_payee: payee(5, 'Guam Waterworks'), existing: true });
    render(<Harness />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'guam waterworks' } });
    fireEvent.click(screen.getByRole('option', { name: /Add “guam waterworks”/ }));
    expect(await screen.findByText('“Guam Waterworks” is already a saved payee, so it was selected.')).toBeTruthy();
    expect(screen.getByTestId('picked').textContent).toBe('5:Guam Waterworks');
    expect((field() as HTMLInputElement).value).toBe('Guam Waterworks');
  });

  it('shows a refused name inline and keeps the typed text', async () => {
    mocks.create.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Name belongs to a deactivated saved payee; reactivate it instead'],
    }));
    render(<Harness />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'Old Vendor' } });
    fireEvent.click(screen.getByRole('option', { name: /Add “Old Vendor”/ }));
    expect((await screen.findByRole('alert')).textContent).toContain('reactivate it instead');
    expect((field() as HTMLInputElement).value).toBe('Old Vendor');
    expect(field().getAttribute('aria-invalid')).toBe('true');
    expect(screen.getByTestId('picked').textContent).toBe('none');
  });

  it('asks to refresh and retry when the client changed organization mid-save', async () => {
    mocks.create.mockRejectedValue(new ApiError('conflict', 409, undefined, {
      error: 'This company\'s organization changed while your request was being processed. Refresh and retry.',
      code: 'organization_changed',
    }));
    render(<Harness />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'New Vendor' } });
    fireEvent.click(screen.getByRole('option', { name: /Add “New Vendor”/ }));
    expect((await screen.findByRole('alert')).textContent).toContain('Nothing was saved. Refresh, then try again.');
    fireEvent.click(screen.getByRole('button', { name: 'Refresh payees' }));
    await waitFor(() => expect(mocks.list).toHaveBeenCalledTimes(2));
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('treats a typed name that exactly matches a saved payee as choosing it', async () => {
    render(<Harness />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'treasurer of guam' } });
    expect(screen.queryByRole('option', { name: /Add “/ })).toBeNull();
    fireEvent.blur(field());
    expect(screen.getByTestId('picked').textContent).toBe('1:Treasurer of Guam');
  });
});
