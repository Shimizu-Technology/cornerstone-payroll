import type { OrganizationAddonKey, PlatformCatalog } from '@/services/platform-entitlements';

export const ORGANIZATION_ADDON_KEYS: OrganizationAddonKey[] = ['org.firm_ops', 'org.tax_practice', 'org.website'];

/** What PlatformModuleCatalog.with_implied adds: Website comes with Firm Operations or Tax Practice. */
const BUILT_IN_IMPLIES: Record<string, string[]> = { 'org.firm_ops': ['org.website'], 'org.tax_practice': ['org.website'] };

/** The enabled modules that bring this one along with them, catalog first. */
export function impliedBy(moduleKey: string, enabledKeys: string[], catalog: PlatformCatalog | null): string[] {
  return enabledKeys.filter((enabled) => {
    const implies = catalog?.modules.modules.find((item) => item.key === enabled)?.implies ?? BUILT_IN_IMPLIES[enabled] ?? [];
    return enabled !== moduleKey && implies.includes(moduleKey);
  });
}
