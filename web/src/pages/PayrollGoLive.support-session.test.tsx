// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { payrollGoLiveApi, type PayrollGoLivePayload, type PayrollGoLiveReview } from '@/services/api';
import { PayrollGoLive } from './PayrollGoLive';

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompany: { id: 7, name: 'Example Successor Co' }, activeCompanyId: 7 }),
}));
vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  payrollGoLiveApi: { show: vi.fn(), signTechnical: vi.fn(), signOperations: vi.fn() },
}));

// A go-live review ready for its two signoffs, technical already given. Fictional people only.
const review = {
  id: 3, status: 'setup_applied', source_company: { id: 6, name: 'Example Prior Co' }, historical_import_batch_id: 11,
  effective_on: '2027-01-01', plan_digest: 'digest', setup_summary: {}, setup_plan: {}, warnings: [], errors: [],
  setup_applied_at: '2026-12-20T00:00:00Z', setup_applied_by_name: 'Robin Ledger', attestations: {}, attestation_labels: {},
  review_notes: 'Checked.', ready_for_signoff: true, blockers: [], readiness: {},
  company_setup: { status: 'current', current: true, missing_required_fields: [], sections: [], acknowledgement: 'REVIEWED' },
  parallel_runs: [], technical_signed_at: '2026-12-21T00:00:00Z', technical_signed_by_name: 'Robin Ledger',
  operations_signed_at: null, operations_signed_by_name: null, approved_at: null,
  created_at: '2026-12-19T00:00:00Z', updated_at: '2026-12-21T00:00:00Z',
} satisfies PayrollGoLiveReview;
const payload: PayrollGoLivePayload = {
  data: review, source_companies: [{ id: 6, name: 'Example Prior Co', active: true, employee_count: 4 }],
  historical_imports: [], eligible_pay_periods: [],
  permissions: { can_preview_setup: true, can_apply_setup: true, can_record_parallel: true, can_review_company_setup: true,
    can_sign_technical: true, can_sign_operations: true },
  acknowledgements: { apply_setup: 'APPLY', technical: 'TECHNICAL', operations: 'OPERATIONS' },
};

function open() {
  render(<MemoryRouter initialEntries={['/companies/7/go-live']}>
    <Routes><Route path="/companies/:companyId/go-live" element={<PayrollGoLive />} /></Routes>
  </MemoryRouter>);
}

describe('Payroll go-live signoffs during Sign in as', () => {
  beforeEach(() => { vi.mocked(payrollGoLiveApi.show).mockResolvedValue(payload); });
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('shows who signed but offers no Sign as someone else, and says why once', async () => {
    setClerkImpersonating(true);
    open();
    expect(await screen.findByText('Payroll operations signoff')).toBeTruthy();
    expect(screen.getByText(/Robin Ledger ·/)).toBeTruthy();
    expect(screen.getByText('Not signed yet.')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Sign' })).toBeNull();
    expect(screen.queryByLabelText('Type OPERATIONS')).toBeNull();
  });

  it('offers the operations signoff in a normal session', async () => {
    open();
    expect(await screen.findByLabelText('Type OPERATIONS')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Sign' })).toBeTruthy();
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
  });
});
