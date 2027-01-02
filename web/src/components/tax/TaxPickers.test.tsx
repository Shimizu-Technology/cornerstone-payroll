// @vitest-environment jsdom

import { useState, type FormEvent } from 'react';
import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({ listClients: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks }));
import { TaxDialog } from './TaxFormParts';
import { ClientPicker } from './TaxPickers';

const CLIENTS = [{ id: 1, display_name: 'Sample, Rosa' }, { id: 2, display_name: 'Sample, Peter' }];

function Form({ onClose = () => undefined }: { onClose?: () => void }) {
  const [client, setClient] = useState<{ id: number; name: string }>();
  return (
    <TaxDialog open title="A form" footer={null} onOpenChange={(open) => { if (!open) onClose(); }}>
      <ClientPicker value={client?.id ?? null} name={client?.name ?? ''} onPick={(picked) => setClient(picked ? { id: picked.id, name: picked.display_name } : undefined)} />
      <input aria-label="The next box" />
    </TaxDialog>
  );
}
const names = () => screen.queryByRole('listbox', { name: 'Matching clients' });

beforeEach(() => mocks.listClients.mockResolvedValue({ items: CLIENTS, page: 1, perPage: 8, total: 2 }));
afterEach(() => { cleanup(); vi.resetAllMocks(); });

describe('ClientPicker', () => {
  it('opens the names over the form, and puts the focus on what takes their place', async () => {
    render(<Form />);
    const box = screen.getByRole('combobox', { name: 'Client' });
    await userEvent.click(box);
    await waitFor(() => expect(names()).toBeTruthy());
    // Outside the form, which would cut it off, and laid over what is there, so nothing moves when it comes and goes.
    expect(screen.getByRole('dialog').contains(names())).toBe(false);
    expect(names()?.closest('.fixed')).toBeTruthy();
    await userEvent.click(within(names() as HTMLElement).getByRole('option', { name: 'Sample, Rosa' }));
    expect(screen.getByText('Sample, Rosa')).toBeTruthy();
    expect(names()).toBeNull();
    const change = screen.getByRole('button', { name: 'Change' });
    expect(document.activeElement).toBe(change);
    await userEvent.click(change);
    expect(document.activeElement).toBe(screen.getByRole('combobox', { name: 'Client' }));
  });

  it('puts the names away when somebody goes on to another box', async () => {
    render(<Form />);
    await userEvent.click(screen.getByRole('combobox', { name: 'Client' }));
    await waitFor(() => expect(names()).toBeTruthy());
    await userEvent.click(screen.getByLabelText('The next box'));
    expect(names()).toBeNull();
  });

  it('closes the names on Escape before the form', async () => {
    const onClose = vi.fn();
    render(<Form onClose={onClose} />);
    await userEvent.click(screen.getByRole('combobox', { name: 'Client' }));
    await waitFor(() => expect(names()).toBeTruthy());
    await userEvent.keyboard('{Escape}');
    expect(names()).toBeNull();
    expect(onClose).not.toHaveBeenCalled();
    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('goes through the names with the arrow keys, and Enter takes the marked one without sending the form', async () => {
    const onSubmit = vi.fn((event: FormEvent) => event.preventDefault());
    render(<form onSubmit={onSubmit}><Form /><button type="submit">Save</button></form>);
    const box = screen.getByRole('combobox', { name: 'Client' });
    await userEvent.click(box);
    await waitFor(() => expect(names()).toBeTruthy());
    expect(box.getAttribute('aria-expanded')).toBe('true');
    expect(box.getAttribute('aria-controls')).toBe(names()?.id);
    const marked = () => document.getElementById(box.getAttribute('aria-activedescendant') ?? '')?.textContent;
    await userEvent.keyboard('{ArrowDown}');
    expect(marked()).toBe('Sample, Rosa');
    await userEvent.keyboard('{ArrowDown}');
    expect(marked()).toBe('Sample, Peter');
    await userEvent.keyboard('{ArrowDown}{ArrowUp}');
    expect(screen.getByRole('option', { selected: true }).textContent).toBe('Sample, Peter');
    await userEvent.keyboard('{Enter}');
    expect(screen.getByText('Sample, Peter')).toBeTruthy();
    expect(onSubmit).not.toHaveBeenCalled();
  });

  it('forgets the marked name as soon as more letters are typed', async () => {
    render(<Form />);
    const box = screen.getByRole('combobox', { name: 'Client' });
    await userEvent.click(box);
    await waitFor(() => expect(names()).toBeTruthy());
    await userEvent.keyboard('{ArrowDown}');
    // Before the new search has even begun, so the old names are still up.
    await userEvent.keyboard('p{Enter}');
    expect(screen.queryByRole('button', { name: 'Change' })).toBeNull();
    expect(screen.getByRole('combobox', { name: 'Client' })).toBeTruthy();
  });

  it('treats the names as part of the box when the focus goes into them', async () => {
    const onClose = vi.fn();
    render(<Form onClose={onClose} />);
    await userEvent.click(screen.getByRole('combobox', { name: 'Client' }));
    await waitFor(() => expect(names()).toBeTruthy());
    act(() => (names()?.closest('[data-names]') as HTMLElement).focus());
    expect(names()).toBeTruthy();
    await userEvent.keyboard('{Escape}');
    expect(names()).toBeNull();
    expect(onClose).not.toHaveBeenCalled();
  });

  it('doesn’t send the form when Enter follows half a name', async () => {
    const onSubmit = vi.fn((event: FormEvent) => event.preventDefault());
    render(<form onSubmit={onSubmit}><ClientPicker value={null} name="" onPick={() => undefined} /><button type="submit">Save</button></form>);
    await userEvent.type(screen.getByRole('combobox', { name: 'Client' }), 'Sam{Enter}');
    expect(onSubmit).not.toHaveBeenCalled();
  });

  it('ignores an older search that answers after a newer one', async () => {
    const answers = new Map<string, (names: string[]) => void>();
    mocks.listClients.mockImplementation(({ q }: { q: string }) => new Promise((resolve) => {
      answers.set(q, (found) => resolve({ items: found.map((display_name, id) => ({ id: id + 1, display_name })), page: 1, perPage: 8, total: found.length }));
    }));
    render(<Form />);
    const box = screen.getByRole('combobox', { name: 'Client' });
    await userEvent.type(box, 'ro');
    await waitFor(() => expect(answers.has('ro')).toBe(true));
    await userEvent.type(box, 's');
    await waitFor(() => expect(answers.has('ros')).toBe(true));
    await act(async () => { answers.get('ros')?.(['Rosa Newer']); });
    expect(screen.getByRole('option', { name: 'Rosa Newer' })).toBeTruthy();
    await act(async () => { answers.get('ro')?.(['Robert Older']); });
    expect(screen.queryByRole('option', { name: 'Robert Older' })).toBeNull();
    expect(screen.getByRole('option', { name: 'Rosa Newer' })).toBeTruthy();
  });

  it('starts a change with an empty box and nobody’s old names', async () => {
    render(<Form />);
    await userEvent.type(screen.getByRole('combobox', { name: 'Client' }), 'rosa');
    await waitFor(() => expect(mocks.listClients).toHaveBeenLastCalledWith(expect.objectContaining({ q: 'rosa' }), expect.anything()));
    await userEvent.click(await screen.findByRole('option', { name: 'Sample, Rosa' }));
    mocks.listClients.mockReturnValue(new Promise(() => undefined));
    await userEvent.click(screen.getByRole('button', { name: 'Change' }));
    expect(screen.getByRole<HTMLInputElement>('combobox', { name: 'Client' }).value).toBe('');
    expect(names()).toBeNull();
  });
});
