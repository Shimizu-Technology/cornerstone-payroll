import { describe, expect, it } from 'vitest';
import { getCompanySwitchRedirect } from './company-switching';

describe('getCompanySwitchRedirect', (): void => {
  it('keeps the reusable library in the selected client and drops the previous field id', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/payroll-fields', 12, '?field_id=88')).toMatchObject({ to: '/companies/12/payroll-fields' });
    expect(getCompanySwitchRedirect('/payroll-fields', 12)).toMatchObject({ to: '/companies/12/payroll-fields' });
  });
  it('keeps the operating profile open for the newly selected client', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/operating-profile', 12)).toMatchObject({ to: '/companies/12/operating-profile' });
  });

  it('keeps the close-out checklist open for the newly selected client', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/closeout-checklist', 12)).toEqual({
      notice: 'Switched clients. Showing the close-out checklist for the selected client.',
      to: '/companies/12/closeout-checklist',
    });
  });

  it('keeps Company package and its open tab for the newly selected client', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/package', 12)).toEqual({
      notice: 'Switched clients. Showing the package for the selected client.',
      to: '/companies/12/package',
    });
    expect(getCompanySwitchRedirect('/companies/7/package', 12, '?tab=change&from=modules')).toMatchObject({ to: '/companies/12/package?tab=change' });
  });

  it('moves a pay-run record back to the selected company queue', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/pay-runs/88/checks', 12)).toEqual({
      notice: 'Switched clients. Showing pay periods for the selected client.',
      to: '/companies/12/pay-runs',
    });
  });

  it('moves a pay period files page to the selected client, never to another client\'s period', (): void => {
    const expected = { notice: 'Switched clients. Showing pay period files for the selected client.', to: '/companies/12/payroll-submissions' };
    expect(getCompanySwitchRedirect('/companies/7/payroll-submissions/88', 12)).toEqual(expected);
    expect(getCompanySwitchRedirect('/companies/7/payroll-submissions', 12)).toEqual(expected);
    expect(getCompanySwitchRedirect('/settings/payroll-submissions/2026-12-14_2026-12-27', 12)).toEqual(expected);
  });

  it('moves the Form 500 page of a pay run to the selected company queue', (): void => {
    expect(getCompanySwitchRedirect('/pay-periods/88/form-500', 12)).toMatchObject({ to: '/companies/12/pay-runs' });
  });

  it('moves an employee record back to the selected company list', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/employees/55/pay-history', 12)).toEqual({
      notice: 'Switched clients. Showing employees for the selected client.',
      to: '/companies/12/employees',
    });
  });

  it('moves a legacy pay-run record to the selected company queue', (): void => {
    expect(getCompanySwitchRedirect('/pay-periods/88', 12)).toEqual({
      notice: 'Switched clients. Showing pay periods for the selected client.',
      to: '/companies/12/pay-runs',
    });
  });

  it('moves a legacy employee record to the selected company list', (): void => {
    expect(getCompanySwitchRedirect('/employees/55', 12)).toEqual({
      notice: 'Switched clients. Showing employees for the selected client.',
      to: '/companies/12/employees',
    });
  });

  it('falls back to legacy lists when no selected company id is available', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/pay-runs/88/checks')).toMatchObject({
      to: '/pay-periods',
    });
    expect(getCompanySwitchRedirect('/companies/7/employees/55/pay-history')).toMatchObject({
      to: '/employees',
    });
  });

  it('moves canonical employee creation to the selected company', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/employees/new', 12)).toEqual({
      notice: 'Switched clients. Starting a new employee for the selected client.',
      to: '/companies/12/employees/new',
    });
  });

  it('keeps the contact details page open for the newly selected client', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/employees/contact-details', 12, '?needs_contact_details=true')).toEqual({
      notice: 'Switched clients. Showing employee contact details for the selected client.',
      to: '/companies/12/employees/contact-details?needs_contact_details=true',
    });
    expect(getCompanySwitchRedirect('/contact-details', 12)).toEqual({
      notice: 'Switched clients. Showing employee contact details for the selected client.',
      to: '/companies/12/employees/contact-details',
    });
  });

  it('leaves legacy employee creation in place', (): void => {
    expect(getCompanySwitchRedirect('/employees/new', 12)).toBeNull();
  });

  it('preserves queue filters while switching companies', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/pay-runs', 12, '?status=draft&sort=pay_date&direction=asc')).toEqual({
      notice: 'Switched clients. Showing pay periods for the selected client.',
      to: '/companies/12/pay-runs?status=draft&sort=pay_date&direction=asc',
    });
  });

  it('drops detail-page query state while switching companies', (): void => {
    expect(getCompanySwitchRedirect('/companies/7/pay-runs/88/overview', 12, '?return_to=%2Fcompanies%2F7%2Fpay-runs%3Fstatus%3Ddraft')).toEqual({
      notice: 'Switched clients. Showing pay periods for the selected client.',
      to: '/companies/12/pay-runs',
    });
  });

  it('leaves company-independent pages in place', (): void => {
    expect(getCompanySwitchRedirect('/reports', 12)).toBeNull();
  });
});
