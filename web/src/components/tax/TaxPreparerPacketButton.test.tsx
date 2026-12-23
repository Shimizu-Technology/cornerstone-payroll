// @vitest-environment jsdom

import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { NO_DOCUMENTS_REASON, TaxPreparerPacketButton } from './TaxPreparerPacketButton';

const mocks = vi.hoisted(() => ({ download: vi.fn(), saveBlob: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { downloadPreparerPacket: mocks.download } }));
vi.mock('@/lib/save-blob', () => ({ saveBlob: mocks.saveBlob }));

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

const button = () => screen.getByRole<HTMLButtonElement>('button', { name: /download preparer packet/i });

describe('TaxPreparerPacketButton', () => {
  it('is disabled with the reason shown when the return has no documents', () => {
    render(<TaxPreparerPacketButton returnId={71} documentCount={0} />);

    expect(button().disabled).toBe(true);
    const reason = document.getElementById(button().getAttribute('aria-describedby') ?? '');
    expect(reason?.textContent).toBe(NO_DOCUMENTS_REASON);
  });

  it('downloads the packet under the server’s file name', async () => {
    const blob = new Blob(['%PDF-1.7'], { type: 'application/pdf' });
    mocks.download.mockResolvedValue({ blob, filename: 'sample-avery-2026-preparer-packet-return-71.pdf' });
    render(<TaxPreparerPacketButton returnId={71} documentCount={3} />);

    expect(button().disabled).toBe(false);
    await userEvent.click(button());

    expect(mocks.download).toHaveBeenCalledWith(71);
    await waitFor(() => expect(mocks.saveBlob).toHaveBeenCalledWith(blob, 'sample-avery-2026-preparer-packet-return-71.pdf'));
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('shows the server’s reason when the packet is refused, and a generic one otherwise', async () => {
    mocks.download.mockRejectedValueOnce(new ApiError('This packet would be 412 pages, over the 300-page limit. Download the documents one at a time from the Documents tab.', 422));
    render(<TaxPreparerPacketButton returnId={71} documentCount={40} />);

    await userEvent.click(button());
    expect((await screen.findByRole('alert')).textContent).toContain('over the 300-page limit');
    expect(mocks.saveBlob).not.toHaveBeenCalled();

    mocks.download.mockRejectedValueOnce(new ApiError('Server error', 500));
    await userEvent.click(button());
    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('The packet couldn’t be made'));
  });

  it('stays enabled when the count is unknown and explains itself in a tip', async () => {
    render(<TaxPreparerPacketButton returnId={71} />);

    expect(button().disabled).toBe(false);
    await userEvent.click(screen.getByRole('button', { name: 'About the preparer packet' }));
    expect(screen.getByRole('tooltip').textContent).toContain('scan import');
  });
});
