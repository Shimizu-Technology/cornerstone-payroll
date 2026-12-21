import { useId, useState, type FormEvent, type ReactElement } from 'react';
import { ExternalLink, Globe, Lock } from 'lucide-react';
import { Segmented } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { controlClassName, FIELD_LABEL } from '@/components/ui/field-styles';
import {
  siteHostFor, siteHostLabelProblem, PRESETS, websiteErrorCode, websiteErrorMessage,
} from '@/lib/website-admin';
import { websiteAdminApi, type WebsiteAdminPage, type WebsiteAdminSite, type WebsiteScope } from '@/services/website-admin';
import { safeHttpsUrl } from '@/website/site-data';
import type { WebsiteTemplateKey } from '@/website/types';

interface WebsiteAddressSectionProps {
  scope: WebsiteScope;
  site: WebsiteAdminSite | null;
  baseDomain: string | null;
  /** A publish is running, so the address can't change until it finishes. */
  building: boolean;
  readOnly: boolean;
  defaultTemplate: WebsiteTemplateKey;
  onSaved: (site: WebsiteAdminSite, pages: WebsiteAdminPage[] | null, message: string) => void;
}

/**
 * The site's platform address, <name>.sites.<platform domain>. It can be
 * chosen and changed until the site is first published; after that it's
 * permanent, because visitors' links and your own domain point at it.
 */
export function WebsiteAddressSection({ scope, site, baseDomain, building, readOnly, defaultTemplate, onSaved }: WebsiteAddressSectionProps): ReactElement {
  const inputId = useId();
  const [label, setLabel] = useState(site?.site_host_label ?? '');
  const [template, setTemplate] = useState<keyof typeof PRESETS>(site?.template_key ?? defaultTemplate);
  const [touched, setTouched] = useState(false);
  const [problem, setProblem] = useState<string>();
  const [busy, runSingle] = useSingleFlight();
  const trimmed = label.trim().toLowerCase();
  const labelProblem = siteHostLabelProblem(trimmed);
  const preview = siteHostFor(trimmed, baseDomain);
  const liveUrl = site?.default_host ? safeHttpsUrl(`https://${site.default_host}`) : null;
  const locked = Boolean(site?.site_host_label_locked);

  const submit = (event: FormEvent) => {
    event.preventDefault();
    setTouched(true);
    if (labelProblem || (site && trimmed === site.site_host_label)) return;
    void runSingle(async () => {
      setProblem(undefined);
      try {
        const result = await websiteAdminApi.saveSite(scope, site ? { site_host_label: trimmed } :
          template === 'training_and_tours'
            ? { site_host_label: trimmed, template_key: 'employer_business', branding: { layout_style: template } }
            : { site_host_label: trimmed, template_key: template });
        setLabel(result.site.site_host_label);
        setTouched(false);
        onSaved(result.site, site ? null : result.pages, site ? `Website address saved: ${result.site.default_host ?? result.site.site_host_label}.` : 'Website created with starter pages. Edit them in Pages & look.');
      } catch (error) {
        const code = websiteErrorCode(error);
        if (code === 'site_host_label_taken') setProblem('Another website already uses that name. Choose another. Nothing was saved.');
        else if (code === 'site_host_label_locked') setProblem('The site has been published, so its address can’t change anymore. Nothing was saved.');
        else setProblem(websiteErrorMessage(error, 'The address couldn’t be saved.'));
      }
    });
  };

  return (
    <section aria-labelledby={`${inputId}-title`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
      <h3 id={`${inputId}-title`} className="flex items-center gap-2 text-base font-bold text-neutral-950">
        <Globe aria-hidden="true" className="h-5 w-5" />Website address
      </h3>
      {site && (locked || building) ? (
        <div className="space-y-2">
          <p className="break-words text-base font-semibold text-neutral-950 [overflow-wrap:anywhere]" data-testid="website-locked-address">{site.default_host ?? site.site_host_label}</p>
          <p className="flex items-start gap-2 text-sm text-neutral-700">
            <Lock aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
            {locked
              ? 'This address is permanent because the site has been published. Visitors’ links and your own domain rely on it.'
              : 'The address can’t change while a publish is in progress. Try again when it finishes.'}
          </p>
          {liveUrl && site.status === 'published' && (
            <a href={liveUrl} target="_blank" rel="noopener noreferrer" className="inline-flex min-h-11 items-center gap-2 text-sm font-semibold text-primary-700 underline-offset-4 hover:underline">
              Open the live site<ExternalLink aria-hidden="true" className="h-4 w-4" /><span className="sr-only">(opens in a new tab)</span>
            </a>
          )}
        </div>
      ) : readOnly ? (
        site
          ? <p className="break-words font-semibold text-neutral-950 [overflow-wrap:anywhere]">{site.default_host ?? site.site_host_label}</p>
          : <Alert tone="info">The website hasn’t been set up yet. A company administrator can set it up.</Alert>
      ) : (
        <form noValidate onSubmit={submit} className="space-y-4">
          {!site && (
            <>
              <p className="text-sm text-neutral-700">Choose a template and a web address name to create your website. You can change both until you first publish.</p>
              <div className="[&_[role=radiogroup]]:flex-wrap">
                <Segmented<keyof typeof PRESETS>
                  label="Template"
                  value={template}
                  onChange={setTemplate}
                  options={(Object.keys(PRESETS) as (keyof typeof PRESETS)[]).map((key) => ({ value: key, label: PRESETS[key] }))}
                />
              </div>
            </>
          )}
          <div className="space-y-1.5">
            <label htmlFor={inputId} className={FIELD_LABEL}>Web address name</label>
            <div className="flex min-w-0 flex-col gap-1 sm:flex-row sm:items-center">
              <input
                id={inputId}
                value={label}
                maxLength={63}
                autoCapitalize="none"
                autoCorrect="off"
                spellCheck={false}
                aria-invalid={touched && labelProblem ? 'true' : 'false'}
                aria-describedby={`${inputId}-preview`}
                onChange={(event) => { setLabel(event.target.value.toLowerCase()); setProblem(undefined); }}
                onBlur={() => setTouched(true)}
                className={controlClassName('sm:max-w-56', { invalid: touched && Boolean(labelProblem) })}
              />
              <span className="break-all text-sm text-neutral-700">.sites.{baseDomain ?? '(platform address not set up yet)'}</span>
            </div>
            <p id={`${inputId}-preview`} className="break-words text-sm text-neutral-700 [overflow-wrap:anywhere]" aria-live="polite">
              {touched && labelProblem
                ? <span className="text-danger-700">{labelProblem}</span>
                : preview
                  ? <>Visitors will find your site at <span className="font-semibold text-neutral-950" data-testid="website-address-preview">{preview}</span></>
                  : 'Use lowercase letters, numbers and hyphens.'}
            </p>
          </div>
          {!baseDomain && <Alert tone="info">The platform’s website address isn’t set up yet, so the full address can’t be shown. You can still choose the name.</Alert>}
          <p className="text-sm text-neutral-600">After the first publish the address is permanent.</p>
          {problem && <Alert tone="error">{problem}</Alert>}
          <Button type="submit" variant={site ? 'outline' : 'primary'} loading={busy} disabled={Boolean(site && trimmed === site.site_host_label)}>
            {site ? 'Save address' : 'Create website'}
          </Button>
        </form>
      )}
    </section>
  );
}
