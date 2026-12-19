// @vitest-environment jsdom
import { act, cleanup, render, renderHook, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useScanDownload } from '@/lib/useStepUpDownload';
import { sendDownloadRequest } from '@/services/step-up-download';

vi.mock('@/lib/useOptionalStepUpRequest', () => ({
  useOptionalStepUpRequest: (request: (token: string, ...args: unknown[]) => Promise<Response>) =>
    (...args: unknown[]) => request('', ...args),
}));
vi.mock('@/services/step-up-download', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/step-up-download')>(),
  sendDownloadRequest: vi.fn(),
}));

afterEach(() => {
  cleanup();
  vi.mocked(sendDownloadRequest).mockReset();
});

const reasonRequired = () => Response.json(
  { error: 'Give a reason for opening the full copy.', code: 'full_copy_reason_required' }, { status: 422 },
);
const pdf = (name: string) => new Response('%PDF', {
  headers: { 'Content-Type': 'application/pdf', 'Content-Disposition': `attachment; filename="${name}"` },
});

function setup() {
  return { hook: renderHook(() => useScanDownload('client', 7)) };
}

describe('useScanDownload', () => {
  it('refuses another scan while a reason is being sent, and clears only its own prompt', async () => {
    let finishFirst: (response: Response) => void = () => {};
    vi.mocked(sendDownloadRequest)
      .mockResolvedValueOnce(reasonRequired())
      .mockReturnValueOnce(new Promise((resolve) => { finishFirst = resolve; }));
    const { hook } = setup();

    let first!: Promise<unknown>;
    act(() => { first = hook.result.current.download(6, 91); });
    await waitFor(() => expect(hook.result.current.reasonPrompt).not.toBeNull());
    const view = render(<>{hook.result.current.reasonPrompt}</>);
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Checking the signature');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));

    await expect(hook.result.current.download(6, 92)).rejects.toThrow(/still finishing/);
    expect(sendDownloadRequest).toHaveBeenCalledTimes(2);

    await act(async () => { finishFirst(pdf('first.pdf')); });
    await expect(first).resolves.toMatchObject({ filename: 'first.pdf' });
    await waitFor(() => expect(hook.result.current.reasonPrompt).toBeNull());
    view.unmount();
  });

  it('lets a new scan replace a prompt that is still waiting, and the earlier one resolves to nothing', async () => {
    vi.mocked(sendDownloadRequest)
      .mockResolvedValueOnce(reasonRequired())
      .mockResolvedValueOnce(reasonRequired())
      .mockResolvedValueOnce(pdf('second.pdf'));
    const { hook } = setup();

    let first!: Promise<unknown>;
    act(() => { first = hook.result.current.download(6, 91); });
    await waitFor(() => expect(hook.result.current.reasonPrompt).not.toBeNull());
    const firstPrompt = hook.result.current.reasonPrompt;
    let second!: Promise<unknown>;
    act(() => { second = hook.result.current.download(6, 92); });
    await expect(first).resolves.toBeNull();
    await waitFor(() => expect(hook.result.current.reasonPrompt).not.toBe(firstPrompt));

    // The first prompt no longer answers: submitting it sends nothing.
    const stale = render(<>{firstPrompt}</>);
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Old reason');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));
    expect(sendDownloadRequest).toHaveBeenCalledTimes(2);
    stale.unmount();

    render(<>{hook.result.current.reasonPrompt}</>);
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Agency asked');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));
    await expect(second).resolves.toMatchObject({ filename: 'second.pdf' });
    expect(vi.mocked(sendDownloadRequest).mock.calls[2].slice(2)).toEqual([
      '/client/employees/6/signed_form_uploads/92/download', { method: 'POST', body: { reason: 'Agency asked' } },
    ]);
  });

  it('starts a replacing prompt empty, without the earlier scan\'s reason', async () => {
    vi.mocked(sendDownloadRequest).mockResolvedValueOnce(reasonRequired()).mockResolvedValueOnce(reasonRequired());
    let scan!: ReturnType<typeof useScanDownload>;
    function Host() {
      scan = useScanDownload('client', 7);
      return <>{scan.reasonPrompt}</>;
    }
    render(<Host />);

    act(() => { void scan.download(6, 91); });
    await userEvent.type(await screen.findByLabelText('Why do you need the full copy?'), 'Reason for the first scan');
    act(() => { void scan.download(6, 92); });

    await waitFor(() => expect(sendDownloadRequest).toHaveBeenCalledTimes(2));
    await waitFor(() => expect((screen.getByLabelText('Why do you need the full copy?') as HTMLTextAreaElement).value).toBe(''));
  });
});
