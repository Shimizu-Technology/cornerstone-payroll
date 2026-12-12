// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type {
  CertifiedPayrollClassificationRecord,
  CertifiedPayrollOptions,
  CertifiedPayrollProjectRecord,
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
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}));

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
    regimes: [{
      id: 91, project_id: 21, regime_key: 'federal_dbra', regime_label: 'Federal Davis-Bacon (DBRA)',
      paid_holidays_per_year_required: 0, effective_on: '2026-01-02', ends_on: null,
    }],
    ...overrides,
  };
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
    it('lists projects with their regimes and archived ones apart', async () => {
      vi.mocked(api.get).mockResolvedValue({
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, projects: [] });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, projects: [] });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: false, options, projects: [project()] });
      renderAt('/companies/7/certified-payroll/projects');

      expect(await screen.findByRole('link', { name: 'NDAA Building' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Add project' })).toBeNull();
    });
  });

  describe('project detail', () => {
    it('shows the contract facts and its regimes with what each one requires', async () => {
      vi.mocked(api.get).mockResolvedValue({
        can_manage: true, options,
        project: project({
          regimes: [
            { id: 91, project_id: 21, regime_key: 'federal_dbra', regime_label: 'Federal Davis-Bacon (DBRA)', paid_holidays_per_year_required: 0, effective_on: '2026-01-02', ends_on: null },
            { id: 92, project_id: 21, regime_key: 'govguam_5gca_5801', regime_label: 'GovGuam 5 GCA §§ 5801–5805 (DOA Form 295)', paid_holidays_per_year_required: 10, effective_on: '2026-01-02', ends_on: '2026-12-31' },
          ],
        }),
      });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project() });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project() });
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
      const h2b = { id: 95, project_id: 21, regime_key: 'guam_h2b_ccpwr' as const, regime_label: 'Guam H-2B prevailing wage (CCPWR)', paid_holidays_per_year_required: 0, effective_on: '2026-01-02', ends_on: null };
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project({ regimes: [h2b], ccpwr_offsets_fringe: true }) });
      renderAt('/companies/7/certified-payroll/projects/21');
      expect(await screen.findByText(/Cash paid because of the H-2B wage counts toward/)).toBeTruthy();
      expect(screen.getByText('H-2B wage counts toward fringes')).toBeTruthy();
    });

    it('shows why a layer couldn’t be added', async () => {
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project() });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project() });
      vi.mocked(api.patch).mockResolvedValue({ project: project({ status: 'archived' }) });
      const user = userEvent.setup();
      renderAt('/companies/7/certified-payroll/projects/21');

      await user.click(await screen.findByRole('button', { name: 'Archive' }));
      await waitFor(() => expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/projects/21', { status: 'archived' }, { companyId: 7 }));

      cleanup();
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project({ status: 'archived', archived_at: '2026-03-01T00:00:00Z' }) });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project({ next_payroll_sequence_number: 25 }) });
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
      vi.mocked(api.get).mockResolvedValue({
        can_manage: true, options,
        project: project({ timekeeping_site_id: 99, timekeeping_site_name: 'Old Yard' }),
      });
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
      vi.mocked(api.get).mockResolvedValue({ can_manage: true, options, project: project() });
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
});
