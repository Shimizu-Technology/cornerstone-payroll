# frozen_string_literal: true

require "openssl"

module TaxPortal
  # Taxpayer-signed IRS §7216 consents from the Tax Client Portal (#985, p3.04).
  #
  # A tax_return_consents row is a consent that someone has already signed;
  # there is no unsigned state. Signing in the portal therefore records a new
  # portal_esign consent from a consent form: the firm's published Rev. Proc.
  # 2013-14 template for that purpose (or the built-in default), rendered on
  # the server only from values the stored row keeps. The row keeps the
  # template version, the exact signed text (rendered_disclosure_text) and
  # its SHA-256, which the database checks, so a later firm or client rename
  # never changes the taxpayer's signed copy.
  #
  # Portal-signable forms in v1:
  # - payroll_entity_link (Use, whole client): business clients only, the only
  #   clients that link to a Payroll company.
  # - portal_third_party_access (Disclosure): the taxpayer names the person who
  #   gets view-and-download portal access.
  # A portal consent covers the whole client or one tax year. A single-return
  # consent, advisory_cross_service and third_party_disclosure (which need a
  # service list or purpose the firm writes) stay staff-recorded.
  module ConsentService
    PORTAL_SIGNABLE_PURPOSES = %w[payroll_entity_link portal_third_party_access].freeze
    BUSINESS_ONLY_PURPOSES = %w[payroll_entity_link].freeze
    PLACEHOLDER = /\{\{[a-z_]+\}\}/
    PORTAL_SPECIFIC_INFORMATION = "the tax returns, documents and status information that {{firm_name}} makes visible " \
      "in your Tax Client Portal profile"
    PREVIEW_SIGNATURE = "[your typed full name]"
    PREVIEW_DATE = "[date signed]"
    PREVIEW_RECIPIENT = "[the person you name]"
    MAX_TEXT_LENGTH = 200

    module_function

    # The consents the acting link may list, open and download. The client's
    # own login, and anyone acting on their authority, sees all of them.
    # Somebody whose access rests on a consent sees that consent, and those
    # that reach no further than it does, by the rule for their returns
    # (TaxPortal::VisibleReturns): on a return they can open, or for the year
    # it names, or every one when it names neither. When it can't be read or
    # is no longer active, the answer is none.
    def consents_for(link)
      consents = client_consents(link)
      return consents unless VisibleReturns.consent_limited?(link)

      access = VisibleReturns.consent_for(link)
      return consents.none unless access

      visible = consents.where(id: access.id).or(consents.where(tax_return_id: VisibleReturns.for(link).select(:id)))
      return visible if access.tax_return_id

      beyond_returns = consents.where(tax_return_id: nil)
      visible.or(access.tax_year ? beyond_returns.where(tax_year: access.tax_year) : beyond_returns)
    end

    # Every consent of the client. Row level security already limits a portal
    # session to its own client; the pins keep the query honest anywhere.
    def client_consents(link)
      TaxReturnConsent.where(organization_id: link.organization_id, tax_client_id: link.tax_client_id)
    end

    def signable?(purpose_key, tax_client)
      PORTAL_SIGNABLE_PURPOSES.include?(purpose_key) &&
        (!BUSINESS_ONLY_PURPOSES.include?(purpose_key) || tax_client.client_type == "business")
    end

    def client_wide?(purpose_key)
      TaxReturnConsent::CLIENT_WIDE_PURPOSES.include?(purpose_key)
    end

    def template_for(organization, purpose_key)
      TaxComplianceTemplate.effective_for(organization: organization, template_key: purpose_key)
    end

    # The forms this client may sign, each with a preview of its text and the
    # version and body digest a signature must echo back. scope: client (the
    # form always covers the whole client), year (a tax year is required) or
    # client_or_year.
    def forms(organization:, tax_client:, authority:, at: Time.current)
      PORTAL_SIGNABLE_PURPOSES.filter_map do |purpose|
        next unless signable?(purpose, tax_client)

        template = template_for(organization, purpose)
        preview = render(template, organization: organization, tax_client: tax_client, signer_name: PREVIEW_SIGNATURE,
          granted_at: at, expires_at: expires_at_for(template, at), recipient_name: PREVIEW_RECIPIENT, preview: true)
        next if preview.nil?

        whole_client = client_wide?(purpose)
        year_only = !whole_client && !authority.consent_decision(client_wide: true).allowed?
        {
          id: purpose, purpose_key: purpose, consent_kind: template.consent_kind, title: template.title,
          disclosure_version: template.version, template_sha256: template.body_sha256,
          default_expiry_days: template.default_expiry_days,
          scope: whole_client ? "client" : (year_only ? "year" : "client_or_year"),
          recipient_required: template.consent_kind == "disclosure",
          preview_text: preview,
          can_sign: authority.consent_decision(client_wide: whole_client).allowed?
        }
      end
    end

    def expires_at_for(template, granted_at)
      granted_at + (template.default_expiry_days || TaxComplianceTemplate::DEFAULT_EXPIRY_DAYS).days
    end

    # The template's text with every placeholder filled, or nil when the
    # template uses one the portal can't fill (a firm's custom field).
    def render(template, organization:, tax_client:, signer_name:, granted_at:, expires_at:, recipient_name: nil,
               tax_year: nil, preview: false)
      values = {
        "firm_name" => organization.name,
        "taxpayer_name" => taxpayer_name(tax_client),
        "tax_scope" => tax_year ? "your tax returns for tax year #{tax_year}" : "all tax years in your client profile",
        "specific_information" => PORTAL_SPECIFIC_INFORMATION.gsub("{{firm_name}}", organization.name.to_s),
        "recipient_name" => recipient_name,
        "duration_text" => "This consent expires on #{long_date(expires_at)}.",
        "signature_block" => preview ? PREVIEW_SIGNATURE : "/s/ #{signer_name} (signed electronically)",
        "signed_date" => preview ? PREVIEW_DATE : long_date(granted_at)
      }
      text = template.body_text.gsub(PLACEHOLDER) do |placeholder|
        value = values[placeholder[2..-3]]
        value.nil? ? placeholder : value.to_s
      end
      text.match?(PLACEHOLDER) ? nil : TaxComplianceTemplate.canonical_body(text)
    end

    # The verbatim signed text of a portal e-signed consent and whether its
    # SHA-256 matches: the stored copy, or for a consent signed before copies
    # were stored, the text rendered again from its terms (the organization's
    # non-draft template of that version, then the built-in default of that
    # version, since a firm may reuse its number). A staff consent was signed
    # on paper; its signed copy is the evidence document.
    def signed_text(consent, organization:, tax_client:)
      return [ nil, false ] unless consent.signature_method == "portal_esign"

      stored = consent.rendered_disclosure_text
      return [ stored, true ] if stored && Digest::SHA256.hexdigest(stored) == consent.disclosure_text_sha256
      return [ nil, false ] unless consent.tax_return_id.nil?

      candidates = TaxComplianceTemplate.for_organization(organization)
        .where(template_key: consent.purpose_key, version: consent.disclosure_version).where.not(status: "draft").to_a
      if consent.disclosure_version == TaxComplianceTemplate::DEFAULT_VERSION
        candidates << TaxComplianceTemplate.builtin_default_for(organization: organization, template_key: consent.purpose_key)
      end
      candidates.each do |template|
        text = render(template, organization: organization, tax_client: tax_client, signer_name: consent.signer_name,
          granted_at: consent.granted_at, expires_at: consent.expires_at, recipient_name: consent.recipient_name,
          tax_year: consent.tax_year)
        return [ text, true ] if text && TaxComplianceTemplate.canonical_sha256(text) == consent.disclosure_text_sha256
      end
      [ nil, false ]
    end

    # An unrevoked, unexpired consent with the same terms: signing again would
    # only duplicate it.
    def duplicate_active?(link, purpose_key:, tax_year:, recipient_name:, at: Time.current)
      scope = client_consents(link).active_at(at).where(purpose_key: purpose_key, tax_year: tax_year, tax_return_id: nil)
      scope = scope.where("lower(recipient_name) = ?", recipient_name.downcase) if recipient_name
      TaxReturnConsent.uncached { scope.exists? }
    end

    # Holds the client's signing of one purpose until the transaction ends, so
    # two concurrent signatures never both pass duplicate_active?.
    def lock_signing!(link, purpose_key)
      key = Zlib.crc32("tax_portal_consent:#{link.tax_client_id}:#{purpose_key}") & 0x7fffffff
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", link.organization_id.to_i, key ])
      )
    end

    # A keyed hash, so the stored value never gives the address back.
    def signer_ip_hash(ip_address)
      OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "tax_consent_signer_ip:#{ip_address}")
    end

    def taxpayer_name(tax_client)
      return tax_client.business_name.to_s if tax_client.client_type == "business" && tax_client.business_name.present?

      [ tax_client.first_name, tax_client.last_name ].compact_blank.join(" ")
    end

    def long_date(time)
      time.utc.strftime("%B %-d, %Y")
    end
  end
end
