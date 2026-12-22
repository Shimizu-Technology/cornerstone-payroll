import { SocialLinks } from './SocialLinks';
import { useWebsiteMedia, embedUrl } from './media';
import type { ReactElement, ReactNode } from 'react';
import { Link } from 'react-router';
import { ArrowRight, CheckCircle2, ChevronDown, Clock, ExternalLink, FileText, Mail, MapPin, Phone } from 'lucide-react';
import { InquiryForm } from './InquiryForm';
import { isTrainingLayout, safeApplicationLink, safeEmailHref, safeLink, safePhoneHref, type SiteColors } from './site-data';
import type { WebsiteBranding, WebsiteSection, WebsiteTemplateKey } from './types';

export interface SectionContext {
  basePath: string;
  branding: WebsiteBranding;
  siteName: string;
  colors: SiteColors;
  template: WebsiteTemplateKey;
  pagePath: string;
}

function SiteLink({ url, ctx, className, style, children, application }: {
  application?: boolean;
  url?: string; ctx: SectionContext; className: string; style?: React.CSSProperties; children: ReactNode;
}): ReactElement | null {
  const link = application ? safeApplicationLink(url, ctx.basePath) : safeLink(url, ctx.basePath);
  if (!link) return null;
  if (link.kind === 'email') return <a href={link.href} className={className} style={style}>{children}</a>;
  if (link.kind === 'internal') return <Link to={link.to} className={className} style={style}>{children}</Link>;
  return <a href={link.href} target="_blank" rel="noopener noreferrer" className={className} style={style}>{children}</a>;
}

function SectionHeading({ heading, intro, center }: { heading?: string; intro?: string; center?: boolean }): ReactElement | null {
  if (!heading && !intro) return null;
  return (
    <div className={center ? 'mx-auto max-w-2xl text-center' : 'max-w-2xl'}>
      {heading && <h2 className="text-2xl font-semibold tracking-tight text-slate-900 sm:text-3xl">{heading}</h2>}
      {intro && <p className="mt-3 text-lg text-slate-700">{intro}</p>}
    </div>
  );
}

function paragraphs(body: string): string[] {
  return body.split(/\n{2,}/).map((part) => part.trim()).filter(Boolean);
}

const buttonClass = 'inline-flex min-h-11 items-center justify-center gap-2 rounded-lg px-5 py-2.5 text-base font-semibold transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-offset-2 motion-reduce:transition-none';

function Photo({ item, hero = false }: { item: {
  image_url?: string; media_asset_id?: number; image_alt?: string; alt?: string; video_media_asset_id?: number;
}; hero?: boolean }) {
  const asset = useWebsiteMedia(item.media_asset_id);
  const video = useWebsiteMedia(item.video_media_asset_id);
  const link = safeLink(item.image_url, '');
  const src = asset?.src ?? (link?.kind === 'internal' ? link.to : link?.href);
  if (!src) return null;
  return <div className="relative min-w-0">
    <img className="block aspect-[16/10] w-full rounded-2xl object-cover" src={src}
      alt={item.alt || item.image_alt || asset?.alt_text || ''} loading={hero ? 'eager' : 'lazy'} />
    {hero && video?.src && <video key={video.src} autoPlay muted loop playsInline poster={src} aria-label={video.alt_text}
      className="absolute inset-0 h-full w-full rounded-2xl object-cover motion-reduce:hidden">
      <source src={video.src} media="(prefers-reduced-motion: no-preference)" />
    </video>}
  </div>;
}

function Hero({ section, ctx }: { section: Extract<WebsiteSection, { type: 'hero' }>; ctx: SectionContext }): ReactElement {
  const taxFirm = ctx.template === 'accounting_tax_firm';
  const visual = Boolean(section.media_asset_id || section.image_url);
  const tours = isTrainingLayout(ctx.template, ctx.branding.layout_style);
  const split = taxFirm || visual || tours;
  const primary = tours ? { backgroundColor: '#ffffff', color: ctx.colors.ink }
    : { backgroundColor: ctx.colors.onPrimary, color: ctx.colors.primary };
  const officeFacts = [ctx.branding.business_hours, ctx.branding.contact_phone, ctx.branding.address].filter((fact): fact is string => Boolean(fact));
  const facts = taxFirm && officeFacts.length > 0 && (
    <ul className={`grid min-w-0 gap-3 rounded-2xl border p-6 text-base ${visual ? 'mt-8' : ''}`} style={{ borderColor: 'currentColor' }}>
      {officeFacts.map((item) => <li key={item}>{item}</li>)}
    </ul>
  );
  return (
    <section className="tour-hero py-14 @5xl:py-20 [font-family:system-ui] leading-[1.6] wrap-anywhere" style={{ backgroundColor: ctx.colors.primary, color: ctx.colors.onPrimary }}>
      <div className={`mx-auto max-w-6xl px-4 ${split ? 'grid items-center gap-8 @5xl:grid-cols-[1.4fr_1fr]' : 'text-center'}`}>
        <div className={split ? 'min-w-0' : 'mx-auto min-w-0 max-w-3xl'}>
          {section.eyebrow && (
            <p className="inline-flex items-center gap-2 rounded-full border px-3 py-1 text-sm font-medium" style={{ borderColor: 'currentColor' }}>
              {section.eyebrow}
            </p>
          )}
          <h1 className="mt-2 text-3xl leading-[1.15] font-bold @5xl:text-5xl">{section.heading}</h1>
          {section.subheading && <p className="mt-5 text-xl leading-[1.6]">{section.subheading}</p>}
          {(section.cta_label || section.secondary_cta_label) && <div className={`mt-8 flex flex-col gap-3 @2xl:flex-row flex-wrap ${split ? '' : 'sm:justify-center'}`}>
            {section.cta_label && (
              <SiteLink url={section.cta_url} ctx={ctx} className={buttonClass} style={primary}>
                {section.cta_label}
              </SiteLink>
            )}
            {section.secondary_cta_label && (
              <SiteLink url={section.secondary_cta_url} ctx={ctx} className={`${buttonClass} border-2`} style={{ borderColor: ctx.colors.onPrimary }}>
                {section.secondary_cta_label}
              </SiteLink>
            )}
          </div>}
          {visual && facts}
        </div>
        {visual ? <Photo item={section} hero /> : facts}
      </div>
    </section>
  );
}

function cardDetails(...fields: (string | undefined)[]): string {
  return fields.map((value) => value?.trim()).filter(Boolean).join(' · ');
}

function ItemGrid({ section, ctx, jobs }: { jobs?: boolean; section: Extract<WebsiteSection, { type: 'feature_list' | 'service_cards' }>; ctx: SectionContext }): ReactElement {
  const tours = isTrainingLayout(ctx.template, ctx.branding.layout_style);
  const cards = section.type === 'service_cards';
  return (
    <section className={`px-4 py-14 sm:px-6 ${cards ? 'bg-slate-50' : ''}`}>
      <div className="mx-auto max-w-6xl">
        <SectionHeading heading={section.heading} intro={section.intro} />
        <ul className="mt-8 grid gap-5 sm:grid-cols-2 lg:grid-cols-3">
          {section.items.map((item, index) => (
            <li key={`${item.title}-${index}`} className={`flex min-w-0 flex-col rounded-2xl ${cards ? 'tour-card border border-slate-200 bg-white p-6 shadow-sm' : 'p-1'}`}>
              {cards && (item.media_asset_id || item.image_url) && <div className="tour-photo mb-4"><Photo item={item} /></div>}
              {cards && item.badge && (
                <span className="mb-3 self-start rounded-full px-3 py-1 text-xs font-semibold" style={{ backgroundColor: ctx.colors.primary, color: ctx.colors.onPrimary }}>{item.badge}</span>
              )}
              <h3 className="flex items-start gap-2 text-lg font-semibold text-slate-900">
                {!cards && <CheckCircle2 aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0" style={{ color: ctx.colors.accent }} />}
                <span className="min-w-0">{item.title}</span>
              </h3>
              {cards && (item.price?.trim() || item.duration?.trim()) && (
                <p className="tour-details mt-2 font-semibold" style={tours ? undefined : { color: ctx.colors.ink }}>{cardDetails(item.price, item.duration)}</p>
              )}
              {item.description && <p className="mt-2 text-slate-700">{item.description}</p>}
              {cards && item.cta_label && (
                <SiteLink application={jobs} url={item.cta_url} ctx={ctx} className="mt-auto inline-flex min-h-11 items-center gap-1 pt-4 font-semibold underline-offset-4 hover:underline" style={{ color: ctx.colors.ink }}>
                  {item.cta_label}<ArrowRight aria-hidden="true" className="h-4 w-4" />
                </SiteLink>
              )}
            </li>
          ))}
        </ul>
      </div>
    </section>
  );
}

function ResourceLinks({ section, ctx }: { section: Extract<WebsiteSection, { type: 'resource_links' }>; ctx: SectionContext }): ReactElement {
  return (
    <section className="px-4 py-14 sm:px-6">
      <div className="mx-auto max-w-4xl">
        <SectionHeading heading={section.heading} intro={section.intro} />
        <ul className="mt-8 divide-y divide-slate-200 rounded-2xl border border-slate-200">
          {section.items.map((item, index) => {
            const link = safeLink(item.url, ctx.basePath);
            return (
              <li key={`${item.title}-${index}`} className="flex min-w-0 items-start gap-4 p-5">
                <FileText aria-hidden="true" className="mt-1 h-5 w-5 shrink-0" style={{ color: ctx.colors.accent }} />
                <div className="min-w-0 flex-1">
                  <SiteLink url={item.url} ctx={ctx} className="inline-flex min-h-11 items-center gap-1.5 break-words text-lg font-semibold underline-offset-4 hover:underline" style={{ color: ctx.colors.ink }}>
                    {item.title}
                    {link?.kind === 'external' && <><ExternalLink aria-hidden="true" className="h-4 w-4 shrink-0" /><span className="sr-only"> (opens in a new tab)</span></>}
                  </SiteLink>
                  {!link && <p className="text-lg font-semibold text-slate-900">{item.title}</p>}
                  {item.description && <p className="text-slate-700">{item.description}</p>}
                  {item.label && <p className="mt-1 text-sm text-slate-600">{item.label}</p>}
                </div>
              </li>
            );
          })}
        </ul>
      </div>
    </section>
  );
}

function FaqList({ section }: { section: Extract<WebsiteSection, { type: 'faq_list' }> }): ReactElement {
  return (
    <section className="px-4 py-14 sm:px-6">
      <div className="mx-auto max-w-3xl">
        <SectionHeading heading={section.heading} />
        <div className="mt-8 space-y-3">
          {section.items.map((item, index) => (
            <details key={`${item.question}-${index}`} className="group rounded-xl border border-slate-200 bg-white">
              <summary className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-4 px-5 py-4 font-semibold text-slate-900 [&::-webkit-details-marker]:hidden">
                <span className="min-w-0">{item.question}</span>
                <ChevronDown aria-hidden="true" className="h-5 w-5 shrink-0 motion-safe:transition-transform group-open:rotate-180" />
              </summary>
              <p className="px-5 pb-5 text-slate-700">{item.answer}</p>
            </details>
          ))}
        </div>
      </div>
    </section>
  );
}

function ContactDetails({ section, ctx }: { section: Extract<WebsiteSection, { type: 'contact_details' }>; ctx: SectionContext }): ReactElement {
  const phone = section.phone || ctx.branding.contact_phone;
  const email = section.email || ctx.branding.contact_email;
  const address = section.address || ctx.branding.address;
  const hours = section.hours || ctx.branding.business_hours;
  const rows: Array<[ReactElement, ReactNode]> = [];
  const phoneHref = safePhoneHref(phone);
  const emailHref = safeEmailHref(email);
  const linkClass = 'inline-flex min-h-11 items-center break-all font-semibold underline-offset-4 hover:underline';
  for (const entry of section.phones ?? []) {
    const digits = entry.number.replace(/\D/g, '');
    if (!/^\+?[\d ().-]{7,40}$/.test(entry.number) || !/^[1-9]\d{6,14}$/.test(digits)) continue;
    rows.push([<Phone key="i" aria-hidden="true" size={20} />, <span className="[overflow-wrap:anywhere]">
      {entry.label} <a className={linkClass} href={'tel:' + (entry.number.startsWith('+') ? '+' : '') + digits}>{entry.number}</a>
      {entry.whatsapp && <> · <a className={linkClass} href={'https://wa.me/' + digits} target="_blank" rel="noopener noreferrer">WhatsApp</a></>}
    </span>]);
  }
  if (phone) rows.push([<Phone key="i" aria-hidden="true" className="h-5 w-5" />, phoneHref ? <a href={phoneHref} className={linkClass}>{phone}</a> : <span className="font-semibold">{phone}</span>]);
  if (email) rows.push([<Mail key="i" aria-hidden="true" className="h-5 w-5" />, emailHref ? <a href={emailHref} className={linkClass}>{email}</a> : <span className="break-all font-semibold">{email}</span>]);
  if (address) rows.push([<MapPin key="i" aria-hidden="true" className="h-5 w-5" />, <span>{address}</span>]);
  if (hours) rows.push([<Clock key="i" aria-hidden="true" className="h-5 w-5" />, <span>{hours}</span>]);
  return (
    <section className="px-4 pt-14 sm:px-6">
      <div className="mx-auto max-w-4xl">
        <SectionHeading heading={section.heading} />
        <ul className="mt-6 grid gap-4 sm:grid-cols-2">
          {rows.map(([icon, content], index) => (
            <li key={index} className="flex min-w-0 items-center gap-3 rounded-xl border border-slate-200 bg-white px-4 py-2 text-slate-800">
              <span className="shrink-0" style={{ color: ctx.colors.accent }}>{icon}</span>
              <span className="min-w-0">{content}</span>
            </li>
          ))}
        </ul>
        <SocialLinks links={ctx.branding.social_links} />
        {section.note && <p className="mt-4 text-slate-700">{section.note}</p>}
      </div>
    </section>
  );
}

function CtaBanner({ section, ctx }: { section: Extract<WebsiteSection, { type: 'cta_banner' }>; ctx: SectionContext }): ReactElement {
  return (
    <section className="px-4 py-14 sm:px-6">
      <div className="mx-auto flex max-w-6xl flex-col gap-6 rounded-3xl p-8 sm:p-12 lg:flex-row lg:items-center lg:justify-between" style={{ backgroundColor: ctx.colors.primary, color: ctx.colors.onPrimary }}>
        <div className="min-w-0 max-w-2xl">
          <h2 className="text-2xl font-semibold sm:text-3xl">{section.heading}</h2>
          {section.body && <p className="mt-3 text-lg">{section.body}</p>}
        </div>
        {section.cta_label && (
          <SiteLink url={section.cta_url} ctx={ctx} className={`${buttonClass} shrink-0`} style={{ backgroundColor: ctx.colors.onPrimary, color: ctx.colors.primary }}>
            {section.cta_label}<ArrowRight aria-hidden="true" className="h-5 w-5" />
          </SiteLink>
        )}
      </div>
    </section>
  );
}

export function FormSection({ ctx, formKind, heading, intro, submitLabel, topics }: {
  ctx: SectionContext; formKind: Extract<WebsiteSection, { type: 'form_embed' }>['form_kind']; heading?: string; intro?: string; submitLabel?: string; topics?: string[];
}): ReactElement | null {
  if (formKind === 'business_tax_inquiry' && ctx.template !== 'accounting_tax_firm') return null;
  return (
    <section className="px-4 py-14 sm:px-6">
      <div className="mx-auto max-w-3xl">
        <InquiryForm
          key={`${ctx.pagePath}-${formKind}`}
          template={ctx.template}
          formKind={formKind}
          heading={heading}
          intro={intro}
          topics={topics}
          submitLabel={submitLabel}
          branding={ctx.branding}
          siteName={ctx.siteName}
          colors={ctx.colors}
          sourcePath={ctx.pagePath}
        />
      </div>
    </section>
  );
}

export function Section({ section, ctx }: { section: WebsiteSection; ctx: SectionContext }): ReactElement | null {
  const tours = isTrainingLayout(ctx.template, ctx.branding.layout_style);
  switch (section.type) {
    case 'team_roster': return <section className="mx-auto max-w-6xl px-4 py-12">
      <SectionHeading heading={section.heading} intro={section.intro} />
      <div className="tour-team mt-6 grid gap-6 sm:grid-cols-2 lg:grid-cols-3">
        {section.items.map((member, i) => <article key={i} className="min-w-0 overflow-hidden rounded-2xl border border-slate-300 bg-white text-slate-900 [overflow-wrap:anywhere] [&_img]:aspect-[4/3] [&_img]:rounded-none [&_img]:object-cover [&_img]:object-top"
          style={{ boxShadow: member.featured ? '0 0 0 2px ' + ctx.colors.primary : undefined,
            borderTop: tours ? '4px solid ' + ctx.colors.accent : undefined }}>
          {tours && !member.media_asset_id && !member.image_url
            ? <span aria-hidden="true" className="ml-5 mt-5 grid size-16 place-items-center rounded-full text-3xl font-bold" style={{ background: ctx.colors.primary, color: ctx.colors.onPrimary }}>{Array.from(member.name.trim())[0]}</span>
            : <Photo item={member} />}
          <div className="space-y-1 p-5">
            {member.group && <small className="text-xs tracking-widest uppercase">{member.group}</small>}
            <h3 className="text-xl font-bold">{member.name}</h3>
            <p>{member.role}</p>
            {member.credentials && <p>{member.credentials}</p>}
            {member.bio && <p className="pt-2">{member.bio}</p>}
          </div>
        </article>)}
      </div>
    </section>;
    case 'photo_gallery': return <section className="mx-auto max-w-6xl px-4 py-12">
      <SectionHeading heading={section.heading} intro={section.intro} />
      <div className="mt-8 grid gap-5 @2xl:grid-cols-2 @5xl:grid-cols-3">
        {section.items.map((item, index) => <figure key={index} className="min-w-0">
          <Photo item={item} />{item.caption && <figcaption>{item.caption}</figcaption>}
        </figure>)}
      </div>
    </section>;
    case 'video_embed': {
      const src = embedUrl(section.video_url);
      return <section className="mx-auto max-w-6xl px-4 py-12">
        <SectionHeading heading={section.heading} intro={section.intro} />
        {src && <>
          <iframe className="mt-8 mb-4 block aspect-video w-full rounded-2xl border-0" src={src} title={section.title} loading="lazy"
            referrerPolicy="strict-origin-when-cross-origin" allow="accelerometer; encrypted-media; gyroscope; picture-in-picture" allowFullScreen />
          <a className="underline" href={section.video_url}>Watch {section.title}</a>
          {section.caption && <p>{section.caption}</p>}
        </>}
      </section>;
    }
    case 'hero': return <Hero section={section} ctx={ctx} />;
    case 'rich_text':
      return (
        <section className="px-4 py-14 sm:px-6">
          <div className="mx-auto max-w-3xl">
            <SectionHeading heading={section.heading} />
            <div className="mt-4 space-y-4 text-lg text-slate-700">
              {paragraphs(section.body).map((paragraph, index) => <p key={index}>{paragraph}</p>)}
            </div>
          </div>
        </section>
      );
    case 'jobs_list':
      return <ItemGrid jobs ctx={ctx} section={{
        ...section,
        type: 'service_cards',
        items: section.items.map((job) => ({
          title: job.title,
          description: job.summary,
          badge: cardDetails(job.department, job.location, job.employment_type),
          cta_url: job.apply_url,
          cta_label: job.apply_url ? job.apply_label?.trim() || 'Apply' : undefined,
        })),
      }} />;
    case 'feature_list':
    case 'service_cards': return <ItemGrid section={section} ctx={ctx} />;
    case 'resource_links': return <ResourceLinks section={section} ctx={ctx} />;
    case 'faq_list': return <FaqList section={section} />;
    case 'contact_details': return <ContactDetails section={section} ctx={ctx} />;
    case 'cta_banner': return <CtaBanner section={section} ctx={ctx} />;
    case 'form_embed':
      return <FormSection ctx={ctx} formKind={section.form_kind} heading={section.heading} intro={section.intro} topics={section.topics} submitLabel={section.submit_label} />;
    default: return null;
  }
}
