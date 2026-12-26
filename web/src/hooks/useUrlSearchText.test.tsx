// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it } from 'vitest';
import { MemoryRouter, useLocation, useNavigate, useSearchParams } from 'react-router';
import { useUrlSearchText } from './useUrlSearchText';

function SearchBox() {
  const location = useLocation();
  const navigate = useNavigate();
  const [, setParams] = useSearchParams();
  const [text, setText] = useUrlSearchText('search');
  return (
    <>
      <button type="button" onClick={() => navigate(-1)}>Back</button>
      <button type="button" onClick={() => navigate(1)}>Forward</button>
      <button type="button" onClick={() => setParams((current) => { const next = new URLSearchParams(current); next.set('status', 'all'); return next; })}>Show everyone</button>
      <input aria-label="Search employees" value={text} onChange={(event) => setText(event.target.value)} />
      <output data-testid="address">{location.search}</output>
      <button type="button" onClick={() => navigate('?status=all')}>Clear search</button>
    </>
  );
}

const renderBox = (entry: string | string[] = '/employees?page=3') => {
  const entries = Array.isArray(entry) ? entry : [entry];
  return render(<MemoryRouter initialEntries={entries} initialIndex={entries.length - 1}><SearchBox /></MemoryRouter>);
};

afterEach(cleanup);

describe('useUrlSearchText', () => {
  it('keeps every letter when typing fast, then puts the text in the address', async () => {
    renderBox();
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    await userEvent.type(box, 'Wren Ivy-Santos', { delay: null });

    expect(box).toHaveProperty('value', 'Wren Ivy-Santos');
    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe('?search=Wren+Ivy-Santos'));
    expect(box).toHaveProperty('value', 'Wren Ivy-Santos');
  });

  it('keeps letters typed while the address is catching up', async () => {
    renderBox();
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    await userEvent.type(box, 'No', { delay: null });
    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe('?search=No'));
    // A letter every 15 ms, the speed that dropped letters before.
    for (const letter of 'el Tamar') {
      fireEvent.change(box, { target: { value: `${(box as HTMLInputElement).value}${letter}` } });
      await act(() => new Promise((resolve) => setTimeout(resolve, 15)));
    }
    expect(box).toHaveProperty('value', 'Noel Tamar');
    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe('?search=Noel+Tamar'));
  });

  it('starts from the address and follows a change made elsewhere', async () => {
    renderBox('/employees?search=Mia');
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    expect(box).toHaveProperty('value', 'Mia');

    await userEvent.click(screen.getByRole('button', { name: 'Clear search' }));
    expect(box).toHaveProperty('value', '');
  });

  it('keeps the other filters and goes back to the first page', async () => {
    renderBox('/employees?status=all&page=4');
    await userEvent.type(screen.getByRole('textbox', { name: 'Search employees' }), 'Ka', { delay: null });
    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe('?status=all&search=Ka'));
  });

  it('can be emptied', async () => {
    renderBox('/employees?search=Mia');
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    await userEvent.clear(box);
    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe(''));
    expect(box).toHaveProperty('value', '');
  });

  it('follows Back and Forward', async () => {
    renderBox(['/employees?search=Mia', '/employees?search=Noel']);
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    expect(box).toHaveProperty('value', 'Noel');

    await userEvent.click(screen.getByRole('button', { name: 'Back' }));
    expect(box).toHaveProperty('value', 'Mia');
    await userEvent.click(screen.getByRole('button', { name: 'Forward' }));
    expect(box).toHaveProperty('value', 'Noel');
  });

  it('keeps the text and the other filter when that filter changes mid-typing', async () => {
    renderBox('/employees');
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    await userEvent.type(box, 'Wr', { delay: null });
    await userEvent.click(screen.getByRole('button', { name: 'Show everyone' }));
    expect(screen.getByTestId('address').textContent).toBe('?status=all');
    expect(box).toHaveProperty('value', 'Wr');
    await userEvent.type(box, 'en', { delay: null });

    await waitFor(() => expect(screen.getByTestId('address').textContent).toBe('?status=all&search=Wren'));
    expect(box).toHaveProperty('value', 'Wren');
  });

  it('drops a pending write on Back, even when both entries have the same search text', async () => {
    renderBox(['/employees?status=active', '/employees?status=all']);
    const box = screen.getByRole('textbox', { name: 'Search employees' });
    await userEvent.type(box, 'Ma', { delay: null });
    await userEvent.click(screen.getByRole('button', { name: 'Back' }));

    expect(box).toHaveProperty('value', '');
    await act(() => new Promise((resolve) => setTimeout(resolve, 400)));
    expect(screen.getByTestId('address').textContent).toBe('?status=active');
    expect(box).toHaveProperty('value', '');

    await userEvent.click(screen.getByRole('button', { name: 'Forward' }));
    await act(() => new Promise((resolve) => setTimeout(resolve, 400)));
    expect(screen.getByTestId('address').textContent).toBe('?status=all');
    expect(box).toHaveProperty('value', '');
  });
});
