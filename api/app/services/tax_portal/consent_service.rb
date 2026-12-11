# frozen_string_literal: true

require "openssl"

module TaxPortal
  # Taxpayer-signed IRS §7216 consents from the Tax Client Portal (#985, p3.04).
  #
  # A tax_return_consents row is a consent that someone has already signed;
  # there is no unsigned state. Signing in the portal therefore records a new
  # portal_esign consent from a consent form: the firm's published Rev. Proc.
  # 2013-14 template for that purpose (or the built-in default), rendered on
  # the server with values the server can reproduce from the stored row. The
  # row keeps the template version and the SHA-256 of the exact signed text,
  # so the verbatim text is rendered again on read and returned only when its
  # hash still matches.
  #
  # Portal-signable forms in v1:
  # - payroll_entity_link (Use, whole client): business clients only, the only
  #   clients that link to a Payroll company.
  # - portal_third_party_access (Disclosure): the taxpayer names the person who
  #   gets view-and-download portal access.
  # advisory_cross_service and third_party_disclosure need a service list or a
  # purpose the firm writes, so staff keep recording them offline.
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

    # The client's consents, pinned to the acting link's organization and
    # client (the Tax system scope sees every organization).
    def consents_for(link)
      TaxReturnConsent.where(organization_id: link.organization_id, tax_client_id: link.tax_client_id)
    end

    def signable?(purpose_key, tax_client)
      PORTAL_SIGNABLE_PURPOSES.include?(purpose_key) &&
        (!BUSINESS_ONLY_PURPOSES.include?(purpose_key) || tax_client.client_type == "business")
    end

    def template_for(organization, purpose_key)
      TaxComplianceTemplate.effective_for(organization: organization, template_key: purpose_key)
    end

    # The forms this client may sign, each with a preview of its text.
    def forms(organization:, tax_client:, authority:, at: Time.current)
      PORTAL_SIGNABLE_PURPOSES.filter_map do |purpose|
        next unless signable?(purpose, tax_client)

        template = template_for(organization, purpose)
        preview = render(template, organization: organization, tax_client: tax_client, signer_name: PREVIEW_SIGNATURE,
          granted_at: at, expires_at: expires_at_for(template, at), recipient_name: PREVIEW_RECIPIENT, preview: true)
        next if preview.nil?

        {
          id: purpose, purpose_key: purpose, consent_kind: template.consent_kind, title: template.title,
          disclosure_version: template.version, default_expiry_days: template.default_expiry_days,
          scope: TaxReturnConsent::CLIENT_WIDE_PURPOSES.include?(purpose) ? "client" : "client_year_or_return",
          recipient_required: template.consent_kind == "disclosure",
          preview_text: preview,
          can_sign: authority.consent_decision(client_wide: TaxReturnConsent::CLIENT_WIDE_PURPOSES.include?(purpose)).allowed?
        }
      end
    end

    def expires_at_for(template, granted_at)
      granted_at + (template.default_expiry_days || TaxComplianceTemplate::DEFAULT_EXPIRY_DAYS).days
    end

    # The template's text with every placeholder filled, or nil when the
    # template uses one the portal can't fill (a firm's custom field).
    def render(template, organization:, tax_client:, signer_name:, granted_at:, expires_at:, recipient_name: nil,
               tax_year: nil, tax_return: nil, preview: false)
      values = {
        "firm_name" => organization.name,
        "taxpayer_name" => taxpayer_name(tax_client),
        "tax_scope" => tax_scope(tax_year: tax_year, tax_return: tax_return),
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

    # The verbatim signed text of a portal e-signed consent, rendered again
    # from its stored terms, and whether its SHA-256 still matches. A staff
    # consent was signed on paper; its signed copy is the evidence document.
    def signed_text(consent, organization:, tax_client:)
      return [ nil, false ] unless consent.signature_method == "portal_esign"

      template = TaxComplianceTemplate.for_organization(organization)
        .where(template_key: consent.purpose_key, version: consent.disclosure_version).where.not(status: "draft").first
      if template.nil? && consent.disclosure_version == TaxComplianceTemplate::DEFAULT_VERSION
        template = TaxComplianceTemplate.builtin_default_for(organization: organization, template_key: consent.purpose_key)
      end
      return [ nil, false ] unless template

      text = render(template, organization: organization, tax_client: tax_client, signer_name: consent.signer_name,
        granted_at: consent.granted_at, expires_at: consent.expires_at, recipient_name: consent.recipient_name,
        tax_year: consent.tax_year, tax_return: consent.tax_return)
      verified = text.present? && TaxComplianceTemplate.canonical_sha256(text) == consent.disclosure_text_sha256
      verified ? [ text, true ] : [ nil, false ]
    end

    # An unrevoked, unexpired consent with the same terms: signing again would
    # only duplicate it.
    def duplicate_active?(link, purpose_key:, tax_year:, tax_return_id:, recipient_name:, at: Time.current)
      scope = consents_for(link).active_at(at).where(purpose_key: purpose_key, tax_year: tax_year, tax_return_id: tax_return_id)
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

    def tax_scope(tax_year:, tax_return:)
      if tax_return
        "your tax return for tax year #{tax_return.tax_year}"
      elsif tax_year
        "your tax returns for tax year #{tax_year}"
      else
        "all tax years in your client profile"
      end
    end

    def long_date(time)
      time.utc.strftime("%B %-d, %Y")
    end
  end
end
