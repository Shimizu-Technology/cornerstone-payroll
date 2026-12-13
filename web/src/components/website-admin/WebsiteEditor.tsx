import { useEffect, useId, useMemo, useState, type ReactElement } from 'react';
import { useSearchParams } from 'react-router';
import { RotateCcw, Save } from 'lucide-react';
import { Segmented, TaxDialog } from '@/components/tax/TaxFormParts';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { readSessionDraft, writeSessionDraft } from '@/lib/session-draft';
import { cleanSections, httpsUrlProblem, sectionProblems } from '@/lib/website-sections';
import {
  compact, editorStateFrom, isHexColor, PAGE_KEYS, PAGE_LABELS, previewData, primaryColorFeedback, sameJson, TEMPLATE_COLOR_DEFAULTS, TEMPLATE_LABELS,
  usableDraft, websiteDraftKey, websiteDraftStamp, websiteErrorMessage, type WebsiteDraft, type WebsiteEditorPage, type WebsiteEditorState,
} from '@/lib/website-admin';
import { websiteAdminApi, type WebsiteAdminPage, type WebsiteAdminSite, type WebsiteScope } from '@/services/website-admin';
import { contrastRatio } from '@/website/site-data';
import type { WebsiteBranding, WebsitePageKey, WebsiteSeoMetadata, WebsiteTemplateKey } from '@/website/types';
import { SectionListEditor } from './SectionEditor';
import { WebsitePreview, type PreviewWidth } from './WebsitePreview';

function pageKeyFrom(value: string | null): WebsitePageKey {
  return PAGE_KEYS.includes(value as WebsitePageKey) ? value as WebsitePageKey : 'home';
}

interface WebsiteEditorProps {
  scope: WebsiteScope;
  scopeKey: string;
  site: WebsiteAdminSite;
  pages: WebsiteAdminPage[];
  readOnly: boolean;
  onSiteSaved: (site: WebsiteAdminSite) => void;
  onPageSaved: (page: WebsiteAdminPage) => void;
}

/**
 * The template, brand, search details and every page's sections, with the
 * real template previewed beside them. Unsaved changes are kept for this
 * browser tab, so Back or a reload never loses them.
 */
export function WebsiteEditor({ scope, scopeKey, site, pages, readOnly, onSiteSaved, onPageSaved }: WebsiteEditorProps): ReactElement {
  const ids = useId();
  const [params, setParams] = useSearchParams();
  const pageKey = pageKeyFrom(params.get('page'));
  const previewWidth: PreviewWidth = params.get('view') === 'phone' ? 'phone' : 'desktop';
  const saved = useMemo(() => editorStateFrom(site, pages), [site, pages]);
  const draftKey = websiteDraftKey(scopeKey);
  const stamp = useMemo(() => websiteDraftStamp(site, pages), [site, pages]);
  // A draft that doesn't look like one (an older shape, a hand edit) is ignored, never half-loaded.
  const [restored] = useState(() => (readOnly ? null : usableDraft(readSessionDraft<WebsiteDraft>(draftKey))));
  const [state, setState] = useState<WebsiteEditorState>(() => restored?.state ?? saved);
  const [restoredNotice, setRestoredNotice] = useState(() => Boolean(restored && !sameJson(restored.state, saved)));
  // Stale when anyone saved the site or any page after this draft began.
  const staleDraft = restoredNotice && restored?.base_stamp !== stamp;
  const [previewPath, setPreviewPath] = useState('/');
  const [problems, setProblems] = useState<string[]>([]);
  const [failure, setFailure] = useState<string>();
  const [savedMessage, setSavedMessage] = useState<string>();
  const [confirmDiscard, setConfirmDiscard] = useState(false);
  const [busy, runSingle] = useSingleFlight();
  // Fields lock while a save is in flight: the server's answer replaces what they hold, so nothing typed meanwhile is lost.
  const locked = readOnly || busy;
  const dirty = !sameJson(state, saved);

  useEffect(() => {
    if (readOnly) return;
    // A restored draft keeps the stamp it started from, so it stays stale until saved or discarded.
    writeSessionDraft<WebsiteDraft>(draftKey, dirty ? { base_stamp: restoredNotice && restored ? restored.base_stamp : stamp, state } : null);
  }, [draftKey, dirty, readOnly, stamp, state, restoredNotice, restored]);

  const setParam = (key: string, value: string | null) => {
    setParams((current) => {
      const next = new URLSearchParams(current);
      if (value === null) next.delete(key);
      else next.set(key, value);
      return next;
    }, { replace: true });
  };

  const page = state.pages.find((item) => item.page_key === pageKey) ?? state.pages[0];
  const updatePage = (patch: Partial<WebsiteEditorPage>) =>
    setState((current) => ({ ...current, pages: current.pages.map((item) => (item.page_key === page?.page_key ? { ...item, ...patch } : item)) }));
  const setBranding = (patch: Partial<WebsiteBranding>) => setState((current) => ({ ...current, branding: { ...current.branding, ...patch } }));
  const setSeo = (patch: Partial<WebsiteSeoMetadata>) => setState((current) => ({ ...current, seo_metadata: { ...current.seo_metadata, ...patch } }));
  const primary = state.branding.primary_color ?? '';
  const accent = state.branding.accent_color ?? '';
  const colorFeedback = primary ? primaryColorFeedback(primary, state.template_key) : null;
  const accentProblem = accent && (!isHexColor(accent) || contrastRatio(accent, '#ffffff') < 3)
    ? 'This accent is too faint on white (3:1 needed), so the site uses the template’s accent instead.'
    : null;

  const save = () => runSingle(async () => {
    setFailure(undefined);
    setSavedMessage(undefined);
    const found = state.pages.flatMap((item) => sectionProblems(item.sections, PAGE_LABELS[item.page_key]));
    if (primary && !isHexColor(primary)) found.unshift('Brand color: enter a color like #1d3a5f, or leave it empty.');
    if (accent && !isHexColor(accent)) found.unshift('Accent color: enter a color like #a16207, or leave it empty.');
    if (httpsUrlProblem(state.branding.logo_url)) found.unshift(`Logo web address: ${httpsUrlProblem(state.branding.logo_url)}`);
    if (httpsUrlProblem(state.seo_metadata.og_image_url)) found.unshift(`Picture for shared links: ${httpsUrlProblem(state.seo_metadata.og_image_url)}`);
    state.pages.forEach((item) => { if (!item.title.trim()) found.push(`${PAGE_LABELS[item.page_key]}: enter a page title.`); });
    setProblems(found);
    if (found.length > 0) return;

    const changedPages = state.pages.filter((item) => !sameJson(item, saved.pages.find((original) => original.page_key === item.page_key)));
    const siteChanged = state.template_key !== saved.template_key || !sameJson(state.branding, saved.branding) || !sameJson(state.seo_metadata, saved.seo_metadata);

    const savePages = async (): Promise<boolean> => {
      for (const item of changedPages) {
        try {
          const { page: next } = await websiteAdminApi.savePage(scope, item.page_key, {
            title: item.title.trim(),
            slug: item.slug,
            seo_title: item.seo_title.trim() || null,
            seo_description: item.seo_description.trim() || null,
            sections: cleanSections(item.sections),
            position: item.position,
            visible: item.visible,
          });
          onPageSaved(next);
          setState((current) => ({ ...current, pages: current.pages.map((entry) => (entry.page_key === next.page_key ? editorStateFrom(site, [next]).pages[0] : entry)) }));
        } catch (error) {
          setFailure(`${PAGE_LABELS[item.page_key]} page: ${websiteErrorMessage(error, 'The page couldn’t be saved.')} Your other changes are still here.`);
          return false;
        }
      }
      return true;
    };
    const saveSite = async (): Promise<boolean> => {
      if (!siteChanged) return true;
      try {
        const result = await websiteAdminApi.saveSite(scope, {
          template_key: state.template_key,
          branding: compact(state.branding),
          seo_metadata: compact(state.seo_metadata),
        });
        onSiteSaved(result.site);
        setState((current) => ({ ...current, branding: { ...result.site.branding }, seo_metadata: { ...result.site.seo_metadata } }));
        return true;
      } catch (error) {
        setFailure(`Brand and search details: ${websiteErrorMessage(error, 'They couldn’t be saved.')} Your changes are still here.`);
        return false;
      }
    };

    // Each page is checked against the site's saved template. Moving to the tax firm template
    // saves the template first, so a page can add the Business tax inquiry form in the same
    // edit; any other change saves pages first, so a form the new template lacks is gone first.
    const widening = state.template_key === 'accounting_tax_firm' && saved.template_key !== 'accounting_tax_firm';
    const ok = widening ? (await saveSite()) && (await savePages()) : (await savePages()) && (await saveSite());
    if (!ok) return;
    setRestoredNotice(false);
    setSavedMessage('Changes saved. Publish when you’re ready for visitors to see them.');
  });

  const discard = () => {
    setState(saved);
    setProblems([]);
    setFailure(undefined);
    setRestoredNotice(false);
    setConfirmDiscard(false);
    writeSessionDraft(draftKey, null);
  };

  return (
    <div className="space-y-6">
      {readOnly && <Alert tone="info">You can look at the website but not change it. Ask a company administrator to make changes.</Alert>}
      {restoredNotice && (
        <Alert tone={staleDraft ? 'warning' : 'info'}>
          {staleDraft
            ? 'We kept your unsaved changes, but someone saved the website since you started. Saving puts your version in place of theirs.'
            : 'We kept your unsaved changes from earlier. Save them, or discard them to go back to the saved website.'}
        </Alert>
      )}

      <div className="grid min-w-0 gap-6 xl:grid-cols-[minmax(0,5fr)_minmax(0,6fr)]">
        <div className="min-w-0 space-y-6">
          <section aria-labelledby={`${ids}-look`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <h3 id={`${ids}-look`} className="text-base font-bold text-neutral-950">Template and brand</h3>
            <Segmented<WebsiteTemplateKey>
              label="Template"
              value={state.template_key}
              disabled={locked}
              onChange={(template_key) => setState((current) => ({ ...current, template_key }))}
              options={(Object.keys(TEMPLATE_LABELS) as WebsiteTemplateKey[]).map((key) => ({ value: key, label: TEMPLATE_LABELS[key] }))}
            />
            <div className="grid gap-3 sm:grid-cols-2">
              <Input label="Business name on the site" value={state.branding.display_name ?? ''} maxLength={200} disabled={locked} onChange={(event) => setBranding({ display_name: event.target.value })} />
              <Input label="Tagline (optional)" value={state.branding.tagline ?? ''} maxLength={200} disabled={locked} onChange={(event) => setBranding({ tagline: event.target.value })} />
              <div className="sm:col-span-2">
                <Input label="Logo web address (optional, https://)" value={state.branding.logo_url ?? ''} maxLength={500} inputMode="url" autoCapitalize="none" spellCheck={false} disabled={locked} onChange={(event) => setBranding({ logo_url: event.target.value })} />
              </div>
              <ColorField label="Brand color (optional)" value={primary} placeholder={TEMPLATE_COLOR_DEFAULTS[state.template_key].primary} disabled={locked} onChange={(primary_color) => setBranding({ primary_color })}
                feedback={colorFeedback} />
              <ColorField label="Accent color (optional)" value={accent} placeholder={TEMPLATE_COLOR_DEFAULTS[state.template_key].accent} disabled={locked} onChange={(accent_color) => setBranding({ accent_color })}
                feedback={accentProblem ? { tone: 'warn', text: accentProblem } : accent ? { tone: 'ok', text: 'Readable as lines and icons on white.' } : null} />
              <Input label="Office phone (optional)" type="tel" value={state.branding.contact_phone ?? ''} maxLength={200} disabled={locked} onChange={(event) => setBranding({ contact_phone: event.target.value })} />
              <Input label="Office email (optional)" type="email" value={state.branding.contact_email ?? ''} maxLength={200} autoCapitalize="none" spellCheck={false} disabled={locked} onChange={(event) => setBranding({ contact_email: event.target.value })} />
              <div className="space-y-1.5 sm:col-span-2">
                <label htmlFor={`${ids}-address`} className={FIELD_LABEL}>Office address (optional)</label>
                <Textarea id={`${ids}-address`} rows={2} maxLength={500} value={state.branding.address ?? ''} disabled={locked} onChange={(event) => setBranding({ address: event.target.value })} />
              </div>
              <div className="space-y-1.5 sm:col-span-2">
                <label htmlFor={`${ids}-hours`} className={FIELD_LABEL}>Office hours (optional)</label>
                <Textarea id={`${ids}-hours`} rows={2} maxLength={500} value={state.branding.business_hours ?? ''} disabled={locked} onChange={(event) => setBranding({ business_hours: event.target.value })} />
              </div>
            </div>
          </section>

          <section aria-labelledby={`${ids}-seo`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
            <div>
              <h3 id={`${ids}-seo`} className="text-base font-bold text-neutral-950">Search and sharing</h3>
              <p className="text-sm text-neutral-600">What search engines and shared links show for your site.</p>
            </div>
            <Input label="Site title (optional)" helperText="Shown on browser tabs and in search results. Write %s where each page’s name goes, like “%s | Example Firm”." value={state.seo_metadata.title_template ?? ''} maxLength={200} disabled={locked} onChange={(event) => setSeo({ title_template: event.target.value })} />
            <div className="space-y-1.5">
              <label htmlFor={`${ids}-description`} className={FIELD_LABEL}>Site description (optional)</label>
              <Textarea id={`${ids}-description`} rows={2} maxLength={500} value={state.seo_metadata.default_description ?? ''} disabled={locked} onChange={(event) => setSeo({ default_description: event.target.value })} />
            </div>
            <Input label="Picture for shared links (optional, https://)" value={state.seo_metadata.og_image_url ?? ''} maxLength={500} inputMode="url" autoCapitalize="none" spellCheck={false} disabled={locked} onChange={(event) => setSeo({ og_image_url: event.target.value })} />
            <label className="flex min-h-11 items-center gap-3 text-sm font-medium text-neutral-800">
              <input type="checkbox" className="h-5 w-5 rounded border-neutral-300" checked={state.seo_metadata.robots_index !== false} disabled={locked} onChange={(event) => setSeo({ robots_index: event.target.checked })} />
              Let search engines list this site
            </label>
          </section>

          {page && (
            <section aria-labelledby={`${ids}-pages`} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
              <h3 id={`${ids}-pages`} className="text-base font-bold text-neutral-950">Pages</h3>
              <Segmented<WebsitePageKey>
                label="Page to edit"
                value={page.page_key}
                onChange={(key) => { setParam('page', key); setPreviewPath(pathFor(state.pages, key)); }}
                options={state.pages.map((item) => ({ value: item.page_key, label: PAGE_LABELS[item.page_key] }))}
              />
              <div className="grid gap-3 sm:grid-cols-2">
                <Input label="Page name in the menu" value={page.title} maxLength={200} disabled={locked} onChange={(event) => updatePage({ title: event.target.value })} />
                <Input label="Page address" value={page.slug === '/' ? '/' : `/${page.slug}`} disabled readOnly helperText="Set by the template." />
                <Input label="Search title for this page (optional)" value={page.seo_title} maxLength={200} disabled={locked} onChange={(event) => updatePage({ seo_title: event.target.value })} />
                <Input label="Search description for this page (optional)" value={page.seo_description} maxLength={500} disabled={locked} onChange={(event) => updatePage({ seo_description: event.target.value })} />
              </div>
              {page.page_key !== 'home' && (
                <label className="flex min-h-11 items-center gap-3 text-sm font-medium text-neutral-800">
                  <input type="checkbox" className="h-5 w-5 rounded border-neutral-300" checked={page.visible} disabled={locked} onChange={(event) => updatePage({ visible: event.target.checked })} />
                  Show this page on the site
                </label>
              )}
              <SectionListEditor sections={page.sections} template={state.template_key} disabled={locked} onChange={(sections) => updatePage({ sections })} />
            </section>
          )}
        </div>

        <div className="min-w-0 xl:sticky xl:top-36 xl:self-start">
          <WebsitePreview
            data={previewData(site.site_host_label, state)}
            width={previewWidth}
            onWidthChange={(width) => setParam('view', width === 'phone' ? 'phone' : null)}
            path={previewPath}
            onPathChange={setPreviewPath}
          />
        </div>
      </div>

      {!readOnly && (
        <div className="sticky bottom-0 z-10 -mx-4 space-y-3 border-t border-neutral-200 bg-white/95 px-4 py-3 backdrop-blur sm:-mx-6 sm:px-6">
          {problems.length > 0 && (
            <Alert tone="error">
              <p className="font-semibold">Fix these before saving:</p>
              <ul className="mt-1 list-disc space-y-1 pl-5">{problems.slice(0, 8).map((problem) => <li key={problem}>{problem}</li>)}</ul>
              {problems.length > 8 && <p className="mt-1">And {problems.length - 8} more.</p>}
            </Alert>
          )}
          {failure && <Alert tone="error">{failure}</Alert>}
          {savedMessage && !dirty && <Alert tone="success" role="status">{savedMessage}</Alert>}
          <div className="flex flex-col-reverse gap-2 sm:flex-row sm:items-center sm:justify-between">
            <p className="text-sm text-neutral-700" role="status">{dirty ? 'You have unsaved changes.' : 'Everything is saved.'}</p>
            <div className="flex flex-col-reverse gap-2 sm:flex-row">
              <Button type="button" variant="ghost" disabled={!dirty || busy} onClick={() => setConfirmDiscard(true)}>
                <RotateCcw aria-hidden="true" className="mr-2 h-4 w-4" />Discard changes
              </Button>
              <Button type="button" loading={busy} disabled={!dirty} onClick={() => { void save(); }}>
                <Save aria-hidden="true" className="mr-2 h-4 w-4" />Save changes
              </Button>
            </div>
          </div>
        </div>
      )}

      <TaxDialog
        open={confirmDiscard}
        onOpenChange={setConfirmDiscard}
        title="Discard your unsaved changes?"
        description="The editor goes back to the saved website. This can’t be undone."
        footer={(
          <>
            <Button type="button" variant="ghost" onClick={() => setConfirmDiscard(false)}>Keep editing</Button>
            <Button type="button" variant="danger" onClick={discard}>Discard changes</Button>
          </>
        )}
      >
        <p className="text-sm text-neutral-700">Nothing on your live site changes.</p>
      </TaxDialog>
    </div>
  );
}

function pathFor(pages: WebsiteEditorPage[], key: WebsitePageKey): string {
  const page = pages.find((item) => item.page_key === key);
  return !page || page.slug === '/' ? '/' : `/${page.slug}`;
}

function ColorField({ label, value, placeholder, disabled, onChange, feedback }: {
  label: string; value: string; placeholder: string; disabled: boolean; onChange: (value: string) => void; feedback: { tone: 'ok' | 'warn'; text: string } | null;
}): ReactElement {
  const id = useId();
  return (
    <div className="min-w-0 space-y-1.5">
      <label htmlFor={id} className={FIELD_LABEL}>{label}</label>
      <div className="flex items-center gap-2">
        <input
          type="color"
          aria-label={`${label}: color picker`}
          value={isHexColor(value) ? value : placeholder}
          disabled={disabled}
          onChange={(event) => onChange(event.target.value)}
          className="h-11 w-11 shrink-0 cursor-pointer rounded-lg border border-neutral-300 bg-white p-1 sm:h-10 sm:w-10"
        />
        <div className="min-w-0 flex-1">
          <Input id={id} value={value} placeholder={placeholder} maxLength={7} autoCapitalize="none" spellCheck={false} disabled={disabled}
            aria-describedby={feedback ? `${id}-feedback` : undefined} onChange={(event) => onChange(event.target.value.trim())} />
        </div>
      </div>
      {feedback && <p id={`${id}-feedback`} className={feedback.tone === 'ok' ? 'text-sm text-success-700' : 'text-sm text-warning-800'}>{feedback.text}</p>}
    </div>
  );
}
