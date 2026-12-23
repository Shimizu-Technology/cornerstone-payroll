import { useEffect, type ReactElement } from 'react';
import { Link, useParams } from 'react-router';
import { DEMO_SITES } from '@/website/demo-sites';
import { MediaContext } from '@/website/media';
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

  if (!data) return <UnknownTemplate />;
  return <MediaContext.Provider value={data.media ?? []}><PublicWebsite data={data} basePath={basePath} /></MediaContext.Provider>;
}

const TEMPLATE_CHOICES: Array<[string, string]> = [
  ['accounting_tax_firm', 'Accounting & Tax Firm'],
  ['employer_business', 'Small Business Employer'],
];

function UnknownTemplate(): ReactElement {
  useEffect(() => {
    document.title = 'Website template preview';
  }, []);
  return (
    <main className="mx-auto max-w-xl px-4 py-20 text-center">
      <h1 className="text-2xl font-semibold text-slate-900">No website template here</h1>
      <p className="mt-3 text-slate-700">Choose one of the website templates:</p>
      <ul className="mt-6 flex flex-col items-center gap-3 sm:flex-row sm:justify-center">
        {TEMPLATE_CHOICES.map(([key, label]) => (
          <li key={key}>
            <Link to={`${WEBSITE_PREVIEW_ROOT}/${key}`} className="inline-flex min-h-11 items-center rounded-lg border border-slate-300 px-5 font-semibold text-slate-900 hover:bg-slate-50">
              {label}
            </Link>
          </li>
        ))}
      </ul>
    </main>
  );
}
