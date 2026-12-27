import { describe, expect, it } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import { canWriteClientEmployeeProfile, canWriteCompany, isBillingClient } from './company-write-access';
const live = { id: 1, payroll_environment: 'live' } as CompanyListItem;
const sandbox = { ...live, payroll_environment: 'migration_rehearsal', test_workspace: true, test_workspace_purpose: 'sandbox' } as CompanyListItem;
describe('effective company write access', () => {
  it('preserves ordinary client behavior while requiring explicit workspace permission', () => {
    expect(canWriteCompany(live)).toBe(true);
    expect(canWriteCompany(sandbox)).toBe(false);
    expect(canWriteCompany({ ...sandbox, workspace_can_write: false })).toBe(false);
    expect(canWriteCompany({ ...sandbox, workspace_can_write: true })).toBe(true);
  });
  it.each(['test_workspace_expired', 'test_workspace_read_only', 'test_workspace_archived_at', 'test_workspace_sealed_at'])('does not treat %s as writable', key => {
    expect(canWriteCompany({ ...sandbox, workspace_can_write: true, [key]: key.endsWith('_at') ? '2026-10-14T00:00:00Z' : true })).toBe(false);
    expect(canWriteCompany({ ...live, [key]: key.endsWith('_at') ? '2026-10-14T00:00:00Z' : true })).toBe(false);
  });
  it('keeps an explicit backup read-only when optional workspace metadata is absent', () => {
    expect(canWriteCompany({ id: 1, test_workspace_purpose: 'backup_snapshot' } as CompanyListItem)).toBe(false);
  });
});

describe('capability-specific workspace writes', () => {
  it('allows only client profile editing for the server-scoped practice portal', () => {
    const practice = { ...sandbox, practice_portal: true, workspace_can_write: false };
    expect(canWriteClientEmployeeProfile(practice)).toBe(true);
    expect(canWriteCompany(practice)).toBe(false);
    expect(canWriteCompany(practice, 'manage_client_configuration')).toBe(false);
    expect(canWriteClientEmployeeProfile({ ...practice, active: false })).toBe(false);
    expect(canWriteClientEmployeeProfile({ ...practice, practice_portal: false })).toBe(false);
    // A login that can only look never edits, on a practice copy or a live company.
    expect(canWriteClientEmployeeProfile({ ...practice, client_view_only: true })).toBe(false);
    expect(canWriteClientEmployeeProfile({ ...live, client_view_only: true })).toBe(false);
    expect(canWriteClientEmployeeProfile({ ...live, client_view_only: false })).toBe(true);
  });
  it('does not turn payroll operator permission into configuration administration', () => {
    const operator = { ...sandbox, workspace_can_write: true, workspace_write_permissions: { payroll_operations: true, manage_client_configuration: false, manage_payroll_fields: true } };
    expect(canWriteCompany(operator)).toBe(true);
    expect(canWriteCompany(operator, 'manage_client_configuration')).toBe(false);
    expect(canWriteCompany(operator, 'manage_payroll_fields')).toBe(true);
    expect(canWriteCompany({ ...operator, workspace_write_permissions: { ...operator.workspace_write_permissions, manage_client_configuration: true } }, 'manage_client_configuration')).toBe(true);
  });
  it('fails closed for missing non-payroll permissions in known workspaces while preserving ordinary compatibility', () => {
    expect(canWriteCompany({ ...sandbox, workspace_can_write: true }, 'manage_client_configuration')).toBe(false);
    expect(canWriteCompany(live, 'manage_client_configuration')).toBe(true);
  });
});

describe('billing client choices', () => {
  // A demo company serializes with the live shape; only the server list tells finance it can't be billed.
  const demo = { id: 3, payroll_environment: 'live', test_workspace: false } as CompanyListItem;
  it('uses the server list of billable clients when present', () => {
    expect(isBillingClient(live, [ 1 ])).toBe(true);
    expect(isBillingClient(demo, [ 1 ])).toBe(false);
    expect(isBillingClient({ ...sandbox, id: 2 }, [ 1 ])).toBe(false);
  });
  it('falls back to the workspace flag without a server list', () => {
    expect(isBillingClient(live, null)).toBe(true);
    expect(isBillingClient(sandbox, undefined)).toBe(false);
    expect(isBillingClient(null, [ 1 ])).toBe(false);
  });
});
