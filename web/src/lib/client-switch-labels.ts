// Shared by the sidebar client switcher and the ⌘K client picker (which the phone
// header opens), so both name and offer clients the same way.

interface SwitchableClient {
  id: number;
  name: string;
  test_workspace?: boolean;
  payroll_environment?: string;
  migration_rehearsal_status?: string | null;
}

/** The clients a switcher offers: the active organization's, or every client when none is chosen. */
export function organizationClients<T extends { organization_id?: number | null }>(
  companies: readonly T[],
  activeOrganizationId: number | null | undefined,
): T[] {
  return companies.filter((company) => !activeOrganizationId || company.organization_id === activeOrganizationId);
}

export function isTestWorkspace(company: Pick<SwitchableClient, 'test_workspace' | 'payroll_environment'>): boolean {
  return company.test_workspace ?? company.payroll_environment === 'migration_rehearsal';
}

/** A test workspace that isn't ready yet can't be opened. */
export function isUnreadyTestWorkspace(company: Omit<SwitchableClient, 'id' | 'name'>): boolean {
  return isTestWorkspace(company) && company.migration_rehearsal_status !== 'ready';
}

/**
 * Labels that tell similar client records apart without changing the employer name
 * printed on reports, checks, or earnings statements: duplicate names get their client number.
 */
export function clientLabels(companies: readonly Pick<SwitchableClient, 'name'>[]): {
  hasDuplicateName: (company: Pick<SwitchableClient, 'name'>) => boolean;
  clientLabel: (company: Pick<SwitchableClient, 'id' | 'name'>) => string;
} {
  const normalizedName = (name: string): string => name.toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
  const nameCounts = new Map<string, number>();
  companies.forEach((company) => {
    const name = normalizedName(company.name);
    nameCounts.set(name, (nameCounts.get(name) || 0) + 1);
  });
  const hasDuplicateName = (company: Pick<SwitchableClient, 'name'>): boolean =>
    (nameCounts.get(normalizedName(company.name)) || 0) > 1;
  const clientLabel = (company: Pick<SwitchableClient, 'id' | 'name'>): string =>
    hasDuplicateName(company) ? `${company.name} · Client #${company.id}` : company.name;
  return { hasDuplicateName, clientLabel };
}
