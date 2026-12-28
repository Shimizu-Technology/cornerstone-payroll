/**
 * Whether the server would take an invite for this client: one in the
 * admin's own firm, and not a test workspace other than a sandbox copy (a
 * demo reports test_workspace false). Mirrors users#create_client_invite and
 * the practice-copy rule it shares with Users & access.
 */
export function clientInviteAllowed(
  company: { organization_id?: number | null; test_workspace?: boolean; test_workspace_purpose?: string | null } | null | undefined,
  userOrganizationId: number | null | undefined,
): boolean {
  if (!company || userOrganizationId == null || company.organization_id !== userOrganizationId) return false;
  return !company.test_workspace || company.test_workspace_purpose === 'sandbox';
}
