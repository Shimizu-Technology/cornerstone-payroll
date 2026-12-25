// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import api, { ApiError } from '@/services/api';
import type { PortalMappingRecord, PortalMappingsResponse } from '@/services/certified-payroll';
import { PortalExportCard } from './PortalExportCard';

vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn(), getBlobWithParams: vi.fn() },
}));

function response(overrides: Partial<PortalMappingsResponse> = {}): PortalMappingsResponse {
  return {
    can_manage: true,
    can_include_pii: true,
    options: {
      portals: [
        { portal_type: 'custom_csv', label: 'Custom CSV', available: true, format_key: 'custom_csv_v1', pii_opt_in: true, unavailable_reason: null },
        { portal_type: 'lcptracker', label: 'LCPtracker', available: false, format_key: null, pii_opt_in: false,
          unavailable_reason: "LCPtracker export isn't available yet. It arrives once a sample upload file from the prime contractor confirms its exact columns. Use Custom CSV for now." },
      ],
      classifications: [{ id: 11, code: 'LAB', name: 'Laborer: Common or General', status: 'active' }],
      deduction_labels: ['Retirement', 'Union dues'],
      default_max_rows_per_file: 200,
      max_rows_per_file_limit: 10000,
    },
    mappings: [],
    ...overrides,
  };
}

const saved: PortalMappingRecord = {
  id: 3, project_id: 5, portal_type: 'custom_csv', portal_label: 'Custom CSV', format_key: 'custom_csv_v1', portal_project_code: 'PRJ-100',
  portal_contractor_id: null, max_rows_per_file: 200, classification_mappings: { 11: { portal_craft: 'LAB-01' } }, deduction_mappings: {},
  include_pii: false, pii_opted_in_at: null, pii_opted_in_by_name: null, lock_version: 0, updated_at: '2026-07-01T00:00:00Z',
};

function renderCard(canEdit = true): void {
  render(<MemoryRouter><PortalExportCard companyId={4} projectId={5} canEdit={canEdit} onSaved={vi.fn()} /></MemoryRouter>);
}

describe('PortalExportCard', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('sets up the Custom CSV export with classification and deduction codes, personal details off', async () => {
    vi.mocked(api.get).mockResolvedValue(response());
    vi.mocked(api.post).mockResolvedValue({ mapping: saved });
    renderCard();
    expect(await screen.findByText(/LCPtracker:/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Set up Custom CSV export' }));
    await userEvent.type(screen.getByLabelText('Portal project code'), 'PRJ-100');
    await userEvent.type(screen.getByLabelText('Portal craft for LAB'), 'LAB-01');
    await userEvent.type(screen.getByLabelText('Portal code for Union dues'), 'UD');
    await userEvent.click(screen.getByRole('button', { name: 'Save export settings' }));

    await waitFor(() => expect(api.post).toHaveBeenCalled());
    expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects/5/portal_mappings', expect.objectContaining({
      portal_type: 'custom_csv', portal_project_code: 'PRJ-100', max_rows_per_file: 200, include_pii: false,
      classification_mappings: { 11: { portal_craft: 'LAB-01' } }, deduction_mappings: { 'Union dues': 'UD' },
    }), { companyId: 4 });
    const payload = vi.mocked(api.post).mock.calls[0][1] as Record<string, unknown>;
    expect(payload).not.toHaveProperty('pii_acknowledged');
  });

  it('needs the privacy notice confirmed before personal details are turned on', async () => {
    vi.mocked(api.get).mockResolvedValue(response({ mappings: [saved] }));
    vi.mocked(api.patch).mockResolvedValue({ mapping: { ...saved, include_pii: true } });
    renderCard();
    expect(await screen.findByText('Personal details left out')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Edit export settings' }));
    await userEvent.click(screen.getByRole('checkbox', { name: /Include each worker’s full SSN/ }));
    expect(screen.getByText('Privacy notice')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Save export settings' }));
    expect(await screen.findByText('Confirm the privacy notice to include personal details in this export.')).toBeTruthy();
    expect(api.patch).not.toHaveBeenCalled();

    await userEvent.click(screen.getByRole('checkbox', { name: /I understand/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Save export settings' }));
    await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/5/portal_mappings/3',
      expect.objectContaining({ include_pii: true, pii_acknowledged: true, lock_version: 0 }), { companyId: 4 }));
  });

  it('keeps the personal details box locked for staff who are not admins, and hides editing when read-only', async () => {
    vi.mocked(api.get).mockResolvedValue(response({ can_include_pii: false, mappings: [saved] }));
    renderCard();
    await userEvent.click(await screen.findByRole('button', { name: 'Edit export settings' }));
    const box = screen.getByRole('checkbox', { name: /Include each worker’s full SSN/ }) as HTMLInputElement;
    expect(box.disabled).toBe(true);
    expect(screen.getByText(/Only an admin can turn this on/)).toBeTruthy();
    cleanup();

    vi.mocked(api.get).mockResolvedValue(response({ mappings: [saved] }));
    renderCard(false);
    expect(await screen.findByText('PRJ-100')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Edit export settings' })).toBeNull();
  });

  it('after a conflict, leaves the stale form, reloads and shows why, so a second save cannot overwrite the other change', async () => {
    const theirs: PortalMappingRecord = { ...saved, portal_project_code: 'THEIRS', include_pii: true, pii_opted_in_at: '2026-07-01T00:00:00Z',
      pii_opted_in_by_name: 'Sample Admin', lock_version: 1 };
    vi.mocked(api.get).mockResolvedValueOnce(response({ mappings: [saved] })).mockResolvedValueOnce(response({ mappings: [theirs] }));
    vi.mocked(api.patch).mockRejectedValueOnce(new ApiError('These export settings changed since you opened them. Reload them and try again.', 409));
    renderCard();
    await userEvent.click(await screen.findByRole('button', { name: 'Edit export settings' }));
    const code = screen.getByLabelText('Portal project code');
    await userEvent.clear(code);
    await userEvent.type(code, 'MINE');
    await userEvent.click(screen.getByRole('button', { name: 'Save export settings' }));

    expect(await screen.findByText(/These export settings changed since you opened them.*Your changes were not saved/)).toBeTruthy();
    expect(await screen.findByText('THEIRS')).toBeTruthy();
    expect(screen.queryByRole('form', { name: 'Custom CSV export settings' })).toBeNull();
    expect(api.get).toHaveBeenCalledTimes(2);

    await userEvent.click(screen.getByRole('button', { name: 'Edit export settings' }));
    expect((screen.getByLabelText('Portal project code') as HTMLInputElement).value).toBe('THEIRS');
    expect((screen.getByRole('checkbox', { name: /Include each worker’s full SSN/ }) as HTMLInputElement).checked).toBe(true);
    expect(screen.queryByText(/Your changes were not saved/)).toBeNull();
  });

  it('shows when personal details were turned on as the Guam date', async () => {
    // 20:30 UTC on June 30 is already July 1 in Guam.
    vi.mocked(api.get).mockResolvedValue(response({ mappings: [{ ...saved, include_pii: true, pii_opted_in_at: '2026-06-30T20:30:00Z',
      pii_opted_in_by_name: 'Sample Admin' }] }));
    renderCard();
    expect(await screen.findByText(/Turned on by Sample Admin on .*Jul.* 1, 2026/)).toBeTruthy();
  });
});
