// Who may do what on Organization Package & Firm Defaults. The API decides
// every write; this only keeps the screen honest about what will work.

export type OrganizationRole = 'super_admin' | 'org_admin' | 'admin' | 'other';

/** Why organization-wide changes are unavailable right now, whatever the role. */
export type OrganizationLock =
  | { kind: 'view_as' }
  /** A demo or practice client is selected; liveCompany is one to switch to, when there is one. */
  | { kind: 'contained'; companyName: string; liveCompany: { id: number; name: string } | null };

export interface OrganizationAccess {
  organizationId: number;
  organizationName: string;
  role: OrganizationRole;
  /** Signed-in user, so saved drafts never carry over to another login. */
  userId: number;
  lock: OrganizationLock | null;
  /** Platform admins: organization add-ons, limits, seasonal seats and enforcement. */
  canEditPackage: boolean;
  /** Organization admins and platform admins can read the switches. */
  canReadSwitches: boolean;
  /** ...and turn them on and off, unless something locks organization changes. */
  canManageSwitches: boolean;
  /** Firm configuration and close-out checklist defaults: organization admins and platform admins read them... */
  canReadFirmDefaults: boolean;
  /** ...and change them, unless something locks organization changes. */
  canManageFirmDefaults: boolean;
  /** Who clients call: the firm's own owner or organization admin, for their own firm only... */
  canReadSupportContact: boolean;
  /** ...and change it, unless something locks organization changes. */
  canManageSupportContact: boolean;
}

export interface OrganizationPanelProps {
  access: OrganizationAccess;
}

export function organizationAccess({
  organizationId, organizationName, role, userId, lock, ownOrganization = false,
}: Pick<OrganizationAccess, 'organizationId' | 'organizationName' | 'role' | 'userId' | 'lock'> & {
  /** The selected organization is the signed-in user's own (platform admins can select others). */
  ownOrganization?: boolean;
}): OrganizationAccess {
  const switchRole = role === 'super_admin' || role === 'org_admin';
  // manage_organization: owners (the legacy admin role) and organization admins, own firm only.
  const contactRole = ownOrganization && role !== 'other' && lock?.kind !== 'view_as';
  return {
    organizationId, organizationName, role, userId, lock,
    canEditPackage: role === 'super_admin' && !lock,
    // A support view is refused by the switches API, so don't ask it.
    canReadSwitches: switchRole && lock?.kind !== 'view_as',
    canManageSwitches: switchRole && !lock,
    // The same people as the switches (manage_organization_modules); support views are refused.
    canReadFirmDefaults: switchRole && lock?.kind !== 'view_as',
    canManageFirmDefaults: switchRole && !lock,
    canReadSupportContact: contactRole,
    canManageSupportContact: contactRole && !lock,
  };
}
