// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { setClerkImpersonating } from '@/lib/support-session';
import { taxPracticeAdminApi } from '@/services/tax-practice-admin';
import { PortalAddressSection } from './PortalAddressSection';

vi.mock('@/services/tax-practice-admin', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/tax-practice-admin')>(),
  taxPracticeAdminApi: { portalHost: vi.fn(), updatePortalHost: vi.fn() },
}));

describe('Tax portal address during Sign in as', () => {
  beforeEach(() => {
    vi.mocked(taxPracticeAdminApi.portalHost).mockResolvedValue({
      organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample', portal_base_domain: 'example.test',
      portal_host: 'sample.portal.example.test', portal_origin: 'https://sample.portal.example.test', locked: false, client_portal_active: false,
    });
  });
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('shows the address without a way to change it', async () => {
    setClerkImpersonating(true);
    render(<PortalAddressSection organizationId={1} clientPortalActive={false} />);
    expect(await screen.findByText('sample.portal.example.test')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save address' })).toBeNull();
    expect(screen.queryByLabelText('Web address name')).toBeNull();
  });

  it('offers the form in a normal session', async () => {
    render(<PortalAddressSection organizationId={1} clientPortalActive={false} />);
    expect(await screen.findByRole('button', { name: 'Save address' })).toBeTruthy();
    expect(screen.getByLabelText('Web address name')).toBeTruthy();
  });
});
