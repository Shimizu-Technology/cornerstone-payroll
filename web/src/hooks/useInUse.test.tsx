// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { useRef, useState, type ReactElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useHeld } from './useHeld';
import { IN_USE_MS, useInUse } from './useInUse';

function Panel(): ReactElement {
  const ref = useRef<HTMLDivElement>(null);
  const [rows, setRows] = useState('1,2');
  const inUse = useInUse(ref);
  const { shown, held, showLatest } = useHeld(rows, rows, inUse);
  return (
    <>
      <button type="button" onClick={() => setRows('3,1,2')}>Somebody else</button>
      <div ref={ref}>
        <p>{inUse ? 'In use' : 'Free'}</p>
        <output>{shown}</output>
        <select aria-label="Status"><option>One</option></select>
        <input type="checkbox" aria-label="Pick" />
        {held && <button type="button" onClick={showLatest}>Show the latest</button>}
      </div>
    </>
  );
}

beforeEach(() => { vi.useFakeTimers(); });
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('whether someone is using a part of the page', () => {
  it('is in use while a picker has the cursor, and free once it leaves', () => {
    render(<Panel />);
    expect(screen.getByText('Free')).toBeTruthy();
    act(() => screen.getByLabelText('Status').focus());
    expect(screen.getByText('In use')).toBeTruthy();
    act(() => screen.getByLabelText('Status').blur());
    expect(screen.getByText('Free')).toBeTruthy();
  });

  it('is in use for a few seconds after a touch or a mouse move', () => {
    render(<Panel />);
    fireEvent.pointerMove(screen.getByLabelText('Pick'));
    act(() => { vi.advanceTimersByTime(IN_USE_MS - 1); });
    expect(screen.getByText('In use')).toBeTruthy();
    fireEvent.pointerMove(screen.getByLabelText('Pick'));
    act(() => { vi.advanceTimersByTime(IN_USE_MS - 1); });
    expect(screen.getByText('In use')).toBeTruthy();
    act(() => { vi.advanceTimersByTime(1); });
    expect(screen.getByText('Free')).toBeTruthy();
  });

  it('holds a new order while in use, and shows it when free or asked', () => {
    render(<Panel />);
    act(() => screen.getByLabelText('Status').focus());
    fireEvent.click(screen.getByText('Somebody else'));
    expect(screen.getByRole('status').textContent).toBe('1,2');
    fireEvent.click(screen.getByText('Show the latest'));
    expect(screen.getByRole('status').textContent).toBe('3,1,2');
    expect(screen.queryByText('Show the latest')).toBeNull();
  });
});
