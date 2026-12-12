import type { WebsiteSiteData, WebsiteTemplateKey } from './types';

// Synthetic sample content for the two curated templates. Used by the
// preview route and the tests; every name, address and domain is made up.

const taxFirm: WebsiteSiteData = {
  site: {
    site_host_label: 'harbor-point-tax',
    template_key: 'accounting_tax_firm',
    branding: {
      display_name: 'Harbor Point Tax & Accounting',
      tagline: 'Tax preparation and bookkeeping for families and local businesses',
      primary_color: '#1d3a5f',
      accent_color: '#c08a2e',
      contact_email: 'office@harbor-point-tax.example.test',
      contact_phone: '(671) 555-0142',
      address: '200 Marine View Dr, Suite 4, Hagåtña, GU 96910',
      business_hours: 'Mon–Fri 8:30 AM–5:00 PM, Sat by appointment',
    },
    seo_metadata: {
      title_template: '%s | Harbor Point Tax & Accounting',
      default_description: 'Individual and business tax preparation, bookkeeping, and IRS notice help.',
    },
  },
  pages: [
    {
      page_key: 'home', title: 'Home', slug: '/', position: 0, visible: true,
      seo_title: 'Tax preparation and bookkeeping',
      sections: [
        {
          id: 'hero', type: 'hero', eyebrow: 'Now booking 2026 tax appointments',
          heading: 'Clear answers for your taxes and your books',
          subheading: 'We prepare individual and business returns, keep your books current, and help you respond to IRS letters without the stress.',
          cta_label: 'Send us a message', cta_url: '/contact',
          secondary_cta_label: 'Business tax inquiry', secondary_cta_url: '/intake/business',
        },
        {
          id: 'why', type: 'feature_list', heading: 'Why clients stay with us',
          items: [
            { title: 'Local and year-round', description: 'Our office is open after tax season, so questions never wait until next spring.' },
            { title: 'Plain-English advice', description: 'We explain what each form means and what you owe before you sign anything.' },
            { title: 'Secure document handling', description: 'Sensitive numbers go through our secure client portal, never email or web forms.' },
          ],
        },
        {
          id: 'services', type: 'service_cards', heading: 'What we do',
          items: [
            { title: 'Individual tax returns', description: 'Federal and territorial returns, dependents, and education credits.', cta_label: 'Start your intake', cta_url: '/intake' },
            { title: 'Business tax returns', description: 'Sole proprietors, partnerships, S corporations, and LLCs.', badge: 'Most requested', cta_label: 'Start an inquiry', cta_url: '/intake/business' },
            { title: 'Bookkeeping and payroll', description: 'Monthly reconciliations and payroll filings that stay on schedule.', cta_label: 'Learn more', cta_url: '/services' },
          ],
        },
        {
          id: 'cta', type: 'cta_banner', heading: 'Have a question before you book?',
          body: 'Send a short note and we will call or email you back within one business day.',
          cta_label: 'Contact the office', cta_url: '/contact',
        },
      ],
    },
    {
      page_key: 'about', title: 'About', slug: 'about', position: 1, visible: true,
      seo_description: 'Meet the team at Harbor Point Tax & Accounting.',
      sections: [
        {
          id: 'story', type: 'rich_text', heading: 'About our office',
          body: 'Harbor Point Tax & Accounting has helped island families and small businesses since 2009.\n\nOur preparers are IRS-credentialed and complete continuing education every year, so your return reflects current law.',
        },
        {
          id: 'values', type: 'feature_list', heading: 'How we work',
          items: [
            { title: 'You see the numbers first', description: 'We review every return with you before filing.' },
            { title: 'Fixed, upfront pricing', description: 'You get a quote before we start, not a surprise invoice.' },
          ],
        },
      ],
    },
    {
      page_key: 'services', title: 'Services', slug: 'services', position: 2, visible: true,
      sections: [
        {
          id: 'service-list', type: 'service_cards', heading: 'What we help with', intro: 'Every engagement starts with a free 15-minute call.',
          items: [
            { title: 'Individual returns', description: 'Wages, self-employment, rental income, and retirement distributions.' },
            { title: 'Business returns', description: 'Forms 1065, 1120-S, 1120, and Schedule C.', cta_label: 'Start an inquiry', cta_url: '/intake/business' },
            { title: 'Quarterly estimates', description: 'We calculate and remind you of each estimated payment.' },
            { title: 'IRS notice help', description: 'We read the letter, explain it, and respond for you with a power of attorney.' },
          ],
        },
        {
          id: 'faq', type: 'faq_list', heading: 'Common questions',
          items: [
            { question: 'What should I bring to my appointment?', answer: 'Last year\'s return, your W-2s and 1099s, and any letters from the IRS. We will send a checklist after you book.' },
            { question: 'Can you file an extension for me?', answer: 'Yes. Contact us before the filing deadline and we will file Form 4868 or Form 7004 for you.' },
          ],
        },
        {
          id: 'interest', type: 'form_embed', form_kind: 'interest', heading: 'Interested in a service?',
          intro: 'Tell us what you need and we will send pricing and next steps.', submit_label: 'Send my interest',
        },
      ],
    },
    {
      page_key: 'resource', title: 'Tax Resources', slug: 'resources', position: 3, visible: true,
      sections: [
        {
          id: 'forms', type: 'resource_links', heading: 'Forms and IRS resources',
          intro: 'Official IRS pages for the forms we ask clients about most.',
          items: [
            { title: 'Form 2848, Power of Attorney', url: 'https://www.irs.gov/forms-pubs/about-form-2848', label: 'IRS.gov', description: 'Lets us speak with the IRS for you about a notice or account.' },
            { title: 'Form 8821, Tax Information Authorization', url: 'https://www.irs.gov/forms-pubs/about-form-8821', label: 'IRS.gov', description: 'Lets us receive copies of your IRS transcripts.' },
            { title: 'Where\'s My Refund?', url: 'https://www.irs.gov/refunds', label: 'IRS.gov', description: 'Check the status of a federal refund.' },
          ],
        },
        {
          id: 'secure-note', type: 'rich_text', heading: 'Sending documents safely',
          body: 'Never email Social Security numbers, bank account numbers, or tax documents. After we talk, we send you a secure upload link.',
        },
      ],
    },
    {
      page_key: 'contact', title: 'Contact', slug: 'contact', position: 4, visible: true,
      sections: [
        { id: 'details', type: 'contact_details', heading: 'Visit or call', note: 'Walk-ins are welcome during business hours.' },
        { id: 'form', type: 'form_embed', form_kind: 'contact', heading: 'Send us a message', intro: 'We reply within one business day.' },
      ],
    },
  ],
};

const employer: WebsiteSiteData = {
  site: {
    site_host_label: 'reef-and-rye',
    template_key: 'employer_business',
    branding: {
      display_name: 'Reef & Rye Bakery',
      tagline: 'Fresh bread and island pastries, baked every morning',
      primary_color: '#8a3b12',
      accent_color: '#2f6f62',
      contact_email: 'hello@reef-and-rye.example.test',
      contact_phone: '(671) 555-0187',
      address: '48 Harbor Loop, Tamuning, GU 96913',
      business_hours: 'Tue–Sun 6:00 AM–2:00 PM',
    },
    seo_metadata: {
      title_template: '%s | Reef & Rye Bakery',
      default_description: 'A neighborhood bakery for bread, pastries, catering, and wholesale orders.',
    },
  },
  pages: [
    {
      page_key: 'home', title: 'Home', slug: '/', position: 0, visible: true,
      sections: [
        {
          id: 'hero', type: 'hero', eyebrow: 'Open six days a week',
          heading: 'Baked fresh before sunrise',
          subheading: 'Sourdough, pan de leche, and coconut rolls from our ovens to your table. Order ahead for catering and events.',
          cta_label: 'Ask about catering', cta_url: '/contact',
          secondary_cta_label: 'See what we offer', secondary_cta_url: '/services',
        },
        {
          id: 'highlights', type: 'feature_list', heading: 'Made the slow way',
          items: [
            { title: 'Local ingredients', description: 'Island coconut, calamansi, and flour milled for us every week.' },
            { title: 'Small batches', description: 'We bake several times a day so nothing sits on the shelf.' },
            { title: 'Catering for any size', description: 'From office breakfasts to weddings for two hundred.' },
          ],
        },
        {
          id: 'cta', type: 'cta_banner', heading: 'Planning an event?',
          body: 'Tell us the date and headcount and we will put together a menu.', cta_label: 'Start a catering request', cta_url: '/contact',
        },
      ],
    },
    {
      page_key: 'about', title: 'About', slug: 'about', position: 1, visible: true,
      sections: [
        {
          id: 'story', type: 'rich_text', heading: 'Our story',
          body: 'Reef & Rye started as a weekend market stall in 2016. Today our team of fourteen bakes for neighbors, cafés, and hotels across the island.\n\nWe pay fair wages, train apprentices, and close on Mondays so everyone gets a full weekend.',
        },
      ],
    },
    {
      page_key: 'services', title: 'Services', slug: 'services', position: 2, visible: true,
      sections: [
        {
          id: 'offer', type: 'service_cards', heading: 'What we offer',
          items: [
            { title: 'Retail bakery', description: 'Bread, pastries, and coffee at our Harbor Loop shop.' },
            { title: 'Catering', description: 'Breakfast trays, dessert tables, and custom cakes.', badge: 'Book 7 days ahead', cta_label: 'Request catering', cta_url: '/contact' },
            { title: 'Wholesale', description: 'Daily bread delivery for cafés and restaurants.' },
          ],
        },
        {
          id: 'interest', type: 'form_embed', form_kind: 'interest', heading: 'Wholesale or catering interest',
          intro: 'Tell us about your business or event and we will follow up with pricing.', submit_label: 'Send my interest',
        },
      ],
    },
    {
      page_key: 'resource', title: 'Resources', slug: 'resources', position: 3, visible: true,
      sections: [
        {
          id: 'links', type: 'resource_links', heading: 'Helpful links',
          items: [
            { title: 'Allergen guide', url: '/contact', description: 'Ask us for the allergen list for any item.' },
            { title: 'Careers', url: '/contact', description: 'We hire bakers and counter staff year-round.' },
          ],
        },
        {
          id: 'faq', type: 'faq_list', heading: 'Questions we hear often',
          items: [
            { question: 'Do you make gluten-free bread?', answer: 'We bake a gluten-free loaf on Fridays. Our kitchen handles wheat, so it is not safe for celiac disease.' },
            { question: 'How far ahead should I order a cake?', answer: 'Three days for standard cakes and two weeks for tiered cakes.' },
          ],
        },
      ],
    },
    {
      page_key: 'contact', title: 'Contact', slug: 'contact', position: 4, visible: true,
      sections: [
        { id: 'details', type: 'contact_details', heading: 'Find us' },
        { id: 'form', type: 'form_embed', form_kind: 'contact', heading: 'Send us a message', intro: 'Catering, wholesale, or just a question, we read every note.' },
      ],
    },
  ],
};

export const DEMO_SITES: Record<WebsiteTemplateKey, WebsiteSiteData> = {
  accounting_tax_firm: taxFirm,
  employer_business: employer,
};
