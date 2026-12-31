// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { openPrintWindow } from './print-window';

const popup = () => ({
  closed: false, opener: window as unknown, document: { title: '', body: { textContent: '' }, readyState: 'loading' },
  location: { href: 'about:blank', replace: vi.fn() }, close: vi.fn(), focus: vi.fn(), print: vi.fn(),
});

beforeEach(() => {
  vi.useFakeTimers();
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:stub');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
});
afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

it('prints once, after the file has loaded in the window', () => {
  const target = popup();
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);

  openPrintWindow()?.print(new Blob(['%PDF']));
  expect(target.location.replace).toHaveBeenCalledExactlyOnceWith('blob:stub');
  vi.advanceTimersByTime(300);
  expect(target.print).not.toHaveBeenCalled();

  target.location.href = 'blob:stub';
  target.document.readyState = 'complete';
  vi.advanceTimersByTime(1000);
  expect(target.print).toHaveBeenCalledOnce();
});

it('leaves the file on screen when the browser won’t print it', () => {
  const target = popup();
  target.location.href = 'blob:stub';
  target.document.readyState = 'complete';
  target.print.mockImplementation(() => { throw new Error('blocked'); });
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);

  openPrintWindow()?.print(new Blob(['%PDF']));

  expect(() => vi.advanceTimersByTime(1000)).not.toThrow();
  expect(target.print).toHaveBeenCalledOnce();
  expect(target.close).not.toHaveBeenCalled();
});

it('says where the file may be when the window stays blank', () => {
  const target = popup();
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);

  openPrintWindow()?.print(new Blob(['%PDF']));
  expect(target.document.body.textContent).toBe('Getting your file ready to print…');
  vi.advanceTimersByTime(4000);

  expect(target.document.body.textContent).toContain('your browser may have downloaded it. Open it from your downloads');
  expect(target.print).not.toHaveBeenCalled();

  target.location.href = 'blob:stub';
  target.document.readyState = 'complete';
  vi.advanceTimersByTime(200);
  expect(target.print).toHaveBeenCalledOnce();
});

it('never writes over a file that is still loading', () => {
  const target = popup();
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);

  openPrintWindow()?.print(new Blob(['%PDF']));
  target.location.href = 'blob:stub';
  target.document.body.textContent = 'the file';
  vi.advanceTimersByTime(5000);
  expect(target.document.body.textContent).toBe('the file');

  target.document.readyState = 'complete';
  vi.advanceTimersByTime(200);
  expect(target.print).toHaveBeenCalledOnce();
});

it('gives the print window no way back to this page', () => {
  const target = popup();
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);
  openPrintWindow();
  expect(target.opener).toBeNull();
});

it('does nothing in a window closed while the file loaded', () => {
  const target = { ...popup(), closed: true };
  vi.spyOn(window, 'open').mockReturnValue(target as unknown as Window);

  openPrintWindow()?.print(new Blob(['%PDF']));

  expect(target.location.replace).not.toHaveBeenCalled();
});

it('says when the browser blocked the window', () => {
  vi.spyOn(window, 'open').mockReturnValue(null);
  expect(openPrintWindow()).toBeNull();
});
