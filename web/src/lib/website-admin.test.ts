// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import type { WebsiteRelease } from '@/services/website-admin';
import { analyticsProblem, choiceLabel, primaryColorFeedback, releaseDisplay, siteHostFor, sitesBaseDomain, slugProblem, usableDraft, websiteDraftStamp, websiteErrorMessage } from './website-admin';
import { cleanSections, fieldMax, httpsUrlProblem, linkProblem, SECTION_SPECS, sectionProblems } from './website-sections';

const release = (overrides: Partial<WebsiteRelease>): WebsiteRelease => ({
  id: 1, version_number: 1, status: 'live', current: false, rollback_eligible: false, content_sha256: null, file_count: null,
  published_by_id: null, published_at: null, deploy_id: null, deploy_url: null, notes: null, created_at: null, ...overrides,
});

describe('website admin helpers', () => {
  it('requires a matching public analytics identifier and provider', () => {
    const domain = ('a'.repeat(63) + '.').repeat(3) + 'b'.repeat(61);
    expect(analyticsProblem({ analytics_provider: 'plausible', analytics_id: domain })).toBeUndefined();
    expect(analyticsProblem({ analytics_provider: 'plausible', analytics_id: domain + 'b' })).toBeTruthy();
    expect(analyticsProblem({})).toBeUndefined();
    expect(analyticsProblem({ analytics_id: 'example.com' })).toBeTruthy();
    for (const [provider, valid, invalid] of [
      ['ga4', 'G-123456', 'G-12345'], ['ga4', 'G-ABCDEF01234567', 'G-ABCDEF012345678'],
      ['plausible', 'a-b.example.com', 'Example.com'], ['plausible', 'example.com', 'example.com/path'],
      ['cloudflare_web_analytics', '01af'.repeat(8), '01AF'.repeat(8)],
    ] as const) {
      expect(analyticsProblem({ analytics_provider: provider })).toBeTruthy();
      expect(analyticsProblem({ analytics_provider: provider, analytics_id: valid })).toBeUndefined();
      expect(analyticsProblem({ analytics_provider: provider, analytics_id: invalid })).toBeTruthy();
    }
  });

  it('suggests a brand color for the selected layout', () => {
    expect(primaryColorFeedback('invalid', 'employer_business', 'training_and_tours').text).toContain('#0f2942');
    expect(primaryColorFeedback('invalid', 'accounting_tax_firm', 'training_and_tours').text).toContain('#1d3a5f');
  });

  it('ignores blank topic lines before validating and saving', () => {
    const section = { type: 'form_embed', form_kind: 'contact', topics: [' Classes ', '', 'Events', '  '] } as const;
    const draft = { ...section, topics: [...section.topics] };
    expect(sectionProblems([draft], 'Contact')).toEqual([]);
    expect(cleanSections([draft])).toEqual([{ ...draft, topics: ['Classes', 'Events'] }]);
  });

  it('identifies the phone line that needs a label or valid number', () => {
    const phone = { label: 'Studio', number: '+1 (671) 555-0100', whatsapp: true };
    const section = { type: 'contact_details' as const, phones: [phone] };
    expect(sectionProblems([section], 'Contact')).toEqual([]);
    section.phones.push({ ...phone, label: '', number: '1234567x' });
    const problems = sectionProblems([section], 'Contact');
    expect(problems[0]).toContain('phone line 2: enter a label');
    expect(problems[1]).toContain('phone line 2: enter 7–15 digits');
  });

  it('checks custom addresses and job application links', () => {
    expect(slugProblem('summer-classes', [], 'custom')).toBeUndefined();
    for (const slug of ['admin', 'payroll', 'tax', 'contact', 'a', 'A-Z', 'a--b', 'x'.repeat(61)]) expect(slugProblem(slug, [], 'custom')).toBeTruthy();
    expect(sectionProblems([{ type: 'jobs_list', items: [{ title: 'Trainer', summary: 'Teach', apply_url: 'javascript:bad' }] }], 'Jobs')).toHaveLength(1);
  });

  it('allows a single mailbox only on job applications', () => {
    const valid = 'mailto:jobs+training@example.test';
    expect(linkProblem(valid, 'apply_url')).toBeNull();
    expect(linkProblem(valid)).toBeTruthy();
    for (const bad of ['mailto:user@example.com?subject=x', 'mailto: jobs@example.test', 'mailto:jobs%0a@example.test',
      'mailto:jobs@example.test\r\n', 'mailto:a,b@example.test', 'http://example.test', '//example.test', '/a/../b',
      '/%2e%2e/x', 'javascript:x', 'data:x', 'vbscript:x']) expect(linkProblem(bad, 'apply_url')).toBeTruthy();
  });

  it('builds the platform address only from a valid label and the configured domain', () => {
    expect(siteHostFor('harbor-tax', 'sites-platform.example.test')).toBe('harbor-tax.sites.sites-platform.example.test');
    expect(siteHostFor('sites', 'sites-platform.example.test')).toBeNull();
    expect(siteHostFor('xn--bad', 'sites-platform.example.test')).toBeNull();
    expect(siteHostFor('harbor-tax', null)).toBeNull();
    expect(sitesBaseDomain(null, { site_host_label: 'harbor', default_host: 'harbor.sites.sites-platform.example.test' })).toBe('sites-platform.example.test');
    expect(sitesBaseDomain(null, { site_host_label: 'harbor', default_host: null })).toBeNull();
  });

  it('names release states in plain words, telling the live release from replaced ones', () => {
    expect(releaseDisplay(release({ status: 'live', current: true })).label).toBe('Live now');
    expect(releaseDisplay(release({ status: 'live', current: false })).label).toBe('Replaced');
    expect(releaseDisplay(release({ status: 'rolled_back' })).label).toBe('Replaced');
    expect(releaseDisplay(release({ status: 'building' })).label).toBe('Publishing…');
    expect(releaseDisplay(release({ status: 'failed' })).variant).toBe('danger');
  });

  it('turns server validation positions into words and always says nothing was saved', () => {
    const error = new ApiError('Validation failed', 422, undefined, { errors: ['Sections sections[1].items[0].title is required'] });
    expect(websiteErrorMessage(error, 'fallback')).toBe('Section 2, entry 1: title is required Nothing was saved.');
    expect(websiteErrorMessage(new ApiError('The website host didn’t respond. Nothing changed on your live site.', 502), 'x'))
      .toBe('The website host didn’t respond. Nothing changed on your live site.');
    expect(websiteErrorMessage(new Error('boom'), 'It didn’t work.')).toBe('It didn’t work.');
  });

  it('explains brand color contrast', () => {
    expect(primaryColorFeedback('#1d3a5f', 'accounting_tax_firm').tone).toBe('ok');
    expect(primaryColorFeedback('#777777', 'accounting_tax_firm').tone).toBe('warn');
    expect(primaryColorFeedback('blue', 'employer_business').tone).toBe('warn');
  });

  it('checks sections the way the server does and leaves empty optional text out', () => {
    expect(sectionProblems([{ type: 'faq_list', items: [] }], 'About')).toEqual(['About, section 1 (Questions & answers): add at least one question.']);
    expect(sectionProblems([{ type: 'cta_banner', heading: 'Call us', cta_url: 'data:text/html,x' }], 'Home'))
      .toEqual(['Home, section 1 (Call to action): button link must start with https:// or /.']);
    expect(cleanSections([{ type: 'rich_text', heading: '', body: 'Hello' }])).toEqual([{ type: 'rich_text', body: 'Hello' }]);
  });

  it('refuses links and pictures with a user name or password, as the API does', () => {
    expect(linkProblem('https://user:secret@example.test/page')).not.toBeNull();
    expect(linkProblem('https://example.test/page')).toBeNull();
    expect(linkProblem('/contact')).toBeNull();
    expect(httpsUrlProblem('https://user@example.test/logo.png')).not.toBeNull();
    expect(httpsUrlProblem('http://example.test/logo.png')).not.toBeNull();
    expect(httpsUrlProblem('/logo.png')).not.toBeNull();
    expect(httpsUrlProblem('https://cdn.example.test/logo.png')).toBeNull();
    expect(httpsUrlProblem('')).toBeNull();
  });

  it('matches the API’s length limits for each section field', () => {
    const limit = (type: keyof typeof SECTION_SPECS, key: string) => fieldMax(SECTION_SPECS[type].fields.find((field) => field.key === key)!);
    expect(limit('hero', 'subheading')).toBe(200);
    expect(limit('contact_details', 'address')).toBe(200);
    expect(limit('contact_details', 'hours')).toBe(200);
    expect(limit('contact_details', 'note')).toBe(4000);
    expect(limit('rich_text', 'body')).toBe(4000);
    expect(limit('cta_banner', 'cta_url')).toBe(500);
  });

  it('only restores a draft that has the editor’s shape', () => {
    const state = { template_key: 'employer_business', branding: {}, seo_metadata: {}, pages: [{ page_key: 'home', title: 'Home', slug: '/', sections: [] }] };
    expect(usableDraft({ base_stamp: 's', state })).not.toBeNull();
    expect(usableDraft({ base_stamp: 's', state: { ...state, pages: 'oops' } })).toBeNull();
    expect(usableDraft({ base_stamp: 's', state: { ...state, template_key: 'other' } })).toBeNull();
    expect(usableDraft({ base_stamp: 's', state: { ...state, pages: [{ page_key: 'blog', title: 'x', sections: [] }] } })).toBeNull();
    expect(usableDraft({ base_updated_at: null, state })).toBeNull();
    expect(usableDraft('nonsense')).toBeNull();
  });

  it('changes the draft stamp when any page is saved, not only the site', () => {
    const site = { updated_at: '2026-12-01T00:00:00Z' };
    const before = websiteDraftStamp(site, [{ page_key: 'home', updated_at: 'a' }, { page_key: 'about', updated_at: 'b' }]);
    expect(websiteDraftStamp(site, [{ page_key: 'about', updated_at: 'b' }, { page_key: 'home', updated_at: 'a' }])).toBe(before);
    expect(websiteDraftStamp(site, [{ page_key: 'home', updated_at: 'a' }, { page_key: 'about', updated_at: 'c' }])).not.toBe(before);
  });

  it('turns form choice values into words and leaves free text alone', () => {
    expect(choiceLabel('sole_proprietor')).toBe('Sole proprietor');
    expect(choiceLabel('business_tax_return')).toBe('Business tax return');
    expect(choiceLabel('email')).toBe('Email');
    expect(choiceLabel('Payroll for 12 people')).toBe('Payroll for 12 people');
  });
});

it('checks incomplete video drafts and trims only ordinary links', () => {
  expect(sectionProblems([{ type: 'hero', heading: 'Sample', cta_url: ' /team ' }], 'Home')).toEqual([]);
  const missing = JSON.parse('[{"type":"video_embed","video_url":"https://vimeo.com/123"}]');
  expect(sectionProblems(missing, 'Home').join(' ')).toContain('video title');
  expect(sectionProblems([{ type: 'video_embed', title: 'Sample', video_url: ' https://vimeo.com/123 ' }], 'Home')).not.toEqual([]);
});

it('trims ordinary section and item links without repairing strict video or application URLs', () => {
  const video = ' https://vimeo.com/123 ';
  const apply = ' https://example.com/jobs ';
  expect(cleanSections([
    { type: 'hero', heading: 'Sample', image_url: ' /photo.webp ', cta_url: '  ' },
    { type: 'photo_gallery', items: [{ alt: 'Sample', image_url: ' https://example.com/a ' }] },
    { type: 'video_embed', title: 'Sample', video_url: video },
    { type: 'jobs_list', items: [{ title: 'Trainer', summary: 'Teach', apply_url: apply }] },
  ])).toEqual([
    { type: 'hero', heading: 'Sample', image_url: '/photo.webp' },
    { type: 'photo_gallery', items: [{ alt: 'Sample', image_url: 'https://example.com/a' }] },
    { type: 'video_embed', title: 'Sample', video_url: video },
    { type: 'jobs_list', items: [{ title: 'Trainer', summary: 'Teach', apply_url: apply }] },
  ]);
});
