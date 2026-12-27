// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type { CertifyingOfficialRecord } from '@/services/certified-payroll';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { CertifyingOfficialsCard } from './CertifyingOfficialsCard';

vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}));

function official(overrides: Partial<CertifyingOfficialRecord> = {}): CertifyingOfficialRecord {
  return {
    id: 3, user_id: 8, name: 'Sample Official', title: 'Payroll Manager', phone: '(555) 555-0100', email: 'official@example.test',
    active: true, designated_at: '2026-06-01T00:00:00Z', designated_by_name: 'Sample Admin', revoked_at: null, revoked_by_name: null,
    is_you: false, ...overrides,
  };
}

describe('CertifyingOfficialsCard', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => {
    cleanup();
    setClerkImpersonating(false);
  });

  it('lists officials during Sign in as but names or removes no one, and says why once', async () => {
    setClerkImpersonating(true);
    vi.mocked(api.get).mockResolvedValue({ officials: [official()], candidates: [{ id: 9, name: 'Second Official' }] });
    render(<CertifyingOfficialsCard companyId={4} canManage />, { wrapper: FeedbackProvider });

    expect(await screen.findByText('Sample Official, Payroll Manager')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Name an official|Remove/ })).toBeNull();
  });

  it('says reports cannot be signed until someone is named, and names an official', async () => {
    let saved = false;
    vi.mocked(api.get).mockImplementation(async () => ({
      officials: saved ? [official()] : [], candidates: [{ id: 8, name: 'Sample Official' }],
    }));
    vi.mocked(api.post).mockImplementation(async () => { saved = true; return { official: official() }; });
    render(<CertifyingOfficialsCard companyId={4} canManage />, { wrapper: FeedbackProvider });

    expect(await screen.findByText("No certifying official yet, so reports can't be signed.")).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Name an official' }));
    await userEvent.click(screen.getByRole('button', { name: 'Save official' }));
    expect(screen.getByText('Choose a person and fill in the title, phone and email.')).toBeTruthy();
    await userEvent.selectOptions(screen.getByLabelText('Person'), 'Sample Official');
    await userEvent.type(screen.getByLabelText('Title'), 'Payroll Manager');
    await userEvent.type(screen.getByLabelText('Phone'), '(555) 555-0100');
    await userEvent.type(screen.getByLabelText('Email'), 'official@example.test');
    await userEvent.click(screen.getByRole('button', { name: 'Save official' }));
    await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/certifying_officials',
      { user_id: 8, title: 'Payroll Manager', phone: '(555) 555-0100', email: 'official@example.test' }, { companyId: 4 }));
    expect(await screen.findByText('Sample Official, Payroll Manager')).toBeTruthy();
  });

  it('shows the server\'s reason when the person has no two-step sign-in', async () => {
    vi.mocked(api.get).mockResolvedValue({ officials: [], candidates: [{ id: 8, name: 'Sample Official' }] });
    vi.mocked(api.post).mockRejectedValue(new ApiError('Sample Official needs two-step sign-in turned on first.', 422));
    render(<CertifyingOfficialsCard companyId={4} canManage />, { wrapper: FeedbackProvider });
    await userEvent.click(await screen.findByRole('button', { name: 'Name an official' }));
    await userEvent.selectOptions(screen.getByLabelText('Person'), 'Sample Official');
    await userEvent.type(screen.getByLabelText('Title'), 'Payroll Manager');
    await userEvent.type(screen.getByLabelText('Phone'), '(555) 555-0100');
    await userEvent.type(screen.getByLabelText('Email'), 'official@example.test');
    await userEvent.click(screen.getByRole('button', { name: 'Save official' }));
    expect(await screen.findByText('Sample Official needs two-step sign-in turned on first.')).toBeTruthy();
  });

  it('removes an official and keeps past ones on record', async () => {
    let removed = false;
    vi.mocked(api.get).mockImplementation(async () => ({
      officials: removed ? [official({ active: false, revoked_at: '2026-06-02T00:00:00Z' })] : [official()], candidates: [],
    }));
    vi.mocked(api.delete).mockImplementation(async () => { removed = true; return { official: official({ active: false }) }; });
    render(<CertifyingOfficialsCard companyId={4} canManage />, { wrapper: FeedbackProvider });
    await userEvent.click(await screen.findByRole('button', { name: 'Remove' }));
    expect(api.delete).toHaveBeenCalledWith('/admin/certified_payroll/certifying_officials/3', { companyId: 4 });
    expect(await screen.findByText('Past officials (1)')).toBeTruthy();
  });

  it('offers no changes to someone who can only view', async () => {
    vi.mocked(api.get).mockResolvedValue({ officials: [official()], candidates: [{ id: 9, name: 'Another Person' }] });
    render(<CertifyingOfficialsCard companyId={4} canManage={false} />, { wrapper: FeedbackProvider });
    expect(await screen.findByText('Sample Official, Payroll Manager')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Remove' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Name an official' })).toBeNull();
  });
});
