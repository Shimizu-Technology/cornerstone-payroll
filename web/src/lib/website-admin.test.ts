// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { ApiError } from '@/services/api';
import type { WebsiteRelease } from '@/services/website-admin';
import { primaryColorFeedback, releaseDisplay, siteHostFor, sitesBaseDomain, websiteErrorMessage } from './website-admin';
import { cleanSections, sectionProblems } from './website-sections';

const release = (overrides: Partial<WebsiteRelease>): WebsiteRelease => ({
  id: 1, version_number: 1, status: 'live', current: false, rollback_eligible: false, content_sha256: null, file_count: null,
  published_by_id: null, published_at: null, deploy_id: null, deploy_url: null, notes: null, created_at: null, ...overrides,
});

describe('website admin helpers', () => {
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
});
