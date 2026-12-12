import type { ReactElement } from 'react';
import { PublicWebsite } from '@/website/PublicWebsite';
import { readEmbeddedSiteData } from '@/website/site-data';
import type { WebsiteSiteData } from '@/website/types';

/** Without a firm's published site data, the intake forms show under a plain, unindexed header. */
const STANDALONE_SITE: WebsiteSiteData = {
  site: {
    site_host_label: 'intake',
    template_key: 'accounting_tax_firm',
    branding: { display_name: 'Tax intake' },
    seo_metadata: { title_template: '%s', robots_index: false },
  },
  pages: [],
};

/**
 * /intake, /intake/personal (also ?mode=kiosk) and /intake/business at a
 * site's root (#991), outside the signed-in app: no Clerk, no Payroll
 * session, no analytics, and no API call until the visitor sends a form. A
 * published static bundle embeds the firm's site data, so the forms carry
 * its name, colors, and contact details.
 */
export function PublicTaxIntake(): ReactElement {
  const embedded = readEmbeddedSiteData();
  return embedded ? <PublicWebsite data={embedded} basePath="" /> : <PublicWebsite data={STANDALONE_SITE} basePath="" officeName="the tax office" />;
}
