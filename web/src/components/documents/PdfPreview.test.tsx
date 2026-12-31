// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { PdfPreview } from './PdfPreview';
import { rememberFile } from '@/lib/file-purpose';

const pdfMocks = vi.hoisted(() => ({ destroy: vi.fn(), getDocument: vi.fn(), getPage: vi.fn(), cancel: vi.fn() }));
vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => ({ GlobalWorkerOptions: { workerSrc: '' }, getDocument: pdfMocks.getDocument }));

beforeEach(() => {
  pdfMocks.destroy.mockReset();
  pdfMocks.cancel.mockReset();
  pdfMocks.getPage.mockReset().mockResolvedValue({ getViewport: () => ({ width: 612, height: 792 }), render: () => ({ promise: Promise.resolve(), cancel: pdfMocks.cancel }) });
  pdfMocks.getDocument.mockReset().mockImplementation(() => ({ promise: Promise.resolve({ numPages: 2, getPage: pdfMocks.getPage }), destroy: pdfMocks.destroy }));
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it('renders pages without downloading until requested and cleans up the PDF worker', async () => {
  const create = vi.spyOn(URL, 'createObjectURL').mockReturnValue('http://localhost/preview.pdf');
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  const open = vi.spyOn(window, 'open').mockImplementation(() => null);
  const artifact = { blob: new Blob(['%PDF-1.4'], { type: 'application/pdf' }), filename: 'test-checks.pdf', title: 'Mock checks' };
  const onClose = vi.fn();

  const view = render(<PdfPreview artifact={artifact} onClose={onClose} />);
  expect(screen.queryByTitle('PDF print source')).toBeNull();
  expect(open).not.toHaveBeenCalled();
  expect(await screen.findByText('Page 1 of 2')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Next' }));
  expect(await screen.findByText('Page 2 of 2')).toBeTruthy();
  expect(pdfMocks.getPage).toHaveBeenCalledWith(2);
  expect(click).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Open to print' }));
  expect(open).toHaveBeenCalledWith('http://localhost/preview.pdf', '_blank');
  fireEvent.click(screen.getByRole('button', { name: 'Download' }));
  expect(click).toHaveBeenCalledOnce();
  expect(create).toHaveBeenCalledWith(artifact.blob);

  fireEvent.keyDown(document, { key: 'Escape' });
  expect(onClose).toHaveBeenCalledOnce();
  view.unmount();
  expect(revoke).toHaveBeenCalledWith('http://localhost/preview.pdf');
  expect(pdfMocks.destroy).toHaveBeenCalledOnce();
});


it('keeps the original statement download available when a page cannot render', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:statement');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  pdfMocks.getPage.mockRejectedValue(new Error('Page render failed'));
  const artifact = { blob: new Blob(['%PDF-1.4'], { type: 'application/pdf' }), filename: 'statement.pdf' };
  render(<PdfPreview artifact={artifact} onClose={vi.fn()} />);
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('page could not be displayed'));
  fireEvent.click(screen.getByRole('button', { name: 'Download' }));
  expect(click).toHaveBeenCalledOnce();
});

it('resets shared statement pages and cancels stale rendering when its blob changes', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValueOnce('blob:first').mockReturnValueOnce('blob:second');
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const first = { blob: new Blob(['%PDF-first']), filename: 'first.pdf' };
  const second = { blob: new Blob(['%PDF-second']), filename: 'second.pdf' };
  const view = render(<PdfPreview artifact={first} onClose={vi.fn()} />);
  await screen.findByText('Page 1 of 2');
  fireEvent.click(screen.getByRole('button', { name: 'Next' }));
  await screen.findByText('Page 2 of 2');
  let resolveOldPage!: (page: { getViewport: () => { width: number; height: number }; render: () => { promise: Promise<void>; cancel: () => void } }) => void;
  pdfMocks.getPage.mockReturnValueOnce(new Promise((resolve) => { resolveOldPage = resolve; }));
  fireEvent.click(screen.getByRole('button', { name: 'Previous' }));
  await waitFor(() => expect(pdfMocks.getPage).toHaveBeenCalledTimes(3));
  view.rerender(<PdfPreview artifact={second} onClose={vi.fn()} />);
  await screen.findByText('Page 1 of 2');
  const paint = vi.fn(() => ({ promise: Promise.resolve(), cancel: vi.fn() }));
  await act(async () => { resolveOldPage({ getViewport: () => ({ width: 612, height: 792 }), render: paint }); });
  expect(paint).not.toHaveBeenCalled();
  expect(pdfMocks.destroy).toHaveBeenCalled();
  expect(revoke).toHaveBeenCalledWith('blob:first');
  view.unmount();
  expect(revoke).toHaveBeenCalledWith('blob:second');
});


it('hides prior page pixels while the next page loads or fails and preserves the original PDF fallback', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:original');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  const open = vi.spyOn(window, 'open').mockReturnValue({ opener: window } as unknown as Window);
  const artifact = { blob: new Blob(['%PDF-original']), filename: 'original.pdf' };
  render(<PdfPreview artifact={artifact} onClose={vi.fn()} />);
  await waitFor(() => expect(screen.queryByText('Rendering page…')).toBeNull());
  await screen.findByText('Page 1 of 2');
  const canvas = screen.getByLabelText('Page 1 preview');
  canvas.setAttribute('data-painted-pixels', 'page-one');
  await waitFor(() => expect(canvas.style.visibility).not.toBe('hidden'));

  let rejectPage!: (error: Error) => void;
  pdfMocks.getPage.mockReturnValueOnce(new Promise((_, reject) => { rejectPage = reject; }));
  fireEvent.click(screen.getByRole('button', { name: 'Next' }));
  expect(screen.getByText('Page 2 of 2')).toBeTruthy();
  await waitFor(() => expect(pdfMocks.getPage).toHaveBeenCalledWith(2));
  await act(async () => { rejectPage(new Error('Page two unavailable')); });
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('page could not be displayed'));
  expect(canvas.getAttribute('data-painted-pixels')).toBe('page-one');
  expect(canvas.style.visibility).toBe('hidden');
  expect(canvas.getAttribute('aria-hidden')).toBe('true');
  fireEvent.click(screen.getByRole('button', { name: 'Download' }));
  fireEvent.click(screen.getByRole('button', { name: 'Open to print' }));
  expect(click).toHaveBeenCalledOnce();
  expect(open).toHaveBeenCalledWith('blob:original', '_blank');

  fireEvent.click(screen.getByRole('button', { name: 'Previous' }));
  await waitFor(() => expect(canvas.style.visibility).toBe('visible'));
  expect(screen.queryByRole('alert')).toBeNull();
});

it('reveals a requested page only after its paint finishes', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:pages');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  render(<PdfPreview artifact={{ blob: new Blob(['%PDF-pages']), filename: 'pages.pdf' }} onClose={vi.fn()} />);
  await screen.findByText('Page 1 of 2');
  await waitFor(() => expect(screen.queryByText('Rendering page…')).toBeNull());
  let finishPaint!: () => void;
  const renderNext = vi.fn(({ canvas }: { canvas: HTMLCanvasElement }) => {
    canvas.setAttribute('data-painted-pixels', 'incomplete-page-two');
    return { promise: new Promise<void>((resolve) => { finishPaint = resolve; }), cancel: pdfMocks.cancel };
  });
  pdfMocks.getPage.mockResolvedValueOnce({ getViewport: () => ({ width: 612, height: 792 }), render: renderNext });
  fireEvent.click(screen.getByRole('button', { name: 'Next' }));
  await waitFor(() => expect(renderNext).toHaveBeenCalledOnce());
  const canvas = screen.getByLabelText('Page 2 preview');
  expect(canvas.style.visibility).toBe('hidden');
  await act(async () => { finishPaint(); });
  await waitFor(() => expect(canvas.style.visibility).toBe('visible'));
  expect(canvas.getAttribute('aria-hidden')).toBe('false');
});

it('does not expose a new document canvas when a canceled old paint completes', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:document');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const first = { blob: new Blob(['%PDF-first']), filename: 'first.pdf' };
  const second = { blob: new Blob(['%PDF-second']), filename: 'second.pdf' };
  const view = render(<PdfPreview artifact={first} onClose={vi.fn()} />);
  await screen.findByText('Page 1 of 2');
  await waitFor(() => expect(screen.queryByText('Rendering page…')).toBeNull());
  let finishOldPaint!: () => void;
  const oldPaint = vi.fn(() => ({ promise: new Promise<void>((resolve) => { finishOldPaint = resolve; }), cancel: pdfMocks.cancel }));
  pdfMocks.getPage.mockResolvedValueOnce({ getViewport: () => ({ width: 612, height: 792 }), render: oldPaint });
  fireEvent.click(screen.getByRole('button', { name: 'Next' }));
  await waitFor(() => expect(oldPaint).toHaveBeenCalledOnce());
  let finishNewPaint!: () => void;
  const newPaint = vi.fn(() => ({ promise: new Promise<void>((resolve) => { finishNewPaint = resolve; }), cancel: pdfMocks.cancel }));
  pdfMocks.getPage.mockResolvedValueOnce({ getViewport: () => ({ width: 612, height: 792 }), render: newPaint });
  view.rerender(<PdfPreview artifact={second} onClose={vi.fn()} />);
  await waitFor(() => expect(newPaint).toHaveBeenCalledOnce());
  const canvas = screen.getByLabelText('Page 1 preview');
  expect(canvas.style.visibility).toBe('hidden');
  await act(async () => { finishOldPaint(); });
  expect(canvas.style.visibility).toBe('hidden');
  expect(pdfMocks.cancel).toHaveBeenCalled();
  await act(async () => { finishNewPaint(); });
  await waitFor(() => expect(canvas.style.visibility).toBe('visible'));
});

it('records a print or a save from the open preview, and still does both when the record fails', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:recorded');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  const printWindow = { opener: window } as unknown as Window;
  const open = vi.spyOn(window, 'open').mockReturnValue(printWindow);
  const record = vi.fn().mockRejectedValue(new Error('offline'));
  const blob = new Blob(['%PDF-recorded']);
  rememberFile(blob, record);
  render(<PdfPreview artifact={{ blob, filename: 'recorded.pdf' }} onClose={vi.fn()} />);

  fireEvent.click(await screen.findByRole('button', { name: 'Open to print' }));
  fireEvent.click(screen.getByRole('button', { name: 'Download' }));

  expect(record.mock.calls).toEqual([['print'], ['save']]);
  expect(printWindow.opener).toBeNull();
  expect(open).toHaveBeenCalledOnce();
  expect(click).toHaveBeenCalledOnce();
  expect(screen.queryByRole('alert')).toBeNull();
});

it('records nothing and says so when the browser blocks the print window', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:blocked');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const open = vi.spyOn(window, 'open').mockReturnValue(null);
  const record = vi.fn().mockResolvedValue(undefined);
  const blob = new Blob(['%PDF-blocked']);
  rememberFile(blob, record);
  render(<PdfPreview artifact={{ blob, filename: 'blocked.pdf' }} onClose={vi.fn()} />);

  fireEvent.click(await screen.findByRole('button', { name: 'Open to print' }));
  expect(record).not.toHaveBeenCalled();
  expect(screen.getByRole('alert').textContent).toContain('Your browser blocked the print window. Allow pop-ups');

  open.mockReturnValue({ opener: window } as unknown as Window);
  fireEvent.click(screen.getByRole('button', { name: 'Open to print' }));
  expect(record).toHaveBeenCalledExactlyOnceWith('print');
  expect(screen.queryByRole('alert')).toBeNull();
});

it('reading mode opens at a size that can be read, zooms by steps and drops the file on close', async () => {
  const create = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:form');
  const revoke = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  vi.spyOn(HTMLElement.prototype, 'clientWidth', 'get').mockReturnValue(390);
  pdfMocks.getPage.mockResolvedValue({
    getViewport: ({ scale }: { scale: number }) => ({ width: 612 * scale, height: 792 * scale }),
    render: () => ({ promise: Promise.resolve(), cancel: pdfMocks.cancel }),
  });
  const artifact = { blob: new Blob(['%PDF-form']), filename: 'form.pdf', title: '2026 W-2GU' };
  const reader = { startLeft: 0.5 };
  const onClose = vi.fn();
  const view = render(<PdfPreview artifact={artifact} onClose={onClose} reader={reader} />);

  expect(screen.getByRole('dialog', { name: '2026 W-2GU' })).toBeTruthy();
  const page = screen.getByRole('region', { name: /PDF page/ });
  await waitFor(() => expect(page.querySelector('canvas')?.style.visibility).toBe('visible'));
  const canvas = page.querySelector('canvas')!;
  expect(canvas.style.width).toBe('225%');
  expect(page.scrollLeft).toBe(195);
  // Drawn at the size on screen, not stretched up to it.
  expect(Math.abs(canvas.width - 390 * 2.25)).toBeLessThan(2);
  expect(screen.queryByRole('button', { name: 'Open to print' })).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: 'Zoom in' }));
  expect(canvas.style.width).toBe('300%');
  await waitFor(() => expect(Math.abs(canvas.width - 390 * 3)).toBeLessThan(2));
  // The page stays up while its sharper copy is drawn.
  expect(canvas.style.visibility).toBe('visible');
  fireEvent.click(screen.getByRole('button', { name: 'Zoom in' }));
  const zoomIn = screen.getByRole('button', { name: 'Zoom in' });
  expect(zoomIn.getAttribute('aria-disabled')).toBe('true');
  fireEvent.click(zoomIn);
  expect(canvas.style.width).toBe('400%');
  for (let i = 0; i < 4; i += 1) fireEvent.click(screen.getByRole('button', { name: 'Zoom out' }));
  expect(canvas.style.width).toBe('100%');
  expect(screen.getByRole('button', { name: 'Zoom out' }).getAttribute('aria-disabled')).toBe('true');

  // Two fingers moving apart zoom the form.
  const touches = (gap: number) => [{ clientX: 100, clientY: 100 }, { clientX: 100 + gap, clientY: 100 }];
  fireEvent.touchStart(page, { touches: touches(100) });
  fireEvent.touchMove(page, { touches: touches(200) });
  expect(canvas.style.width).toBe('200%');
  fireEvent.touchEnd(page, { touches: [] });
  await waitFor(() => expect(Math.abs(canvas.width - 390 * 2)).toBeLessThan(2));

  expect(create).toHaveBeenCalledOnce();
  fireEvent.click(screen.getByRole('button', { name: 'Close' }));
  expect(onClose).toHaveBeenCalledOnce();
  view.rerender(<PdfPreview artifact={null} onClose={onClose} reader={reader} />);
  expect(revoke).toHaveBeenCalledWith('blob:form');
});

it('reading mode gives back a stopped drawing\'s memory', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:form');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const drawn: HTMLCanvasElement[] = [];
  // Never finishes on its own; stopping it rejects, as pdf.js does.
  const slowRender = ({ canvas }: { canvas: HTMLCanvasElement }) => {
    drawn.push(canvas);
    let stop!: (error: Error) => void;
    return { promise: new Promise<void>((_, reject) => { stop = reject; }), cancel: () => stop(new Error('Rendering cancelled')) };
  };
  pdfMocks.getPage.mockResolvedValue({ getViewport: ({ scale }: { scale: number }) => ({ width: 612 * scale, height: 792 * scale }), render: slowRender });
  const view = render(<PdfPreview artifact={{ blob: new Blob(['%PDF-form']), filename: 'form.pdf' }} onClose={vi.fn()} reader={{ startLeft: 0.5 }} />);
  await waitFor(() => expect(drawn).toHaveLength(1));
  expect(drawn[0].width).toBeGreaterThan(0);
  view.unmount();
  await waitFor(() => expect([drawn[0].width, drawn[0].height]).toEqual([0, 0]));
});

it('reading mode says plainly when a PDF can\'t be drawn and still offers Download', async () => {
  vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:form');
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  pdfMocks.getPage.mockRejectedValue(new Error('Page render failed'));
  render(<PdfPreview artifact={{ blob: new Blob(['%PDF-form']), filename: 'form.pdf' }} onClose={vi.fn()} reader={{}} />);
  expect((await screen.findByRole('alert')).textContent).toBe('We couldn’t show this PDF here. Choose Download to open it on your phone or computer.');
  fireEvent.click(screen.getByRole('button', { name: 'Download' }));
  expect(click).toHaveBeenCalledOnce();
});
