# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # IRS §7216 consents on the acting link's taxpayer profile (#985, p3.04).
      #
      # - Every active link views and downloads the profile's consents, except
      #   that somebody whose access rests on a consent sees only what it
      #   covers (TaxPortal::ConsentService.consents_for). The response says
      #   per consent and per form what this link may do.
      # - Signing and revoking follow TaxPortal::ActingLinkAuthority; a refusal
      #   is a logged 403 (portal_view_only_link or portal_authority_insufficient).
      # - Signing records a new portal_esign consent from a consent form (see
      #   TaxPortal::ConsentService): POST /consents/:id/sign takes the form's
      #   id (its purpose key) from consent_forms and must echo its
      #   disclosure_version and template_sha256. A recorded consent is
      #   already signed, so its numeric id there is a logged 409.
      # - Revoking a portal_third_party_access consent also revokes the links
      #   it authorized. tax_portal_links_for_user already stops resolving
      #   them the moment the consent is revoked; marking the rows revoked runs
      #   after the portal scope (TaxPortalLinkSystemStep), since the portal
      #   scope can update only the acting link's notification_preference
      #   (trigger-guarded, #984), never a link's status.
      #
      # - Signing portal_third_party_access also records whom the taxpayer asked
      #   to share with (TaxPortalShareRequest: name, email, relationship), for
      #   staff to invite. It invites nobody, and the email never enters the
      #   signed text or its hash.
      #
      # Everything else runs in TenantScope.with_tax_portal under row level
      # security, where TaxReturnConsentGuards' portal e-sign rule applies.
      # Audit entries hold IDs, kinds and purposes, never signer or recipient
      # names.
      class ConsentsController < BaseController
        include TaxPortalLinkSystemStep

        MAX_CONSENTS = 200
        # The form that names someone to invite.
        SHARE_PURPOSE = "portal_third_party_access"
        DEPENDENT_LINK_REASON = "The §7216 consent that authorized this link was revoked"

        before_action :load_acting_profile
        before_action :set_consent, only: %i[show download revoke]

        # GET /api/v1/tax_portal/consents
        def index
          now = Time.current
          consents = TaxReturnConsent.uncached do
            consent_scope.order(granted_at: :desc, id: :desc).limit(MAX_CONSENTS).to_a
          end
          forms = ::TaxPortal::ConsentService.forms(organization: portal_organization, tax_client: @tax_client,
            authority: @authority, at: now)
          tax_audit("read", resource_type: "TaxReturnConsent", metadata: { result_count: consents.size })
          render json: { consents: consents.map { |consent| summary(consent, at: now) }, consent_forms: forms }
        end

        # GET /api/v1/tax_portal/consents/:id
        # With the verbatim signed text of a portal e-signed consent (rendered
        # again, returned only while its SHA-256 matches), or the id of a staff
        # consent's signed copy when it's visible in the portal.
        def show
          text, verified = signed_text(@consent)
          tax_audit("read", resource: @consent, metadata: audit_terms(@consent).merge(text_verified: verified))
          render json: { consent: summary(@consent).merge(disclosure_text: text, disclosure_text_verified: verified,
            signed_document_id: signed_document&.id) }
        end

        # GET /api/v1/tax_portal/consents/:id/download
        # A portal e-signed consent's verified text as a text attachment, or a
        # short-lived signed link to a staff consent's clean, portal-visible
        # signed copy. Otherwise a logged 404.
        def download
          text, verified = signed_text(@consent)
          if verified
            tax_audit("download", resource: @consent, metadata: audit_terms(@consent).merge(format: "text"))
            return send_data text, filename: "section-7216-consent-#{@consent.id}.txt", type: "text/plain; charset=utf-8",
              disposition: "attachment"
          end

          document = signed_document
          return render_tax_denied(:not_found, reason: "No downloadable copy of this consent", resource: @consent) unless document

          url = begin
            TaxDocumentStorage.new.signed_url(document.storage_key, organization_id: current_portal_link.organization_id,
              filename: document.filename, content_type: document.content_type, disposition: "attachment")
          rescue TaxDocumentStorage::ConfigurationError, TaxDocumentStorage::InvalidKeyError
            return render json: { error: "Tax document storage is unavailable. Try again shortly.",
              code: "tax_document_storage_unavailable" }, status: :service_unavailable
          end
          ttl = TaxDocumentStorage::URL_TTL.to_i
          tax_audit("download", resource: @consent, metadata: audit_terms(@consent).merge(format: "signed_document",
            tax_return_document_id: document.id, expires_in: ttl))
          render json: { url: url, disposition: "attachment", expires_in: ttl, expires_at: ttl.seconds.from_now.iso8601 }
        end

        # POST /api/v1/tax_portal/consents/:id/sign
        # { typed_signature_name, affirmative_consent: true, disclosure_version,
        #   template_sha256, tax_year (not for a whole-client form; required for
        #   a joint return spouse), recipient_name (Disclosure forms only),
        #   recipient_email and recipient_relationship (portal_third_party_access only) }
        def sign
          purpose = params[:id].to_s
          return refuse_unknown_form(purpose) unless ::TaxPortal::ConsentService::PORTAL_SIGNABLE_PURPOSES.include?(purpose)

          # A link that can sign nothing is refused before anything about the
          # form or the request is looked at.
          decision = @authority.consent_decision(client_wide: false)
          return deny_authority(decision, purpose_key: purpose) unless decision.allowed?
          unless ::TaxPortal::ConsentService.signable?(purpose, @tax_client)
            return refuse(:unprocessable_content, code: "tax_consent_form_unavailable",
              error: "This consent form isn't available for this profile", purpose_key: purpose)
          end

          tax_year, scope_error = signing_year(::TaxPortal::ConsentService.client_wide?(purpose))
          if scope_error
            return refuse(:unprocessable_content, code: "tax_consent_invalid", error: scope_error[1], fields: [ scope_error[0] ],
              purpose_key: purpose)
          end

          decision = @authority.consent_decision(client_wide: tax_year.nil?)
          return deny_authority(decision, purpose_key: purpose) unless decision.allowed?

          signer_name = bounded_text(params[:typed_signature_name])
          unless signer_name
            return refuse(:unprocessable_content, code: "tax_consent_signature_required",
              error: "Type your full name to sign", fields: %w[typed_signature_name], purpose_key: purpose)
          end
          unless params[:affirmative_consent].to_s == "true"
            return refuse(:unprocessable_content, code: "tax_consent_affirmation_required",
              error: "Check the box to affirmatively consent", fields: %w[affirmative_consent], purpose_key: purpose)
          end

          template = ::TaxPortal::ConsentService.template_for(portal_organization, purpose)
          unless params[:disclosure_version].to_s == template.version && params[:template_sha256].to_s.downcase == template.body_sha256
            return refuse(:conflict, code: "tax_consent_form_changed",
              error: "This consent form changed since it was shown. Review the current form and sign again.", purpose_key: purpose)
          end

          recipient_name = nil
          if template.consent_kind == "disclosure"
            recipient_name = bounded_text(params[:recipient_name])
            unless recipient_name
              return refuse(:unprocessable_content, code: "tax_consent_invalid", error: "Name the person who gets access",
                fields: %w[recipient_name], purpose_key: purpose)
            end
          elsif params[:recipient_name].present?
            return refuse(:unprocessable_content, code: "tax_consent_invalid", error: "A Use consent names no recipient",
              fields: %w[recipient_name], purpose_key: purpose)
          end

          person = purpose == SHARE_PURPOSE ? share_person(purpose, recipient_name) : nil
          return if performed?

          consent = nil
          text = nil
          TaxReturnConsent.transaction do
            ::TaxPortal::ConsentService.lock_signing!(current_portal_link, purpose)
            if ::TaxPortal::ConsentService.duplicate_active?(current_portal_link, purpose_key: purpose, tax_year: tax_year,
                recipient_name: recipient_name)
              refuse(:conflict, code: "tax_consent_already_active",
                error: "An active consent with these terms is already on file", purpose_key: purpose)
              next
            end

            now = Time.current
            expires_at = ::TaxPortal::ConsentService.expires_at_for(template, now)
            text = ::TaxPortal::ConsentService.render(template, organization: portal_organization, tax_client: @tax_client,
              signer_name: signer_name, granted_at: now, expires_at: expires_at, recipient_name: recipient_name,
              tax_year: tax_year)
            unless text
              refuse(:unprocessable_content, code: "tax_consent_form_unavailable",
                error: "This consent form needs details only the firm can fill in; ask the firm for it", purpose_key: purpose)
              next
            end

            consent = TaxReturnConsent.new(
              organization_id: current_portal_link.organization_id, tax_client: @tax_client, tax_year: tax_year,
              consent_kind: template.consent_kind, purpose_key: purpose, recipient_name: recipient_name,
              disclosure_version: template.version, disclosure_text_sha256: TaxComplianceTemplate.canonical_sha256(text),
              rendered_disclosure_text: text,
              signature_method: "portal_esign", signer_name: signer_name, signer_user_id: current_user.id,
              signer_ip_hash: ::TaxPortal::ConsentService.signer_ip_hash(request.remote_ip),
              signer_user_agent: request.user_agent.to_s.first(500).presence || "unknown",
              granted_at: now, expires_at: expires_at, copy_delivered_at: now, copy_delivery_channel: "portal"
            )
            unless consent.save
              refuse(:unprocessable_content, code: "tax_consent_invalid", error: "Validation failed",
                fields: consent.errors.attribute_names.map(&:to_s).uniq.sort, purpose_key: purpose)
              next
            end
            request = person && TaxPortalShareRequest.create!(**person, organization_id: consent.organization_id,
              tax_client: @tax_client, tax_return_consent: consent, requested_by_link_id: current_portal_link.id)
            record_tax_audit!("mutation", resource: consent, metadata: audit_terms(consent)
              .merge(signed: true, share_request_id: request&.id).compact)
          end
          return if performed?

          render json: { consent: summary(consent).merge(disclosure_text: text, disclosure_text_verified: true) },
            status: :created
        end

        # POST /api/v1/tax_portal/consents/:id/revoke { reason (optional) }
        # Takes effect at once. A consent already revoked (including by a
        # concurrent request) is a logged 409.
        def revoke
          decision = @authority.consent_decision(client_wide: @consent.tax_year.nil? && @consent.tax_return_id.nil?)
          return deny_authority(decision, resource: @consent) unless decision.allowed?

          reason = params[:reason]
          unless reason.nil? || (reason.is_a?(String) && reason.strip.length <= 500)
            return refuse(:unprocessable_content, code: "tax_consent_invalid", error: "reason must be text up to 500 characters",
              fields: %w[revocation_reason], resource: @consent)
          end

          TaxReturnConsent.transaction do
            @consent.lock!
            if @consent.revoked?
              refuse(:conflict, code: "tax_consent_already_revoked", error: "This consent is already revoked.", resource: @consent)
              next
            end

            @consent.revoke!(actor: current_user, reason: reason)
            record_tax_audit!("mutation", resource: @consent, metadata: audit_terms(@consent).merge(revoked: true))
          end
          return if performed?

          revoked = summary(@consent)
          return render json: { consent: revoked, revoked_link_ids: [] } unless @consent.purpose_key == SHARE_PURPOSE

          after_portal_scope do
            render json: { consent: revoked, revoked_link_ids: revoke_dependent_links!(@consent) }
          end
        end

        private

        attr_reader :authority

        def load_acting_profile
          @tax_client = TaxClient.find_by(id: current_portal_link.tax_client_id,
            organization_id: current_portal_link.organization_id, archived_at: nil, system_kind: nil)
          return render_tax_denied(:not_found, reason: "Tax client profile not found") unless @tax_client

          @authority = ::TaxPortal::ActingLinkAuthority.new(link: current_portal_link, tax_client: @tax_client)
        end

        def consent_scope
          ::TaxPortal::ConsentService.consents_for(current_portal_link)
        end

        def set_consent
          id = portal_record_id(params[:id])
          @consent = id && TaxReturnConsent.uncached { consent_scope.find_by(id: id) }
          return if @consent

          render_tax_denied(:not_found, reason: "Consent not found for this profile")
        end

        def signed_text(consent)
          ::TaxPortal::ConsentService.signed_text(consent, organization: portal_organization, tax_client: @tax_client)
        end

        # [tax_year, nil] or [nil, [field, message]]. A portal consent covers
        # the whole client or one tax year, never a single return.
        def signing_year(client_wide)
          if params[:tax_return_id].present?
            return [ nil, [ "tax_return_id", "A portal consent covers a tax year; ask the firm for a single-return consent" ] ]
          end

          value = params[:tax_year].presence
          return [ nil, nil ] if value.nil?
          return [ nil, [ "tax_year", "This consent covers the whole profile, not one year" ] ] if client_wide

          year = value.to_s.match?(/\A\d{4}\z/) ? value.to_i : nil
          year&.between?(1990, 2100) ? [ year, nil ] : [ nil, [ "tax_year", "tax_year must be a four-digit year" ] ]
        end

        # Runs in the Tax system scope, after the consent's revocation committed
        # in the portal scope; audited in its own transaction.
        def revoke_dependent_links!(consent)
          TaxClientAccountLink.transaction do
            links = TaxClientAccountLink.where(organization_id: consent.organization_id, tax_client_id: consent.tax_client_id,
              tax_return_consent_id: consent.id, authorization_basis: "sec_7216_disclosure_consent")
              .where.not(status: "revoked").lock("FOR UPDATE").order(:id).to_a
            links.each do |link|
              link.revoke!(actor: current_user, reason: DEPENDENT_LINK_REASON)
              record_tax_audit!("mutation", resource: link, metadata: { revoked: true, tax_return_consent_id: consent.id,
                link_id: current_portal_link.id, cause: "consent_revoked" })
            end
            links.map(&:id)
          end
        end

        def summary(consent, at: Time.current)
          {
            id: consent.id, consent_kind: consent.consent_kind, purpose_key: consent.purpose_key, tax_year: consent.tax_year,
            tax_return_id: consent.tax_return_id, recipient_name: consent.recipient_name,
            disclosure_version: consent.disclosure_version, disclosure_text_sha256: consent.disclosure_text_sha256,
            signature_method: consent.signature_method, signer_name: consent.signer_name,
            signed_by_you: consent.signer_user_id.present? && consent.signer_user_id == current_user.id,
            granted_at: consent.granted_at.iso8601, expires_at: consent.expires_at.iso8601,
            copy_delivered_at: consent.copy_delivered_at.iso8601, copy_delivery_channel: consent.copy_delivery_channel,
            status: consent.status(at), revoked_at: consent.revoked_at&.iso8601,
            can_sign: false,
            can_revoke: !consent.revoked? &&
              authority.consent_decision(client_wide: consent.tax_year.nil? && consent.tax_return_id.nil?).allowed?
          }
        end

        # A staff consent's signed copy when it's clean and visible in the
        # portal (row level security adds the same rule). A person whose own
        # access rests on a consent gets only files of the returns it covers.
        def signed_document
          return nil unless @consent.signature_evidence_document_id

          documents = TaxReturnDocument.where(organization_id: @consent.organization_id, tax_client_id: @consent.tax_client_id,
            id: @consent.signature_evidence_document_id).portal_visible
          if ::TaxPortal::VisibleReturns.consent_limited?(current_portal_link)
            documents = documents.where(tax_return_id: ::TaxPortal::VisibleReturns.for(current_portal_link).select(:id))
          end
          documents.first
        end

        # { person_name, email, relationship } for the request, or a logged
        # refusal naming the first field that's wrong.
        def share_person(purpose, name)
          email = TaxPortalShareRequest.normalized_email(params[:recipient_email])
          unless email
            refuse(:unprocessable_content, code: "tax_consent_recipient_email_invalid",
              error: "Enter the person's email, like name@example.com", fields: %w[recipient_email], purpose_key: purpose)
            return
          end
          relationship = params[:recipient_relationship].to_s
          unless TaxPortalShareRequest::RELATIONSHIPS.include?(relationship)
            refuse(:unprocessable_content, code: "tax_consent_recipient_relationship_invalid",
              error: "Choose how you're related", fields: %w[recipient_relationship], purpose_key: purpose)
            return
          end

          { person_name: name, email: email, relationship: relationship }
        end

        def bounded_text(value)
          text = value.is_a?(String) ? value.strip : nil
          text if text.present? && text.length <= ::TaxPortal::ConsentService::MAX_TEXT_LENGTH
        end

        # IDs, kinds and purposes only: never signer or recipient names.
        def audit_terms(consent)
          {
            consent_kind: consent.consent_kind, purpose_key: consent.purpose_key, tax_year: consent.tax_year,
            tax_return_id: consent.tax_return_id, signed_via: consent.signature_method,
            disclosure_version: consent.disclosure_version, link_id: current_portal_link.id,
            acting_basis: authority.basis
          }.compact
        end

        def refuse_unknown_form(value)
          id = portal_record_id(value)
          existing = id && TaxReturnConsent.uncached { consent_scope.find_by(id: id) }
          return render_tax_denied(:not_found, reason: "Consent form not found") unless existing

          refuse(:conflict, code: "tax_consent_already_signed",
            error: "This consent is already signed. Sign a new consent form instead.", resource: existing)
        end

        def deny_authority(decision, resource: nil, purpose_key: nil)
          render_tax_denied(:forbidden, reason: decision.reason, code: decision.code, resource: resource,
            resource_type: "TaxReturnConsent", metadata: { link_id: current_portal_link.id, acting_basis: authority.basis,
              purpose_key: purpose_key || resource&.purpose_key }.compact)
        end

        # A logged refusal: the refusal code and field names, never values.
        def refuse(status, code:, error:, fields: nil, resource: nil, purpose_key: nil)
          http_status = Rack::Utils.status_code(status)
          attributes = resource ? { resource: resource } : { resource_type: "TaxReturnConsent" }
          record_tax_audit!("mutation", outcome: "denied", http_status: http_status, reason: error, **attributes,
            metadata: { code: code, invalid_fields: fields, purpose_key: purpose_key, link_id: current_portal_link.id }.compact)
          render json: { error: error, code: code }, status: status
        end
      end
    end
  end
end
