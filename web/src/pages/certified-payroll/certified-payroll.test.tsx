// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import { saveBlob } from '@/lib/save-blob';
import type {
  CertifiedPayrollClassificationRecord,
  CertifiedPayrollOptions,
  CertifiedPayrollProjectRecord,
  CertifiedPayrollRegime,
  RateImportPreview,
  WageDeterminationRecord,
  WageDeterminationsResponse,
  WdRateRecord,
} from '@/services/certified-payroll';
import { CertifiedPayrollClassifications } from './CertifiedPayrollClassifications';
import { CertifiedPayrollProject } from './CertifiedPayrollProject';
import { CertifiedPayrollProjects } from './CertifiedPayrollProjects';

const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isClient: false }),
}));

vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: string }) => (
    <header>
      <h1>{title}</h1>
      {description && <p>{description}</p>}
    </header>
  ),
}));

vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn(), postForm: vi.fn(), getBlobWithParams: vi.fn() },
}));

vi.mock('@/lib/save-blob', () => ({ saveBlob: vi.fn() }));

const options: CertifiedPayrollOptions = {
  regimes: [
    { key: 'federal_dbra', label: 'Federal Davis-Bacon (DBRA)', requires_weekly_pay: true, excess_cash_offsets_fringe_allowed: true, paid_holidays_per_year: 0 },
    { key: 'govguam_5gca_5801', label: 'GovGuam 5 GCA §§ 5801–5805 (DOA Form 295)', requires_weekly_pay: false, excess_cash_offsets_fringe_allowed: false, paid_holidays_per_year: 10 },
    { key: 'govguam_ch55', label: 'GovGuam 5 GCA Chapter 55 public works', requires_weekly_pay: true, excess_cash_offsets_fringe_allowed: true, paid_holidays_per_year: 0 },
    { key: 'guam_h2b_ccpwr', label: 'Guam H-2B prevailing wage (CCPWR)', requires_weekly_pay: null, excess_cash_offsets_fringe_allowed: false, paid_holidays_per_year: 0 },
  ],
  sites: [{ id: 3, name: 'Harbor Yard', code: null }],
  work_categories: [{ id: 5, name: 'Carpentry', code: null }],
  defaults: { weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate', ccpwr_offsets_fringe: false },
};

function project(overrides: Partial<CertifiedPayrollProjectRecord> = {}): CertifiedPayrollProjectRecord {
  return {
    id: 21, code: 'GU20260002', name: 'NDAA Building', status: 'active', timekeeping_site_id: null, timekeeping_site_name: null,
    contractor_role: 'prime', contract_number: 'N40192-26-C-0001', subcontract_number: null, prime_contractor_name: null,
    contracting_agency_name: 'NAVFAC Marianas', project_location: null, cwhssa_applicable: true,
    weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate',
    ccpwr_offsets_fringe: false, submission_channel: 'wh347_pdf', requires_no_work_reports: false, starts_on: '2026-01-02',
    subcontract_completed_on: null, prime_contract_completed_on: null, next_payroll_sequence_number: 1, archived_at: null,
    regimes: [layer()],
    ...overrides,
  };
}

function layer(overrides: Partial<CertifiedPayrollRegime> = {}): CertifiedPayrollRegime {
  return {
    id: 91, project_id: 21, regime_key: 'federal_dbra', regime_label: 'Federal Davis-Bacon (DBRA)',
    paid_holidays_per_year_required: 0, effective_on: '2026-01-02', ends_on: null,
    takes_wage_determination: true, wage_determination_count: 0, ...overrides,
  };
}

const noDeterminations: WageDeterminationsResponse = { can_manage: true, wage_determinations: [], classifications: [] };

/** The project page reads the project and then its wage determinations; answer each by its path. */
function mockProjectPage(record: CertifiedPayrollProjectRecord, determinations: WageDeterminationsResponse = noDeterminations, canManage = true) {
  vi.mocked(api.get).mockImplementation(async (endpoint: string) => (
    endpoint.includes('/wage_determinations') ? determinations : { can_manage: canManage, options, project: record }
  ));
}

function classification(overrides: Partial<CertifiedPayrollClassificationRecord> = {}): CertifiedPayrollClassificationRecord {
  return {
    id: 41, code: 'CARP', name: 'Carpenter (Form Work Only)', status: 'active', timekeeping_work_category_id: 5,
    timekeeping_work_category_name: 'Carpentry', guam_ccpwr_occupation_key: null, archived_at: null, ...overrides,
  };
}

function moduleOff() {
  return new ApiError('Certified payroll is turned off for this company.', 403, undefined, {
    code: 'module_off', error: 'Certified payroll is turned off for this company.',
  });
}

function renderAt(path: string) {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/certified-payroll/projects', element: <CertifiedPayrollProjects /> },
    { path: '/companies/:companyId/certified-payroll/projects/:projectId', element: <CertifiedPayrollProject /> },
    { path: '/companies/:companyId/certified-payroll/classifications', element: <CertifiedPayrollClassifications /> },
    { path: '/companies/:companyId/operating-profile', element: <p>Client modules page</p> },
  ], { initialEntries: [path] });
  render(<RouterProvider router={router} />);
  return router;
}

describe('certified payroll setup screens', () => {
  beforeEach(() => vi.resetAllMocks());
  afterEach(() => cleanup());

  describe('while the module is off', () => {
    it.each([
      [ 'projects', '/companies/7/certified-payroll/projects' ],
      [ 'project detail', '/companies/7/certified-payroll/projects/21' ],
      [ 'classifications', '/companies/7/certified-payroll/classifications' ],
    ])('shows the off state on %s and offers the client modules page', async (_name, path) => {
      vi.mocked(api.get).mockRejectedValue(moduleOff());
      const user = userEvent.setup();
      const router = renderAt(path);

      expect(await screen.findByText('Certified payroll is turned off for this company.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Add / })).toBeNull();
      await user.click(screen.getByRole('link', { name: 'Open client modules' }));
      expect(router.state.location.pathname).toBe('/companies/7/operating-profile');
    });

    it('shows other failures as an error, not as the off state', async () => {
      vi.mocked(api.get).mockRejectedValue(new ApiError('You do not have permission for this action.', 403, undefined, { error: 'nope' }));
      renderAt('/companies/7/certified-payroll/projects');

      expect(await screen.findByText('You do not have permission for this action.')).toBeTruthy();
      expect(screen.queryByText('Certified payroll is turned off for this company.')).toBeNull();
    });
  });

  describe('projects', () => {
    // The page also lists the company's certifying officials.
    function mockProjectsGet(response: unknown): void {
      vi.mocked(api.get).mockImplementation(async (path: string): Promise<unknown> => (path.endsWith('/certifying_officials')
        ? { officials: [], candidates: [] }
        : response));
    }
    it('lists projects with their regimes and archived ones apart', async () => {
      mockProjectsGet({
        can_manage: true, options,
        projects: [
          project({ timekeeping_site_name: 'Harbor Yard' }),
          project({ id: 22, code: 'P2', name: 'Private shop', regimes: [] }),
          project({ id: 23, code: 'OLD', name: 'Old job', status: 'archived', archived_at: '2026-03-01T00:00:00Z' }),
        ],
      });
      renderAt('/companies/7/certified-payroll/projects');

      expect(await screen.findByRole('link', { name: 'NDAA Building' })).toBeTruthy();
      expect(screen.getByText(/Clock-in site: Harbor Yard/)).toBeTruthy();
      expect(screen.getAllByText('Federal Davis-Bacon (DBRA)')).toHaveLength(2);
      expect(screen.getByText(/No wage regimes yet/)).toBeTruthy();
      expect(screen.getByRole('heading', { name: 'Archived projects' })).toBeTruthy();
      expect(screen.getByRole('link', { name: 'Old job' })).toBeTruthy();
      expect(screen.getByRole('link', { name: 'Private shop' })).toBeTruthy();
    });

    it('adds a project with the cautious overtime defaults', async () => {
      mockProjectsGet({ can_manage: true, options, projects: [] });
      vi.mocked(api.post).mockResolvedValue({ project: project() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects');

      await user.click(await screen.findByRole('button', { name: 'Add project' }));
      expect((screen.getByLabelText('Overtime rate floor') as HTMLSelectElement).value).toBe('per_classification_wd_floor');
      expect((screen.getByLabelText('Cash paid in lieu of fringes, for overtime') as HTMLSelectElement).value).toBe('include_full_cash_rate');
      expect(screen.queryByLabelText('Subcontract number')).toBeNull();
      expect(screen.queryByText(/Count H-2B prevailing wage cash/)).toBeNull();

      await user.type(screen.getByLabelText('Project code'), 'GU20260002');
      await user.type(screen.getByLabelText('Project name'), 'NDAA Building');
      await user.selectOptions(screen.getByLabelText('Clock-in job site (optional)'), 'Harbor Yard');
      await user.click(screen.getAllByRole('button', { name: 'Add project' }).at(-1)!);
      await waitFor(() => expect(api.post).toHaveBeenCalled());

      expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects', expect.objectContaining({
        code: 'GU20260002', name: 'NDAA Building', contractor_role: 'prime', timekeeping_site_id: 3,
        weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate',
        ccpwr_offsets_fringe: false, submission_channel: 'wh347_pdf', requires_no_work_reports: false,
        next_payroll_sequence_number: 1, subcontract_number: null,
      }), { companyId: 7 });
    });

    it('shows the server’s reason when a project can’t be saved and keeps the form open', async () => {
      mockProjectsGet({ can_manage: true, options, projects: [] });
      vi.mocked(api.post).mockRejectedValue(new ApiError('Code is already used by another project for this company', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects');

      await user.click(await screen.findByRole('button', { name: 'Add project' }));
      await user.type(screen.getByLabelText('Project code'), 'DUP');
      await user.type(screen.getByLabelText('Project name'), 'Again');
      await user.click(screen.getAllByRole('button', { name: 'Add project' }).at(-1)!);

      expect(await screen.findByText(/already used by another project/)).toBeTruthy();
      expect((screen.getByLabelText('Project code') as HTMLInputElement).value).toBe('DUP');
    });

    it('hides every change control from someone who can only read', async () => {
      mockProjectsGet({ can_manage: false, options, projects: [project()] });
      renderAt('/companies/7/certified-payroll/projects');

      expect(await screen.findByRole('link', { name: 'NDAA Building' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Add project' })).toBeNull();
    });
  });

  describe('project detail', () => {
    it('shows the contract facts and its regimes with what each one requires', async () => {
      mockProjectPage(project({
        regimes: [
          layer(),
          layer({ id: 92, regime_key: 'govguam_5gca_5801', regime_label: 'GovGuam 5 GCA §§ 5801–5805 (DOA Form 295)', paid_holidays_per_year_required: 10, ends_on: '2026-12-31' }),
        ],
      }));
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByRole('heading', { name: 'NDAA Building' })).toBeTruthy();
      expect(screen.getByText('NAVFAC Marianas')).toBeTruthy();
      expect(screen.getByText('Never below each trade’s wage-determination rate (recommended)')).toBeTruthy();
      expect(screen.getByText('Requires weekly pay.')).toBeTruthy();
      expect(screen.getByText('Biweekly or semimonthly pay is allowed.')).toBeTruthy();
      expect(screen.getByText('10 paid holidays a year required.')).toBeTruthy();
      expect(screen.getByText(/Extra cash wages can’t be counted toward this regime’s fringe/)).toBeTruthy();
      expect(api.get).toHaveBeenCalledWith('/admin/certified_payroll/projects/21', undefined, expect.objectContaining({ companyId: 7 }));
    });

    it('adds a regime layer, ends one, and removes one', async () => {
      mockProjectPage(project());
      vi.mocked(api.post).mockResolvedValue({ regime: { id: 93, regime_label: 'GovGuam 5 GCA Chapter 55 public works' } });
      vi.mocked(api.patch).mockResolvedValue({ regime: {} });
      vi.mocked(api.delete).mockResolvedValue(undefined);
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add regime' }));
      const form = screen.getByRole('form', { name: 'Add regime' });
      await user.selectOptions(within(form).getByLabelText('Regime'), 'govguam_ch55');
      await user.type(within(form).getByLabelText('Applies from'), '2026-06-01');
      await user.click(within(form).getByRole('button', { name: 'Add regime' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith(
        '/admin/certified_payroll/projects/21/regimes',
        { regime_key: 'govguam_ch55', effective_on: '2026-06-01', ends_on: null },
        { companyId: 7 },
      ));

      await user.click(screen.getByRole('button', { name: 'Set end date for Federal Davis-Bacon (DBRA)' }));
      await user.type(screen.getByLabelText('Ends on'), '2026-12-31');
      await user.click(screen.getByRole('button', { name: 'Save end date' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith(
        '/admin/certified_payroll/projects/21/regimes/91', { ends_on: '2026-12-31' }, { companyId: 7 },
      ));

      await user.click(screen.getByRole('button', { name: 'Remove Federal Davis-Bacon (DBRA)' }));
      await waitFor(() => expect(api.delete).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/regimes/91', { companyId: 7 }));
    });

    it('offers the paid-holiday requirement only for a regime that has one, and sends an override', async () => {
      mockProjectPage(project());
      vi.mocked(api.post).mockResolvedValue({ regime: { id: 94, regime_label: 'GovGuam 5 GCA §§ 5801–5805 (DOA Form 295)' } });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add regime' }));
      const form = screen.getByRole('form', { name: 'Add regime' });
      expect(within(form).queryByLabelText('Paid holidays a year required')).toBeNull();
      await user.selectOptions(within(form).getByLabelText('Regime'), 'govguam_5gca_5801');
      expect(within(form).getByText('Leave blank to use the number the rule library sets for the date this layer starts.')).toBeTruthy();
      await user.type(within(form).getByLabelText('Applies from'), '2026-01-02');
      await user.type(within(form).getByLabelText('Paid holidays a year required'), '12');
      await user.click(within(form).getByRole('button', { name: 'Add regime' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith(
        '/admin/certified_payroll/projects/21/regimes',
        { regime_key: 'govguam_5gca_5801', effective_on: '2026-01-02', ends_on: null, paid_holidays_per_year_required: 12 },
        { companyId: 7 },
      ));
    });

    it('describes the H-2B layer from the project’s own setting', async () => {
      const h2b = layer({ id: 95, regime_key: 'guam_h2b_ccpwr', regime_label: 'Guam H-2B prevailing wage (CCPWR)', takes_wage_determination: false });
      mockProjectPage(project({ regimes: [h2b], ccpwr_offsets_fringe: true }));
      renderAt('/companies/7/certified-payroll/projects/21');
      expect(await screen.findByText(/Cash paid because of the H-2B wage counts toward/)).toBeTruthy();
      expect(screen.getByText('H-2B wage counts toward fringes')).toBeTruthy();
    });

    it('shows why a layer couldn’t be added', async () => {
      mockProjectPage(project());
      vi.mocked(api.post).mockRejectedValue(new ApiError('Effective on overlaps another layer of the same regime on this project', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add regime' }));
      const form = screen.getByRole('form', { name: 'Add regime' });
      await user.type(within(form).getByLabelText('Applies from'), '2026-06-01');
      await user.click(within(form).getByRole('button', { name: 'Add regime' }));

      expect(await screen.findByText(/overlaps another layer/)).toBeTruthy();
    });

    it('archives a project and, once archived, offers only Restore', async () => {
      mockProjectPage(project());
      vi.mocked(api.patch).mockResolvedValue({ project: project({ status: 'archived' }) });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Archive' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21', { status: 'archived' }, { companyId: 7 }));

      cleanup();
      mockProjectPage(project({ status: 'archived', archived_at: '2026-03-01T00:00:00Z' }));
      renderAt('/companies/7/certified-payroll/projects/21');
      expect(await screen.findByText(/This project is archived and can’t be edited/)).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Restore' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Edit details' })).toBeNull();
      expect(screen.queryByRole('button', { name: 'Add regime' })).toBeNull();
    });
  });

  describe('classifications', () => {
    it('lists active and archived classifications and shows the clock-in category link', async () => {
      vi.mocked(api.get).mockResolvedValue({
        can_manage: true, options,
        classifications: [classification(), classification({ id: 42, code: 'OLD', name: 'Old craft', status: 'archived', timekeeping_work_category_id: null, timekeeping_work_category_name: null })],
      });
      renderAt('/companies/7/certified-payroll/classifications');

      expect(await screen.findByText('Carpenter (Form Work Only)')).toBeTruthy();
      expect(screen.getByText('Clock-in work category: Carpentry')).toBeTruthy();
      expect(screen.getByRole('heading', { name: 'Archived classifications' })).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Restore Old craft' })).toBeTruthy();
    });

    it('adds, archives and restores a classification', async () => {
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, classifications: [classification()] });
      vi.mocked(api.post).mockResolvedValue({ classification: classification({ id: 43 }) });
      vi.mocked(api.patch).mockResolvedValue({ classification: classification() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/classifications');

      await user.click(await screen.findByRole('button', { name: 'Add classification' }));
      await user.type(screen.getByLabelText('Name'), 'Laborer: Common or General');
      await user.type(screen.getByLabelText('Code'), 'LAB');
      await user.selectOptions(screen.getByLabelText('Clock-in work category (optional)'), 'Carpentry');
      await user.click(screen.getByRole('button', { name: 'Save classification' }));
      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/classifications', {
        code: 'LAB', name: 'Laborer: Common or General', timekeeping_work_category_id: 5, guam_ccpwr_occupation_key: null,
      }, { companyId: 7 }));

      await user.click(await screen.findByRole('button', { name: 'Archive Carpenter (Form Work Only)' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/classifications/41', { status: 'archived' }, { companyId: 7 }));
    });

    it('shows the reason when a classification can’t be saved', async () => {
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, classifications: [] });
      vi.mocked(api.post).mockRejectedValue(new ApiError('Timekeeping work category already maps to another active classification', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/classifications');

      await user.click(await screen.findByRole('button', { name: 'Add classification' }));
      await user.type(screen.getByLabelText('Name'), 'Framer');
      await user.type(screen.getByLabelText('Code'), 'FR');
      await user.click(screen.getByRole('button', { name: 'Save classification' }));

      expect(await screen.findByText(/already maps to another active classification/)).toBeTruthy();
    });
  });

  describe('review follow-ups', () => {
    it('refuses an empty payroll number instead of sending 1, and keeps an explicit one', async () => {
      mockProjectPage(project({ next_payroll_sequence_number: 25 }));
      vi.mocked(api.patch).mockResolvedValue({ project: project() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit details' }));
      const field = screen.getByLabelText('Next payroll number') as HTMLInputElement;
      expect(field.required).toBe(true);
      expect(field.value).toBe('25');
      await user.clear(field);
      await user.click(screen.getByRole('button', { name: 'Save project' }));
      // The browser's own required check stops the empty form before any request is made.
      expect(field.validity.valueMissing).toBe(true);
      expect(api.patch).not.toHaveBeenCalled();

      await user.type(field, '26');
      await user.click(screen.getByRole('button', { name: 'Save project' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21',
        expect.objectContaining({ next_payroll_sequence_number: 26 }), { companyId: 7 }));
    });

    it('keeps a linked site that has since been archived selectable in the edit form', async () => {
      mockProjectPage(project({ timekeeping_site_id: 99, timekeeping_site_name: 'Old Yard' }));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit details' }));
      const select = screen.getByLabelText('Clock-in job site (optional)') as HTMLSelectElement;
      expect(select.value).toBe('99');
      expect(within(select).getByRole('option', { name: 'Old Yard (no longer active)' })).toBeTruthy();
    });

    it('keeps a linked work category that has since been archived selectable in the edit form', async () => {
      vi.mocked(api.get).mockResolvedValue({
        can_manage: true, options,
        classifications: [classification({ timekeeping_work_category_id: 77, timekeeping_work_category_name: 'Old Carpentry' })],
      });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/classifications');

      await user.click(await screen.findByRole('button', { name: 'Edit Carpenter (Form Work Only)' }));
      const select = screen.getByLabelText('Clock-in work category (optional)') as HTMLSelectElement;
      expect(select.value).toBe('77');
      expect(within(select).getByRole('option', { name: 'Old Carpentry (no longer active)' })).toBeTruthy();
    });

    it('sends one request when Archive is clicked twice on a classification', async () => {
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, classifications: [classification()] });
      let release: (value: unknown) => void = () => undefined;
      vi.mocked(api.patch).mockImplementation(() => new Promise((resolve) => { release = resolve; }));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/classifications');

      const button = await screen.findByRole('button', { name: 'Archive Carpenter (Form Work Only)' });
      await user.click(button);
      await user.click(button);
      expect(api.patch).toHaveBeenCalledTimes(1);
      expect((button as HTMLButtonElement).disabled).toBe(true);
      release({ classification: classification() });
      await waitFor(() => expect((screen.queryByRole('button', { name: 'Archive Carpenter (Form Work Only)' }) as HTMLButtonElement | null)?.disabled ?? false).toBe(false));
    });

    it('releases the classification button after a failed change so it can be retried', async () => {
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, classifications: [classification()] });
      vi.mocked(api.patch).mockRejectedValue(new ApiError('Something failed.', 500));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/classifications');

      const button = await screen.findByRole('button', { name: 'Archive Carpenter (Form Work Only)' });
      await user.click(button);
      await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));
      await user.click(button);
      expect(api.patch).toHaveBeenCalledTimes(2);
    });

    it('sends one request when a project’s status or a layer’s Remove is clicked twice', async () => {
      mockProjectPage(project());
      vi.mocked(api.patch).mockImplementation(() => new Promise(() => undefined));
      vi.mocked(api.delete).mockImplementation(() => new Promise(() => undefined));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      const archive = await screen.findByRole('button', { name: 'Archive' });
      await user.click(archive);
      await user.click(archive);
      expect(api.patch).toHaveBeenCalledTimes(1);

      const remove = screen.getByRole('button', { name: 'Remove Federal Davis-Bacon (DBRA)' });
      await user.click(remove);
      await user.click(remove);
      expect(api.delete).toHaveBeenCalledTimes(1);
    });
  });

  describe('wage determinations and rates', () => {
    function rate(overrides: Partial<WdRateRecord> = {}): WdRateRecord {
      return {
        id: 301, wage_determination_id: 201, classification_id: 41, classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
        classification_archived: false, basic_hourly_rate: '17.48', fringe_hourly_rate: '1.25', is_conformance: false,
        conformance_sf1444_status: 'none', conformance_retroactive_from: null, ...overrides,
      };
    }

    function revision(overrides: Partial<WageDeterminationRecord> = {}): WageDeterminationRecord {
      return {
        id: 201, project_id: 21, project_regime_id: 91, label: 'GU20260002 Mod 1', wd_number: 'GU20260002', modification_number: '1',
        wd_source_type: 'sam_dba', construction_type: 'building', effective_on: '2026-05-18', ends_on: null, change_reason: 'option_exercise',
        source_url: null, document: null, rates: [rate()], ...overrides,
      };
    }

    const mod0 = () => revision({ id: 200, label: 'GU20260002 Mod 0', modification_number: '0', effective_on: '2026-01-02', ends_on: '2026-05-17',
      change_reason: 'initial_award', rates: [rate({ id: 300, wage_determination_id: 200, basic_hourly_rate: '17.00', fringe_hourly_rate: '1.00' })] });
    const laborer = () => classification({ id: 42, code: 'LAB', name: 'Laborer: Common or General', timekeeping_work_category_id: null, timekeeping_work_category_name: null });

    function page(determinations: Partial<WageDeterminationsResponse> = {}, record = project({ regimes: [layer({ wage_determination_count: 2 })] }), canManage = true) {
      mockProjectPage(record, { can_manage: true, wage_determinations: [mod0(), revision()], classifications: [classification(), laborer()], ...determinations }, canManage);
    }

    it('lists each layer’s revisions with their dates and rates, the latest open and the earlier one folded', async () => {
      page();
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByRole('heading', { name: 'GU20260002 Mod 1' })).toBeTruthy();
      expect(screen.getByRole('heading', { name: 'GU20260002 Mod 0' })).toBeTruthy();
      expect(screen.getByText(/From May 18, 2026, no end date · Building construction/)).toBeTruthy();
      expect(screen.getByText(/From Jan 2, 2026 to May 17, 2026/)).toBeTruthy();
      expect(screen.getByText('Option exercised')).toBeTruthy();
      expect(screen.getByText('Initial award')).toBeTruthy();

      const table = screen.getByRole('table', { name: 'Rates for GU20260002 Mod 1' });
      expect(within(table).getByText('Carpenter (Form Work Only)')).toBeTruthy();
      expect(within(table).getByText('$17.48')).toBeTruthy();
      expect(within(table).getByText('$1.25')).toBeTruthy();
      expect(within(table).getByText('$18.73')).toBeTruthy();
      expect(screen.queryByRole('table', { name: 'Rates for GU20260002 Mod 0' })).toBeNull();

      await userEvent.setup().click(screen.getByRole('button', { name: 'Show rates for GU20260002 Mod 0' }));
      expect(within(screen.getByRole('table', { name: 'Rates for GU20260002 Mod 0' })).getByText('$18.00')).toBeTruthy();
      expect(api.get).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations', undefined, expect.objectContaining({ companyId: 7 }));
    });

    it('tells the operator the layer’s regime and why Remove is unavailable once it has a wage determination', async () => {
      page();
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByText(/Has 2 wage determination revisions, so it can’t be removed/)).toBeTruthy();
      expect((screen.getByRole('button', { name: 'Remove Federal Davis-Bacon (DBRA)' }) as HTMLButtonElement).disabled).toBe(true);
      expect(screen.getByRole('button', { name: 'Set end date for Federal Davis-Bacon (DBRA)' })).toBeTruthy();
    });

    it('shows the server’s reason when a layer’s dates would leave a revision uncovered', async () => {
      page();
      vi.mocked(api.patch).mockRejectedValue(new ApiError('Ends on can’t be before GU20260002 Mod 1 is over (from 2026-05-18); change that revision first', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Set end date for Federal Davis-Bacon (DBRA)' }));
      await user.type(screen.getByLabelText('Ends on'), '2026-03-01');
      await user.click(screen.getByRole('button', { name: 'Save end date' }));
      expect(await screen.findByText(/can’t be before GU20260002 Mod 1 is over/)).toBeTruthy();
    });

    it('says an H-2B layer has no wage determination', async () => {
      page({ wage_determinations: [], classifications: [] },
        project({ regimes: [layer(), layer({ id: 95, regime_key: 'guam_h2b_ccpwr', regime_label: 'Guam H-2B prevailing wage (CCPWR)', takes_wage_determination: false })] }));
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByText(/takes its rates from the Guam H-2B prevailing wage schedule/)).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Add a wage determination revision to Federal Davis-Bacon (DBRA)' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Add a wage determination revision to Guam H-2B prevailing wage (CCPWR)' })).toBeNull();
    });

    it('adds a revision to a layer, saying the earlier open one ends the day before', async () => {
      page({ wage_determinations: [revision({ id: 200, label: 'GU20260002 Mod 0', modification_number: '0', effective_on: '2026-01-02', ends_on: null })] });
      vi.mocked(api.post).mockResolvedValue({ wage_determination: revision() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add a wage determination revision to Federal Davis-Bacon (DBRA)' }));
      const form = screen.getByRole('form', { name: 'Add wage determination revision' });
      expect(within(form).getByText(/The earlier revision with no end date ends the day before this one starts/)).toBeTruthy();
      await user.type(within(form).getByLabelText('Wage determination number'), 'GU20260002');
      await user.type(within(form).getByLabelText('Modification'), '1');
      await user.type(within(form).getByLabelText('Takes effect on'), '2026-05-18');
      await user.selectOptions(within(form).getByLabelText('Why it changed'), 'option_exercise');
      await user.selectOptions(within(form).getByLabelText('Construction type (optional)'), 'building');
      await user.click(within(form).getByRole('button', { name: 'Add revision' }));

      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations', {
        wd_number: 'GU20260002', modification_number: '1', effective_on: '2026-05-18', ends_on: null, change_reason: 'option_exercise',
        construction_type: 'building', source_url: null, project_regime_id: 91,
      }, { companyId: 7 }));
      await waitFor(() => expect(vi.mocked(api.get).mock.calls.filter(([path]) => String(path).includes('/wage_determinations')).length).toBeGreaterThan(1));
    });

    it('shows why a revision couldn’t be added and keeps the form', async () => {
      page({ wage_determinations: [] });
      vi.mocked(api.post).mockRejectedValue(new ApiError('Effective on overlaps GU20260002 Mod 0, which applies from 2026-01-02 with no end date on this regime layer', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add a wage determination revision to Federal Davis-Bacon (DBRA)' }));
      const form = screen.getByRole('form', { name: 'Add wage determination revision' });
      await user.type(within(form).getByLabelText('Wage determination number'), 'GU20260002');
      await user.type(within(form).getByLabelText('Modification'), '1');
      await user.type(within(form).getByLabelText('Takes effect on'), '2026-03-01');
      await user.click(within(form).getByRole('button', { name: 'Add revision' }));

      expect(await screen.findByText(/overlaps GU20260002 Mod 0/)).toBeTruthy();
      expect((within(form).getByLabelText('Modification') as HTMLInputElement).value).toBe('1');
    });

    it('corrects a revision’s details', async () => {
      page();
      vi.mocked(api.patch).mockResolvedValue({ wage_determination: revision() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit GU20260002 Mod 1' }));
      const form = screen.getByRole('form', { name: 'Edit GU20260002 Mod 1' });
      expect((within(form).getByLabelText('Modification') as HTMLInputElement).value).toBe('1');
      await user.clear(within(form).getByLabelText('Published at (optional web address)'));
      await user.type(within(form).getByLabelText('Published at (optional web address)'), 'https://sam.gov/wd/GU20260002/1');
      await user.click(within(form).getByRole('button', { name: 'Save revision' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201',
        expect.objectContaining({ modification_number: '1', source_url: 'https://sam.gov/wd/GU20260002/1', ends_on: null }), { companyId: 7 }));
    });

    it('uploads a PDF and downloads the one on file', async () => {
      page({ wage_determinations: [revision({ document: { filename: 'GU20260002-mod1.pdf', byte_size: 20480, sha256: 'a'.repeat(64), uploaded_at: '2026-12-12T00:00:00Z' } })] });
      vi.mocked(api.postForm).mockResolvedValue({ wage_determination: revision() });
      vi.mocked(api.getBlobWithParams).mockResolvedValue({ blob: new Blob(['%PDF-1.4']), filename: 'GU20260002-mod1.pdf' });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByText(/PDF on file: GU20260002-mod1.pdf \(20 KB\)/)).toBeTruthy();
      await user.click(screen.getByRole('button', { name: 'Download the PDF for GU20260002 Mod 1' }));
      await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'GU20260002-mod1.pdf'));
      expect(api.getBlobWithParams).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/document', undefined, { companyId: 7 });

      const file = new File(['%PDF-1.4'], 'replacement.pdf', { type: 'application/pdf' });
      await user.upload(screen.getByLabelText('Replace the PDF for GU20260002 Mod 1'), file);
      await waitFor(() => expect(api.postForm).toHaveBeenCalledTimes(1));
      const [path, form, options] = vi.mocked(api.postForm).mock.calls[0];
      expect(path).toBe('/admin/certified_payroll/projects/21/wage_determinations/201/document');
      expect((form as FormData).get('file')).toBe(file);
      expect(options).toEqual({ companyId: 7 });
    });

    it('shows the reason an upload was refused', async () => {
      page();
      vi.mocked(api.postForm).mockRejectedValue(new ApiError('The file isn’t a PDF. Save or export it again as a PDF file.', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.upload(await screen.findByLabelText('Upload the PDF for GU20260002 Mod 1'), new File(['x'], 'scan.pdf', { type: 'application/pdf' }));
      expect(await screen.findByText(/isn’t a PDF/)).toBeTruthy();
    });

    it('adds a rate for a trade that has none, and offers only trades without one', async () => {
      page();
      vi.mocked(api.post).mockResolvedValue({ rate: rate({ id: 302 }) });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Add a rate to GU20260002 Mod 1' }));
      const form = screen.getByRole('form', { name: 'Add rate to GU20260002 Mod 1' });
      const trade = within(form).getByLabelText('Trade') as HTMLSelectElement;
      expect(within(trade).queryByRole('option', { name: 'Carpenter (Form Work Only)' })).toBeNull();
      await user.selectOptions(trade, 'Laborer: Common or General');
      await user.type(within(form).getByLabelText('Basic hourly rate'), '11.45');
      await user.click(within(form).getByRole('button', { name: 'Save rate' }));

      await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates', {
        classification_id: 42, basic_hourly_rate: '11.45', fringe_hourly_rate: '0.00', is_conformance: false,
        conformance_sf1444_status: 'none', conformance_retroactive_from: null,
      }, { companyId: 7 }));
    });

    it('edits a rate as a conformed one, with its SF-1444 status', async () => {
      page();
      vi.mocked(api.patch).mockResolvedValue({ rate: rate() });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit the Carpenter (Form Work Only) rate on GU20260002 Mod 1' }));
      const form = screen.getByRole('form', { name: 'Edit rate for Carpenter (Form Work Only) on GU20260002 Mod 1' });
      expect(within(form).queryByLabelText('SF-1444 status')).toBeNull();
      await user.click(within(form).getByLabelText(/This trade isn’t on the wage determination/));
      await user.selectOptions(within(form).getByLabelText('SF-1444 status'), 'pending_dol');
      await user.type(within(form).getByLabelText('Retroactive from (optional)'), '2026-05-18');
      await user.click(within(form).getByRole('button', { name: 'Save rate' }));

      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates/301', {
        basic_hourly_rate: '17.48', fringe_hourly_rate: '1.25', is_conformance: true, conformance_sf1444_status: 'pending_dol',
        conformance_retroactive_from: '2026-05-18',
      }, { companyId: 7 }));
    });

    it('shows each rate’s own values when another rate’s editor is opened, and saves them to that rate', async () => {
      page({ wage_determinations: [revision({ rates: [rate(), rate({ id: 302, classification_id: 42, classification_code: 'LAB', classification_name: 'Laborer: Common or General', basic_hourly_rate: '11.45', fringe_hourly_rate: '0.00' })] })] });
      vi.mocked(api.patch).mockResolvedValue({ rate: rate({ id: 302 }) });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit the Carpenter (Form Work Only) rate on GU20260002 Mod 1' }));
      expect((screen.getByLabelText('Basic hourly rate') as HTMLInputElement).value).toBe('17.48');
      await user.click(screen.getByRole('button', { name: 'Edit the Laborer: Common or General rate on GU20260002 Mod 1' }));

      const form = screen.getByRole('form', { name: 'Edit rate for Laborer: Common or General on GU20260002 Mod 1' });
      expect((within(form).getByLabelText('Basic hourly rate') as HTMLInputElement).value).toBe('11.45');
      expect((within(form).getByLabelText('Fringe hourly rate') as HTMLInputElement).value).toBe('0.00');
      await user.click(within(form).getByRole('button', { name: 'Save rate' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates/302',
        expect.objectContaining({ basic_hourly_rate: '11.45', fringe_hourly_rate: '0.00' }), { companyId: 7 }));
    });

    it('can’t open another rate editor while a save is in flight', async () => {
      page({ wage_determinations: [revision({ rates: [rate(), rate({ id: 302, classification_id: 42, classification_name: 'Laborer: Common or General' })] })] });
      let release: (value: unknown) => void = () => undefined;
      vi.mocked(api.patch).mockImplementation(() => new Promise((resolve) => { release = resolve; }));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Edit the Carpenter (Form Work Only) rate on GU20260002 Mod 1' }));
      await user.click(screen.getByRole('button', { name: 'Save rate' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledTimes(1));
      expect((screen.getByRole('button', { name: 'Edit the Laborer: Common or General rate on GU20260002 Mod 1' }) as HTMLButtonElement).disabled).toBe(true);
      release({ rate: rate() });
    });

    it('marks a conformed rate and shows its pending status', async () => {
      page({ wage_determinations: [revision({ rates: [rate({ is_conformance: true, conformance_sf1444_status: 'pending_dol', conformance_retroactive_from: '2026-05-18' })] })] });
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByText('Conformed · Pending DOL (SF-1444)')).toBeTruthy();
      expect(screen.getByText(/Retroactive from/)).toBeTruthy();
    });

    it('removes a rate, and shows why a rate couldn’t be saved', async () => {
      page();
      vi.mocked(api.delete).mockResolvedValue(undefined);
      vi.mocked(api.post).mockRejectedValue(new ApiError('Basic hourly rate can have at most 4 decimal places', 422));
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Remove the Carpenter (Form Work Only) rate from GU20260002 Mod 1' }));
      await waitFor(() => expect(api.delete).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates/301', { companyId: 7 }));

      await user.click(screen.getByRole('button', { name: 'Add a rate to GU20260002 Mod 1' }));
      const form = screen.getByRole('form', { name: 'Add rate to GU20260002 Mod 1' });
      await user.selectOptions(within(form).getByLabelText('Trade'), 'Laborer: Common or General');
      await user.type(within(form).getByLabelText('Basic hourly rate'), '11.45678');
      await user.click(within(form).getByRole('button', { name: 'Save rate' }));
      expect(await screen.findByText(/at most 4 decimal places/)).toBeTruthy();
    });

    describe('importing rates', () => {
      const good: RateImportPreview = {
        can_import: true, counts: { add: 1, update: 1, unchanged: 0 }, errors: [],
        rows: [
          { line: 2, classification_id: 42, classification_code: 'LAB', classification_name: 'Laborer: Common or General', action: 'add', error: null,
            basic_hourly_rate: '11.45', fringe_hourly_rate: '0.00', previous_basic_hourly_rate: null, previous_fringe_hourly_rate: null },
          { line: 3, classification_id: 41, classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)', action: 'update', error: null,
            basic_hourly_rate: '18.00', fringe_hourly_rate: '1.25', previous_basic_hourly_rate: '17.48', previous_fringe_hourly_rate: '1.25' },
        ],
      };
      const bad: RateImportPreview = {
        can_import: false, counts: { add: 0, update: 0, unchanged: 0 },
        errors: [{ line: 3, message: 'doesn’t match any classification: “Electrician”. Add it on the Classifications page first, or fix the spelling.' }],
        rows: [
          { line: 2, classification_id: 42, classification_code: 'LAB', classification_name: 'Laborer: Common or General', action: 'add', error: null,
            basic_hourly_rate: '11.45', fringe_hourly_rate: '0.00', previous_basic_hourly_rate: null, previous_fringe_hourly_rate: null },
          { line: 3, classification_id: null, classification_code: null, classification_name: 'Electrician', action: null,
            error: 'doesn’t match any classification: “Electrician”. Add it on the Classifications page first, or fix the spelling.',
            basic_hourly_rate: null, fringe_hourly_rate: null, previous_basic_hourly_rate: null, previous_fringe_hourly_rate: null },
        ],
      };

      async function openImport(user: ReturnType<typeof userEvent.setup>) {
        await user.click(await screen.findByRole('button', { name: 'Import rates for GU20260002 Mod 1' }));
        return screen.getByRole('group', { name: 'Import rates for GU20260002 Mod 1' });
      }

      it('checks the pasted rows first, then imports them all', async () => {
        page();
        vi.mocked(api.post).mockImplementation(async (_path: string, payload?: unknown) => (
          (payload as { commit?: boolean }).commit
            ? { import: good, committed: true, wage_determination: revision() }
            : { import: good, committed: false }
        ));
        const user = userEvent.setup();
        renderAt('/companies/7/certified-payroll/projects/21');

        const panel = await openImport(user);
        expect(within(panel).queryByRole('button', { name: /^Import \d/ })).toBeNull();
        const csv = 'classification,basic,fringe\nLAB,11.45,0.00\nCARP,18.00,1.25';
        await user.click(within(panel).getByLabelText('Rates to import for GU20260002 Mod 1'));
        await user.paste(csv);
        await user.click(within(panel).getByRole('button', { name: 'Check rates' }));

        expect(await within(panel).findByText('1 new, 1 changed, 0 unchanged.')).toBeTruthy();
        expect(within(panel).getByText('New')).toBeTruthy();
        expect(within(panel).getByText('Changed')).toBeTruthy();
        expect(within(panel).getByText('was $17.48')).toBeTruthy();
        expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates/import', { text: csv }, { companyId: 7 });

        await user.click(within(panel).getByRole('button', { name: 'Import 2 rates' }));
        await waitFor(() => expect(api.post).toHaveBeenCalledWith('/admin/certified_payroll/projects/21/wage_determinations/201/rates/import', { text: csv, commit: true }, { companyId: 7 }));
        await waitFor(() => expect(screen.queryByRole('group', { name: 'Import rates for GU20260002 Mod 1' })).toBeNull());
      });

      it('names each bad row, offers no import, and drops the check when the text changes', async () => {
        page();
        vi.mocked(api.post).mockResolvedValue({ import: bad, committed: false });
        const user = userEvent.setup();
        renderAt('/companies/7/certified-payroll/projects/21');

        const panel = await openImport(user);
        await user.click(within(panel).getByLabelText('Rates to import for GU20260002 Mod 1'));
        await user.paste('LAB,11.45\nElectrician,30');
        await user.click(within(panel).getByRole('button', { name: 'Check rates' }));

        expect(await within(panel).findByText('1 row needs a fix. Nothing will be saved until every row is good.')).toBeTruthy();
        expect(within(panel).getByText(/Line 3 doesn’t match any classification: “Electrician”/)).toBeTruthy();
        expect(within(panel).queryByRole('button', { name: /^Import/ })).toBeNull();

        await user.type(within(panel).getByLabelText('Rates to import for GU20260002 Mod 1'), '!');
        expect(within(panel).queryByRole('region', { name: 'What the import will do' })).toBeNull();
      });

      it('shows the rows when the server refuses the import, so nothing looks saved', async () => {
        page();
        vi.mocked(api.post).mockImplementation(async (_path: string, payload?: unknown) => {
          if ((payload as { commit?: boolean }).commit) {
            throw new ApiError('Some rows could not be imported. Nothing was changed.', 422, undefined, { error: 'Some rows could not be imported. Nothing was changed.', import: bad });
          }
          return { import: good, committed: false };
        });
        const user = userEvent.setup();
        renderAt('/companies/7/certified-payroll/projects/21');

        const panel = await openImport(user);
        await user.click(within(panel).getByLabelText('Rates to import for GU20260002 Mod 1'));
        await user.paste('LAB,11.45\nCARP,18.00,1.25');
        await user.click(within(panel).getByRole('button', { name: 'Check rates' }));
        await user.click(await within(panel).findByRole('button', { name: 'Import 2 rates' }));

        expect(await within(panel).findByText(/Nothing was changed/)).toBeTruthy();
        expect(within(panel).getByText(/Line 3 doesn’t match any classification/)).toBeTruthy();
        expect(within(panel).queryByRole('button', { name: /^Import \d/ })).toBeNull();
      });

      it('drops a check that finishes after the text was changed', async () => {
        page();
        let release: (value: unknown) => void = () => undefined;
        vi.mocked(api.post).mockImplementation(() => new Promise((resolve) => { release = resolve; }));
        const user = userEvent.setup();
        renderAt('/companies/7/certified-payroll/projects/21');

        const panel = await openImport(user);
        const box = within(panel).getByLabelText('Rates to import for GU20260002 Mod 1');
        await user.click(box);
        await user.paste('LAB,11.45');
        await user.click(within(panel).getByRole('button', { name: 'Check rates' }));
        await user.type(box, '0');
        release({ import: good, committed: false });

        await waitFor(() => expect((within(panel).getByRole('button', { name: 'Check rates' }) as HTMLButtonElement).disabled).toBe(false));
        expect(within(panel).queryByRole('region', { name: 'What the import will do' })).toBeNull();
        expect(within(panel).queryByRole('button', { name: /^Import \d/ })).toBeNull();
      });

      it('reads a chosen CSV file into the box', async () => {
        page();
        const user = userEvent.setup();
        renderAt('/companies/7/certified-payroll/projects/21');

        const panel = await openImport(user);
        await user.upload(within(panel).getByLabelText('Choose a CSV file of rates for GU20260002 Mod 1'),
          new File(['LAB,11.45\n'], 'rates.csv', { type: 'text/csv' }));
        await waitFor(() => expect((within(panel).getByLabelText('Rates to import for GU20260002 Mod 1') as HTMLTextAreaElement).value).toBe('LAB,11.45\n'));
      });
    });

    it('lets someone who can only read see the revisions, rates and PDF but change nothing', async () => {
      page({ can_manage: false, wage_determinations: [revision({ document: { filename: 'wd.pdf', byte_size: 100, sha256: 'a'.repeat(64), uploaded_at: null } })] },
        project({ regimes: [layer({ wage_determination_count: 1 })] }), false);
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByRole('heading', { name: 'GU20260002 Mod 1' })).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Download the PDF for GU20260002 Mod 1' })).toBeTruthy();
      for (const name of [/^Add a wage determination revision/, /^Edit /, /^Add a rate/, /^Import rates/, /^Remove the /]) {
        expect(screen.queryByRole('button', { name })).toBeNull();
      }
      expect(screen.queryByLabelText(/^(Upload|Replace) the PDF/)).toBeNull();
    });

    it('keeps an archived project’s determinations readable but not editable', async () => {
      page({}, project({ status: 'archived', archived_at: '2026-03-01T00:00:00Z', regimes: [layer({ wage_determination_count: 2 })] }));
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByRole('heading', { name: 'GU20260002 Mod 1' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Add a wage determination revision/ })).toBeNull();
      expect(screen.queryByRole('button', { name: /^Edit GU20260002/ })).toBeNull();
      expect(screen.queryByRole('button', { name: /^Add a rate/ })).toBeNull();
    });

    it('shows a load failure inside the card without hiding the rest of the page', async () => {
      vi.mocked(api.get).mockImplementation(async (endpoint: string) => {
        if (endpoint.includes('/wage_determinations')) throw new ApiError('The wage determinations could not be loaded right now.', 500);
        return { can_manage: true, options, project: project() };
      });
      renderAt('/companies/7/certified-payroll/projects/21');

      expect(await screen.findByText('The wage determinations could not be loaded right now.')).toBeTruthy();
      expect(screen.getByRole('heading', { name: 'Wage regimes' })).toBeTruthy();
    });
  });
});
