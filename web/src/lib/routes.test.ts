import { describe, expect, it } from 'vitest';
import {
  aireAccountConnectionPath,
  checkPrintingSetupPath,
  correctionRunPath,
  employeeEditPath,
  retirementSetupPath,
  employeePath,
  employeesPath,
  importedPayRunPath,
  newEmployeePath,
  payrollItemPath,
  payrollGoLivePath,
  payRunPath,
  payRunsPath,
  safeCheckPrintingReturnPath,
  safeInternalReturnPath,
} from './routes';

describe('canonical payroll routes', (): void => {
  it('preserves personal connection context and rejects external return routes', (): void => {
    expect(aireAccountConnectionPath(4, '/companies/7/pay-runs/67/work'))
      .toBe('/app/aire-account-connection?source_id=4&return_to=%2Fcompanies%2F7%2Fpay-runs%2F67%2Fwork');
    expect(aireAccountConnectionPath(4, 'https://evil.example/'))
      .toBe('/app/aire-account-connection?source_id=4&return_to=%2Fapp');
    expect(aireAccountConnectionPath(-1)).toBe('/app/aire-account-connection');
    expect(aireAccountConnectionPath(4, '/companies/7/?q=' + '&'.repeat(1200)))
      .toBe('/app/aire-account-connection?source_id=4');
  });

  it('opens the correct retirement year and section with a bounded return link', () => {
    expect(retirementSetupPath(7, 30, 2027, 'retirement-year-evidence', { returnTo: '/companies/7/pay-runs/12/work' }))
      .toBe('/companies/7/employees/30/pay-setup?return_to=%2Fcompanies%2F7%2Fpay-runs%2F12%2Fwork&retirement_year=2027#retirement-year-evidence');
    expect(retirementSetupPath(7, 30, Number.NaN, 'retirement-plan')).toBe('/companies/7/employees/30/pay-setup#retirement-plan');
    expect(retirementSetupPath(7, 30, 2027, 'retirement-plan', { returnTo: `/${'x'.repeat(2050)}` }).length).toBeLessThanOrEqual(2048);
  });
  it('builds company-scoped list and record routes', (): void => {
    expect(employeesPath(12, '?status=active')).toBe('/companies/12/employees?status=active');
    expect(employeesPath(12, 'status=active')).toBe('/companies/12/employees?status=active');
    expect(newEmployeePath(12)).toBe('/companies/12/employees/new');
    expect(employeePath(12, 44, 'pay-history')).toBe('/companies/12/employees/44/pay-history');
    expect(employeeEditPath(12, 44)).toBe('/companies/12/employees/44/edit');
    expect(payRunsPath(12, '?status=draft')).toBe('/companies/12/pay-runs?status=draft');
    expect(payRunsPath(12, 'status=draft')).toBe('/companies/12/pay-runs?status=draft');
    expect(payRunPath(12, 91, 'checks')).toBe('/companies/12/pay-runs/91/checks');
    expect(importedPayRunPath(12, 55)).toBe('/companies/12/pay-runs/imported/55');
    expect(payrollItemPath(12, 91, 305)).toBe('/companies/12/pay-runs/91/payroll-items/305');
    expect(payrollGoLivePath(12)).toBe('/companies/12/payroll-go-live');
  });

  it('encodes an explicit return destination without losing its query', (): void => {
    expect(payRunPath(12, 91, 'overview', {
      returnTo: '/companies/12/pay-runs?status=draft&year=2026',
    })).toBe('/companies/12/pay-runs/91/overview?return_to=%2Fcompanies%2F12%2Fpay-runs%3Fstatus%3Ddraft%26year%3D2026');
    expect(importedPayRunPath(12, 55, {
      returnTo: '/companies/12/pay-runs?source=quickbooks&year=2024',
    })).toBe('/companies/12/pay-runs/imported/55?return_to=%2Fcompanies%2F12%2Fpay-runs%3Fsource%3Dquickbooks%26year%3D2024');
  });

  it('preserves filtered list context across canonical and legacy correction links', (): void => {
    const returnTo = '/companies/12/pay-runs?status=committed&year=2026';

    expect(correctionRunPath(12, 91, { returnTo })).toBe(
      `/companies/12/pay-runs/91/work?return_to=${encodeURIComponent(returnTo)}`,
    );
    expect(correctionRunPath(undefined, 91, { returnTo })).toBe(
      `/pay-periods/91?return_to=${encodeURIComponent(returnTo)}`,
    );
  });

  it('bounds circular record navigation instead of nesting return destinations forever', (): void => {
    let path = '/companies/12/pay-runs?status=draft&year=2026';
    let longestPath = path.length;

    for (let index = 0; index < 20; index += 1) {
      path = payRunPath(12, 91, 'overview', { returnTo: path });
      longestPath = Math.max(longestPath, path.length);
      path = payrollItemPath(12, 91, 305, { returnTo: path });
      longestPath = Math.max(longestPath, path.length);
    }

    expect(longestPath).toBeLessThanOrEqual(2048);
  });

  it('measures the final encoded route when bounding return context', (): void => {
    const reservedCharacters = '?&='.repeat(400);

    expect(newEmployeePath(12, {
      returnTo: `/companies/12/employees?search=${reservedCharacters}`,
    })).toBe('/companies/12/employees/new');
  });
});

describe('safeInternalReturnPath', (): void => {
  const fallback = '/companies/12/pay-runs';

  it('accepts internal paths and preserves search and hash context', (): void => {
    expect(safeInternalReturnPath('/companies/12/pay-runs?status=draft#queue', fallback))
      .toBe('/companies/12/pay-runs?status=draft#queue');
  });

  it.each([
    ['https://example.com/payroll'],
    ['//example.com/payroll'],
    ['/\\example.com/payroll'],
    ['/\\evil.com'],
    ['/..//evil.com'],
    ['/.//evil.com'],
    ['/a/../..//evil.com/payroll'],
    ['/./%2F/evil.com'],
    ['/%2F%2Fevil.com'],
    ['/%5Cevil.com'],
    ['pay-periods'],
    [null],
  ])('rejects unsafe or invalid return destinations: %s', (value): void => {
    expect(safeInternalReturnPath(value, fallback)).toBe(fallback);
  });

  it('rejects an excessively nested return destination', (): void => {
    expect(safeInternalReturnPath(`/companies/12/pay-runs?return_to=${'a'.repeat(2048)}`, fallback))
      .toBe(fallback);
  });
});

describe('checkPrintingSetupPath and safeCheckPrintingReturnPath', (): void => {
  it('carries a safe way back to the page that opened it', (): void => {
    expect(checkPrintingSetupPath('/companies/7/pay-runs/9?tab=checks')).toBe(`/check-settings?return_to=${encodeURIComponent('/companies/7/pay-runs/9?tab=checks')}`);
    expect(safeCheckPrintingReturnPath('/companies/7/pay-runs/9?tab=checks')).toBe('/companies/7/pay-runs/9?tab=checks');
    expect(safeCheckPrintingReturnPath('/check-settings-other')).toBe('/check-settings-other');
  });

  it.each([undefined, '', 'https://evil.example', '//evil.example', '/\\evil.example', '/check-settings', '/check-settings/', '/check-settings?return_to=%2F', '/check-settings#top', '/check-settings/sub'])('drops a missing, unsafe or self return path (%s)', (returnTo): void => {
    expect(checkPrintingSetupPath(returnTo)).toBe('/check-settings');
    expect(safeCheckPrintingReturnPath(returnTo)).toBe('');
  });
});
