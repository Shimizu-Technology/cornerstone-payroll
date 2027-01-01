import type { ComponentType } from 'react';
import type { OrganizationPanelProps } from './access';
import { FIRM_CHECKLISTS_TAB, FIRM_CLIENT_CONTACT_TAB, FIRM_DEFAULTS_TAB } from '@/lib/routes';
import { ChecklistDefaultsPanel } from './ChecklistDefaultsPanel';
import { FirmDefaultsPanel } from './FirmDefaultsPanel';
import { OrganizationPackagePanel } from './OrganizationPackagePanel';
import { OrganizationSwitchesPanel } from './OrganizationSwitchesPanel';
import { SupportContactPanel } from './SupportContactPanel';

/** The firm's plan, limits and managed clients. Mostly for reading, so it comes last. */
export const ORGANIZATION_PLAN_TAB = 'package';

export interface OrganizationTab {
  /** The ?tab= value; the first tab is the default and leaves it out of the URL. */
  id: string;
  label: string;
  Panel: ComponentType<OrganizationPanelProps>;
}

/**
 * The tabs on Firm plan & defaults: what firm admins change first, what only
 * support changes last. Each area adds
 * its own entry here with a panel in this folder; the page shell, URL state
 * and access rules stay as they are.
 */
export const ORGANIZATION_TABS: OrganizationTab[] = [
  { id: FIRM_DEFAULTS_TAB, label: 'Firm defaults', Panel: FirmDefaultsPanel },
  { id: FIRM_CHECKLISTS_TAB, label: 'Payday checklist (all clients)', Panel: ChecklistDefaultsPanel },
  { id: FIRM_CLIENT_CONTACT_TAB, label: 'Who clients call', Panel: SupportContactPanel },
  { id: 'switches', label: 'Firm features', Panel: OrganizationSwitchesPanel },
  { id: ORGANIZATION_PLAN_TAB, label: 'Your plan', Panel: OrganizationPackagePanel },
];

export function organizationTab(value: string | null): OrganizationTab {
  return ORGANIZATION_TABS.find((tab) => tab.id === value) ?? ORGANIZATION_TABS[0];
}
