import { beforeEach, describe, expect, it, vi } from 'vitest';

const get = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ default: { get }, api: { get } }));

import { clientReturn } from '@/test-support/tax-client-return';
import { taxPortalApi } from './tax-portal';

// What the server sent before each return came with its own headline.
const before = { id: 71, tax_year: 2026, form_type: '1040', stage: { name: 'Documents', action: 'documents_needed' }, document_requests: [] };

describe('a return from a server that hasn’t been updated yet', () => {
  beforeEach(() => { get.mockReset(); });

  it('is refused, so the page says it couldn’t be loaded instead of showing blanks', async () => {
    get.mockResolvedValue({ return: before });
    await expect(taxPortalApi.getReturn(11, 71)).rejects.toThrow();
    get.mockResolvedValue({ returns: [clientReturn(), before] });
    await expect(taxPortalApi.returns(11)).rejects.toThrow();
    get.mockResolvedValue({ return: { ...clientReturn(), document_requests: undefined } });
    await expect(taxPortalApi.getReturn(11, 71)).rejects.toThrow();
  });

  it('is passed on as it came once the server is updated', async () => {
    get.mockResolvedValue({ return: clientReturn() });
    await expect(taxPortalApi.getReturn(11, 71)).resolves.toEqual(clientReturn());
    get.mockResolvedValue({ returns: [clientReturn()] });
    await expect(taxPortalApi.returns(11)).resolves.toEqual([clientReturn()]);
  });
});
