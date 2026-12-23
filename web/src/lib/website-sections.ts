import { embedUrl } from '@/website/media';
import { safeApplicationLink } from '@/website/site-data';
import type { WebsiteSection } from '@/website/types';

// Mirrors WebsitePageSchema::SECTION_FIELDS and ITEM_FIELDS on the API: every
// field is plain text or a link, so a page can never carry HTML or scripts.

export type SectionType = WebsiteSection['type'];
export type FieldKind = 'text' | 'long' | 'link' | 'photo' | 'hero_video';
/** max mirrors the API's length limit: 200 for one-line text, 4000 for body, intro, note, description and answer. */
export interface FieldSpec { key: string; label: string; kind: FieldKind; required?: boolean; max?: number }

export const ITEM_LIMIT = 24;
export const SECTION_LIMIT = 30;

export const SECTION_SPECS: Record<SectionType, { label: string; fields: FieldSpec[]; items?: { label: string; fields: FieldSpec[] } }> = {
  hero: {
    label: 'Large banner',
    fields: [
      { key: 'eyebrow', label: 'Small line above the heading', kind: 'text' },
      { key: 'heading', label: 'Heading', kind: 'text', required: true },
      { key: 'subheading', label: 'Text under the heading', kind: 'long', max: 200 },
      { key: 'cta_label', label: 'Button text', kind: 'text' },
      { key: 'cta_url', label: 'Button link', kind: 'link' },
      { key: 'secondary_cta_label', label: 'Second button text', kind: 'text' },
      { key: 'secondary_cta_url', label: 'Second button link', kind: 'link' },
      { key: 'media_asset_id', label: 'Banner photo', kind: 'photo' },
      { key: 'video_media_asset_id', label: 'Hero video loop', kind: 'hero_video' },
      { key: 'image_url', label: 'Picture web address (https://)', kind: 'link' },
      { key: 'image_alt', label: 'Picture description for screen readers', kind: 'text' },
    ],
  },
  team_roster: {
    label: 'Team roster',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: { label: 'Member', fields: [
      { key: 'name', label: 'Name', kind: 'text', required: true, max: 120 },
      { key: 'role', label: 'Role', kind: 'text', required: true, max: 120 },
      { key: 'group', label: 'Group', kind: 'text', max: 80 },
      { key: 'credentials', label: 'Credentials', kind: 'text' },
      { key: 'bio', label: 'Biography', kind: 'long', max: 1000 },
      { key: 'media_asset_id', label: 'Headshot', kind: 'photo' },
      { key: 'image_url', label: 'Portrait URL (https://)', kind: 'link' },
      { key: 'image_alt', label: 'Portrait description', kind: 'text', max: 300 },
    ] },
  },
  photo_gallery: {
    label: 'Photo gallery',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: { label: 'Photo', fields: [
      { key: 'media_asset_id', label: 'Library photo', kind: 'photo' },
      { key: 'image_url', label: 'Picture web address', kind: 'link' },
      { key: 'alt', label: 'Photo description', kind: 'text', required: true },
      { key: 'caption', label: 'Caption', kind: 'text' },
    ] },
  },
  video_embed: {
    label: 'Video embed',
    fields: [
      { key: 'heading', label: 'Heading', kind: 'text' },
      { key: 'intro', label: 'Introduction', kind: 'long' },
      { key: 'video_url', label: 'YouTube or Vimeo link', kind: 'link', required: true },
      { key: 'title', label: 'Video title', kind: 'text', required: true, max: 120 },
      { key: 'caption', label: 'Caption', kind: 'text' },
    ],
  },
  rich_text: {
    label: 'Text',
    fields: [
      { key: 'heading', label: 'Heading', kind: 'text' },
      { key: 'body', label: 'Text', kind: 'long', required: true },
    ],
  },
  feature_list: {
    label: 'Feature list',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: { label: 'Feature', fields: [{ key: 'title', label: 'Title', kind: 'text', required: true }, { key: 'description', label: 'Description', kind: 'long' }] },
  },
  service_cards: {
    label: 'Service cards',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: {
      label: 'Service',
      fields: [
        { key: 'image_url', label: 'Picture web address', kind: 'link' },
        { key: 'media_asset_id', label: 'Service photo', kind: 'photo' },
        { key: 'image_alt', label: 'Picture description', kind: 'text' },
        { key: 'title', label: 'Title', kind: 'text', required: true },
        { key: 'description', label: 'Description', kind: 'long' },
        { key: 'price', label: 'Price', kind: 'text', max: 60 },
        { key: 'duration', label: 'Duration', kind: 'text', max: 60 },
        { key: 'badge', label: 'Small label', kind: 'text' },
        { key: 'cta_label', label: 'Button text', kind: 'text' },
        { key: 'cta_url', label: 'Button link', kind: 'link' },
      ],
    },
  },
  jobs_list: {
    label: 'Job openings',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: {
      label: 'Job',
      fields: [
        { key: 'title', label: 'Job title', kind: 'text', required: true },
        { key: 'department', label: 'Department', kind: 'text' },
        { key: 'location', label: 'Location', kind: 'text' },
        { key: 'employment_type', label: 'Employment type', kind: 'text' },
        { key: 'summary', label: 'Summary', kind: 'long', required: true },
        { key: 'apply_label', label: 'Apply button text', kind: 'text' },
        { key: 'apply_url', label: 'Application link', kind: 'link' },
      ],
    },
  },
  resource_links: {
    label: 'Links & forms',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }, { key: 'intro', label: 'Introduction', kind: 'long' }],
    items: {
      label: 'Link',
      fields: [
        { key: 'title', label: 'Title', kind: 'text', required: true },
        { key: 'url', label: 'Link', kind: 'link', required: true },
        { key: 'description', label: 'Description', kind: 'long' },
        { key: 'label', label: 'Small label', kind: 'text' },
      ],
    },
  },
  faq_list: {
    label: 'Questions & answers',
    fields: [{ key: 'heading', label: 'Heading', kind: 'text' }],
    items: { label: 'Question', fields: [{ key: 'question', label: 'Question', kind: 'text', required: true }, { key: 'answer', label: 'Answer', kind: 'long', required: true }] },
  },
  contact_details: {
    label: 'Contact details',
    fields: [
      { key: 'heading', label: 'Heading', kind: 'text' },
      { key: 'phone', label: 'Phone', kind: 'text' },
      { key: 'email', label: 'Email', kind: 'text' },
      { key: 'address', label: 'Address', kind: 'long', max: 200 },
      { key: 'hours', label: 'Office hours', kind: 'long', max: 200 },
      { key: 'note', label: 'Note', kind: 'long' },
    ],
  },
  cta_banner: {
    label: 'Call to action',
    fields: [
      { key: 'heading', label: 'Heading', kind: 'text', required: true },
      { key: 'body', label: 'Text', kind: 'long' },
      { key: 'cta_label', label: 'Button text', kind: 'text' },
      { key: 'cta_url', label: 'Button link', kind: 'link' },
    ],
  },
  form_embed: {
    label: 'Form',
    fields: [
      { key: 'heading', label: 'Heading', kind: 'text' },
      { key: 'intro', label: 'Introduction', kind: 'long' },
      { key: 'submit_label', label: 'Send button text', kind: 'text' },
    ],
  },
};

const LINK = /^(?:https:\/\/[^\s<>]+|\/(?!\/)[A-Za-z0-9\-._~/?#=&%]*)$/;

/** The field's length limit on the API. */
export function fieldMax(spec: FieldSpec): number {
  return spec.max ?? (spec.kind === 'link' ? 500 : spec.kind === 'long' ? 4000 : 200);
}

/** An https:// address with a host and no user name or password in it, as the API and safeHttpsUrl require. */
function httpsUrlOk(value: string): boolean {
  try {
    const url = new URL(value);
    return url.protocol === 'https:' && Boolean(url.hostname) && !url.username && !url.password;
  } catch {
    return false;
  }
}

export function linkProblem(value: string, field?: string): string | null {
  if (!value) return null;
  if (field === 'video_url') return embedUrl(value) ? null : 'Use a direct HTTPS YouTube or Vimeo link without extra parameters.';
  if (field === 'apply_url') return safeApplicationLink(value, '') ? null : 'Use https://, a site path like /contact or mailto: followed by one email address.';
  if (LINK.test(value) && (value.startsWith('/') || httpsUrlOk(value))) return null;
  return 'Use a link that starts with https:// or a page path like /contact.';
}

/** For a picture or logo: https:// only, never a page path. */
export function httpsUrlProblem(value: string | undefined): string | null {
  const trimmed = value?.trim() ?? '';
  if (!trimmed) return null;
  return httpsUrlOk(trimmed) && !/[\s<>]/.test(trimmed) ? null : 'use a full address that starts with https://, with no user name or password in it.';
}

export type Values = Record<string, unknown>;
export const text = (values: Values, key: string): string => (typeof values[key] === 'string' || typeof values[key] === 'number' ? String(values[key]) : '');

const cleanTopics = (topics: string[]) => topics.map(topic => topic.trim()).filter(Boolean);

/** What still blocks saving these sections, in plain words. */
export function sectionProblems(sections: WebsiteSection[], pageLabel: string): string[] {
  const problems: string[] = [];
  sections.forEach((section, index) => {
    const spec = SECTION_SPECS[section.type];
    const where = `${pageLabel}, section ${index + 1} (${spec.label})`;
    const values = section as unknown as Values;
    if (section.type === 'form_embed' && section.topics) {
      const topics = cleanTopics(section.topics);
      if (topics.length > 12 || topics.some(topic => topic.length < 2 || topic.length > 80)) {
        problems.push(where + ': enter up to 12 topics, each 2–80 characters.');
      }
    }
    if (section.type === 'contact_details' && section.phones) {
      if (section.phones.length > 8) problems.push(where + ': add up to eight phone lines.');
      section.phones.forEach(({ label, number }, i) => {
        const line = where + ', phone line ' + (i + 1);
        if (!label.trim() || label.length > 80) problems.push(line + ': enter a label of up to 80 characters.');
        if (!/^\+?[\d ().-]{7,40}$/.test(number) || !/^[1-9]\d{6,14}$/.test(number.replace(/\D/g, ''))) {
          problems.push(line + ': enter 7–15 digits starting with the country code, like +1 671 555 0100.');
        }
      });
    }
    if (section.type === 'hero' && section.video_media_asset_id && !section.media_asset_id && !section.image_url) problems.push(`${where}: choose a poster photo for the video.`);
    if (section.type === 'video_embed' && text(values, 'title').trim().length < 2) problems.push(`${where}: enter a video title of at least two characters.`);
    for (const field of spec.fields) {
      const value = text(values, field.key).trim();
      if (field.required && !value) problems.push(`${where}: fill in ${field.label.toLowerCase()}.`);
      const problem = field.kind === 'link' && linkProblem(field.key === 'video_url' || field.key === 'apply_url' ? text(values, field.key) : value, field.key);
      if (problem) problems.push(field.key === 'video_url' ? `${where}: ${problem}` : `${where}: ${field.label.toLowerCase()} must start with https:// or /.`);
    }
    if (spec.items) {
      const items = Array.isArray(values.items) ? values.items as Values[] : [];
      if (items.length === 0) problems.push(`${where}: add at least one ${spec.items.label.toLowerCase()}.`);
      items.forEach((item, itemIndex) => {
        if (section.type === 'team_roster' && (item.media_asset_id || item.image_url) && !text(item, 'image_alt').trim()) problems.push(where + ': add a description for each portrait.');
        if (section.type === 'photo_gallery' && !item.media_asset_id && !item.image_url) problems.push(`${where}: choose a photo or enter its address.`);
        for (const field of spec.items!.fields) {
          const value = text(item, field.key).trim();
          if (field.required && !value) problems.push(`${where}, ${spec.items!.label.toLowerCase()} ${itemIndex + 1}: fill in ${field.label.toLowerCase()}.`);
          if (field.key === 'apply_url') {
            const problem = linkProblem(text(item, field.key), field.key);
            if (problem) problems.push(`${where}, job ${itemIndex + 1}: ${problem}`);
          } else if (field.kind === 'link' && linkProblem(value)) problems.push(`${where}, ${spec.items!.label.toLowerCase()} ${itemIndex + 1}: ${field.label.toLowerCase()} must start with https:// or /.`);
        }
      });
    }
  });
  return problems;
}

/** Empty optional text is left out, as the API stores it. */
export function cleanSections(sections: WebsiteSection[]): WebsiteSection[] {
  const clean = (values: Values, fields: FieldSpec[]): Values => {
    const result = { ...values };
    for (const { key, kind } of fields) {
      if (kind === 'link' && key !== 'video_url' && key !== 'apply_url' && typeof result[key] === 'string') {
        result[key] = result[key].trim();
      }
    }
    return Object.fromEntries(Object.entries(result).filter(([, value]) => value !== '' && value !== undefined));
  };
  return sections.map((section) => {
    const spec = SECTION_SPECS[section.type];
    const values = clean(section as unknown as Values, spec.fields);
    if (section.type === 'form_embed' && section.topics) values.topics = cleanTopics(section.topics);
    if (Array.isArray(values.items)) values.items = (values.items as Values[]).map((item) => clean(item, spec.items?.fields ?? []));
    return values as unknown as WebsiteSection;
  });
}

export function newSection(type: SectionType, existing: WebsiteSection[]): WebsiteSection {
  let n = existing.length + 1;
  const ids = new Set(existing.map((section) => section.id));
  while (ids.has(`${type.replace(/_/g, '-')}-${n}`)) n += 1;
  const id = `${type.replace(/_/g, '-')}-${n}`;
  const spec = SECTION_SPECS[type];
  const base: Values = { id, type };
  for (const field of spec.fields) if (field.required) base[field.key] = '';
  if (spec.items) base.items = [Object.fromEntries(spec.items.fields.filter((field) => field.required).map((field) => [field.key, '']))];
  if (type === 'form_embed') base.form_kind = 'contact';
  return base as unknown as WebsiteSection;
}
