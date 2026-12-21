// @vitest-environment jsdom
import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { DEMO_SITES } from './demo-sites';
import { PublicWebsite } from './PublicWebsite';
import type { WebsiteTemplateKey } from './types';

const BASE = '/website-preview';
const SENSITIVE_REMINDER = /Please don't include Social Security numbers, EINs, or bank account numbers/;

function renderSite(template: WebsiteTemplateKey, subPath = '') {
  const basePath = `${BASE}/${template}`;
  return render(
    <MemoryRouter initialEntries={[`${basePath}${subPath}`]}>
      <Routes>
        <Route path={`${basePath}/*`} element={<PublicWebsite data={DEMO_SITES[template]} basePath={basePath} />} />
      </Routes>
    </MemoryRouter>,
  );
}

describe('curated public Website templates', () => {
  let fetchMock: ReturnType<typeof vi.spyOn>;

  beforeEach(() => {
    fetchMock = vi.spyOn(globalThis, 'fetch');
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => { callback(0); return 0; });
  });

  afterEach(() => {
    cleanup();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it('uses the employer schema fallback, omits blank details and keeps a white hero button on light brands', () => {
    const data = structuredClone(DEMO_SITES.employer_business);
    data.canonical_origin = 'https://example.com';
    data.site.seo_metadata.schema_type = 'Unknown';
    data.site.branding = { layout_style: 'training_and_tours', primary_color: '#ffffee', address: '  ', contact_phone: '' };
    data.pages[0].sections = [{ type: 'hero', heading: 'Tours', cta_label: 'Book now', cta_url: '/contact' }];
    render(<MemoryRouter><PublicWebsite data={data} basePath="" /></MemoryRouter>);
    const schema = JSON.parse(document.head.querySelector('script[type="application/ld+json"]')!.textContent!);
    expect(schema['@type']).toBe('LocalBusiness');
    expect(schema).not.toHaveProperty('address');
    expect(schema).not.toHaveProperty('telephone');
    const button = screen.getByRole('link', { name: 'Book now' });
    expect(button.style.color).toBe('rgb(17, 24, 39)');
    expect(button.style.backgroundColor).toBe('rgb(255, 255, 255)');
  });

  it.each([
    ['accounting_tax_firm', ['', '/about', '/services', '/resources', '/contact', '/intake/business']],
    ['employer_business', ['', '/about', '/services', '/resources', '/contact']],
  ] as const)('renders every %s page from site data without calling the API', (template, paths) => {
    for (const subPath of paths) {
      renderSite(template, subPath);
      expect(screen.getAllByRole('heading', { level: 1 })).toHaveLength(1);
      expect(screen.queryByText("We couldn't find that page")).toBeNull();
      cleanup();
    }
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('shows the tax firm home, sets the page title and description, and links to the inquiry form', () => {
    renderSite('accounting_tax_firm');
    expect(screen.getByRole('heading', { level: 1, name: 'Clear answers for your taxes and your books' })).toBeTruthy();
    expect(document.title).toBe('Tax preparation and bookkeeping | Harbor Point Tax & Accounting');
    expect(document.head.querySelector('meta[name="description"]')?.getAttribute('content')).toMatch(/Individual and business tax preparation/);
    const inquiryLinks = screen.getAllByRole('link', { name: /Business tax inquiry|Start an inquiry/ });
    expect(inquiryLinks.every((link) => link.getAttribute('href') === `${BASE}/accounting_tax_firm/intake/business`)).toBe(true);
  });

  it('opens IRS resources in a new tab with a safe rel, and keeps the Business Tax Inquiry off employer sites', () => {
    renderSite('accounting_tax_firm', '/resources');
    const form2848 = screen.getByRole('link', { name: /Form 2848, Power of Attorney/ });
    expect(form2848.getAttribute('href')).toBe('https://www.irs.gov/forms-pubs/about-form-2848');
    expect(form2848.getAttribute('rel')).toBe('noopener noreferrer');
    cleanup();

    renderSite('employer_business', '/intake/business');
    expect(screen.getByRole('heading', { level: 1, name: "We couldn't find that page" })).toBeTruthy();
    expect(screen.queryByRole('form')).toBeNull();
  });

  it('reminds visitors not to send SSNs, EINs, or bank numbers only on tax forms', () => {
    for (const [template, subPath] of [['accounting_tax_firm', '/contact'], ['accounting_tax_firm', '/services'], ['accounting_tax_firm', '/intake/business'], ['employer_business', '/services'], ['employer_business', '/contact']] as const) {
      renderSite(template, subPath);
      expect(Boolean(screen.queryByText(SENSITIVE_REMINDER))).toBe(template === 'accounting_tax_firm');
      cleanup();
    }
  });

  it('renders custom service prices, jobs and safe application links in both menus and content', () => {
    const data = structuredClone(DEMO_SITES.employer_business);
    data.pages.push({
      page_key: 'custom-1', title: 'Workshops', slug: 'workshops', position: 5, visible: true, show_in_nav: true,
      sections: [
        { type: 'service_cards', items: [{ title: 'First aid', price: '$195', duration: '90 minutes' }, { title: 'Practice', price: '  ', duration: ' 2 days ' }] },
        { type: 'jobs_list', items: [
          { title: 'Trainer', summary: 'Teach workshops', apply_url: '/contact' },
          { title: 'Coach', summary: 'Coach students', location: ' Campus ', department: ' ', apply_url: 'mailto:jobs@example.test', apply_label: '   ' },
          { title: 'Assistant', summary: 'Support classes', apply_url: 'javascript:bad', apply_label: 'Invalid' },
        ] },
      ],
    });
    render(
      <MemoryRouter initialEntries={['/x/workshops/']}>
        <Routes><Route path="/x/*" element={<PublicWebsite data={data} basePath="/x" />} /></Routes>
      </MemoryRouter>,
    );
    expect(screen.getByText('$195 · 90 minutes')).toBeTruthy();
    expect(screen.getByText('Teach workshops')).toBeTruthy();
    expect(screen.getByText('2 days')).toBeTruthy();
    expect(screen.getByText('Campus')).toBeTruthy();
    expect(screen.getAllByRole('link', { name: 'Apply' }).map((link) => link.getAttribute('href'))).toEqual(['/x/contact', 'mailto:jobs@example.test']);
    expect(screen.queryByRole('link', { name: 'Invalid' })).toBeNull();
    for (const name of ['Main', 'Footer']) {
      expect(within(screen.getByRole('navigation', { name })).getByRole('link', { name: 'Workshops' })).toBeTruthy();
    }
  });

  it('checks required fields before sending and moves focus to the first problem', async () => {
    const user = userEvent.setup();
    renderSite('accounting_tax_firm', '/contact');

    await user.click(screen.getByRole('button', { name: 'Send message' }));

    expect(fetchMock).not.toHaveBeenCalled();
    const name = screen.getByLabelText(/Your name/);
    expect(name.getAttribute('aria-invalid')).toBe('true');
    expect(document.activeElement).toBe(name);
    expect(screen.getAllByText('This field is required.')).toHaveLength(3);
  });

  it('sends a business tax inquiry and confirms it right away, noting removed sensitive numbers', async () => {
    fetchMock.mockResolvedValue(Response.json({ status: 'received', reference: 'x', sensitive_data_removed: true }, { status: 201 }));
    const user = userEvent.setup();
    renderSite('accounting_tax_firm', '/intake/business');

    await user.type(screen.getByLabelText(/Your name/), 'Kai Synthetic');
    await user.type(screen.getByRole('textbox', { name: /^Email/ }), 'kai@example.test');
    await user.type(screen.getByLabelText(/Business name/), 'Kai Charters LLC');
    await user.selectOptions(screen.getByLabelText(/Business type/), 'llc');
    await user.click(screen.getByRole('checkbox', { name: 'Payroll' }));
    await user.click(screen.getByRole('radio', { name: 'Phone' }));
    await user.type(screen.getByLabelText(/Anything else/), 'First business return.');
    await user.click(screen.getByRole('button', { name: 'Send inquiry' }));

    const confirmation = await screen.findByRole('status');
    expect(within(confirmation).getByRole('heading', { name: 'Thanks, we got your message' })).toBeTruthy();
    expect(confirmation.textContent).toMatch(/removed what looked like a Social Security/);
    const body = JSON.parse(String(fetchMock.mock.calls[0][1]?.body));
    expect(body).toEqual({
      form_kind: 'business_tax_inquiry', source_path: '/intake/business', name: 'Kai Synthetic', email: 'kai@example.test',
      business_name: 'Kai Charters LLC', entity_type: 'llc', services: ['payroll'], preferred_contact: 'phone', message: 'First business return.',
    });
    expect(body).not.toHaveProperty('website_url');
  });

  it('shows server field errors from a 422 next to the field', async () => {
    fetchMock.mockResolvedValue(Response.json({ code: 'website_form_invalid', errors: { email: 'Enter an email address like name@example.com.' } }, { status: 422 }));
    const user = userEvent.setup();
    renderSite('employer_business', '/services');

    await user.type(screen.getByLabelText(/Your name/), 'Lee Synthetic');
    await user.type(screen.getByRole('textbox', { name: /^Email/ }), 'lee@example.test');
    await user.click(screen.getByRole('button', { name: 'Send my interest' }));

    await waitFor(() => expect(screen.getByRole('textbox', { name: /^Email/ }).getAttribute('aria-invalid')).toBe('true'));
    expect(screen.getByText('Enter an email address like name@example.com.')).toBeTruthy();
  });

  it('keeps the answers and offers the office phone and email when the form API is down', async () => {
    fetchMock.mockRejectedValue(new TypeError('Failed to fetch'));
    const user = userEvent.setup();
    renderSite('employer_business', '/contact');

    await user.type(screen.getByLabelText(/Your name/), 'Dana Synthetic');
    await user.type(screen.getByRole('textbox', { name: /^Email/ }), 'dana@example.test');
    await user.type(screen.getByLabelText(/How can we help/), 'Do you cater weddings?');
    await user.click(screen.getByRole('button', { name: 'Send message' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toMatch(/couldn't send your message right now/);
    expect(within(alert).getByRole('link', { name: 'Call (671) 555-0187' }).getAttribute('href')).toBe('tel:6715550187');
    expect(within(alert).getByRole('link', { name: 'Email hello@reef-and-rye.example.test' }).getAttribute('href')).toBe('mailto:hello@reef-and-rye.example.test');
    expect((screen.getByLabelText(/How can we help/) as HTMLTextAreaElement).value).toBe('Do you cater weddings?');
  });

  it('keeps the answers and asks for a shorter message when the API answers 413', async () => {
    fetchMock.mockResolvedValue(Response.json({ code: 'website_form_too_large' }, { status: 413 }));
    const user = userEvent.setup();
    renderSite('accounting_tax_firm', '/contact');

    await user.type(screen.getByLabelText(/Your name/), 'Dana Synthetic');
    await user.type(screen.getByRole('textbox', { name: /^Email/ }), 'dana@example.test');
    await user.type(screen.getByLabelText(/How can we help/), 'A long question');
    await user.click(screen.getByRole('button', { name: 'Send message' }));

    const message = screen.getByLabelText(/How can we help/) as HTMLTextAreaElement;
    await waitFor(() => expect(message.getAttribute('aria-invalid')).toBe('true'));
    expect(screen.getByText('Your message is too long to send. Shorten it and try again.')).toBeTruthy();
    expect(message.value).toBe('A long question');
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('starts each page with a fresh form instead of carrying answers over', async () => {
    const user = userEvent.setup();
    renderSite('accounting_tax_firm', '/services');
    await user.type(screen.getByLabelText(/Your name/), 'Dana Synthetic');
    expect(screen.getByLabelText(/Business or organization name/)).toBeTruthy();

    await user.click(within(screen.getAllByRole('navigation', { name: 'Main' })[0]).getByRole('link', { name: 'Contact' }));

    await screen.findByRole('heading', { level: 1, name: 'Contact' });
    expect((screen.getByLabelText(/Your name/) as HTMLInputElement).value).toBe('');
  });

  it('renders contact details as plain text when they are not safe link targets', () => {
    const data = structuredClone(DEMO_SITES.employer_business);
    data.site.branding.contact_email = 'hello@reef.example.test?bcc=everyone@example.test';
    data.site.branding.contact_phone = 'Ask at the counter';
    data.site.branding.logo_url = 'javascript:alert(1)';
    render(
      <MemoryRouter initialEntries={['/x/contact']}>
        <Routes><Route path="/x/*" element={<PublicWebsite data={data} basePath="/x" />} /></Routes>
      </MemoryRouter>,
    );
    const hrefs = screen.getAllByRole('link').map((link) => link.getAttribute('href') ?? '');
    expect(hrefs.some((href) => href.startsWith('mailto:') || href.startsWith('tel:'))).toBe(false);
    expect(screen.getAllByText('hello@reef.example.test?bcc=everyone@example.test').length).toBeGreaterThan(0);
    expect(document.querySelector('img')).toBeNull();
  });

  it('renders site content only as text: no raw HTML injection anywhere in the Website templates', () => {
    const dir = path.resolve(__dirname);
    const sources = readdirSync(dir).filter((file) => /\.tsx?$/.test(file) && !/\.test\.tsx?$/.test(file));
    for (const file of sources) {
      const source = readFileSync(path.join(dir, file), 'utf8');
      expect(source, file).not.toMatch(/dangerouslySetInnerHTML|innerHTML|outerHTML|insertAdjacentHTML|document\.write|new Function|eval\(/);
    }
  });
});
