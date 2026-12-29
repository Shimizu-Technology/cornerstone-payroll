import type { ComponentType } from 'react';
import type { OrganizationPanelProps } from './access';
import { FIRM_CHECKLISTS_TAB, FIRM_CLIENT_CONTACT_TAB, FIRM_DEFAULTS_TAB } from '@/lib/routes';
import { ChecklistDefaultsPanel } from './ChecklistDefaultsPanel';
import { FirmDefaultsPanel } from './FirmDefaultsPanel';
import { OrganizationPackagePanel } from './OrganizationPackagePanel';
import { OrganizationSwitchesPanel } from './OrganizationSwitchesPanel';
import { SupportContactPanel } from './SupportContactPanel';

export interface OrganizationTab {
  /** The ?tab= value; the first tab is the default and leaves it out of the URL. */
  id: string;
  label: string;
  Panel: ComponentType<OrganizationPanelProps>;
}

/**
 * The tabs on Organization Package & Firm Defaults, in order. Each area adds
 * its own entry here with a panel in this folder; the page shell, URL state
 * and access rules stay as they are.
 */
export const ORGANIZATION_TABS: OrganizationTab[] = [
  { id: 'package', label: 'Organization package', Panel: OrganizationPackagePanel },
  { id: 'switches', label: 'Organization switches', Panel: OrganizationSwitchesPanel },
  { id: FIRM_DEFAULTS_TAB, label: 'Firm defaults', Panel: FirmDefaultsPanel },
  { id: FIRM_CHECKLISTS_TAB, label: 'Payday checklist (all clients)', Panel: ChecklistDefaultsPanel },
  { id: FIRM_CLIENT_CONTACT_TAB, label: 'Who clients call', Panel: SupportContactPanel },
];

export function organizationTab(value: string | null): OrganizationTab {
  return ORGANIZATION_TABS.find((tab) => tab.id === value) ?? ORGANIZATION_TABS[0];
}
