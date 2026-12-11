import type { ReactElement } from 'react';
import { useParams } from 'react-router';
import { DEMO_SITES } from '@/website/demo-sites';
import { PublicWebsite } from '@/website/PublicWebsite';
import { isTemplateKey, readEmbeddedSiteData } from '@/website/site-data';

export const WEBSITE_PREVIEW_ROOT = '/website-preview';

/**
 * The curated public Website templates (#988) outside the signed-in app: no
 * Clerk, no Payroll session, no analytics. A published static bundle embeds
 * its own site data; otherwise the template's synthetic sample content shows.
 */
export function PublicWebsitePreview(): ReactElement {
  const { templateKey } = useParams();
  const basePath = `${WEBSITE_PREVIEW_ROOT}/${templateKey ?? ''}`;
  const embedded = readEmbeddedSiteData();
  const data = embedded?.site.template_key === templateKey ? embedded : isTemplateKey(templateKey) ? DEMO_SITES[templateKey] : null;

  if (!data) {
    return (
      <main className="mx-auto max-w-xl px-4 py-20 text-center">
        <h1 className="text-2xl font-semibold text-slate-900">No website template here</h1>
        <p className="mt-3 text-slate-700">Choose the Accounting & Tax Firm or Small Business Employer template.</p>
      </main>
    );
  }
  return <PublicWebsite data={data} basePath={basePath} />;
}
