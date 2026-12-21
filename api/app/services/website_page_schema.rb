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
    hero photo_gallery video_embed rich_text feature_list service_cards jobs_list resource_links faq_list contact_details cta_banner form_embed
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
      optional: %w[heading phone email address hours note]
    },
    "cta_banner" => {
      required: %w[heading],
      optional: %w[body cta_label cta_url]
    },
    "form_embed" => {
      required: %w[form_kind],
      optional: %w[heading intro submit_label]
    }
  }.freeze

  ITEM_FIELDS = {
    "photo_gallery" => { required: %w[alt], optional: %w[media_asset_id image_url caption] },
    "feature_list" => { required: %w[title], optional: %w[description] },
    "service_cards" => { required: %w[title], optional: %w[description media_asset_id image_alt badge price duration cta_label cta_url] },
    "jobs_list" => { required: %w[title summary], optional: %w[department location employment_type apply_label apply_url] },
    "resource_links" => { required: %w[title url], optional: %w[description label] },
    "faq_list" => { required: %w[question answer], optional: [] }
  }.freeze

  URL_FIELD_NAMES = %w[apply_url cta_url secondary_cta_url image_url url logo_url og_image_url].freeze

  class << self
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

    def default_pages_for(template_key)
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
      return [ "#{prefix} cannot have more than #{MAX_ITEMS_PER_SECTION} entries" ] if items.length > MAX_ITEMS_PER_SECTION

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
            max = 60 if %w[price duration].include?(key)
            errors.concat(validate_text_field(raw[key], field_name: "#{item_prefix}.#{key}", max_length: max, allow_blank: !spec[:required].include?(key)))
          end
        end
      end
      errors
    end
  end
end
