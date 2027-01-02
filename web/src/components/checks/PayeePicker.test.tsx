// @vitest-environment jsdom
import { useState } from 'react';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { Dialog, DialogContent, DialogTitle } from '@/components/ui/dialog';
import { PayeePicker, type PickedPayee } from './PayeePicker';

const mocks = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn() }));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPayeesApi: { list: mocks.list, create: mocks.create },
}));

const payee = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, default_check_type: null, active: true, deactivated_at: null, lock_version: 0,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});

function Harness({ onChange = vi.fn(), error, onRefresh }: { onChange?: (value: PickedPayee | null) => void; error?: string; onRefresh?: () => void }) {
  const [value, setValue] = useState<PickedPayee | null>(null);
  return (
    <>
      <PayeePicker value={value} onChange={(next) => { setValue(next); onChange(next); }} newPayeeCheckType="vendor" error={error} onRefresh={onRefresh} />
      <output data-testid="picked">{value ? `${value.id}:${value.name}` : 'none'}</output>
      <button type="button" onClick={() => setValue(null)}>Reset form</button>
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
    const onRefresh = vi.fn();
    render(<Harness onRefresh={onRefresh} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'New Vendor' } });
    fireEvent.click(screen.getByRole('option', { name: /Add “New Vendor”/ }));
    expect((await screen.findByRole('alert')).textContent).toContain('Nothing was saved. Refresh, then try again.');
    fireEvent.click(screen.getByRole('button', { name: 'Refresh payees' }));
    await waitFor(() => expect(mocks.list).toHaveBeenCalledTimes(2));
    expect(screen.queryByRole('alert')).toBeNull();
    // The surrounding form refreshes too, so it learns about lost access.
    expect(onRefresh).toHaveBeenCalledTimes(1);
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

  it('shows a newer 409 and its Refresh over the form’s earlier required-field error', async () => {
    mocks.create.mockRejectedValue(new ApiError('conflict', 409, undefined, {
      error: 'This company\'s organization changed while your request was being processed. Refresh and retry.',
      code: 'organization_changed',
    }));
    render(<Harness error="Check payee must be one of this client’s saved payees" />);
    expect(screen.getByRole('alert').textContent).toContain('Check payee must be one of');
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'New Vendor' } });
    fireEvent.click(screen.getByRole('option', { name: /Add “New Vendor”/ }));
    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Nothing was saved. Refresh, then try again.'));
    expect(screen.getByRole('button', { name: 'Refresh payees' })).toBeTruthy();
  });

  it('closes the open list on the first Escape inside a dialog and keeps the draft', async () => {
    const onOpenChange = vi.fn();
    render(
      <Dialog open onOpenChange={onOpenChange}>
        <DialogContent>
          <DialogTitle>Add a template</DialogTitle>
          <Harness />
        </DialogContent>
      </Dialog>,
    );
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'Harbor' } });
    expect(screen.getByRole('listbox')).toBeTruthy();
    fireEvent.keyDown(field(), { key: 'Escape' });
    expect(screen.queryByRole('listbox')).toBeNull();
    expect(onOpenChange).not.toHaveBeenCalled();
    expect((field() as HTMLInputElement).value).toBe('Harbor');
    // With the list closed, Escape is the dialog's again.
    fireEvent.keyDown(field(), { key: 'Escape' });
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it('empties the field when the parent resets the choice, but keeps text the user typed', async () => {
    render(<Harness />);
    fireEvent.focus(field());
    fireEvent.click(await screen.findByRole('option', { name: /Treasurer of Guam/ }));
    expect((field() as HTMLInputElement).value).toBe('Treasurer of Guam');
    fireEvent.change(field(), { target: { value: 'Treasurer of G' } });
    expect(screen.getByTestId('picked').textContent).toBe('none');
    expect((field() as HTMLInputElement).value).toBe('Treasurer of G');

    fireEvent.click(screen.getByRole('option', { name: /Treasurer of Guam/ }));
    expect(screen.getByTestId('picked').textContent).toBe('1:Treasurer of Guam');
    fireEvent.click(screen.getByRole('button', { name: 'Reset form' }));
    expect(screen.getByTestId('picked').textContent).toBe('none');
    expect((field() as HTMLInputElement).value).toBe('');
  });

  it('keeps the chosen payee when the list opens and Enter is pressed without a change', async () => {
    mocks.list.mockResolvedValue({ check_payees: [payee(7, 'ABC Power'), payee(8, 'Power')], can_manage: true });
    const onChange = vi.fn();
    function Chosen() {
      const [value, setValue] = useState<PickedPayee | null>({ id: 8, name: 'Power' });
      return (
        <>
          <PayeePicker value={value} onChange={(next) => { setValue(next); onChange(next); }} />
          <output data-testid="picked">{value ? `${value.id}:${value.name}` : 'none'}</output>
        </>
      );
    }
    render(<Chosen />);
    fireEvent.focus(field());
    const chosen = await screen.findByRole('option', { name: 'Power' });
    // "ABC Power" is listed first, but the list starts on the payee already chosen.
    expect(screen.getAllByRole('option').map((option) => option.textContent)).toEqual(['ABC Power', 'Power']);
    expect(chosen.getAttribute('aria-selected')).toBe('true');
    expect(field().getAttribute('aria-activedescendant')).toBe(chosen.id);
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(screen.getByTestId('picked').textContent).toBe('8:Power');
    expect(onChange).not.toHaveBeenCalledWith(expect.objectContaining({ id: 7 }));
    expect(screen.queryByRole('listbox')).toBeNull();
  });

  it('keeps a chosen payee that is no longer listed when Enter is pressed without a change', async () => {
    // "Power" was deactivated: only "ABC Power" is offered, and it must not replace it.
    mocks.list.mockResolvedValue({ check_payees: [payee(7, 'ABC Power'), payee(8, 'Power', { active: false })], can_manage: true });
    const onChange = vi.fn();
    render(<PayeePicker value={{ id: 8, name: 'Power' }} onChange={onChange} />);
    fireEvent.focus(field());
    const other = await screen.findByRole('option', { name: 'ABC Power' });
    expect(other.getAttribute('aria-selected')).toBe('false');
    expect(field().getAttribute('aria-activedescendant')).toBeNull();
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(onChange).not.toHaveBeenCalled();
    expect(screen.queryByRole('listbox')).toBeNull();
  });

  it('starts on the exact match for a typed name, not the first partial match', async () => {
    mocks.list.mockResolvedValue({ check_payees: [payee(7, 'ABC Power'), payee(8, 'Power')], can_manage: true });
    const onChange = vi.fn();
    render(<Harness onChange={onChange} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: 'ABC Power' });
    fireEvent.change(field(), { target: { value: 'power' } });
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(onChange).toHaveBeenLastCalledWith({ id: 8, name: 'Power', default_check_type: null });
  });

  it('scrolls the active option into view as the keyboard moves through a long list', async () => {
    mocks.list.mockResolvedValue({
      check_payees: Array.from({ length: 30 }, (_, index) => payee(index + 1, `Vendor ${String(index + 1).padStart(2, '0')}`)),
      can_manage: true,
    });
    const scrolled: string[] = [];
    const original = Element.prototype.scrollIntoView;
    Element.prototype.scrollIntoView = function scrollIntoView(this: Element, options?: boolean | ScrollIntoViewOptions) {
      expect(options).toEqual({ block: 'nearest' });
      scrolled.push(this.textContent ?? '');
    };
    try {
      render(<Harness />);
      fireEvent.focus(field());
      await screen.findByRole('option', { name: 'Vendor 01' });
      for (let step = 0; step < 24; step += 1) fireEvent.keyDown(field(), { key: 'ArrowDown' });
      expect(screen.getByRole('option', { name: 'Vendor 25' }).getAttribute('aria-selected')).toBe('true');
      expect(scrolled.at(-1)).toBe('Vendor 25');
    } finally {
      Element.prototype.scrollIntoView = original;
    }
  });

  it('keeps the active option at the first result when ArrowDown is pressed while payees load', async () => {
    let finish!: (value: unknown) => void;
    mocks.list.mockReturnValueOnce(new Promise((done) => { finish = done; }));
    render(<Harness />);
    fireEvent.focus(field());
    fireEvent.keyDown(field(), { key: 'ArrowDown' });
    fireEvent.keyDown(field(), { key: 'ArrowDown' });
    await act(async () => {
      finish({ check_payees: [payee(1, 'Treasurer of Guam'), payee(2, 'Island Power Co')], can_manage: true });
    });
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(screen.getByTestId('picked').textContent).toBe('1:Treasurer of Guam');
  });

  it('passes every list request to the tracker, even when the list fails', async () => {
    const tracked: Array<Promise<unknown>> = [];
    let calls = 0;
    const trackList = <T,>(request: Promise<T>) => { calls += 1; tracked.push(request); return request; };
    mocks.list.mockResolvedValueOnce({ check_payees: [payee(1, 'Treasurer of Guam')], can_manage: false });
    render(<PayeePicker value={null} onChange={vi.fn()} trackList={trackList} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    expect(calls).toBe(1);
    await expect(tracked[0]).resolves.toEqual(expect.objectContaining({ can_manage: false }));

    mocks.create.mockRejectedValueOnce(new ApiError('conflict', 409, undefined, { code: 'organization_changed' }));
    fireEvent.change(field(), { target: { value: 'Harbor Water Works' } });
    fireEvent.click(screen.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    mocks.list.mockRejectedValueOnce(new Error('Connection interrupted'));
    fireEvent.click(await screen.findByRole('button', { name: 'Refresh payees' }));
    await waitFor(() => expect(calls).toBe(2));
    await expect(tracked[1]).rejects.toThrow('Connection interrupted');
  });

  it('holds "Add new" while the form says writes must wait, by click and by Enter', async () => {
    let allowed = false;
    render(<PayeePicker value={null} onChange={vi.fn()} canAddNew={() => allowed} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'Harbor Water Works' } });
    const add = screen.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' });
    expect(add.getAttribute('aria-disabled')).toBe('true');
    fireEvent.click(add);
    fireEvent.keyDown(field(), { key: 'ArrowDown' });
    fireEvent.keyDown(field(), { key: 'Enter' });
    expect(mocks.create).not.toHaveBeenCalled();

    allowed = true;
    mocks.create.mockResolvedValueOnce({ check_payee: payee(40, 'Harbor Water Works'), existing: false });
    fireEvent.click(screen.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    await waitFor(() => expect(mocks.create).toHaveBeenCalledTimes(1));
  });

  it('tells nobody about an add that finishes after the picker is gone', async () => {
    let finish!: (value: unknown) => void;
    mocks.create.mockReturnValueOnce(new Promise((done) => { finish = done; }));
    const onChange = vi.fn();
    const onAdded = vi.fn();
    const view = render(<PayeePicker value={null} onChange={onChange} onAdded={onAdded} />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'Harbor Water Works' } });
    fireEvent.click(screen.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    view.unmount();
    await act(async () => { finish({ check_payee: payee(40, 'Harbor Water Works'), existing: false }); });
    expect(onAdded).not.toHaveBeenCalled();
    expect(onChange).not.toHaveBeenCalled();
  });

  it('hands a pick that finishes after an add to the parent’s current handler', async () => {
    let finish!: (value: unknown) => void;
    mocks.create.mockReturnValueOnce(new Promise((done) => { finish = done; }));
    const first = vi.fn();
    const latest = vi.fn();
    const view = render(<PayeePicker value={null} onChange={first} newPayeeCheckType="grt" />);
    fireEvent.focus(field());
    await screen.findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(field(), { target: { value: 'Harbor Water Works' } });
    fireEvent.click(screen.getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    view.rerender(<PayeePicker value={null} onChange={latest} newPayeeCheckType="vendor" />);
    await act(async () => { finish({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false }); });
    expect(mocks.create).toHaveBeenCalledWith({ name: 'Harbor Water Works', default_check_type: 'grt' });
    expect(first).not.toHaveBeenCalled();
    expect(latest).toHaveBeenCalledWith({ id: 40, name: 'Harbor Water Works', default_check_type: 'grt' });
  });

  describe('checkedPayees', () => {
    // The list the surrounding form's next refresh hands the picker.
    let nextChecked: ReturnType<typeof payee>[] = [];

    function Refreshable({ onChange }: { onChange: (value: PickedPayee | null) => void }) {
      const [value, setValue] = useState<PickedPayee | null>(null);
      const [checked, setChecked] = useState<ReturnType<typeof payee>[] | undefined>(undefined);
      return (
        <>
          <PayeePicker value={value} checkedPayees={checked} onChange={(next) => { setValue(next); onChange(next); }} />
          <output data-testid="picked">{value ? `${value.id}:${value.name}` : 'none'}</output>
          <button type="button" onClick={() => setChecked([...nextChecked])}>Refresh form</button>
        </>
      );
    }

    async function pickIslandPower(onChange = vi.fn()) {
      render(<Refreshable onChange={onChange} />);
      fireEvent.focus(field());
      fireEvent.click(await screen.findByRole('option', { name: /Island Power Co/ }));
      expect(screen.getByTestId('picked').textContent).toBe('2:Island Power Co');
      return onChange;
    }

    it('shows the form’s list and clears a chosen payee that was renamed, so its old name never picks it', async () => {
      const onChange = await pickIslandPower();
      nextChecked = [payee(2, 'Island Power (old account)'), payee(6, 'Island Power Co')];
      fireEvent.click(screen.getByRole('button', { name: 'Refresh form' }));
      expect(await screen.findByText('“Island Power Co” was renamed to “Island Power (old account)” since you chose it. Choose the payee again.')).toBeTruthy();
      await waitFor(() => expect(onChange).toHaveBeenLastCalledWith(null));
      expect((field() as HTMLInputElement).value).toBe('');
      fireEvent.focus(field());
      fireEvent.change(field(), { target: { value: 'Island Power Co' } });
      fireEvent.keyDown(field(), { key: 'Enter' });
      expect(screen.getByTestId('picked').textContent).toBe('6:Island Power Co');
      // The form's list is the one source: the picker asked for nothing more.
      expect(mocks.list).toHaveBeenCalledTimes(1);
    });

    it('clears a chosen payee that is gone or deactivated in the form’s list', async () => {
      await pickIslandPower();
      nextChecked = [payee(1, 'Treasurer of Guam'), payee(2, 'Island Power Co', { active: false })];
      fireEvent.click(screen.getByRole('button', { name: 'Refresh form' }));
      expect(await screen.findByText('“Island Power Co” is no longer an active saved payee. Choose the payee again.')).toBeTruthy();
      expect(screen.getByTestId('picked').textContent).toBe('none');
    });

    it('keeps a chosen payee whose name only changed in spacing or capitals, showing the new spelling', async () => {
      await pickIslandPower();
      nextChecked = [payee(2, 'Island Power CO')];
      fireEvent.click(screen.getByRole('button', { name: 'Refresh form' }));
      await waitFor(() => expect(screen.getByTestId('picked').textContent).toBe('2:Island Power CO'));
      await waitFor(() => expect((field() as HTMLInputElement).value).toBe('Island Power CO'));
      expect(screen.queryByText(/Choose the payee again/)).toBeNull();
    });
  });
});
