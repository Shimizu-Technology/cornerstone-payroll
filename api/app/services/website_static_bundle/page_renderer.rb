# frozen_string_literal: true

require "cgi"
require "erb"
require "json"

class WebsiteStaticBundle
  # Renders the curated Website templates to plain HTML (#989), matching the
  # React templates from #988 (web/src/website). Each tenant value goes
  # through #h, and each link through #safe_link, #safe_email_href, or
  # #safe_phone_href, so authored content can never become markup, a script,
  # or an unchecked destination.
  class PageRenderer
    TEMPLATE_DEFAULTS = {
      "accounting_tax_firm" => { primary: "#1d3a5f", accent: "#a16207" },
      "employer_business" => { primary: "#7c2d12", accent: "#0f766e" }
    }.freeze
    WHITE = "#ffffff"
    NEAR_BLACK = "#111827"
    RELATIVE_URL = %r{\A/(?!/)[A-Za-z0-9\-._~/?#=&%]*\z}
    SENSITIVE_REMINDER = "Please don't include Social Security numbers, EINs, or bank account numbers."
    ENTITY_TYPES = [
      [ "sole_proprietor", "Sole proprietor" ], [ "llc", "LLC" ], [ "s_corp", "S corporation" ], [ "c_corp", "C corporation" ],
      [ "partnership", "Partnership" ], [ "nonprofit", "Nonprofit" ], [ "other", "Other" ], [ "not_sure", "Not sure" ]
    ].freeze
    SERVICES = [
      [ "business_tax_return", "Business tax return" ], [ "bookkeeping", "Bookkeeping" ], [ "payroll", "Payroll" ],
      [ "quarterly_estimates", "Quarterly estimates" ], [ "sales_or_gross_receipts_tax", "Sales or gross receipts tax" ],
      [ "new_business_setup", "New business setup" ], [ "irs_notice", "IRS or tax office notice" ], [ "other", "Something else" ]
    ].freeze
    SUBMIT_LABELS = { "contact" => "Send message", "interest" => "Send my interest", "business_tax_inquiry" => "Send inquiry" }.freeze

    Colors = Data.define(:primary, :on_primary, :ink, :accent)

    attr_reader :colors

    def initialize(site:, pages:, canonical_origin:, form_endpoint:, generated_at:, format: FORMAT, media: nil)
      @modern = format >= 5
      @directory = format >= 4
      @media_enabled = format >= 3
      @media = Array(media).index_by { |asset| asset["id"] }
      @site = site
      @legacy = format == 1
      @pages = pages.each_with_index.sort_by do |page, index|
        [ page["position"].to_i, @legacy ? page["page_key"].to_s : index ]
      end.map(&:first)
      @branding = site.fetch("branding", {}).to_h
      @seo = site.fetch("seo_metadata", {}).to_h
      @template = site.fetch("template_key")
      @canonical_origin = canonical_origin
      @form_endpoint = form_endpoint
      @year = generated_at.to_s[0, 4].presence
      @site_name = text(@branding["display_name"]).presence || site.fetch("site_host_label")
      fallback = tours? ? { primary: "#0f2942", accent: "#c2410c" } : TEMPLATE_DEFAULTS.fetch(@template)
      @colors = self.class.site_colors(@branding["primary_color"], @branding["accent_color"], fallback)
      @form_counter = 0
    end

    def tours?
      @modern && @template == "employer_business" && @branding["layout_style"] == "training_and_tours"
    end

    def business_inquiry?
      @template == "accounting_tax_firm"
    end

    def page_path(page)
      page["slug"] == "/" ? "/" : "/#{page['slug']}/"
    end

    def page_html(page)
      @form_counter = 0
      sections = Array(page["sections"])
      first_hero = sections.index { |section| section["type"] == "hero" }
      body = +""
      body << %(<div class="page-title"><div class="wrap"><h1>#{h(page['title'])}</h1></div></div>) unless first_hero
      sections.each_with_index { |section, index| body << section_html(section, primary_heading: index == first_hero) }
      title = page["page_key"] == "home" && page["seo_title"].blank? ? @site_name : format_title(page["seo_title"].presence || page["title"])
      document(
        title: title,
        description: page["seo_description"].presence || @seo["default_description"],
        path: page_path(page),
        current_path: page_path(page),
        main: body
      )
    end

    def business_inquiry_html
      @form_counter = 0
      body = %(<div class="page-title"><div class="wrap"><h1>Business tax inquiry</h1></div></div>) +
        form_section("form_kind" => "business_tax_inquiry",
          "intro" => "Tell us about your business and we'll get back to you.")
      document(title: format_title("Business tax inquiry"), description: @seo["default_description"],
        path: BUSINESS_INQUIRY_PATH, current_path: BUSINESS_INQUIRY_PATH, main: body)
    end

    def not_found_html
      home = @pages.find { |page| page["slug"] == "/" } ? "/" : page_path(@pages.first)
      body = %(<div class="page-title"><div class="wrap"><h1>Page not found</h1></div></div>) +
        %(<section class="section"><div class="wrap"><p class="lead">We couldn't find that page.</p>) +
        %(<p><a class="button" href="#{h(home)}">Go to the home page</a></p></div></section>)
      document(title: format_title("Page not found"), description: nil, path: nil, current_path: nil, main: body, robots: "noindex")
    end

    # A static page that sends visitors on, for hosts without _redirects.
    def redirect_html(url)
      <<~HTML
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="robots" content="noindex">
        <meta http-equiv="refresh" content="0; url=#{h(url)}">
        <title>#{h(@site_name)} client portal</title>
        <link rel="stylesheet" href="/assets/site.css">
        </head>
        <body>
        <main id="main" class="section"><div class="wrap">
        <h1>Client portal</h1>
        <p class="lead"><a href="#{h(url)}">Continue to the #{h(@site_name)} client portal</a></p>
        </div></main>
        </body>
        </html>
      HTML
    end

    def self.site_colors(primary, accent, fallback)
      pick = ->(value, default) { value.is_a?(String) && WebsitePageSchema::HEX_COLOR_PATTERN.match?(value) ? value.downcase : default }
      brand = pick.call(primary, fallback.fetch(:primary))
      on_primary = contrast_ratio(brand, WHITE) >= 4.5 ? WHITE : NEAR_BLACK
      safe_primary = contrast_ratio(brand, on_primary) >= 4.5 ? brand : fallback.fetch(:primary)
      # The accent draws thin rules and icons on white, so it needs 3:1 there.
      safe_accent = [ pick.call(accent, fallback.fetch(:accent)), fallback.fetch(:accent), safe_primary ]
        .find { |color| contrast_ratio(color, WHITE) >= 3 } || "#334155"
      ink = contrast_ratio(safe_primary, WHITE) >= 4.5 ? safe_primary : NEAR_BLACK
      Colors.new(primary: safe_primary, on_primary: safe_primary == brand ? on_primary : WHITE, ink: ink, accent: safe_accent)
    end

    def self.contrast_ratio(a, b)
      lighter, darker = [ luminance(a), luminance(b) ].sort.reverse
      (lighter + 0.05) / (darker + 0.05)
    end

    def self.luminance(hex)
      r, g, b = [ 1, 3, 5 ].map { |start| hex[start, 2].to_i(16) / 255.0 }
      channel = ->(value) { value <= 0.03928 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4 }
      (0.2126 * channel.call(r)) + (0.7152 * channel.call(g)) + (0.0722 * channel.call(b))
    end

    private

    def h(value)
      CGI.escapeHTML(value.to_s)
    end

    def text(value)
      value.is_a?(String) ? value.strip : ""
    end

    def format_title(title)
      template = text(@seo["title_template"])
      return template.sub("%s") { title.to_s } if template.include?("%s")

      title == @site_name ? @site_name : "#{title} | #{@site_name}"
    end

    def analytics_tags
      provider, id = @seo.values_at("analytics_provider", "analytics_id")
      return unless TenantSite.analytics_valid?(provider, id)

      case provider
      when "plausible"
        %(<script defer data-domain="#{id}" src="https://plausible.io/js/script.js"></script>)
      when "cloudflare_web_analytics"
        %(<script defer src="https://static.cloudflareinsights.com/beacon.min.js" data-cf-beacon='{"token":"#{id}"}'></script>)
      when "ga4"
        %(<script async src="https://www.googletagmanager.com/gtag/js?id=#{id}"></script>\n<script defer src="/assets/analytics.js" data-ga-id="#{id}"></script>)
      end
    end

    def sharing_tags(title, description, image)
      icon = @media.dig(@seo["favicon_media_asset_id"], "bundle_path")
      icon ||= @seo["favicon_url"] if TenantSite.favicon_url?(@seo["favicon_url"])
      card = @seo["twitter_card"].presence_in(TenantSite::CARDS) || (image ? "summary_large_image" : "summary")
      [
        icon && %(<link rel="icon" href="#{h(icon)}">),
        %(<meta property="og:site_name" content="#{h(@site_name)}">),
        %(<meta name="twitter:card" content="#{card}">),
        %(<meta name="twitter:title" content="#{h(title)}">),
        description && %(<meta name="twitter:description" content="#{h(description)}">),
        image && %(<meta name="twitter:image" content="#{h(image)}">),
        %(<script type="application/ld+json">#{structured_data(description, image)}</script>),
        analytics_tags
      ].compact
    end

    def structured_data(description, image)
      type = @seo["schema_type"].presence_in(TenantSite::SCHEMA_TYPES) || (business_inquiry? ? "AccountingService" : "LocalBusiness")
      logo = @media.dig(@branding["logo_media_asset_id"], "bundle_path")
      logo_url = logo ? "#{@canonical_origin}#{logo}" : @branding["logo_url"]
      profiles = Array(@branding["social_links"]).filter_map { |link| link["url"] if WebsitePageSchema.social_link?(link) }
      data = {
        "@context" => "https://schema.org", "@type" => type, name: @site_name, url: "#{@canonical_origin}/",
        description: description, image: image, logo: (logo_url if WebsitePageSchema.valid_https_url?(logo_url)),
        telephone: @branding["contact_phone"], email: @branding["contact_email"], address: @branding["address"],
        openingHours: @branding["business_hours"], sameAs: profiles
      }
      ERB::Util.json_escape(JSON.generate(data.compact_blank))
    end

    def document(title:, description:, path:, current_path:, main:, robots: nil)
      robots ||= "noindex, nofollow" if @seo["robots_index"] == false
      og_image = WebsitePageSchema.valid_https_url?(@seo["og_image_url"]) ? @seo["og_image_url"] : nil
      path_for_share = @media.dig(@seo["og_image_media_asset_id"], "bundle_path")
      og_image = "#{@canonical_origin}#{path_for_share}" if path_for_share
      description = description.presence || @branding["tagline"].presence || @site_name if @modern && path
      head = [
        %(<meta charset="utf-8">),
        %(<meta name="viewport" content="width=device-width, initial-scale=1">),
        %(<title>#{h(title)}</title>),
        description.present? ? %(<meta name="description" content="#{h(description)}">) : nil,
        robots ? %(<meta name="robots" content="#{h(robots)}">) : nil,
        path ? %(<link rel="canonical" href="#{h("#{@canonical_origin}#{path}")}">) : nil,
        %(<meta property="og:type" content="website">),
        %(<meta property="og:title" content="#{h(title)}">),
        description.present? ? %(<meta property="og:description" content="#{h(description)}">) : nil,
        path ? %(<meta property="og:url" content="#{h("#{@canonical_origin}#{path}")}">) : nil,
        og_image ? %(<meta property="og:image" content="#{h(og_image)}">) : nil,
        @form_endpoint && (!@media_enabled || main.include?("<form ")) ? %(<meta name="website-form-endpoint" content="#{h(@form_endpoint)}">) : nil,
        %(<link rel="stylesheet" href="/assets/site.css">),
        %(<script src="/assets/site.js" defer></script>)
      ].compact
      head.concat(sharing_tags(title, description, og_image)) if @modern
      <<~HTML
        <!doctype html>
        <html lang="en" class="no-js">
        <head>
        #{head.join("\n")}
        </head>
        <body>
        <a class="skip-link" href="#main">Skip to content</a>
        #{header_html(current_path)}
        <main id="main">
        #{main}
        </main>
        #{footer_html}
        <script type="application/json" id="tenant-site-data">#{embedded_site_data}</script>
        </body>
        </html>
      HTML
    end

    # The #988 site data contract, for a future client-side template. JSON
    # escaping keeps "</script>" and HTML-significant characters inert.
    def embedded_site_data
      fields = %w[page_key title slug seo_title seo_description sections position]
      fields << "show_in_nav" unless @legacy
      data = {
        site: @site.slice("site_host_label", "template_key", "branding", "seo_metadata"),
        pages: @pages.map { |page| page.slice(*fields).merge("visible" => true) }
      }
      data[:canonical_origin] = @canonical_origin if @modern
      if @media_enabled
        data[:media] = @media.values.map do |item|
          { id: item["id"], kind: item["kind"], alt_text: item["alt_text"], src: item["bundle_path"] }
        end
      end
      ERB::Util.json_escape(JSON.generate(data))
    end

    def header_html(current_path)
      logo_url = WebsitePageSchema.valid_https_url?(@branding["logo_url"]) ? @branding["logo_url"] : nil
      logo_url = @media.dig(@branding["logo_media_asset_id"], "bundle_path") || logo_url
      brand = logo_url ? %(<img src="#{h(logo_url)}" alt="" class="logo" width="40" height="40">) : ""
      links = navigation_links(current_path)
      tagline = text(@branding["tagline"]).presence
      <<~HTML.chomp
        <header class="site-header">
        <div class="wrap header-row">
        <a class="brand" href="/">#{brand}<span><span class="brand-name">#{h(@site_name)}</span>#{tagline ? %(<span class="tagline">#{h(tagline)}</span>) : ''}</span></a>
        <details class="nav-toggle"><summary>Menu</summary><nav aria-label="Site"><ul>#{links.join}</ul></nav></details>
        <nav class="nav-wide" aria-label="Site"><ul>#{links.join}</ul></nav>
        </div>
        </header>
      HTML
    end

    def navigation_links(current_path)
      @pages.filter_map do |page|
        next if !@legacy && page["show_in_nav"] == false

        path = page_path(page)
        current = path == current_path ? %( aria-current="page") : ""
        %(<li><a href="#{h(path)}"#{current}>#{h(page['title'])}</a></li>)
      end
    end

    def footer_html
      facts = contact_facts(@branding)
      details = []
      details << %(<ul class="facts">#{facts.join}</ul>) if facts.any?
      details << social_links if @directory && @branding["social_links"].present?
      details << "" if @legacy && facts.empty?
      if !@legacy && @pages.any? { |page| page["show_in_nav"] != false && WebsitePageSchema.custom_key?(page["page_key"]) }
        details << %(<nav aria-label="Footer"><ul>#{navigation_links(nil).join}</ul></nav>)
      end
      year = @year ? "&copy; #{h(@year)} " : ""
      details << %(<p class="small">#{year}#{h(@site_name)}</p>)
      <<~HTML.chomp
        <footer class="site-footer">
        <div class="wrap">
        <p class="footer-name">#{h(@site_name)}</p>
        #{details.join("\n")}
        </div>
        </footer>
      HTML
    end

    def contact_facts(source)
      facts = []
      phone = text(source["contact_phone"])
      email = text(source["contact_email"])
      address = text(source["address"])
      hours = text(source["business_hours"])
      if phone.present?
        href = safe_phone_href(phone)
        facts << %(<li><span class="fact-label">Phone</span> #{href ? %(<a href="#{h(href)}">#{h(phone)}</a>) : h(phone)}</li>)
      end
      if email.present?
        href = safe_email_href(email)
        facts << %(<li><span class="fact-label">Email</span> #{href ? %(<a href="#{h(href)}">#{h(email)}</a>) : h(email)}</li>)
      end
      facts << %(<li><span class="fact-label">Address</span> #{h(address)}</li>) if address.present?
      facts << %(<li><span class="fact-label">Hours</span> #{h(hours)}</li>) if hours.present?
      facts
    end

    def section_html(section, primary_heading:)
      case section["type"]
      when "team_roster" then @directory ? roster(section) : ""
      when "photo_gallery" then @media_enabled ? gallery(section) : ""
      when "video_embed" then @media_enabled ? embed(section) : ""
      when "hero" then hero(section, primary_heading)
      when "rich_text" then rich_text(section)
      when "feature_list", "service_cards", "resource_links" then card_list(section)
      when "jobs_list" then @legacy ? "" : card_list(section)
      when "faq_list" then faq_list(section)
      when "contact_details" then contact_details(section)
      when "cta_banner" then cta_banner(section)
      when "form_embed" then form_section(section)
      else ""
      end
    end

    def section_heading(section, level: "h2")
      heading = text(section["heading"])
      intro = text(section["intro"])
      return "" if heading.empty? && intro.empty?

      out = +""
      out << "<#{level}>#{h(heading)}</#{level}>" if heading.present?
      out << %(<p class="lead">#{h(intro)}</p>) if intro.present?
      out
    end

    def hero(section, primary_heading)
      level = primary_heading ? "h1" : "h2"
      out = +%(<section class="hero"><div class="wrap hero-grid"><div>)
      out << %(<p class="eyebrow">#{h(section['eyebrow'])}</p>) if text(section["eyebrow"]).present?
      out << "<#{level}>#{h(section['heading'])}</#{level}>"
      out << %(<p class="hero-sub">#{h(section['subheading'])}</p>) if text(section["subheading"]).present?
      ctas = [
        link_html(section["cta_url"], section["cta_label"], "button button-light"),
        link_html(section["secondary_cta_url"], section["secondary_cta_label"], "button button-outline")
      ].compact
      out << %(<div class="actions">#{ctas.join}</div>) if ctas.any?
      photo = @media_enabled ? visual(section) : ""
      out << "</div>" if photo.empty?
      facts = [ @branding["business_hours"], @branding["contact_phone"], @branding["address"] ].map { |fact| text(fact) }.reject(&:empty?)
      if @template == "accounting_tax_firm" && facts.any?
        out << %(<ul class="office-facts">#{facts.map { |fact| "<li>#{h(fact)}</li>" }.join}</ul>)
      end
      out << "</div>" << photo unless photo.empty?
      out << "</div></section>"
    end

    def visual(item, lazy: false)
      asset = @media[item["media_asset_id"]]
      src = asset&.fetch("bundle_path") || safe_link(item["image_url"])&.first
      return "" unless src

      alt = item["alt"].presence || item["image_alt"].presence || asset&.fetch("alt_text", nil)
      loading = lazy ? ' loading="lazy"' : ""
      image = %(<img class="photo" src="#{h(src)}" alt="#{h(alt)}"#{loading}>)
      return image if lazy

      video = @media[item["video_media_asset_id"]]
      loop_html = if video
        %(<video muted autoplay loop playsinline poster="#{h(src)}" aria-label="#{h(video['alt_text'])}"><source src="#{h(video['bundle_path'])}" media="(prefers-reduced-motion: no-preference)"></video>)
      end
      %(<div class="visual">#{image}#{loop_html}</div>)
    end

    def roster(section)
      members = section.fetch("items").map do |item|
        group = %(<small>#{h(item["group"])}</small>) if item["group"].present?
        details = %w[role credentials bio].filter_map { |key| %(<p>#{h(item[key])}</p>) if item[key].present? }.join
        portrait = visual(item, lazy: true)
        if tours? && portrait.empty?
          portrait = %(<span class="monogram" aria-hidden="true">#{h(text(item["name"]).first)}</span>)
        end
        %(<article class="#{'featured' if item['featured']}">#{portrait}<div>#{group}<h3>#{h(item["name"])}</h3>#{details}</div></article>)
      end
      %(<section class="section"><div class="wrap">#{section_heading(section)}<div class="team">#{members.join}</div></div></section>)
    end

    SOCIAL_NAMES = {
      "facebook" => "Facebook", "instagram" => "Instagram", "youtube" => "YouTube", "linkedin" => "LinkedIn",
      "x" => "X", "tiktok" => "TikTok", "whatsapp" => "WhatsApp", "google_maps" => "Google Maps"
    }.freeze

    def social_links
      links = Array(@branding["social_links"]).filter_map do |link|
        next unless WebsitePageSchema.social_link?(link)

        label = link["label"].presence || SOCIAL_NAMES.fetch(link["platform"])
        %(<a href="#{h(link["url"])}" target="_blank" rel="noopener noreferrer"><svg aria-hidden="true" width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor"><path d="M7 3H2v11h11V9M5 11l9-9M8 2h6v6"/></svg>#{h(label)}</a>)
      end
      links.empty? ? "" : %(<div class="social">#{links.join}</div>)
    end

    def gallery(section)
      photos = section.fetch("items").map do |item|
        caption = %(<figcaption>#{h(item['caption'])}</figcaption>) if item["caption"].present?
        %(<figure>#{visual(item, lazy: true)}#{caption}</figure>)
      end
      %(<section class="section"><div class="wrap">#{section_heading(section)}<div class="gallery">#{photos.join}</div></div></section>)
    end

    def embed(section)
      src = WebsitePageSchema.embed_url(section["video_url"])
      raise Invalid, "Use a direct YouTube or Vimeo link" unless src

      <<~HTML
        <section class="section"><div class="wrap">#{section_heading(section)}
        <iframe class="embed" src="#{h(src)}" title="#{h(section['title'])}" loading="lazy" referrerpolicy="strict-origin-when-cross-origin"
          allow="accelerometer; encrypted-media; gyroscope; picture-in-picture" allowfullscreen></iframe>
        <a href="#{h(section['video_url'])}">Watch #{h(section['title'])}</a>
        #{section["caption"].present? ? "<p>#{h(section['caption'])}</p>" : ""}
        </div></section>
      HTML
    end

    def rich_text(section)
      paragraphs = text(section["body"]).split(/\n{2,}/).map(&:strip).reject(&:empty?)
      body = paragraphs.map { |paragraph| "<p>#{h(paragraph).gsub("\n", '<br>')}</p>" }.join
      %(<section class="section"><div class="wrap prose">#{section_heading(section)}#{body}</div></section>)
    end

    def card_list(section)
      items = Array(section["items"]).select { |item| item.is_a?(Hash) }
      cards = items.map do |item|
        card = +%(<li class="card">)
        card << visual(item, lazy: true) if @media_enabled && section["type"] == "service_cards"
        job = section["type"] == "jobs_list"
        badge = job ? %w[department location employment_type].filter_map { |key| text(item[key]).presence }.join(" · ") : item["badge"]
        card << %(<span class="badge">#{h(badge)}</span>) if text(badge).present?
        title = text(item["title"])
        resource = section["type"] == "resource_links" ? link_html(item["url"], title, "card-title-link") : nil
        card << (resource ? %(<h3>#{resource}</h3>) : %(<h3>#{h(title)}</h3>))
        details = %w[price duration].filter_map { |key| text(item[key]).presence }.join(" · ")
        card << "<p><strong>#{h(details)}</strong></p>" if !@legacy && details.present?
        description = item[job ? "summary" : "description"]
        card << "<p>#{h(@legacy ? description : text(description))}</p>" if text(description).present?
        if (label = text(item["label"])).present? && section["type"] == "resource_links"
          card << %(<p class="small">#{h(label)}</p>)
        end
        cta = if job
          link_html(item["apply_url"], text(item["apply_label"]).presence || "Apply", "text-link", application: true)
        else
          link_html(item["cta_url"], item["cta_label"], "text-link")
        end
        card << "<p>#{cta}</p>" if cta
        card << "</li>"
      end
      %(<section class="section"><div class="wrap">#{section_heading(section)}<ul class="cards">#{cards.join}</ul></div></section>)
    end

    def faq_list(section)
      items = Array(section["items"]).select { |item| item.is_a?(Hash) }.map do |item|
        %(<details class="faq"><summary>#{h(item['question'])}</summary><p>#{h(item['answer'])}</p></details>)
      end
      %(<section class="section"><div class="wrap prose">#{section_heading(section)}#{items.join}</div></section>)
    end

    def contact_details(section)
      # The section's own details win over the site's branding.
      source = {
        "contact_phone" => text(section["phone"]).presence || @branding["contact_phone"],
        "contact_email" => text(section["email"]).presence || @branding["contact_email"],
        "address" => text(section["address"]).presence || @branding["address"],
        "business_hours" => text(section["hours"]).presence || @branding["business_hours"]
      }
      facts = contact_facts(source)
      if @directory
        Array(section["phones"]).each do |entry|
          next unless WebsitePageSchema.directory_phone?(entry)

          number = entry["number"]
          digits = number.gsub(/\D/, "")
          chat = %( <a href="https://wa.me/#{digits}" target="_blank" rel="noopener noreferrer">WhatsApp</a>) if entry["whatsapp"]
          facts << %(<li>#{h(entry["label"])} <a href="tel:#{number.start_with?('+') ? '+' : ''}#{digits}">#{h(number)}</a>#{chat}</li>)
        end
      end
      note = text(section["note"]).present? ? %(<p class="small">#{h(section['note'])}</p>) : ""
      list = facts.empty? ? "" : %(<ul class="facts">#{facts.join}</ul>)
      %(<section class="section"><div class="wrap">#{section_heading(section)}#{list}#{social_links if @directory}#{note}</div></section>)
    end

    def cta_banner(section)
      out = +%(<section class="section"><div class="wrap"><div class="banner">)
      out << "<h2>#{h(section['heading'])}</h2>"
      out << "<p>#{h(section['body'])}</p>" if text(section["body"]).present?
      cta = link_html(section["cta_url"], section["cta_label"], "button button-light")
      out << %(<div class="actions">#{cta}</div>) if cta
      out << "</div></div></section>"
    end

    def sensitive_reminder?
      @legacy || business_inquiry?
    end

    def form_section(section)
      kind = section["form_kind"]
      return "" unless SUBMIT_LABELS.key?(kind)
      return "" if kind == "business_tax_inquiry" && @template != "accounting_tax_firm"

      @form_counter += 1
      id = ->(name) { "f#{@form_counter}-#{name}" }
      heading = text(section["heading"])
      heading_html = heading.present? ? %(<h2 id="#{id.call('heading')}">#{h(heading)}</h2>) : ""
      intro = text(section["intro"]).present? ? %(<p class="lead">#{h(section['intro'])}</p>) : ""
      submit = text(section["submit_label"]).presence || SUBMIT_LABELS.fetch(kind)
      labelled_by = heading.present? ? %( aria-labelledby="#{id.call('heading')}") : ""
      <<~HTML.chomp
        <section class="section"><div class="wrap form-wrap">
        #{heading_html}#{intro}
        <div class="form-nojs">#{fallback_html('To send us a message, call or email the office:')}</div>
        <form class="site-form" data-form-kind="#{h(kind)}"#{labelled_by} novalidate>
        #{%(<p class="notice" id="#{id.call('reminder')}" role="note"><strong>#{h(SENSITIVE_REMINDER)}</strong> We'll ask for those securely if we need them.</p>) if sensitive_reminder?}
        <div class="form-error" data-state="unavailable" tabindex="-1" role="alert" hidden>
        <p><strong>We couldn't send your message right now.</strong></p>
        #{fallback_html('Your answers are still here, so you can try again in a few minutes, or reach us directly:')}
        </div>
        <div class="grid">
        #{fields_html(kind, id, section)}
        </div>
        <div class="hp" aria-hidden="true"><label for="#{id.call('website_url')}">Leave this field empty</label><input id="#{id.call('website_url')}" name="website_url" type="text" tabindex="-1" autocomplete="off"></div>
        <p><button class="button button-primary" type="submit">#{h(submit)}</button></p>
        </form>
        <div class="form-success" data-state="received" tabindex="-1" role="status" hidden>
        <p><strong>Thanks! Your message was sent.</strong> We'll be in touch soon.</p>
        <p class="small" data-sensitive-note hidden>#{sensitive_reminder? ? "For your safety, we removed what looked like a Social Security, tax ID, or bank number before saving your message." : "We removed sensitive numbers before saving your message."}</p>
        </div>
        </div></section>
      HTML
    end

    def fallback_html(lead)
      facts = contact_facts(@branding)
      body = facts.empty? ? "<p>Please try again later.</p>" : %(<ul class="facts">#{facts.join}</ul>)
      "<p>#{h(lead)}</p>#{body}"
    end

    def fields_html(kind, id, section)
      required = { "contact" => %w[name email message], "business_tax_inquiry" => %w[name email business_name] }
        .fetch(kind, %w[name email])
      field = lambda do |name, label, type: "text", autocomplete: nil, wide: false|
        req = required.include?(name)
        auto = autocomplete ? %( autocomplete="#{autocomplete}") : ""
        <<~HTML.chomp
          <div class="field#{wide ? ' wide' : ''}"><label for="#{id.call(name)}">#{h(label)}#{req ? '' : ' <span class="optional">(optional)</span>'}</label>
          <input id="#{id.call(name)}" name="#{name}" type="#{type}"#{auto}#{req ? ' required aria-required="true"' : ''} aria-describedby="#{id.call(name)}-error">
          <p class="field-error" id="#{id.call(name)}-error" data-error-for="#{name}"></p></div>
        HTML
      end
      business_label = if kind == "business_tax_inquiry" then "Business name"
      elsif @template == "employer_business" then "Business or event name"
      else "Business or organization name"
      end
      message_label = { "contact" => "How can we help?", "interest" => "What are you interested in?" }
        .fetch(kind, "Anything else we should know?")
      parts = [
        field.call("name", "Your name", autocomplete: "name"),
        field.call("email", "Email", type: "email", autocomplete: "email"),
        field.call("phone", "Phone", type: "tel", autocomplete: "tel")
      ]
      parts << field.call("business_name", business_label, autocomplete: "organization") unless kind == "contact"
      if @directory && kind != "business_tax_inquiry" && section["topics"].present?
        options = section["topics"].map { |topic| %(<option>#{h(topic)}</option>) }.join
        parts << <<~HTML.chomp
          <div class="field"><label for="#{id.call('topic')}">Topic <span class="optional">(optional)</span></label>
          <select id="#{id.call('topic')}" name="topic" aria-describedby="#{id.call('topic')}-error"><option value="">Choose a topic</option>#{options}</select>
          <p class="field-error" id="#{id.call('topic')}-error" data-error-for="topic"></p></div>
        HTML
      end
      parts << field.call("subject", "Subject") if kind == "contact"
      if kind == "business_tax_inquiry"
        options = ENTITY_TYPES.map { |value, label| %(<option value="#{value}">#{h(label)}</option>) }.join
        parts << <<~HTML.chomp
          <div class="field"><label for="#{id.call('entity_type')}">Business type <span class="optional">(optional)</span></label>
          <select id="#{id.call('entity_type')}" name="entity_type"><option value="">Choose one</option>#{options}</select>
          <p class="field-error" data-error-for="entity_type"></p></div>
        HTML
        parts << field.call("tax_year", "Tax year")
        services = SERVICES.map do |value, label|
          %(<label class="choice"><input type="checkbox" name="services" value="#{value}"> #{h(label)}</label>)
        end
        parts << %(<fieldset class="field wide"><legend>Services you need <span class="optional">(optional)</span></legend><div class="choices">#{services.join}</div></fieldset>)
      end
      req = required.include?("message")
      parts << <<~HTML.chomp
        <div class="field wide"><label for="#{id.call('message')}">#{h(message_label)}#{req ? '' : ' <span class="optional">(optional)</span>'}</label>
        <textarea id="#{id.call('message')}" name="message" rows="5" maxlength="5000"#{req ? ' required aria-required="true"' : ''} aria-describedby="#{sensitive_reminder? ? "#{id.call('reminder')} " : ''}#{id.call('message')}-error"></textarea>
        <p class="field-error" id="#{id.call('message')}-error" data-error-for="message"></p></div>
      HTML
      if kind == "business_tax_inquiry"
        parts << <<~HTML.chomp
          <fieldset class="field wide"><legend>Best way to reach you <span class="optional">(optional)</span></legend><div class="choices">
          <label class="choice"><input type="radio" name="preferred_contact" value="email"> Email</label>
          <label class="choice"><input type="radio" name="preferred_contact" value="phone"> Phone</label>
          </div><p class="field-error" data-error-for="preferred_contact"></p></fieldset>
        HTML
      end
      parts.join("\n")
    end

    # An anchor for a checked link with a label, or nil (render nothing).
    def link_html(url, label, css_class, application: false)
      label = text(label)
      return nil if label.empty?

      return nil if application && !WebsitePageSchema.valid_application_url?(url)

      href, external = application && url.start_with?("mailto:") ? [ url, false ] : safe_link(url)
      return nil unless href

      rel = external ? %( target="_blank" rel="noopener noreferrer") : ""
      %(<a class="#{css_class}" href="#{h(href)}"#{rel}>#{h(label)}</a>)
    end

    # [href, external?] for a relative /path kept inside the site or an
    # https:// URL; nil for anything else (javascript:, data:, //host, ../).
    def safe_link(url)
      value = text(url)
      return nil if value.empty? || WebsitePageSchema.unsafe_text?(value)

      if RELATIVE_URL.match?(value)
        contained = contained_path(value)
        return contained && [ contained, false ]
      end
      return nil unless WebsitePageSchema.valid_https_navigation_url?(value)

      uri = URI.parse(value)
      [ uri.to_s, true ]
    rescue URI::InvalidURIError
      nil
    end

    def contained_path(relative)
      suffix_at = relative.index(/[?#]/)
      path = suffix_at ? relative[0...suffix_at] : relative
      suffix = suffix_at ? relative[suffix_at..] : ""
      segments = []
      path.split("/", -1).drop(1).each do |raw|
        # Malformed escapes and invalid UTF-8 are refused, as in site-data.ts.
        return nil if raw.match?(/%(?![0-9a-fA-F]{2})/)

        segment = CGI.unescape(raw.gsub("+", "%2B")).force_encoding(Encoding::UTF_8)
        return nil unless segment.valid_encoding?
        return nil if segment.include?("/") || segment.include?("\\")
        next if segment.empty? || segment == "."

        if segment == ".."
          return nil if segments.empty?

          segments.pop
          next
        end
        segments << raw
      end
      "/#{segments.join('/')}#{suffix}"
    end

    def safe_email_href(email)
      value = text(email)
      WebsitePageSchema::EMAIL_ADDRESS.match?(value) ? "mailto:#{value}" : nil
    end

    def safe_phone_href(phone)
      value = text(phone)
      return nil unless value.match?(/\A\+?[0-9 ().-]+\z/)

      dial = value.gsub(/[^0-9+]/, "")
      dial.match?(/\A\+?\d{7,15}\z/) ? "tel:#{dial}" : nil
    end
  end
end
