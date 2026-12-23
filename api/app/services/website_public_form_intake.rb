# frozen_string_literal: true

# Validates, redacts, and stores one public Website form submission (#988):
# Contact, Interest, or Business Tax Inquiry (/intake/business). The caller
# has already resolved the published site from the request host. Every write
# runs inside TenantScope.with_website_public_write, whose INSERT-only policy
# lets an anonymous visitor add a row to that one site's inbox and read
# nothing back, so the row goes in with insert_all!(returning: false) and the
# reference UUID is generated here.
class WebsitePublicFormIntake
  class Invalid < StandardError
    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super("Website form submission is invalid")
    end
  end

  Result = Data.define(:reference_uuid, :status, :redacted, :stored)

  FORM_KINDS = WebsiteFormSubmission::FORM_KINDS
  TEXT_LIMITS = {
    "name" => 200, "business_name" => 200, "topic" => 120, "subject" => 200, "tax_year" => 20, "message" => 5_000
  }.freeze
  REQUIRED_FIELDS = {
    "contact" => %w[name email message],
    "interest" => %w[name email],
    "business_tax_inquiry" => %w[name email business_name]
  }.freeze
  ENTITY_TYPES = %w[sole_proprietor llc s_corp c_corp partnership nonprofit other not_sure].freeze
  SERVICES = %w[
    business_tax_return bookkeeping payroll quarterly_estimates sales_or_gross_receipts_tax
    new_business_setup irs_notice other
  ].freeze
  PREFERRED_CONTACT = %w[email phone].freeze
  EMAIL_PATTERN = /\A[^@\s<>]{1,64}@[^@\s<>]{1,255}\.[a-z]{2,63}\z/i
  PHONE_PATTERN = /\A\+?[0-9 ().-]{7,40}\z/
  SOURCE_PATH_PATTERN = %r{\A/[A-Za-z0-9\-._~/]{0,199}\z}
  # One match per link: "https://www.example.test" counts once.
  LINK_PATTERN = %r{https?://\S+|\bwww\.\S+}i
  SPAM_LINK_THRESHOLD = 4
  HONEYPOT_FIELD = "website_url"

  attr_reader :site, :form_kind

  # site: the hash WebsiteHostRegistry.resolve returns.
  def initialize(site:, params:, source_hostname:, ip_address:, request_id:)
    @site = site
    @params = params
    @source_hostname = source_hostname
    @ip_address = ip_address
    @request_id = request_id
    @form_kind = params["form_kind"].to_s
  end

  # A filled honeypot means a bot. The caller answers as if it worked.
  def honeypot_filled?
    @params[HONEYPOT_FIELD].is_a?(String) && @params[HONEYPOT_FIELD].strip.present?
  end

  def submit!
    fields = normalized_fields
    errors = validation_errors(fields)
    raise Invalid, errors if errors.any?

    redacted_fields = redact!(fields)
    status = spam?(fields) ? "spam" : "new"
    reference_uuid = SecureRandom.uuid
    persist!(fields, reference_uuid: reference_uuid, status: status, redacted_fields: redacted_fields)
    Result.new(reference_uuid: reference_uuid, status: status, redacted: redacted_fields.any?, stored: true)
  end

  private

  def normalized_fields
    fields = TEXT_LIMITS.keys.index_with { |key| clean_text(@params[key]) }
    fields["email"] = clean_text(@params["email"])&.downcase
    fields["phone"] = clean_text(@params["phone"])
    fields["entity_type"] = clean_text(@params["entity_type"])
    fields["preferred_contact"] = clean_text(@params["preferred_contact"])
    fields["services"] = Array(@params["services"]).grep(String).map(&:strip).reject(&:empty?).uniq.first(SERVICES.size)
    source_path = clean_text(@params["source_path"])
    fields["source_path"] = source_path if source_path&.match?(SOURCE_PATH_PATTERN)
    fields
  end

  def clean_text(value)
    return nil unless value.is_a?(String)

    value.unicode_normalize(:nfc).delete("\u0000").gsub(/\r\n?/, "\n").strip.presence
  rescue ArgumentError, Encoding::CompatibilityError
    nil
  end

  def validation_errors(fields)
    errors = {}
    errors["form_kind"] = "Choose a form." unless FORM_KINDS.include?(form_kind)
    if form_kind == "business_tax_inquiry" && site.fetch(:template_key) != "accounting_tax_firm"
      errors["form_kind"] = "This website doesn't take business tax inquiries."
    end
    REQUIRED_FIELDS.fetch(form_kind, []).each do |key|
      errors[key] = "This field is required." if fields[key].blank?
    end
    TEXT_LIMITS.each do |key, limit|
      errors[key] = "Keep this under #{limit} characters." if fields[key] && fields[key].length > limit
    end
    if fields["email"] && (fields["email"].length > 320 || !EMAIL_PATTERN.match?(fields["email"]))
      errors["email"] = "Enter an email address like name@example.com."
    end
    if fields["phone"] && !PHONE_PATTERN.match?(fields["phone"])
      errors["phone"] = "Enter a phone number using digits, spaces, or dashes."
    end
    if fields["entity_type"] && !ENTITY_TYPES.include?(fields["entity_type"])
      errors["entity_type"] = "Choose a business type from the list."
    end
    errors["services"] = "Choose services from the list." if (fields["services"] - SERVICES).any?
    if fields["preferred_contact"] && !PREFERRED_CONTACT.include?(fields["preferred_contact"])
      errors["preferred_contact"] = "Choose email or phone."
    end
    errors
  end

  def redact!(fields)
    redacted = []
    %w[name business_name topic subject tax_year message].each do |key|
      fields[key], changed = WebsiteSensitivePatternRedactor.redact(fields[key])
      redacted << key if changed
    end
    fields["phone"], changed = WebsiteSensitivePatternRedactor.redact_phone(fields["phone"])
    redacted << "phone" if changed
    # A page path never needs digits like these; drop it rather than store a mangled path.
    if WebsiteSensitivePatternRedactor.redact(fields["source_path"]).last
      fields.delete("source_path")
      redacted << "source_path"
    end
    redacted
  end

  def spam?(fields)
    fields.values_at("name", "business_name", "topic", "subject", "message").compact.sum { |text| text.scan(LINK_PATTERN).size } >= SPAM_LINK_THRESHOLD
  end

  def persist!(fields, reference_uuid:, status:, redacted_fields:)
    now = Time.current
    payload = fields.slice("business_name", "topic", "subject", "message", "entity_type", "tax_year", "preferred_contact", "source_path")
      .compact
    payload["services"] = fields["services"] if fields["services"].any?
    payload["redacted_fields"] = redacted_fields if redacted_fields.any?

    TenantScope.with_website_public_write(site.fetch(:tenant_site_id)) do
      ApplicationRecord.transaction do
        WebsiteFormSubmission.insert_all!(
          [ {
            tenant_site_id: site.fetch(:tenant_site_id),
            organization_id: site.fetch(:organization_id),
            company_id: site[:company_id],
            reference_uuid: reference_uuid,
            form_kind: form_kind,
            status: status,
            submitter_name: fields["name"],
            submitter_email: fields["email"],
            submitter_phone: fields["phone"],
            payload: payload,
            redacted_sensitive_patterns: redacted_fields.any?,
            source_hostname: @source_hostname&.first(255),
            submitted_at: now,
            created_at: now,
            updated_at: now
          } ],
          returning: false
        )
        WebsiteAuditLog.append!(
          organization_id: site.fetch(:organization_id),
          company_id: site[:company_id],
          actor_type: "public",
          actor_label: ip_label,
          event_category: "submission",
          action: "website_form_submission#create",
          outcome: "success",
          record_type: "WebsiteFormSubmission",
          record_id: reference_uuid,
          request_id: @request_id,
          metadata: {
            form_kind: form_kind,
            status: status,
            redacted_sensitive_patterns: redacted_fields.any?,
            source_hostname: @source_hostname
          }
        )
      end
    end
  end

  # A keyed, per-day label so staff can spot repeat senders without the audit
  # log holding an IP address (a plain hash of an IPv4 address is reversible).
  def ip_label
    return nil if @ip_address.blank?

    digest = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{Date.current.iso8601}:#{@ip_address}")
    "ip:#{digest.first(16)}"
  end
end
