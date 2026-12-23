# frozen_string_literal: true

require "rails_helper"

# p3.08 (#989): the static bundle is self-contained, escapes every tenant
# value, drops unsafe links, carries SEO files and the /portal redirect, and
# renders deterministically so its sha256 is a stable artifact fingerprint.
RSpec.describe WebsiteStaticBundle do
  let(:base_domain) { "sites-platform.example.test" }
  let(:api_origin) { "https://forms-api.example.test" }
  let(:portal_url) { "https://harbor.portal.portal-platform.example.test" }
  let(:pages) do
    [
      {
        "page_key" => "home", "title" => "Home", "slug" => "/", "position" => 0, "seo_title" => nil,
        "seo_description" => "Tax help for island businesses.",
        "sections" => [
          { "type" => "hero", "heading" => "Harbor Tax <script>alert(1)</script>", "subheading" => "We file on time & right.",
            "cta_label" => "Contact us", "cta_url" => "/contact", "secondary_cta_label" => "Bad", "secondary_cta_url" => "javascript:alert(1)" },
          { "type" => "service_cards", "heading" => "Services",
            "items" => [
              { "title" => "Returns", "description" => "\"><img src=x onerror=alert(1)>", "cta_label" => "Climb", "cta_url" => "/../../etc" },
              { "title" => "Payroll", "cta_label" => "Elsewhere", "cta_url" => "//evil.example.test/x" }
            ] },
          { "type" => "contact_details", "heading" => "Reach us", "email" => "not an email<script>", "phone" => "+1 (671) 555-0100" }
        ]
      },
      {
        "page_key" => "contact", "title" => "Contact", "slug" => "contact", "position" => 4,
        "sections" => [ { "type" => "form_embed", "form_kind" => "contact", "heading" => "Get in touch" } ]
      }
    ]
  end
  let(:snapshot) do
    {
      "format" => described_class::FORMAT,
      "generated_at" => "2026-12-01T10:00:00Z",
      "site" => {
        "id" => 1, "site_host_label" => "harbor-tax", "template_key" => "accounting_tax_firm",
        "branding" => { "display_name" => "Harbor Tax", "primary_color" => "#777777", "contact_email" => "office@harbor-tax.example.test",
                        "contact_phone" => "671-555-0100", "logo_url" => "javascript:alert(1)" },
        "seo_metadata" => { "title_template" => "%s | Harbor Tax", "og_image_url" => "https://cdn.example.test/og.png" }
      },
      "pages" => pages,
      "hosts" => { "default" => "harbor-tax.sites.#{base_domain}", "canonical" => "www.harbor-tax.example.test", "custom" => [] },
      "api_origin" => api_origin,
      "portal_url" => portal_url,
      "redirects" => [ { "from" => "/returns/:id", "to" => "#{portal_url}/returns/:id", "status" => 301 } ]
    }
  end

  subject(:bundle) { described_class.build(snapshot) }

  it "rejects private image fallbacks even if an upload takes precedence" do
    [ "/api/v1/media/1", "https://example.com/a?X-Amz-Signature=sample", "https://sample.r2.dev/logo" ].each do |url|
      pages.first["sections"].first["image_url"] = url
      expect { described_class.build(snapshot) }.to raise_error(described_class::Invalid, /public image/)
    end
  end

  it "defaults the employer schema and compact card and supports an external icon" do
    snapshot["site"]["template_key"] = "employer_business"
    snapshot["site"]["seo_metadata"] = { "favicon_url" => "https://example.com/icon.png" }
    doc = Nokogiri::HTML(bundle.files.fetch("/index.html"))
    expect(doc.at_css('link[rel="icon"]')["href"]).to eq("https://example.com/icon.png")
    expect(doc.at_css('meta[name="twitter:card"]')["content"]).to eq("summary")
    expect(JSON.parse(doc.at_css('script[type="application/ld+json"]').text)["@type"]).to eq("LocalBusiness")
  end

  it "keeps JSON-LD parseable and inert even for hostile snapshot text" do
    value = "</script><script>alert(1)</script><!--\u2028\u2029"
    pages.first["seo_description"] = value
    html = bundle.files.fetch("/index.html")
    expect(html).not_to include("</script><script>alert")
    data = JSON.parse(Nokogiri::HTML(html).at_css('script[type="application/ld+json"]').text)
    expect(data).to include("description" => value, "@type" => "AccountingService")
    expect(bundle.files).not_to have_key("/assets/analytics.js")
    expect(bundle.files.fetch("/_headers")).to eq(described_class.build(snapshot.merge("format" => 4)).files.fetch("/_headers"))
  end

  [
    [ "plausible", "example.com", "plausible.io", "plausible.io", 'data-domain="example.com"' ],
    [ "cloudflare_web_analytics", "a" * 32, "static.cloudflareinsights.com", "cloudflareinsights.com", %("token":"#{"a" * 32}") ],
    [ "ga4", "G-ABC123", "www.googletagmanager.com", "www.google-analytics.com https://region1.google-analytics.com", 'data-ga-id="G-ABC123"' ]
  ].each do |provider, id, script, connect, attribute|
    it "limits #{provider} to its own script and collection hosts" do
      snapshot["site"]["seo_metadata"].merge!("analytics_provider" => provider, "analytics_id" => id)
      headers = bundle.files.fetch("/_headers")
      expect(headers).to include("script-src 'self' https://#{script};", "connect-src #{api_origin} https://#{connect};")
      expect(headers).not_to include("unsafe-inline")
      expect(bundle.files.fetch("/index.html")).to include(attribute, "https://#{script}/")
      expect(bundle.files.key?("/assets/analytics.js")).to eq(provider == "ga4")
    end
  end

  # Fingerprints generated with the pre-custom-page renderer at 051b2c90d.
  # Tied positions, an empty footer and padded text exercise byte-level differences.
  let(:historical) do
    {
      "format" => 1, "generated_at" => "2026-12-01T10:00:00Z",
      "site" => { "site_host_label" => "harbor-finch", "template_key" => "employer_business", "branding" => {}, "seo_metadata" => {} },
      "hosts" => { "canonical" => "harbor-finch.example.test" }, "api_origin" => "https://forms.example.test",
      "pages" => [
        { "page_key" => "home", "title" => "Home", "slug" => "/", "position" => 0,
          "sections" => [ { "type" => "service_cards", "items" => [ { "title" => "Training", "description" => "  Workshops  " } ] } ] },
        { "page_key" => "contact", "title" => "Contact", "slug" => "contact", "position" => 0,
          "sections" => [ { "type" => "form_embed", "form_kind" => "contact" } ] }
      ]
    }
  end

  it "rebuilds the exact format 1 employer and tax artifacts for rollback" do
    legacy = described_class.build(historical)
    expect(legacy.sha256).to eq("0c674907a099cdefad91c38bff25bf5d1f36a2fa51fff230224cd5cdba3f1e7a")
    expect(legacy.files.fetch("/contact/index.html")).to include("Social Security")
    expect(legacy.files.fetch("/assets/site.css")).not_to include(".nav-wide ul{flex-wrap:nowrap")
    historical["site"]["template_key"] = "accounting_tax_firm"
    expect(described_class.build(historical).sha256).to eq("b49e2c082adfa2a9403f04a3ee35ad24cbe48ae9585543d30875bfd943c95dc1")
  end

  it "renders the directory, social profiles and topic choices in format 4" do
    snapshot["format"] = 4
    snapshot["site"]["branding"]["social_links"] = [ { "platform" => "instagram", "url" => "https://instagram.com/studio" } ]
    pages.first["sections"].last["phones"] = [ { "number" => "+1 (671) 555-0100", "whatsapp" => true, "label" => "Studio" } ]
    pages.last["sections"].first["topics"] = [ "Classes & events" ]
    expect(described_class.build(snapshot).sha256).to eq("02f32b5fcbcfd018b4186584cede113565a1b56fce4e1e69c10db1da919a57af")
    files = described_class.build(snapshot).files
    expect(files.fetch("/index.html")).to include("https://wa.me/16715550100", "tel:+16715550100")
    expect(files.fetch("/index.html").scan('href="https://instagram.com/studio"').size).to eq(2)
    contact = Nokogiri::HTML(files.fetch("/contact/index.html"))
    topic = contact.at_css(".field > select[name='topic']")
    expect(topic.parent.at_css("label[for='#{topic['id']}']").text).to eq("Topic (optional)")
    expect(topic.css("option").map(&:text)).to eq([ "Choose a topic", "Classes & events" ])
    expect(topic.parent.at_css(".field-error[data-error-for='topic']")["id"]).to eq(topic["aria-describedby"])
  end

  it "publishes format 2 with responsive menus and tax-only reminders, and rejects unknown formats" do
    expect(described_class::FORMAT).to eq(5)
    expect(described_class.build(historical.merge("format" => 3)).sha256).to eq("f747ef4de54d12cd695652a667156c90d573ac789382391cce443c3b6b35ffcd")
    current = described_class.build(historical.merge("format" => 2))
    # Captured from the format 2 renderer at 8e8b40004.
    expect(current.sha256).to eq("78ea695f339ab4a49b3bb1db5cd5660204b27d31e978ecdbc2e9a99e457fa4b7")
    expect(current.files.fetch("/assets/site.css")).to include(".nav-wide ul{flex-wrap:nowrap")
    expect(current.files.fetch("/contact/index.html")).not_to include("Social Security")
    expect { described_class.build(historical.merge("format" => 99)) }.to raise_error(WebsiteStaticBundle::Invalid, /Unsupported/)
  end

  it "publishes custom routes, menu links, service details and jobs without tax prompts" do
    snapshot["site"]["template_key"] = "employer_business"
    pages << { "page_key" => "custom-1", "title" => "Opportunities", "slug" => "join-us", "position" => 2,
      "sections" => [
        { "type" => "service_cards", "items" => [ { "title" => "Training", "price" => "$195", "duration" => "2 days" } ] },
        { "type" => "jobs_list", "items" => [ { "title" => "Instructor", "summary" => "Teach classes", "apply_url" => "/contact" } ] },
        { "type" => "form_embed", "form_kind" => "interest" }
      ] }
    pages.last["show_in_nav"] = true
    pages[1]["show_in_nav"] = false
    html = bundle.files.fetch("/join-us/index.html")
    expect(html).to include("$195 · 2 days", "<h3>Instructor</h3>", "Teach classes", ">Apply</a>")
    expect(html).not_to include("Social Security", "-reminder")
    expect(bundle.files.fetch("/contact/index.html")).not_to include("Social Security")
    expect(bundle.files.fetch("/sitemap.xml")).to include("/join-us/")
    expect(html.scan(%r{<nav.*?</nav>}m)).to all(include('href="/join-us/"'))
    expect(html.scan(%r{<nav.*?</nav>}m).join).not_to include('href="/contact/"')
  end

  it "omits empty footer lines when the template has no custom menu or contact facts" do
    snapshot["site"]["branding"] = {}
    footer = bundle.files.fetch("/index.html")[%r{<footer.*?</footer>}m]
    expect(footer).not_to include("\n\n", 'aria-label="Footer"')
  end

  it "places custom navigation after contact facts and renders a checked job mailbox" do
    pages << { "page_key" => "jobs", "slug" => "jobs", "title" => "Jobs", "sections" => [
      { "type" => "jobs_list", "items" => [ { "title" => "Instructor", "summary" => "Teach classes",
        "apply_label" => "  ", "apply_url" => "mailto:jobs@example.test" } ] }
    ] }
    html = bundle.files.fetch("/jobs/index.html")
    expect(html).to include('href="mailto:jobs@example.test">Apply</a>')
    expect(html).to match(/<footer.*footer-name.*class="facts".*aria-label="Footer"/m)
  end

  it "rejects custom route collisions and raw markup even in a damaged snapshot" do
    custom = { "page_key" => "custom-1", "title" => "Jobs", "slug" => "admin", "sections" => [] }
    pages << custom
    expect { described_class.build(snapshot) }.to raise_error(WebsiteStaticBundle::Invalid, /address/)
    custom["slug"] = "jobs"
    custom["sections"] = [ { "type" => "rich_text", "body" => "<script>bad()</script>" } ]
    expect { described_class.build(snapshot) }.to raise_error(WebsiteStaticBundle::Invalid, /content/)
  end

  it "retains the reminder on accounting sites" do
    expect(bundle.files.fetch("/contact/index.html")).to include("Social Security")
  end

  it "builds every page, SEO file, asset, and host file" do
    expect(bundle.files.keys).to contain_exactly(
      "/index.html", "/contact/index.html", "/intake/business/index.html", "/404.html", "/portal/index.html",
      "/assets/site.css", "/assets/site.js", "/sitemap.xml", "/robots.txt", "/_headers", "/_redirects"
    )
  end

  it "escapes tenant text and drops unsafe links, logos, and contact hrefs" do
    page = bundle.files.fetch("/index.html")
    # The embedded site data is inert JSON (checked below); the markup is the rest.
    html = page.sub(%r{<script type="application/json" id="tenant-site-data">.*?</script>}m, "")
    expect(html).not_to include("<script>alert(1)</script>")
    expect(html).to include("Harbor Tax &lt;script&gt;alert(1)&lt;/script&gt;")
    expect(html).not_to include("<img src=x")
    expect(html).to include("&quot;&gt;&lt;img src=x onerror=alert(1)&gt;")
    expect(html).not_to match(/javascript:/i)
    expect(html).not_to include("evil.example.test")
    expect(html).not_to include("/etc")
    expect(html).to include(%(href="/contact"))
    expect(html).to include(%(href="tel:+16715550100"))
    expect(html).not_to include("mailto:not")
    # The only script is the bundle's own; the site data is inert JSON.
    expect(page.scan(/<script\b[^>]*>/)).to eq([ %(<script src="/assets/site.js" defer>), %(<script type="application/ld+json">), %(<script type="application/json" id="tenant-site-data">) ])
    data = page[%r{<script type="application/json" id="tenant-site-data">(.*?)</script>}m, 1]
    expect(data).not_to include("<")
    expect(JSON.parse(data).dig("site", "site_host_label")).to eq("harbor-tax")
  end

  it "keeps brand colors readable, using the template default when contrast is too low" do
    css = bundle.files.fetch("/assets/site.css")
    expect(css).to include("--primary:#1d3a5f;--on-primary:#ffffff")
    colors = WebsiteStaticBundle::PageRenderer.site_colors("#1a365d", nil, { primary: "#1d3a5f", accent: "#a16207" })
    expect(WebsiteStaticBundle::PageRenderer.contrast_ratio(colors.primary, colors.on_primary)).to be >= 4.5
    expect(WebsiteStaticBundle::PageRenderer.contrast_ratio(colors.ink, "#ffffff")).to be >= 4.5
    yellow = WebsiteStaticBundle::PageRenderer.site_colors("#ffff00", nil, { primary: "#1d3a5f", accent: "#a16207" })
    expect(yellow).to have_attributes(primary: "#ffff00", on_primary: "#111827", ink: "#111827")
  end

  it "adds SEO metadata, a sitemap and robots.txt on the canonical host" do
    contact = bundle.files.fetch("/contact/index.html")
    expect(contact).to include("<title>Contact | Harbor Tax</title>")
    expect(contact).to include(%(<link rel="canonical" href="https://www.harbor-tax.example.test/contact/">))
    expect(contact).to include(%(<meta property="og:image" content="https://cdn.example.test/og.png">))
    expect(bundle.files.fetch("/sitemap.xml")).to include("<loc>https://www.harbor-tax.example.test/contact/</loc><lastmod>2026-12-01</lastmod>")
    expect(bundle.files.fetch("/robots.txt")).to eq("User-agent: *\nAllow: /\nSitemap: https://www.harbor-tax.example.test/sitemap.xml\n")

    hidden = described_class.build(snapshot.deep_merge("site" => { "seo_metadata" => { "robots_index" => false } }))
    expect(hidden.files.fetch("/robots.txt")).to eq("User-agent: *\nDisallow: /\n")
    expect(hidden.files.fetch("/index.html")).to include(%(<meta name="robots" content="noindex, nofollow">))
  end

  it "redirects /portal to the configured portal host and carries tenant migration rules" do
    expect(bundle.files.fetch("/_redirects")).to eq(
      "/portal #{portal_url} 302\n/portal/* #{portal_url}/:splat 302\n/returns/:id #{portal_url}/returns/:id 301\n"
    )
    expect(bundle.files.fetch("/portal/index.html")).to include(%(<meta http-equiv="refresh" content="0; url=#{portal_url}">))

    without_portal = described_class.build(snapshot.merge("portal_url" => nil, "redirects" => []))
    expect(without_portal.files).not_to have_key("/portal/index.html")
    expect(without_portal.files.fetch("/_redirects")).to eq("")
  end

  it "points forms at the configured API origin only, with no API call on page load" do
    contact = bundle.files.fetch("/contact/index.html")
    expect(contact).to include(%(<meta name="website-form-endpoint" content="#{api_origin}/api/v1/public/website_forms">))
    expect(contact).to include("Please don&#39;t include Social Security numbers")
    expect(contact).to include("office@harbor-tax.example.test") # offline fallback
    expect(bundle.files.fetch("/_headers")).to include("connect-src #{api_origin};", "script-src 'self'", "frame-ancestors 'none'")
    expect(bundle.files.fetch("/assets/site.js")).to include("credentials: 'omit'", "new window.AbortController()", "var SEND_TIMEOUT_MS = 15000;",
      "window.clearTimeout(timer);")
    expect(bundle.files.fetch("/index.html")).not_to include(api_origin.delete_prefix("https://") + "/api/v1/public/tenant")
  end

  it "renders deterministically so the sha256 fingerprints the artifact" do
    again = described_class.build(JSON.parse(snapshot.to_json))
    expect(again.sha256).to eq(bundle.sha256)
    expect(described_class.build(snapshot.merge("generated_at" => "2026-12-02T10:00:00Z")).sha256).not_to eq(bundle.sha256)
  end

  it "only offers the Business Tax Inquiry page to tax firms" do
    employer = described_class.build(snapshot.deep_merge("site" => { "template_key" => "employer_business" }))
    expect(employer.files).not_to have_key("/intake/business/index.html")
  end

  it "refuses a snapshot without pages or a canonical host" do
    expect { described_class.build(snapshot.merge("pages" => [])) }.to raise_error(described_class::Invalid)
    expect { described_class.build(snapshot.merge("hosts" => {})) }.to raise_error(described_class::Invalid)
  end

  it "refuses a snapshot whose canonical host or portal URL isn't a plain host or https origin" do
    expect { described_class.build(snapshot.merge("hosts" => { "canonical" => "evil.example.test/\"><script>" })) }
      .to raise_error(described_class::Invalid, /canonical/)
    expect { described_class.build(snapshot.merge("portal_url" => "#{portal_url}/x y")) }.to raise_error(described_class::Invalid, /portal/)
    expect { described_class.build(snapshot.merge("portal_url" => "javascript:alert(1)")) }.to raise_error(described_class::Invalid, /portal/)
    expect { described_class.build(snapshot.merge("redirects" => [ { "from" => "/a", "to" => "/b\n/c", "status" => 301 } ])) }
      .to raise_error(described_class::Invalid, /whitespace/)
  end

  it "drops links with malformed escapes or invalid UTF-8, like the React templates" do
    page = pages.first.merge("sections" => [
      { "type" => "cta_banner", "heading" => "Go", "cta_label" => "Bad escape", "cta_url" => "/a%zz" },
      { "type" => "cta_banner", "heading" => "Go", "cta_label" => "Bad bytes", "cta_url" => "/a%ff" },
      { "type" => "cta_banner", "heading" => "Go", "cta_label" => "Encoded climb", "cta_url" => "/%2e%2e/x" },
      { "type" => "cta_banner", "heading" => "Go", "cta_label" => "Fine", "cta_url" => "/caf%C3%A9" }
    ])
    html = described_class.build(snapshot.merge("pages" => [ page ])).files.fetch("/index.html")
      .sub(%r{<script type="application/json" id="tenant-site-data">.*?</script>}m, "")
    expect(html).not_to include("Bad escape", "Bad bytes", "Encoded climb")
    expect(html).to include(%(href="/caf%C3%A9"))
  end

  it "keeps title templates literal and leaves /portal to the portal redirect" do
    tricky = snapshot.deep_merge("site" => { "seo_metadata" => { "title_template" => "%s | Office" } })
    tricky["pages"] = pages.map { |page| page.merge("title" => 'Rates \\& \\1 fees') } +
      [ { "page_key" => "resource", "title" => "Portal info", "slug" => "portal", "position" => 3, "sections" => [] } ]
    bundle = described_class.build(tricky)
    expect(bundle.files.fetch("/contact/index.html")).to include('<title>Rates \\&amp; \\1 fees | Office</title>')
    expect(bundle.files.fetch("/portal/index.html")).to include("http-equiv=\"refresh\"")
    expect(bundle.files.fetch("/sitemap.xml")).not_to include("/portal/")
    expect(bundle.files.fetch("/index.html")).not_to include("Portal info")
  end

  describe WebsiteRedirectManifest do
    it "refuses case, dot-segment, and encoded tricks aimed at reserved paths" do
      [ "/Portal", "/PORTAL/*", "/./portal", "/a/../portal", "/Assets/x", "/a/./b", "//portal", "//portal/*", "//assets/site.js",
        "//_redirects", "//", "//*" ].each do |from|
        expect { described_class.normalize_tenant_rules([ { from: from, to: "/" } ]) }.to raise_error(described_class::Invalid), from
      end
    end

    it "keeps placeholders out of a target's scheme, host, and port" do
      [
        "https://:host.com/:splat", "https://x:splat.example.test/", "https://example.test::port/", "https://user@example.test/",
        "https://example.test:8443/x", "https://exa mple.test/", "https://example.test/a b", "https://example.test/\tb",
        "/a/../b", "/./b", "//evil.example.test/x", "https:example.test"
      ].each do |to|
        expect { described_class.normalize_tenant_rules([ { from: "/old/:id", to: to } ]) }.to raise_error(described_class::Invalid), to
      end
      expect(described_class.normalize_tenant_rules([ { from: "/old/:id", to: "https://portal.example.test/returns/:id?from=:splat" } ]))
        .to eq([ { "from" => "/old/:id", "to" => "https://portal.example.test/returns/:id?from=:splat", "status" => 301 } ])
    end

    it "validates tenant rules and refuses reserved paths, scripts, and line injection" do
      expect(described_class.normalize_tenant_rules([ { from: "/admin/*", to: "/contact", status: "302" } ]))
        .to eq([ { "from" => "/admin/*", "to" => "/contact", "status" => 302 } ])

      expect { described_class.normalize_tenant_rules([ { from: "/portal/x", to: "/" } ]) }
        .to raise_error(described_class::Invalid, /cannot change/)
      expect { described_class.normalize_tenant_rules([ { from: "/a b", to: "/" } ]) }.to raise_error(described_class::Invalid, /from/)
      expect { described_class.normalize_tenant_rules([ { from: "/a", to: "javascript:alert(1)" } ]) }.to raise_error(described_class::Invalid, /to/)
      expect { described_class.normalize_tenant_rules([ { from: "/a", to: "/b\n/c /d 200" } ]) }.to raise_error(described_class::Invalid, /to/)
      expect { described_class.normalize_tenant_rules([ { from: "/a", to: "/b", status: 200 } ]) }.to raise_error(described_class::Invalid, /status/)
      expect { described_class.normalize_tenant_rules([ { from: "/a", to: "/b" }, { from: "/A", to: "/c" } ]) }
        .to raise_error(described_class::Invalid, /repeats/)
    end

    it "lets only platform rules cover /portal paths, and never the bundle's own files" do
      rule = { from: "/portal/returns/:legacy_id", to: "https://api.example.test/x?legacy_id=:legacy_id", status: 302 }
      expect { described_class.normalize_tenant_rules([ rule ]) }.to raise_error(described_class::Invalid, /cannot change/)
      expect(described_class.normalize_platform_rules([ rule ]).sole).to include("from" => "/portal/returns/:legacy_id")

      [ "/assets/site.js", "/_redirects", "/_headers", "/sitemap.xml", "/robots.txt", "/./portal" ].each do |from|
        expect { described_class.normalize_platform_rules([ { from: from, to: "/" } ]) }.to raise_error(described_class::Invalid), from
      end
      expect { described_class.normalize_platform_rules([ { from: "/a", to: "javascript:alert(1)" } ]) }
        .to raise_error(described_class::Invalid, /to/)
    end

    it "lets only platform rules match a query parameter, as plain name=:placeholder pairs" do
      rule = { from: "/staff/sign-in", query: { "return_to" => ":return_to" },
               to: "https://api.example.test/r?kind=staff_sign_in&return_to=:return_to", status: 302 }
      expect { described_class.normalize_tenant_rules([ rule ]) }.to raise_error(described_class::Invalid, /unsupported keys: query/)

      rules = described_class.normalize_platform_rules([ rule, rule.except(:query).merge(to: "https://api.example.test/r") ])
      expect(described_class.redirects_file(rules)).to eq(
        "/staff/sign-in return_to=:return_to https://api.example.test/r?kind=staff_sign_in&return_to=:return_to 302\n" \
        "/staff/sign-in https://api.example.test/r 302\n"
      )
      expect { described_class.normalize_platform_rules([ rule, rule ]) }.to raise_error(described_class::Invalid, /repeats/)

      [ {}, [ "return_to" ], { "return_to" => "x" }, { "return to" => ":return_to" }, { "return_to" => ":return_to 200" },
        { "Return_To" => ":return_to" }, { "return_to" => ":return_to\n/evil" }, { "a" => ":a", "b" => ":b", "c" => ":c", "d" => ":d" },
        { "return_to" => "javascript:alert(1)" } ].each do |query|
        expect { described_class.normalize_platform_rules([ rule.merge(query: query) ]) }
          .to raise_error(described_class::Invalid, /query/), query.inspect
      end
    end
  end

  describe "platform (legacy) redirect rules" do
    let(:platform) do
      [
        { "from" => "/portal/returns/:legacy_id", "to" => "https://forms-api.example.test/legacy?legacy_id=:legacy_id", "status" => 302 },
        { "from" => "/portal", "to" => "#{portal_url}/returns", "status" => 302 },
        { "from" => "/admin/*", "to" => "https://staff.example.test/tax", "status" => 302 }
      ]
    end

    it "go first, ahead of /portal and tenant rules, and a later rule for the same path is dropped" do
      built = described_class.build(snapshot.merge("platform_redirects" => platform))

      expect(built.files.fetch("/_redirects")).to eq(<<~REDIRECTS)
        /portal/returns/:legacy_id https://forms-api.example.test/legacy?legacy_id=:legacy_id 302
        /portal #{portal_url}/returns 302
        /admin/* https://staff.example.test/tax 302
        /portal/* #{portal_url}/:splat 302
        /returns/:id #{portal_url}/returns/:id 301
      REDIRECTS
      expect(built.sha256).to eq(described_class.build(snapshot.merge("platform_redirects" => platform)).sha256)
      # A snapshot without platform rules builds exactly as before.
      expect(described_class.build(snapshot.merge("platform_redirects" => [])).sha256).to eq(bundle.sha256)
    end

    it "can never redirect a published page or smuggle an unchecked rule" do
      [ "/contact", "/contact/", "/CONTACT", "/" ].each do |from|
        expect { described_class.build(snapshot.merge("platform_redirects" => [ { "from" => from, "to" => "/x", "status" => 302 } ])) }
          .to raise_error(described_class::Invalid, /cannot cover a published page/), from
      end
      expect { described_class.build(snapshot.merge("platform_redirects" => [ { "from" => "/assets/*", "to" => "/x", "status" => 302 } ])) }
        .to raise_error(described_class::Invalid, /cannot change/)
    end
  end

  it "renders legacy HTTPS images, card thumbnails and a reduced-motion video poster only in format 3" do
    bytes = "movie".b
    sha = Digest::SHA256.hexdigest(bytes)
    path = "/assets/media/#{sha}.mp4"
    snapshot["media"] = [ { "id" => 5, "bundle_path" => path, "sha256" => sha, "alt_text" => "Sample" } ]
    pages.first["sections"] = [ { "type" => "hero", "heading" => "Sample", "image_url" => "https://example.test/sample.jpg",
      "image_alt" => "Harbor", "video_media_asset_id" => 5 } ]
    [ 1, 2 ].each do |format|
      snapshot["format"] = format
      historical = described_class.build(snapshot)
      expect(historical.files["/index.html"]).not_to include("<video", 'alt="Harbor"')
      expect(historical.files["/_headers"]).not_to match(/frame-src|media-src/)
      expect(historical.files["/assets/site.css"]).not_to include(".visual video")
      expect(historical.files).not_to have_key(path)
    end
    snapshot["format"] = 3
    result = described_class.build(snapshot, media_loader: ->(_entry) { bytes })
    expect(result.files["/index.html"]).to include('alt="Harbor"', 'poster="https://example.test/sample.jpg"',
      "muted autoplay loop playsinline", path, "(prefers-reduced-motion: no-preference)")
    expect(result.files["/assets/site.css"]).to include("prefers-reduced-motion:reduce")
  end

  it "counts a shared media path once and places office facts with hero copy" do
    bytes = "sample".b
    sha = Digest::SHA256.hexdigest(bytes)
    snapshot["media"] = [ 1, 2 ].map do |id|
      { "id" => id, "bundle_path" => "/assets/media/#{sha}.webp", "sha256" => sha, "byte_size" => bytes.bytesize }
    end
    pages.first["sections"].first["media_asset_id"] = 1
    snapshot["site"]["branding"]["logo_media_asset_id"] = 2
    summary = described_class.build_manifest(snapshot)
    result = described_class.build(snapshot, media_loader: ->(_entry) { bytes })
    expect(summary).to have_attributes(manifest: result.manifest, sha256: result.sha256, bytes: result.bytes)
    hero = Nokogiri::HTML(result.files.fetch("/index.html")).at_css(".hero-grid")
    expect(hero.element_children.size).to eq(2)
    expect(hero.element_children.first.at_css(".office-facts")).to be_present
    expect(hero.element_children.last.at_css("img")).to be_present
  end

  it "ships immutable binary media, scoped frames and no private URLs" do
    bytes = "\xff\x00\x80".b
    sha = Digest::SHA256.hexdigest(bytes)
    path = "/assets/media/#{sha}.webp"
    snapshot["format"] = 3
    snapshot["media"] = [ { "id" => 2, "bundle_path" => path, "sha256" => sha, "storage_key" => "private/sample", "alt_text" => "Sample" } ]
    snapshot["site"]["seo_metadata"]["og_image_media_asset_id"] = 2
    pages.first["sections"] = [
      { "type" => "hero", "heading" => "Sample", "media_asset_id" => 2 },
      { "type" => "service_cards", "items" => [ { "title" => "Sample", "image_alt" => "Card", "media_asset_id" => 2 } ] },
      { "type" => "photo_gallery", "items" => [ { "alt" => "Gallery", "media_asset_id" => 2 } ] }
    ]
    build = -> { described_class.build(snapshot, media_loader: ->(_entry) { bytes }) }
    expect(build.call.files["/_headers"]).not_to include("frame-src")
    pages.first["sections"] << { "type" => "video_embed", "video_url" => "https://vimeo.com/123", "title" => "Sample" }
    result = build.call
    expect(result.files[path]).to eq(bytes)
    expect(result.sha256).to eq(build.call.sha256)
    expect(result.files["/_headers"]).to include("media-src 'self'", "frame-src https://www.youtube-nocookie.com https://player.vimeo.com")
    expect(result.files["/index.html"]).to include('alt="Card" loading="lazy"', 'alt="Gallery" loading="lazy"', %(src="#{path}"), "https://www.harbor-tax.example.test#{path}", "video/123?dnt=1")
    expect(result.files["/index.html"]).not_to match(%r{/api/v1/|private/sample|r2\.cloudflare|X-Amz-}i)
    bytes = "changed"
    expect { build.call }.to raise_error(described_class::Invalid, /checksum/)
  end
end
