// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it } from 'vitest';
import { MemoryRouter, useLocation, useNavigate } from 'react-router';
import { useUrlSearchText } from './useUrlSearchText';

function SearchBox() {
  const location = useLocation();
  const navigate = useNavigate();
  const [text, setText] = useUrlSearchText('search');
  return (
    <>
      <input aria-label="Search employees" value={text} onChange={(event) => setText(event.target.value)} />
      <output data-testid="address">{location.search}</output>
      <button type="button" onClick={() => navigate('?status=all')}>Clear search</button>
    </>
  );
}

const renderBox = (entry = '/employees?page=3') => render(
  <MemoryRouter initialEntries={[entry]}><SearchBox /></MemoryRouter>,
);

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
});
