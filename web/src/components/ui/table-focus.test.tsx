// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from './table';

afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.useRealTimers(); });

function worksheet({ fixedColumn = true, fixedHeader = true, left = 140, top = 60, width = 110 } = {}) {
  const frames: FrameRequestCallback[] = [];
  vi.spyOn(window, 'requestAnimationFrame').mockImplementation(callback => frames.push(callback));
  render(<Table>
    <TableHeader><TableRow><TableHead style={fixedHeader ? { position: 'sticky', top: 0 } : {}}>Name</TableHead><TableHead>Hours</TableHead></TableRow></TableHeader>
    <TableBody><TableRow><TableCell stickyLeft={fixedColumn}>Casey Example</TableCell><TableCell><label htmlFor="hours-box">Edit</label><input id="hours-box" aria-label="Hours" /></TableCell></TableRow></TableBody>
  </Table>);
  const table = screen.getByRole('table');
  const scroller = table.parentElement!;
  const hours = screen.getByRole('textbox');
  const title = screen.getByRole('columnheader', { name: 'Name' });
  const nameCell = screen.getByRole('cell', { name: 'Casey Example' });
  Object.defineProperty(scroller, 'clientWidth', { value: 300 });
  const rect = (node: HTMLElement, x: number, y: number, w: number, h: number) =>
    vi.spyOn(node, 'getBoundingClientRect').mockReturnValue(new DOMRect(x, y, w, h));
  rect(scroller, 0, 0, 300, 200);
  rect(nameCell, 0, 40, 100, 40);
  rect(title, 0, 0, 100, 40);
  rect(title.closest('thead')!, 0, 0, 300, 40);
  scroller.scrollLeft = 50;
  scroller.scrollTop = 50;
  vi.spyOn(hours, 'getBoundingClientRect').mockImplementation(() =>
    new DOMRect(left + 50 - scroller.scrollLeft, top + 50 - scroller.scrollTop, width, 30));
  const focus = () => act(() => {
    hours.focus();
    frames.splice(0).forEach(callback => callback(0));
  });
  return { hours, scroller, focus };
}

it('keeps the start of a wide control clear of the fixed name column after the second pass', () => {
  const { hours, focus } = worksheet({ left: 103, width: 230 });
  focus();
  expect(hours.getBoundingClientRect().left).toBe(108);
});

it.each(['mouse', 'touch'])('does not move a visible control pressed with %s, and still reveals a later focus', pointerType => {
  const { hours, scroller, focus } = worksheet({ left: 103, top: 43 });
  fireEvent.pointerDown(hours, { pointerType });
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([50, 50]);
  act(() => hours.blur());
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([45, 45]);
});

it('does not adjust horizontal scroll without a fixed column', () => {
  const { scroller, focus } = worksheet({ fixedColumn: false, left: 5, top: 43 });
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([50, 45]);
});

it('does not adjust vertical scroll without a fixed header', () => {
  const { scroller, focus } = worksheet({ fixedHeader: false, left: 103, top: 5 });
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([45, 50]);
});

it('does not move the table when a tap focuses the control after the release', () => {
  const { hours, scroller, focus } = worksheet({ left: 103, top: 43 });
  fireEvent.pointerDown(hours, { pointerType: 'touch' });
  fireEvent.pointerUp(hours, { pointerType: 'touch' });
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([50, 50]);
});

it('does not move the table when a press on the label focuses its control', () => {
  const { scroller, focus } = worksheet({ left: 103, top: 43 });
  fireEvent.pointerDown(screen.getByText('Edit'));
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([50, 50]);
});

it.each([
  ['released outside the table', () => { fireEvent.pointerUp(document.body); vi.advanceTimersByTime(500); }],
  ['swallowed by a menu, then a key pressed outside the table', () => { fireEvent.keyDown(document.body, { key: 'Tab' }); }],
])('reveals a later keyboard focus after a press %s', (_case, end) => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
  const { hours, scroller, focus } = worksheet({ left: 103, top: 43 });
  fireEvent.pointerDown(hours);
  end();
  focus();
  expect([scroller.scrollLeft, scroller.scrollTop]).toEqual([45, 45]);
});
