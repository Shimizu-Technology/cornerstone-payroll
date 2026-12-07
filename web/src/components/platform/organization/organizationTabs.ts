import type { ComponentType } from 'react';
import type { OrganizationPanelProps } from './access';
import { OrganizationPackagePanel } from './OrganizationPackagePanel';
import { OrganizationSwitchesPanel } from './OrganizationSwitchesPanel';

export interface OrganizationTab {
  /** The ?tab= value; the first tab is the default and leaves it out of the URL. */
  id: string;
  label: string;
  Panel: ComponentType<OrganizationPanelProps>;
}

/**
 * The tabs on Organization Package & Firm Defaults, in order. Firm Defaults
 * and Close-Out Checklists (p1.15) add their own entry here with a panel in
 * this folder; the page shell, URL state and access rules stay as they are.
 */
export const ORGANIZATION_TABS: OrganizationTab[] = [
  { id: 'package', label: 'Organization package', Panel: OrganizationPackagePanel },
  { id: 'switches', label: 'Organization switches', Panel: OrganizationSwitchesPanel },
];

export function organizationTab(value: string | null): OrganizationTab {
  return ORGANIZATION_TABS.find((tab) => tab.id === value) ?? ORGANIZATION_TABS[0];
}
