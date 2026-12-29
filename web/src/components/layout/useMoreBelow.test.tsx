// @vitest-environment jsdom
import { act, cleanup, render, screen } from '@testing-library/react';
import { useRef } from 'react';
import { afterEach, expect, it } from 'vitest';
import { useMoreBelow } from './useMoreBelow';

function Box() {
  const ref = useRef<HTMLDivElement | null>(null);
  const more = useMoreBelow(ref);
  return <div ref={ref} data-testid="box">{more ? 'More below' : 'All shown'}</div>;
}

function size(box: HTMLElement, { scrollHeight, clientHeight, scrollTop }: { scrollHeight: number; clientHeight: number; scrollTop: number }) {
  Object.defineProperty(box, 'scrollHeight', { configurable: true, value: scrollHeight });
  Object.defineProperty(box, 'clientHeight', { configurable: true, value: clientHeight });
  Object.defineProperty(box, 'scrollTop', { configurable: true, writable: true, value: scrollTop });
}

afterEach(cleanup);

it('says there is more below until the list is scrolled to the end', () => {
  render(<Box />);
  const box = screen.getByTestId('box');
  size(box, { scrollHeight: 900, clientHeight: 500, scrollTop: 0 });
  act(() => { window.dispatchEvent(new Event('resize')); });
  expect(box.textContent).toBe('More below');
  size(box, { scrollHeight: 900, clientHeight: 500, scrollTop: 400 });
  act(() => { box.dispatchEvent(new Event('scroll')); });
  expect(box.textContent).toBe('All shown');
});
