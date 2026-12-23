import { validSocialLink } from './social';
import { SocialLinks } from './SocialLinks';
import { useWebsiteMedia } from './media';
import { useEffect, useId, useState, type ReactElement } from 'react';
import { Link, NavLink, useLocation } from 'react-router';
import { Menu, X } from 'lucide-react';
import { CORE_PAGE_KEYS } from './types';
import { FallbackContact } from './InquiryForm';
import { PersonalTaxIntake } from './PersonalTaxIntake';
import { FrontDeskTabletSetup } from './FrontDeskTabletSetup';
import { FormSection, Section, type SectionContext } from './sections';
import './training.css';
import { isTrainingLayout, SCHEMA_TYPES, websitePalette, BUSINESS_INQUIRY_PATH, findPage, PERSONAL_INTAKE_PATHS, formatTitle, pagePath, safeHttpsUrl, siteColors, navigationPages } from './site-data';
import type { WebsiteSiteData } from './types';

function useDocumentMeta(title: string, description: string | undefined, robotsIndex: boolean | undefined, enabled: boolean): void {
  useEffect(() => {
    if (!enabled) return;
    document.title = title;
    const upsert = (name: string, content: string | undefined): void => {
      let meta = document.head.querySelector<HTMLMetaElement>(`meta[name="${name}"]`);
      if (!content) {
        meta?.remove();
        return;
      }
      if (!meta) {
        meta = document.createElement('meta');
        meta.name = name;
        document.head.appendChild(meta);
      }
      meta.content = content;
    };
    upsert('description', description);
    upsert('robots', robotsIndex === false ? 'noindex, nofollow' : undefined);
  }, [title, description, robotsIndex, enabled]);
}

// A standalone release preview can reproduce the canonical head without loading trackers.
// The embedded editor must never change the surrounding application's metadata.
function useSharingMeta(data: WebsiteSiteData, title: string, description: string | undefined, path: string, enabled: boolean) {
  useEffect(() => {
    const origin = data.canonical_origin;
    if (!enabled || !origin || !/^https:\/\/[a-z0-9.-]+$/.test(origin)) return;
    const { branding, seo_metadata: seo, template_key, site_host_label } = data.site;
    const name = branding.display_name?.trim() || site_host_label;
    const summary = description?.trim() ? description : branding.tagline?.trim() ? branding.tagline : name;
    const schemaType = seo.schema_type && Object.hasOwn(SCHEMA_TYPES, seo.schema_type)
      ? seo.schema_type : template_key === 'accounting_tax_firm' ? 'AccountingService' : 'LocalBusiness';
    const photo = (id?: number) => data.media?.find(item => item.id === id)?.src;
    const absolute = (id?: number, fallback?: string) => {
      const src = photo(id);
      return src ? origin + src : safeHttpsUrl(fallback) ?? undefined;
    };
    const image = absolute(seo.og_image_media_asset_id, seo.og_image_url);
    const icon = photo(seo.favicon_media_asset_id) || safeHttpsUrl(seo.favicon_url);
    const nodes: HTMLElement[] = [];
    if (icon) {
      const link = document.createElement('link');
      link.rel = 'icon';
      link.href = icon;
      nodes.push(link);
    }
    const fields = {
      'og:title': title, 'og:description': summary, 'og:site_name': name, 'og:type': 'website',
      'og:url': origin + (path ? '/' + path + '/' : '/'), 'og:image': image,
      'twitter:card': seo.twitter_card || (image ? 'summary_large_image' : 'summary'),
      'twitter:title': title, 'twitter:description': summary, 'twitter:image': image,
    };
    for (const [key, value] of Object.entries(fields)) {
      if (!value) continue;
      const meta = document.createElement('meta');
      meta.setAttribute(key.startsWith('og:') ? 'property' : 'name', key);
      meta.content = value;
      nodes.push(meta);
    }
    const sameAs = branding.social_links?.filter(validSocialLink).map(link => link.url);
    const schema = document.createElement('script');
    schema.type = 'application/ld+json';
    schema.textContent = JSON.stringify({
      '@context': 'https://schema.org', '@type': schemaType,
      name, url: origin + '/', description: summary, image, logo: absolute(branding.logo_media_asset_id, branding.logo_url),
      telephone: branding.contact_phone, email: branding.contact_email, address: branding.address,
      openingHours: branding.business_hours, sameAs: sameAs?.length ? sameAs : undefined,
    }, (_, value) => typeof value === 'string' && !value.trim() ? undefined : value);
    nodes.push(schema);
    const previous = Array.from(document.head.querySelectorAll(
      'meta[property^="og:"],meta[property^="twitter:"],meta[name^="twitter:"],link[rel="icon"],script[type="application/ld+json"]',
    ));
    previous.forEach(node => node.remove());
    document.head.append(...nodes);
    return () => {
      nodes.forEach(node => node.remove());
      document.head.append(...previous);
    };
  }, [data, title, description, path, enabled]);
}

interface PublicWebsiteProps {
  data: WebsiteSiteData;
  /** Where the site's root lives in this router ("" on its own domain). */
  basePath: string;
  /** How sentences name the office when the site has no name of its own (the standalone intake). */
  officeName?: string;
  /**
   * The page to show, for a preview inside another screen (the Website
   * editor) that keeps its own address. Defaults to the router's location.
   */
  pathname?: string;
  /**
   * Shown inside the signed-in app: the site leaves the tab title, meta tags
   * and the app's landmarks alone (no second main region or skip link), and
   * never turns into the front-desk kiosk.
   */
  preview?: boolean;
}

/**
 * A curated public website (#988) rendered only from structured site data:
 * Home, About, Services, Resources, Contact, and, for tax firms, Personal Tax
 * Intake at /intake (or /intake/personal) and the Business Tax Inquiry form
 * at /intake/business. Loading a page never calls the API; only sending a
 * form does. /intake?mode=kiosk is the front-desk kiosk: no navigation or
 * links out, and a finished intake clears itself (#991).
 */
export function PublicWebsite({ data, basePath, officeName, pathname: previewPathname, preview = false }: PublicWebsiteProps): ReactElement {
  const location = useLocation();
  const pathname = previewPathname ?? location.pathname;
  // The editor's own address (?tab=...) is never the site's query string.
  const search = preview ? '' : location.search;
  const { site } = data;
  const logo = useWebsiteMedia(site.branding.logo_media_asset_id)?.src;
  const branding = site.branding;
  const siteName = branding.display_name?.trim() || site.site_host_label;
  const tours = isTrainingLayout(site.template_key, branding.layout_style);
  const colors = siteColors(branding.primary_color, branding.accent_color, websitePalette(site.template_key, branding.layout_style));
  const subPath = pathname.startsWith(basePath) ? pathname.slice(basePath.length) : pathname;
  const normalizedSubPath = subPath.replace(/^\/+|\/+$/g, '').toLowerCase();
  const taxFirm = site.template_key === 'accounting_tax_firm';
  const businessInquiry = normalizedSubPath === BUSINESS_INQUIRY_PATH && taxFirm;
  const personalIntake = PERSONAL_INTAKE_PATHS.includes(normalizedSubPath) && taxFirm;
  const kiosk = personalIntake && new URLSearchParams(search).get('mode') === 'kiosk';
  const page = businessInquiry || personalIntake ? undefined : findPage(data, subPath);
  const pageTitle = businessInquiry ? 'Business tax inquiry' : personalIntake ? 'Personal tax intake' : page?.seo_title || page?.title || 'Page not found';
  const title = page?.page_key === 'home' && !page.seo_title ? siteName : formatTitle(site.seo_metadata.title_template, pageTitle, siteName);
  useSharingMeta(data, title, page?.seo_description || site.seo_metadata.default_description, normalizedSubPath, !preview && !kiosk);
  useDocumentMeta(title, page?.seo_description || site.seo_metadata.default_description, site.seo_metadata.robots_index, !preview);

  // Forms name the office in sentences; the header and footer keep the site's own name.
  const sentenceName = officeName ?? siteName;
  const hasFooterContact = Boolean(branding.contact_phone || branding.contact_email || branding.address || branding.business_hours);
  const ctx: SectionContext = { basePath, branding, siteName: sentenceName, colors, template: site.template_key, pagePath: `/${normalizedSubPath}` };
  const pages = navigationPages(data);
  const homePath = basePath || '/';

  let content: ReactElement;
  if (personalIntake) {
    content = (
      <>
        <PageIntro
          title="Personal tax intake"
          intro="Answer a few questions so we can get your return started. It takes about five minutes, and you can add documents at the end."
          colors={colors}
        />
        <section className="px-4 py-10 sm:px-6 sm:py-14">
          <div className="mx-auto max-w-3xl">
            <PersonalTaxIntake
              key={kiosk ? 'kiosk' : 'web'}
              branding={branding}
              siteName={sentenceName}
              colors={colors}
              kiosk={kiosk}
              businessInquiryPath={`${basePath}/${BUSINESS_INQUIRY_PATH}`}
            />
            {kiosk && <FrontDeskTabletSetup colors={colors} />}
          </div>
        </section>
      </>
    );
  } else if (businessInquiry) {
    content = (
      <>
        <PageIntro title="Business tax inquiry" intro="Tell us about your business and what you need. We'll reply with next steps and a quote, usually within one business day." colors={colors} />
        <FormSection ctx={ctx} formKind="business_tax_inquiry" />
      </>
    );
  } else if (page) {
    const startsWithHero = page.sections[0]?.type === 'hero';
    content = (
      <>
        {!startsWithHero && <PageIntro title={page.title} colors={colors} />}
        {page.sections.map((section, index) => <Section key={`${page.slug}-${section.id ?? `${section.type}-${index}`}`} section={section} ctx={ctx} />)}
      </>
    );
  } else {
    content = (
      <section className="px-4 py-20 text-center sm:px-6">
        <h1 className="text-3xl font-bold text-slate-900">We couldn't find that page</h1>
        <p className="mt-3 text-lg text-slate-700">It may have moved. Try the home page or contact us.</p>
        <Link to={homePath} className="mt-6 inline-flex min-h-11 items-center rounded-lg px-5 font-semibold" style={{ backgroundColor: colors.primary, color: colors.onPrimary }}>
          Go to the home page
        </Link>
      </section>
    );
  }

  return (
    <div className={`flex ${tours ? 'tour-site' : ''} ${preview ? 'min-h-full' : 'min-h-screen'} @container flex-col overflow-x-clip bg-white text-slate-900 antialiased`}>
      {!preview && (
        <a href="#site-main" className="sr-only focus:not-sr-only focus:absolute focus:left-4 focus:top-4 focus:z-50 focus:rounded-lg focus:bg-white focus:px-4 focus:py-2 focus:text-slate-900 focus:shadow">
          Skip to main content
        </a>
      )}
      {kiosk
        ? <KioskHeader siteName={siteName} logoUrl={logo ?? branding.logo_url} colors={colors} />
        : <SiteHeader siteName={siteName} logoUrl={logo ?? branding.logo_url} homePath={homePath} pages={pages.map((item) => ({ title: item.title, to: pagePath(basePath, item) }))} colors={colors} homeActive={normalizedSubPath === ''} navLabel={preview ? 'Website preview menu' : 'Main'} />}
      {preview ? <div className="flex-1">{content}</div> : <main id="site-main" tabIndex={-1} className="flex-1 outline-none">{content}</main>}
      {!kiosk && <footer className="@container border-t border-slate-200 bg-slate-50 px-4 py-10 sm:px-6">
        <div className="mx-auto grid max-w-6xl gap-8 sm:grid-cols-2">
          <div className="min-w-0">
            <p className="text-lg font-semibold">{siteName}</p>
            <SocialLinks links={branding.social_links} />
            {branding.tagline && <p className="mt-1 text-slate-700">{branding.tagline}</p>}
          </div>
          {hasFooterContact && (
            <div className="min-w-0">
              <h2 className="text-sm font-semibold uppercase tracking-wide text-slate-700">Contact</h2>
              <FallbackContact branding={branding} />
            </div>
          )}
        </div>
        {pages.some((item) => !CORE_PAGE_KEYS.includes(item.page_key)) && (
          <nav aria-label="Footer" className="mx-auto mt-4 grid max-w-6xl grid-cols-2 gap-x-4 gap-y-2 @[40rem]:flex @[40rem]:flex-wrap @[40rem]:gap-x-5">
            {pages.map((item) => <Link key={item.page_key} className="inline-flex min-h-11 items-center font-semibold underline" to={pagePath(basePath, item)}>{item.title}</Link>)}
          </nav>
        )}
        <p className="mx-auto mt-8 max-w-6xl text-sm text-slate-600">© {new Date().getFullYear()} {siteName}</p>
      </footer>}
    </div>
  );
}

function PageIntro({ title, intro, colors }: { title: string; intro?: string; colors: ReturnType<typeof siteColors> }): ReactElement {
  return (
    <section className="border-b border-slate-200 px-4 py-12 sm:px-6" style={{ borderTop: `4px solid ${colors.accent}` }}>
      <div className="mx-auto max-w-6xl">
        <h1 className="text-3xl font-bold tracking-tight text-slate-900 sm:text-4xl">{title}</h1>
        {intro && <p className="mt-3 max-w-2xl text-lg text-slate-700">{intro}</p>}
      </div>
    </section>
  );
}

/** The firm's name only, with nothing to tap away to: the front-desk kiosk, or a site with no pages. */
function KioskHeader({ siteName, logoUrl, colors }: { siteName: string; logoUrl?: string; colors: ReturnType<typeof siteColors> }): ReactElement {
  const safeLogo = logoUrl?.startsWith('blob:') || logoUrl?.startsWith('/assets/media/') ? logoUrl : safeHttpsUrl(logoUrl) ?? undefined;
  return (
    <header className="border-b border-slate-200 bg-white">
      <div className="mx-auto flex max-w-6xl items-center gap-3 px-4 py-3 sm:px-6">
        {safeLogo && <img src={safeLogo} alt="" className="h-9 w-9 shrink-0 rounded object-contain" />}
        <p className="min-w-0 truncate text-lg font-semibold" style={{ color: colors.ink }}>{siteName}</p>
      </div>
    </header>
  );
}

function SiteHeader({ siteName, logoUrl, homePath, pages, colors, homeActive, navLabel }: {
  siteName: string; logoUrl?: string; homePath: string; pages: Array<{ title: string; to: string }>;
  colors: ReturnType<typeof siteColors>; homeActive: boolean; navLabel: string;
}): ReactElement {
  const [open, setOpen] = useState(false);
  const menuId = useId();
  const safeLogo = logoUrl?.startsWith('blob:') || logoUrl?.startsWith('/assets/media/') ? logoUrl : safeHttpsUrl(logoUrl) ?? undefined;
  const linkClass = ({ isActive }: { isActive: boolean }): string =>
    `inline-flex min-h-11 items-center rounded-lg px-3 text-base font-medium ${isActive ? 'underline decoration-2 underline-offset-8' : 'hover:bg-slate-100'}`;
  const navLinks = pages.map((item) => (
    <li key={item.to}>
      <NavLink to={item.to} end={item.to === homePath} className={(state) => linkClass({ isActive: item.to === homePath ? homeActive : state.isActive })} style={{ textDecorationColor: colors.accent }}>
        {item.title}
      </NavLink>
    </li>
  ));

  // A site with no pages (the standalone intake) has nowhere to go: no menu and no home link.
  if (pages.length === 0) return <KioskHeader siteName={siteName} logoUrl={logoUrl} colors={colors} />;

  return (
    <header className="@container sticky top-0 z-40 border-b border-slate-200 bg-white/95 backdrop-blur">
      {/* The name keeps at least 12rem (or the full width); a menu that doesn't fit beside it moves to its own line. */}
      <div className="mx-auto flex max-w-6xl flex-wrap items-center justify-between gap-x-4 gap-y-1 px-4 py-2 sm:px-6">
        <Link to={homePath} className="flex min-h-11 min-w-[min(12rem,100%)] items-center gap-3 text-lg font-semibold" style={{ color: colors.ink }}>
          {safeLogo && <img src={safeLogo} alt="" className="h-9 w-9 shrink-0 rounded object-contain" />}
          <span className="truncate">{siteName}</span>
        </Link>
        <nav aria-label={navLabel} className="hidden min-w-0 max-w-full @[48rem]:block">
          <ul data-scroll-row className="flex items-center gap-1 overflow-x-auto whitespace-nowrap">{navLinks}</ul>
        </nav>
        <button
          type="button"
          className="inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-lg border border-slate-300 @[48rem]:hidden"
          aria-expanded={open}
          aria-controls={menuId}
          onClick={() => setOpen((value) => !value)}
        >
          {open ? <X aria-hidden="true" className="h-5 w-5" /> : <Menu aria-hidden="true" className="h-5 w-5" />}
          <span className="sr-only">{open ? 'Close menu' : 'Open menu'}</span>
        </button>
      </div>
      <nav id={menuId} aria-label={navLabel} hidden={!open} className="border-t border-slate-200 px-4 py-2 @[48rem]:hidden">
        <ul className="flex flex-col" onClick={() => setOpen(false)}>{navLinks}</ul>
      </nav>
    </header>
  );
}
