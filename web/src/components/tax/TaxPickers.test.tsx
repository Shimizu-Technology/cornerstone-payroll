// @vitest-environment jsdom

import { useState } from 'react';
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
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
const names = () => screen.queryByRole('list', { name: 'Matching clients' });

beforeEach(() => mocks.listClients.mockResolvedValue({ items: CLIENTS, page: 1, perPage: 8, total: 2 }));
afterEach(() => { cleanup(); vi.resetAllMocks(); });

describe('ClientPicker', () => {
  it('opens the names over the form, and puts the focus on what takes their place', async () => {
    render(<Form />);
    const box = screen.getByRole('searchbox', { name: 'Client' });
    await userEvent.click(box);
    await waitFor(() => expect(names()).toBeTruthy());
    // Laid over what is below, so nothing moves when they come and go.
    expect(names()?.parentElement?.className).toContain('absolute');
    await userEvent.click(within(names() as HTMLElement).getByRole('button', { name: 'Sample, Rosa' }));
    expect(screen.getByText('Sample, Rosa')).toBeTruthy();
    expect(names()).toBeNull();
    const change = screen.getByRole('button', { name: 'Change' });
    expect(document.activeElement).toBe(change);
    await userEvent.click(change);
    expect(document.activeElement).toBe(screen.getByRole('searchbox', { name: 'Client' }));
  });

  it('puts the names away when somebody goes on to another box', async () => {
    render(<Form />);
    await userEvent.click(screen.getByRole('searchbox', { name: 'Client' }));
    await waitFor(() => expect(names()).toBeTruthy());
    await userEvent.click(screen.getByLabelText('The next box'));
    expect(names()).toBeNull();
  });

  it('closes the names on Escape before the form', async () => {
    const onClose = vi.fn();
    render(<Form onClose={onClose} />);
    await userEvent.click(screen.getByRole('searchbox', { name: 'Client' }));
    await waitFor(() => expect(names()).toBeTruthy());
    await userEvent.keyboard('{Escape}');
    expect(names()).toBeNull();
    expect(onClose).not.toHaveBeenCalled();
    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(1);
  });
});
