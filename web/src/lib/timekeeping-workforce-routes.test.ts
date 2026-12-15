/** @vitest-environment node */
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';

const srcDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const app = readFileSync(path.join(srcDir, 'App.tsx'), 'utf8');

function routeLine(routePath: string): string {
  const line = app.split('\n').find((candidate) => candidate.includes(`<Route path="${routePath}"`));
  if (!line) throw new Error(`No route for ${routePath}`);
  return line;
}

// A delegated accountant has the capability on the selected company, not the
// firm-wide one. Every timekeeping staff route (and the sidebar entry that
// links to it) must check the selected company's capability, or the page the
// sidebar shows redirects the accountant away.
describe('timekeeping workforce staff routes', () => {
  it.each([
    'timekeeping-review',
    'timekeeping-workforce-exports',
    'timekeeping-activity-history',
  ])('%s checks the selected company capability', (routePath) => {
    const line = routeLine(routePath);
    expect(line).toContain('<CompanyTimeRoute ');
    expect(line).toContain('capability="manage_client_configuration"');
    const gate = app.slice(app.indexOf('function CompanyTimeRoute'), app.indexOf('interface HistoricalPayrollRouteProps'));
    expect(gate).toContain('<StaffOnlyRoute>');
    expect(gate).toContain('<CapabilityRoute capability={capability} clientCapability={capability}>');
    expect(gate).toContain("user?.client_access_level !== 'manager'");
    expect(gate).toContain('!activeCompany?.manage_client_timekeeping');
    expect(gate).toContain('activeCompany.id !== activeCompanyId');
  });

  it.each([
    'timekeeping-practice-choices',
    'timekeeping-work-details',
    'timekeeping-staff-time-history',
  ])('%s stays in the firm workspace', (routePath) => {
    expect(routeLine(routePath)).toContain('<StaffOnlyRoute>');
    expect(routeLine(routePath)).not.toContain('<CompanyTimeRoute');
  });

  it('timekeeping-clock-rules is staff-only and checks the selected company capability (p3.02)', () => {
    const line = routeLine('timekeeping-clock-rules');
    expect(line).toContain('<StaffOnlyRoute>');
    expect(line).toContain('<CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration">');
  });
});
