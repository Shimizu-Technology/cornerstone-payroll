# frozen_string_literal: true

# Strict typed schema validation for curated Universal Website pages, branding,
# and SEO metadata (#986). Rejects raw HTML tags, <script>, javascript:/data:
# URLs, and inline event handlers so static site rendering can never inject
# untrusted markup or scripts.
module WebsitePageSchema
  TEMPLATES = %w[accounting_tax_firm employer_business].freeze
  PAGE_KEYS = %w[home about services resource contact].freeze
  MAX_PAGES_PER_SITE = 12
  RESERVED = %w[api admin app payroll tax clock kiosk supervisor employee assets static public auth login logout index 404 sitemap robots portal intake sign-in sign-out signup dashboard webhooks preview].freeze
  SECTION_TYPES = %w[
    hero team_roster photo_gallery video_embed rich_text feature_list service_cards jobs_list resource_links faq_list contact_details cta_banner form_embed
  ].freeze
  FORM_KINDS = %w[contact interest business_tax_inquiry].freeze

  MAX_SECTIONS = 30
  MAX_SECTIONS_BYTES = 200_000
  MAX_ITEMS_PER_SECTION = 24
  MAX_TITLE_LENGTH = 200
  MAX_TEXT_LENGTH = 4_000
  MAX_URL_LENGTH = 500
  MAX_LABEL_LENGTH = 120
  MAX_ID_LENGTH = 80

  SECTION_ID_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,79}\z/
  RAW_HTML_TAG_PATTERN = /<\s*\/?\s*[a-z!?][^>]*>/i
  DANGEROUS_TEXT_PATTERN = /<\s*script\b|javascript\s*:|vbscript\s*:|data\s*:\s*text\/html|\bon[a-z]{2,}\s*=/i
  RELATIVE_URL_PATTERN = %r{\A/(?!/)[A-Za-z0-9\-._~/?#=&%]*\z}
  EMAIL_ADDRESS = %r{\A[^@\s<>?&#:/\\]{1,64}@[a-z0-9.-]{1,255}\.[a-z]{2,63}\z}i
  HEX_COLOR_PATTERN = /\A#[0-9a-f]{6}\z/i

  SECTION_FIELDS = {
    "hero" => {
      required: %w[heading],
      optional: %w[eyebrow subheading cta_label cta_url secondary_cta_label secondary_cta_url image_url image_alt media_asset_id video_media_asset_id]
    },
    "team_roster" => { required: %w[items], optional: %w[heading intro] },
    "photo_gallery" => { required: %w[items], optional: %w[heading intro] },
    "video_embed" => { required: %w[video_url title], optional: %w[heading intro caption] },
    "rich_text" => {
      required: %w[body],
      optional: %w[heading]
    },
    "feature_list" => {
      required: %w[items],
      optional: %w[heading intro]
    },
    "service_cards" => {
      required: %w[items],
      optional: %w[heading intro]
    },
    "jobs_list" => { required: %w[items], optional: %w[heading intro] },
    "resource_links" => {
      required: %w[items],
      optional: %w[heading intro]
    },
    "faq_list" => {
      required: %w[items],
      optional: %w[heading]
    },
    "contact_details" => {
      required: [],
      optional: %w[heading phones phone email address hours note]
    },
    "cta_banner" => {
      required: %w[heading],
      optional: %w[body cta_label cta_url]
    },
    "form_embed" => {
      required: %w[form_kind],
      optional: %w[heading intro submit_label topics]
    }
  }.freeze

  ITEM_FIELDS = {
    "team_roster" => { required: %w[name role], optional: %w[bio credentials group media_asset_id image_url image_alt featured] },
    "photo_gallery" => { required: %w[alt], optional: %w[media_asset_id image_url caption] },
    "feature_list" => { required: %w[title], optional: %w[description] },
    "service_cards" => { required: %w[title], optional: %w[description media_asset_id image_url image_alt badge price duration cta_label cta_url] },
    "jobs_list" => { required: %w[title summary], optional: %w[department location employment_type apply_label apply_url] },
    "resource_links" => { required: %w[title url], optional: %w[description label] },
    "faq_list" => { required: %w[question answer], optional: [] }
  }.freeze

  URL_FIELD_NAMES = %w[apply_url cta_url secondary_cta_url image_url url logo_url og_image_url].freeze

  SOCIAL_HOSTS = {
    "facebook" => %w[facebook.com www.facebook.com m.facebook.com],
    "instagram" => %w[instagram.com www.instagram.com],
    "youtube" => %w[youtube.com www.youtube.com],
    "linkedin" => %w[linkedin.com www.linkedin.com],
    "x" => %w[x.com www.x.com twitter.com www.twitter.com],
    "tiktok" => %w[tiktok.com www.tiktok.com],
    "whatsapp" => %w[wa.me],
    "google_maps" => %w[maps.google.com maps.app.goo.gl www.google.com]
  }.freeze

  class << self
    def social_link?(link)
      return false unless link.is_a?(Hash)
      link = link.stringify_keys
      return false unless (link.keys - %w[platform url label]).empty?
      return false unless validate_text_field(link["label"], field_name: "label", max_length: 80).empty?

      url = link["url"]
      return false unless url.is_a?(String) && url.length <= 500 && !unsafe_text?(url)
      match = %r{\Ahttps://([a-z0-9.]+)(/[a-zA-Z0-9_./~@+%=-]*)?([?#][a-zA-Z0-9_./~@+%=&?#,:-]*)?\z}.match(url)
      return false unless match && SOCIAL_HOSTS.fetch(link["platform"], []).include?(match[1])
      path = match[2].to_s
      return false if url.match?(/%(?![a-f0-9]{2})/i) || path.match?(%r{%(?:2e|25|2f|5c)|(?:^|/)\.{1,2}(?:/|$)}i)
      return path.match?(%r{\A/maps(?:/|\z)}) if match[1] == "www.google.com"
      return path.match?(%r{\A/[1-9]\d{6,14}\z}) if match[1] == "wa.me"

      true
    end

    def directory_phone?(entry)
      return false unless entry.is_a?(Hash)
      entry = entry.stringify_keys
      return false unless (entry.keys - %w[label number whatsapp]).empty?
      return false if entry.key?("whatsapp") && ![ true, false ].include?(entry["whatsapp"])
      number = entry["number"]
      number.is_a?(String) && number.match?(/\A\+?[\d ().-]{7,40}\z/) && number.gsub(/\D/, "").match?(/\A[1-9]\d{6,14}\z/) &&
        validate_text_field(entry["label"], field_name: "label", max_length: 80, allow_blank: false).empty?
    end

    def embed_url(value)
      return unless value.is_a?(String)

      case value
      when %r{\Ahttps://(?:(?:www\.)?youtube\.com/(?:watch\?v=|embed/)|youtu\.be/|(?:www\.)?youtube-nocookie\.com/embed/)([A-Za-z0-9_-]{11})\z}
        "https://www.youtube-nocookie.com/embed/#{$1}?rel=0"
      when %r{\Ahttps://(?:(?:www\.)?vimeo\.com/|player\.vimeo\.com/video/)([0-9]{1,20})\z}
        "https://player.vimeo.com/video/#{$1}?dnt=1"
      end
    end

    def custom_key?(key)
      key.is_a?(String) && key.length.between?(2, 60) && /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/.match?(key) &&
        !RESERVED.include?(key) && !PAGE_KEYS.include?(key)
    end

    def custom_slug?(slug)
      custom_key?(slug) && slug != "resources"
    end

    def unsafe_text?(value)
      return false unless value.is_a?(String)

      RAW_HTML_TAG_PATTERN.match?(value) || DANGEROUS_TEXT_PATTERN.match?(value)
    end

    def valid_link_url?(value)
      return false unless value.is_a?(String) && value.length <= MAX_URL_LENGTH
      return false if unsafe_text?(value)
      return true if RELATIVE_URL_PATTERN.match?(value)

      valid_https_navigation_url?(value)
    end

    # Job applications alone may address a single mailbox. Never decode
    # percent escapes or accept headers, lists of recipients or query strings.
    def valid_application_url?(value)
      return false unless value.is_a?(String) && !value.match?(/[[:space:][:cntrl:]]/)

      if value.start_with?("mailto:")
        address = value.delete_prefix("mailto:")
        return EMAIL_ADDRESS.match?(address) && address.match?(/\A[a-z0-9_+'-]+(?:\.[a-z0-9_+'-]+)*@[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/i) &&
          !address.match?(/[@.]-|-\./)
      end

      return false unless valid_link_url?(value)

      value.split(/[?#]/, 2).first.split("/").none? do |part|
        decoded = URI::DEFAULT_PARSER.unescape(part)
        part.match?(/%(?![a-f0-9]{2})/i) || !decoded.valid_encoding? || decoded == ".." || decoded.match?(%r{[/\\[:cntrl:]]})
      end
    end

    def valid_https_url?(value)
      return false unless value.is_a?(String) && value.length <= MAX_URL_LENGTH
      return false if unsafe_text?(value)

      TenantSubdomainRegistry.https_url(value).present?
    end

    def valid_https_navigation_url?(value)
      uri = URI.parse(value)
      return false unless uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && uri.host.present?

      base_url = URI::HTTPS.build(host: uri.host, port: uri.port, path: uri.path.presence || "/").to_s
      TenantSubdomainRegistry.https_url(base_url).present?
    rescue URI::InvalidURIError, URI::InvalidComponentError
      false
    end

    def jsonb_text_bytesize(value)
      case value
      when Hash
        return 2 if value.empty?

        2 + value.sum { |k, v| k.to_s.to_json.bytesize + 2 + jsonb_text_bytesize(v) } + ((value.size - 1) * 2)
      when Array
        return 2 if value.empty?

        2 + value.sum { |item| jsonb_text_bytesize(item) } + ((value.size - 1) * 2)
      else
        value.to_json.bytesize
      end
    end

    def validate_text_field(value, field_name:, max_length:, allow_blank: true)
      if value.nil? || (value.is_a?(String) && value.strip.empty?)
        return allow_blank ? [] : [ "#{field_name} can't be blank" ]
      end
      return [ "#{field_name} must be a string" ] unless value.is_a?(String)

      errors = []
      errors << "#{field_name} is too long (maximum is #{max_length} characters)" if value.length > max_length
      errors << "#{field_name} cannot contain raw HTML or script content" if unsafe_text?(value)
      errors
    end

    def validate_sections(sections, template_key: nil, page_key: nil)
      return [ "sections must be an array" ] unless sections.is_a?(Array)
      return [ "sections cannot have more than #{MAX_SECTIONS} items" ] if sections.length > MAX_SECTIONS
      if jsonb_text_bytesize(sections) > MAX_SECTIONS_BYTES
        return [ "sections exceed the maximum size of #{MAX_SECTIONS_BYTES} bytes" ]
      end

      errors = []
      seen_ids = Set.new
      sections.each_with_index do |section, idx|
        prefix = "sections[#{idx}]"
        unless section.is_a?(Hash)
          errors << "#{prefix} must be an object"
          next
        end
        raw = section.stringify_keys
        type = raw["type"]
        unless SECTION_TYPES.include?(type)
          errors << "#{prefix}.type must be one of #{SECTION_TYPES.join(', ')}"
          next
        end

        if raw.key?("id") && raw["id"].present?
          id = raw["id"]
          if !id.is_a?(String) || !SECTION_ID_PATTERN.match?(id)
            errors << "#{prefix}.id must be a lowercase identifier"
          elsif !seen_ids.add?(id)
            errors << "#{prefix}.id must be unique within the page"
          end
        end

        spec = SECTION_FIELDS.fetch(type)
        allowed_keys = %w[id type] + spec[:required] + spec[:optional]
        unknown_keys = raw.keys - allowed_keys
        errors << "#{prefix} contains unsupported keys: #{unknown_keys.sort.join(', ')}" if unknown_keys.any?

        spec[:required].each do |key|
          if !raw.key?(key) || raw[key].nil? || (raw[key].is_a?(String) && raw[key].strip.empty?)
            errors << "#{prefix}.#{key} is required"
          end
        end

        if type == "video_embed"
          errors << "#{prefix}: use a direct YouTube or Vimeo link" unless embed_url(raw["video_url"])
          errors << "#{prefix}: title must be 2–120 characters" unless raw["title"].to_s.strip.size.between?(2, 120)
        elsif type == "hero" && raw["video_media_asset_id"] && !raw["media_asset_id"] && raw["image_url"].blank?
          errors << "#{prefix}: choose a poster photo for the video"
        end

        if type == "form_embed"
          if !raw["form_kind"].nil? && !FORM_KINDS.include?(raw["form_kind"])
            errors << "#{prefix}.form_kind must be one of #{FORM_KINDS.join(', ')}"
          elsif raw["form_kind"] == "business_tax_inquiry" && template_key.present? && template_key != "accounting_tax_firm"
            errors << "#{prefix}.form_kind business_tax_inquiry is only available for accounting_tax_firm sites"
          end
        end

        (spec[:required] + spec[:optional]).each do |key|
          next unless raw.key?(key) && !raw[key].nil?
          next if key == "form_kind"
          if key == "phones"
            entries = raw[key]
            errors << "#{prefix}: invalid phone directory" unless entries.is_a?(Array) && entries.size <= 8 && entries.all? { |e| directory_phone?(e) }
            next
          elsif key == "topics"
            topics = raw[key]
            unless %w[contact interest].include?(raw["form_kind"]) && topics.is_a?(Array) && topics.size <= 12 &&
                topics.all? { |t| t.is_a?(String) && t.strip.size >= 2 && t.size <= 80 && !unsafe_text?(t) }
              errors << "#{prefix}: choose up to 12 topics of 2–80 characters"
            end
            next
          end

          if key.end_with?("media_asset_id")
            errors << "#{prefix}: invalid media ID" unless raw[key].is_a?(Integer) && raw[key].positive?
          elsif key == "items"
            errors.concat(validate_items(raw["items"], section_type: type, prefix: "#{prefix}.items"))
          elsif URL_FIELD_NAMES.include?(key)
            unless valid_link_url?(raw[key])
              errors << "#{prefix}.#{key} must be an https:// URL or relative /path without HTML/script"
            end
          else
            max = %w[body intro note].include?(key) ? MAX_TEXT_LENGTH : MAX_TITLE_LENGTH
            errors.concat(validate_text_field(raw[key], field_name: "#{prefix}.#{key}", max_length: max, allow_blank: !spec[:required].include?(key)))
          end
        end
      end
      errors
    end

    def training_pages
      photos = %w[1551632811-561732d1e306 1470770841072-f978cf4d019e 1464822759023-fed622ff2c3b].map do |photo|
        "https://images.unsplash.com/photo-#{photo}?w=1400&q=85"
      end
      programs = [
        [ "Trail skills", "Learn to read a map and choose a safe route with a guide.", "$85", "3 hours", "Workshop" ],
        [ "Lakeside walk", "Follow the shoreline to a quiet spot for a picnic.", "$55", "2 hours", "Guided tour" ],
        [ "Alpine ascent", "Climb above the tree line for a view of the entire valley.", "$145", "Full day", "Small group" ]
      ].map.with_index do |(title, description, price, duration, badge), index|
        { title: title, description: description, price: price, duration: duration, badge: badge, image_url: photos[index],
          image_alt: title, cta_label: "Ask about dates", cta_url: "/contact" }
      end
      gallery = [ "On the trail", "At the water’s edge", "Above the valley" ].map.with_index do |caption, index|
        { image_url: photos[index], alt: caption, caption: caption }
      end
      [
        [ "home", "Home", "/", [
          { type: "hero", eyebrow: "Field courses & guided tours", heading: "Find your footing in the mountains",
            subheading: "Build trail skills and explore the valley with a local guide.",
            image_url: photos.last, image_alt: "Snow on the peaks", cta_label: "Explore programs", cta_url: "/services",
            secondary_cta_label: "Plan a trip", secondary_cta_url: "/contact" },
          { type: "service_cards", heading: "Featured programs", items: programs },
          { type: "photo_gallery", heading: "From the trail", items: gallery.rotate }
        ] ],
        [ "services", "Programs", "services", [ { type: "service_cards", heading: "Choose your outing", items: programs } ] ],
        [ "about", "Team", "about", [ { type: "team_roster", heading: "Your guides", items: [
          { name: "River", role: "Lead guide", bio: "Leads small groups along the ridge and teaches navigation." },
          { name: "Sky", role: "Field instructor", bio: "Teaches first-time hikers how to plan a day outdoors." }
        ] } ] ],
        [ "contact", "Contact", "contact", [
          { type: "contact_details", heading: "Call a guide", phones: [ { label: "Bookings", number: "+1 202 555 0142", whatsapp: true } ] },
          { type: "form_embed", form_kind: "contact", heading: "Plan a trip", topics: [ "Training", "Guided tours" ] }
        ] ]
      ].map.with_index do |(key, title, slug, sections), position|
        { page_key: key, title: title, slug: slug, position: position, visible: true, sections: sections.map(&:deep_stringify_keys) }
      end
    end

    def default_pages_for(template_key, layout_style: nil)
      return training_pages if template_key == "employer_business" && layout_style == "training_and_tours"

      is_tax = template_key == "accounting_tax_firm"
      [
        {
          page_key: "home", title: "Home", slug: "/", position: 0, visible: true,
          sections: [
            {
              "id" => "hero-main",
              "type" => "hero",
              "heading" => is_tax ? "Trusted Tax & Accounting Advisory" : "Welcome to Our Business",
              "subheading" => is_tax ? "Serving individuals and businesses with clarity and care." : "Learn about our team and services.",
              "cta_label" => "Contact Us",
              "cta_url" => "/contact"
            }
          ]
        },
        {
          page_key: "about", title: "About", slug: "about", position: 1, visible: true,
          sections: [
            { "id" => "about-body", "type" => "rich_text", "heading" => "About Us", "body" => "Tell visitors about your organization." }
          ]
        },
        {
          page_key: "services", title: "Services", slug: "services", position: 2, visible: true,
          sections: [
            {
              "id" => "services-list",
              "type" => "service_cards",
              "heading" => "Our Services",
              "items" => [
                { "title" => is_tax ? "Tax Preparation & Advisory" : "Core Services", "description" => "Structured service overview." }
              ]
            }
          ]
        },
        {
          page_key: "resource", title: is_tax ? "Tax Resources" : "Resources", slug: "resources", position: 3, visible: true,
          sections: [
            {
              "id" => "resource-links",
              "type" => "resource_links",
              "heading" => is_tax ? "Helpful Forms & Resources" : "Resources",
              "items" => [
                { "title" => "Contact Office", "url" => "/contact", "description" => "Reach out for assistance." }
              ]
            }
          ]
        },
        {
          page_key: "contact", title: "Contact", slug: "contact", position: 4, visible: true,
          sections: [
            { "id" => "contact-form", "type" => "form_embed", "heading" => "Get in Touch", "form_kind" => "contact" }
          ]
        }
      ]
    end

    private

    def validate_items(items, section_type:, prefix:)
      return [ "#{prefix} must be an array" ] unless items.is_a?(Array)
      return [ "#{prefix} cannot have more than #{MAX_ITEMS_PER_SECTION} entries" ] if section_type != "team_roster" && items.length > MAX_ITEMS_PER_SECTION
      return [ "#{prefix} needs 1–36 members" ] if section_type == "team_roster" && !items.size.between?(1, 36)

      if section_type == "photo_gallery" && !items.size.between?(1, 12)
        return [ "#{prefix} needs 1–12 photos" ]
      end
      spec = ITEM_FIELDS.fetch(section_type)
      allowed = spec[:required] + spec[:optional]
      errors = []

      items.each_with_index do |item, index|
        item_prefix = "#{prefix}[#{index}]"
        unless item.is_a?(Hash)
          errors << "#{item_prefix} must be an object"
          next
        end
        raw = item.stringify_keys
        if section_type == "team_roster"
          errors << "#{item_prefix}: featured must be boolean" if raw.key?("featured") && ![ true, false ].include?(raw["featured"])
          errors << "#{item_prefix}: use HTTPS" if raw["image_url"].present? && !valid_https_url?(raw["image_url"])
          errors << "#{item_prefix}: add a portrait description" if (raw["media_asset_id"] || raw["image_url"].present?) && raw["image_alt"].blank?
        end
        if section_type == "photo_gallery" && raw["media_asset_id"].blank? && raw["image_url"].blank?
          errors << "#{item_prefix}: choose a photo or enter its URL"
        end
        unknown = raw.keys - allowed
        errors << "#{item_prefix} contains unsupported keys: #{unknown.sort.join(', ')}" if unknown.any?

        spec[:required].each do |key|
          if !raw.key?(key) || raw[key].nil? || (raw[key].is_a?(String) && raw[key].strip.empty?)
            errors << "#{item_prefix}.#{key} is required"
          end
        end

        allowed.each do |key|
          next unless raw.key?(key) && !raw[key].nil?

          next if key == "featured"
          next if section_type == "team_roster" && key == "image_url" && raw[key].is_a?(String) && raw[key].blank?
          if key == "media_asset_id"
            errors << "#{item_prefix}: invalid media ID" unless raw[key].is_a?(Integer) && raw[key].positive?
          elsif key == "apply_url"
            errors << "#{item_prefix}.apply_url must be an https:// URL, /path or mailto: address" unless valid_application_url?(raw[key])
          elsif URL_FIELD_NAMES.include?(key)
            unless valid_link_url?(raw[key])
              errors << "#{item_prefix}.#{key} must be an https:// URL or relative /path without HTML/script"
            end
          else
            max = %w[description answer summary].include?(key) ? MAX_TEXT_LENGTH : MAX_TITLE_LENGTH
            max = { "name" => 120, "role" => 120, "bio" => 1000, "group" => 80, "image_alt" => 300 }.fetch(key, max) if section_type == "team_roster"
            max = 60 if %w[price duration].include?(key)
            errors.concat(validate_text_field(raw[key], field_name: "#{item_prefix}.#{key}", max_length: max, allow_blank: !spec[:required].include?(key)))
          end
        end
      end
      errors
    end
  end
end
