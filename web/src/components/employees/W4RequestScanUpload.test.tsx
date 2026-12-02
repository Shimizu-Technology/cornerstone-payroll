// @vitest-environment jsdom
import { act, fireEvent, render, screen } from '@testing-library/react';
import { expect, it, vi } from 'vitest';
import { signedFormUploadsApi } from '@/services/signed-form-uploads';
import { W4RequestScanUpload } from './W4RequestScanUpload';

it('saves an attachment once when clicked twice before the request resolves', async () => {
  let rejectUpload!: (failure: Error) => void;
  const response = new Promise<Awaited<ReturnType<typeof signedFormUploadsApi.uploadW4>>>((_, reject) => {
    rejectUpload = reject;
  });
  const upload = vi.spyOn(signedFormUploadsApi, 'uploadW4').mockReturnValue(response);
  try {
    render(<W4RequestScanUpload employeeId={7} requestId={41} companyId={1} receivedOn="2026-06-12" />);
    const file = new File(['synthetic PDF'], 'synthetic.pdf', { type: 'application/pdf' });
    fireEvent.change(screen.getByLabelText('Signed W-4 scan (optional)'), { target: { files: [file] } });
    fireEvent.click(screen.getByRole('checkbox', { name: /complete and legible/ }));
    const attach = screen.getByRole('button', { name: 'Attach signed original' });

    act(() => {
      attach.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      attach.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    });

    expect(upload).toHaveBeenCalledTimes(1);
    expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Saving…' }).disabled).toBe(true);
    await act(async () => {
      rejectUpload(new Error('Synthetic upload failure'));
    });
    expect((await screen.findByRole('alert')).textContent).toContain('Synthetic upload failure');
    expect(screen.getByRole<HTMLButtonElement>('button', { name: 'Attach signed original' }).disabled).toBe(false);
  } finally {
    upload.mockRestore();
  }
});
