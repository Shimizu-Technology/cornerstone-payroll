// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { api, checksApi, payStubsApi } from '@/services/api';
import { currentFilePurpose, forPurpose, onFileRecorded, recordFileUse } from './file-purpose';

const file = (record?: string) => new Response('%PDF', { headers: { 'Content-Type': 'application/pdf', ...(record ? { 'X-File-Record': record } : {}) } });
const purposeOf = (call: unknown[]) => new URL(String(call[0])).searchParams.get('purpose');

afterEach(() => { vi.restoreAllMocks(); api.setActiveCompanyId(null); });

describe('the purpose sent with a file request', () => {
  it('goes with that request only, for each way of fetching a file', async () => {
    const fetched = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => file());

    await Promise.all([
      forPurpose('print', () => checksApi.printRunPdf(4)),
      checksApi.printRunPdf(4),
      forPurpose('save', () => payStubsApi.batchPdf(8, [42])),
      forPurpose('view', () => checksApi.checkPdf(42)),
    ]);

    const sent = fetched.mock.calls.map((call) => [new URL(String(call[0])).pathname.replace(/.*\/admin\//, ''), purposeOf(call)]);
    expect(sent).toEqual([
      ['check_print_runs/4/pdf', 'print'],
      ['check_print_runs/4/pdf', null],
      ['pay_stubs/batch_pdf', 'save'],
      ['payroll_items/42/check', 'view'],
    ]);
  });

  it('is forgotten when the request throws at once', () => {
    expect(() => forPurpose('print', () => { throw new Error('no'); })).toThrow('no');
    expect(currentFilePurpose()).toBeUndefined();
  });
});

describe('printing or saving a file that is already open', () => {
  it('records it against the server’s own record, for the client it was opened under', async () => {
    api.setActiveCompanyId(7);
    const fetched = vi.spyOn(globalThis, 'fetch').mockImplementationOnce(async () => file('55'))
      .mockImplementation(async () => new Response(null, { status: 204 }));
    const heard = vi.fn();
    const stop = onFileRecorded(heard);

    const { blob } = await forPurpose('view', () => checksApi.printRunPdf(4));
    expect(heard).toHaveBeenCalledOnce();
    api.setActiveCompanyId(9);
    recordFileUse(blob, 'print');
    await vi.waitFor(() => expect(heard).toHaveBeenCalledTimes(2));
    stop();

    const [url, options] = fetched.mock.calls[1];
    expect(String(url)).toMatch(/\/admin\/print_history$/);
    expect(options?.method).toBe('POST');
    expect(JSON.parse(String(options?.body))).toEqual({ file_record: 55, purpose: 'print' });
    expect((options?.headers as Record<string, string>)['X-Company-Id']).toBe('7');
  });

  it('stays quiet when the record fails, so printing goes on', async () => {
    const fetched = vi.spyOn(globalThis, 'fetch').mockImplementationOnce(async () => file('55'))
      .mockRejectedValue(new TypeError('offline'));
    const { blob } = await checksApi.printRunPdf(4);

    expect(() => recordFileUse(blob, 'save')).not.toThrow();
    await vi.waitFor(() => expect(fetched).toHaveBeenCalledTimes(2));
  });

  it('asks for nothing when the server kept no record', async () => {
    const fetched = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => file());
    const { blob } = await checksApi.printRunPdf(4);

    recordFileUse(blob, 'print');
    recordFileUse(null, 'print');

    expect(fetched).toHaveBeenCalledOnce();
  });
});
