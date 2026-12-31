# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # IRS §7216 consents on a Tax client (#974). Every Tax staff role may
      # list, read, record and revoke them.
      #
      # - Staff record only offline consents: the taxpayer signed on paper or
      #   elsewhere. The signed copy is a clean file in the client's Tax
      #   Documents Vault (signature_evidence_document_id), or stays in the
      #   firm's own file (paper_on_file: true), said plainly on the record.
      #   Portal e-signed consents come only from the taxpayer portal.
      # - When the paper is the firm's own form (firm_form_id), its version
      #   and the SHA-256 of its wording come from the firm's template
      #   (TaxReturnConsentForms), never from the request. A form that came
      #   into use after the day they signed is refused. When more than one
      #   was in use that day, staff have to say which one was signed
      #   (firm_form_chosen: true); a form nobody chose is refused. Only
      #   another form sends disclosure_version and disclosure_text_sha256.
      # - One record is one kind: a Use or a Disclosure consent. A request that
      #   combines both is refused, as is one without signature evidence, and
      #   one signed document never backs both kinds.
      # - expires_at defaults to one year after granted_at.
      # - A consent's terms never change; revoke is the only update, once.
      #
      # Every request writes tax_audit_logs (never Payroll's audit_logs) with
      # IDs, kinds and purposes only, never signer or recipient names.
      class TaxReturnConsentsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        STATUS_FILTERS = (TaxReturnConsent::STATUSES + %w[all]).freeze
        # guard_tax_return_consent_change's refusal (TaxReturnConsentGuards).
        EVIDENCE_KIND_CONFLICT = "tax_consent_evidence_kind_conflict"
        PERMITTED = %i[
          purpose_key tax_year recipient_name disclosure_version disclosure_text_sha256 signer_name granted_at expires_at
          copy_delivered_at copy_delivery_channel
        ].freeze

        before_action :set_client
        before_action :set_consent, only: %i[show revoke]

        # GET /api/v1/tax_practice/clients/:client_id/consents
        # Filters: status (active, expired, revoked or all, the default) and
        # purpose_key. Keyset pages: pass meta.next_after_id back as after_id.
        def index
          status = params[:status].presence || "all"
          purpose = params[:purpose_key].presence
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          after_id = params[:after_id].present? ? tax_record_id(params[:after_id]) : nil
          unless STATUS_FILTERS.include?(status) && (purpose.nil? || TaxReturnConsent::PURPOSE_KEYS.include?(purpose)) &&
              (params[:after_id].blank? || after_id)
            tax_audit("read", resource_type: "TaxReturnConsent", metadata: { invalid_filter: true })
            return render json: { error: "Unknown status, purpose_key or after_id filter", code: "invalid_filter" },
              status: :unprocessable_content
          end

          now = Time.current
          scope = consents
          scope = scope.where(purpose_key: purpose) if purpose
          scope = case status
          when "active" then scope.active_at(now)
          when "expired" then scope.expired_at(now)
          when "revoked" then scope.revoked
          else scope
          end
          scope = scope.where(TaxReturnConsent.arel_table[:id].lt(after_id)) if after_id
          page = TaxReturnConsent.uncached { scope.order(id: :desc).limit(per_page + 1).to_a }
          more = page.size > per_page
          page = page.first(per_page)
          tax_audit("read", resource_type: "TaxReturnConsent", metadata: { result_count: page.size, status: status,
            purpose_key: purpose }.compact)
          render json: { consents: page.map { |consent| TaxReturnConsentPayload.summary(consent, at: now) },
            firm_forms: TaxReturnConsentForms.options(tax_organization),
            meta: { per_page: per_page, next_after_id: (page.last.id if more) } }
        end

        # GET /api/v1/tax_practice/clients/:client_id/consents/:id
        def show
          tax_audit("read", resource: @consent, metadata: audit_terms(@consent))
          render json: { consent: TaxReturnConsentPayload.summary(@consent) }
        end

        # POST /api/v1/tax_practice/clients/:client_id/consents
        # { consent: { consent_kind, purpose_key, tax_year | tax_return_id,
        #   recipient_name (Disclosure only), firm_form_id (with
        #   firm_form_chosen when several were in use that day), or
        #   disclosure_version and disclosure_text_sha256 for another form,
        #   signer_name, signature_evidence_document_id or paper_on_file,
        #   granted_at, expires_at (optional), copy_delivered_at,
        #   copy_delivery_channel } }
        def create
          body = params[:consent]
          return refuse(code: "tax_consent_invalid", error: "Send a consent object") unless body.respond_to?(:key?)

          kind = body[:consent_kind]
          if combined_kinds?(kind)
            return refuse(code: "tax_consent_combined_refused",
              error: "Use and Disclosure consents are separate records; record each on its own", fields: %w[consent_kind])
          end
          unless kind.is_a?(String)
            return refuse(code: "tax_consent_invalid", error: "consent_kind must be use or disclosure", fields: %w[consent_kind])
          end
          if body[:signature_method].present? && body[:signature_method] != "staff_offline"
            return refuse(code: "tax_consent_portal_esign_only_from_portal",
              error: "Staff record offline consents only; e-signed consents come from the taxpayer portal",
              fields: %w[signature_method])
          end
          paper_on_file = body[:paper_on_file] == true
          if body[:signature_evidence_document_id].blank? && !paper_on_file
            return refuse(code: "tax_consent_signature_evidence_required",
              error: "Choose the scan of the signed consent, or say the signed paper is in your file",
              fields: %w[signature_evidence_document_id])
          end
          if body[:signature_evidence_document_id].present? && paper_on_file
            return refuse(code: "tax_consent_invalid", error: "Choose the scan or the paper in your file, not both",
              fields: %w[paper_on_file])
          end
          form = nil
          if body[:firm_form_id].present?
            form = TaxReturnConsentForms.find(tax_organization, body[:purpose_key], body[:firm_form_id])
            unless form
              return refuse(code: "tax_consent_form_unknown", error: "That version of your firm's form wasn't found. Choose it again",
                fields: %w[firm_form_id])
            end
          end
          terms = form ? { disclosure_version: form.version, disclosure_text_sha256: form.body_sha256 } : {}

          consent = nil
          TaxReturnConsent.transaction do
            evidence = evidence_document(body[:signature_evidence_document_id]) unless paper_on_file
            unless evidence || paper_on_file
              refuse(code: "tax_consent_signature_evidence_invalid",
                error: "The signed consent must be a clean, undeleted file in this client's Tax Documents Vault",
                fields: %w[signature_evidence_document_id])
              next
            end
            tax_return = nil
            if body[:tax_return_id].present?
              tax_return = client_return(body[:tax_return_id])
              unless tax_return
                refuse(code: "tax_consent_invalid", error: "The tax return must be this client's", fields: %w[tax_return_id])
                next
              end
            end

            consent = TaxReturnConsent.new(body.permit(*PERMITTED).to_h.merge(terms).merge(organization: tax_organization,
              tax_client: @client, tax_return: tax_return, consent_kind: kind, signature_method: "staff_offline",
              signature_evidence_document: evidence, paper_on_file: paper_on_file, created_by: current_user))
            if form && TaxReturnConsentForms.too_new?(form, consent.granted_at)
              refuse(code: "tax_consent_form_too_new",
                error: "Your firm started using that form after the day they signed. Choose the form they signed",
                fields: %w[firm_form_id granted_at])
              next
            end
            if form_not_chosen?(body, form, consent)
              refuse(code: "tax_consent_form_not_chosen",
                error: "More than one version of your form was in use the day they signed. Choose the one they signed",
                fields: %w[firm_form_id])
              next
            end
            unless consent.save
              kind_conflict = consent.errors.of_kind?(:signature_evidence_document, :kind_conflict)
              refuse(code: kind_conflict ? EVIDENCE_KIND_CONFLICT : "tax_consent_invalid", record: consent)
              next
            end
            record_tax_audit!("mutation", resource: consent, metadata: audit_terms(consent).merge(created: true,
              firm_form: form.present?))
          end
          return if performed?

          render json: { consent: TaxReturnConsentPayload.summary(consent) }, status: :created
        rescue ActiveRecord::StatementInvalid => error
          raise unless database_refusal?(error)

          kind_conflict = error.message.include?(EVIDENCE_KIND_CONFLICT)
          refuse(code: kind_conflict ? EVIDENCE_KIND_CONFLICT : "tax_consent_invalid",
            error: "The consent was refused by its database guard",
            fields: (%w[signature_evidence_document_id] if kind_conflict))
        end

        # POST /api/v1/tax_practice/clients/:client_id/consents/:id/revoke
        # { reason (optional) }. Takes effect at once: the next cross-module
        # read under this consent is refused. A consent already revoked
        # (including by a concurrent request) is a logged 409.
        def revoke
          reason = params[:reason]
          unless reason.nil? || reason.is_a?(String)
            return refuse(code: "tax_consent_invalid", error: "reason must be text", fields: %w[revocation_reason])
          end

          TaxReturnConsent.transaction do
            @consent.lock!
            if @consent.revoked?
              record_tax_audit!("mutation", outcome: "denied", http_status: 409, resource: @consent,
                reason: "Consent is already revoked", metadata: audit_terms(@consent).merge(code: "tax_consent_already_revoked"))
              render json: { error: "This consent is already revoked.", code: "tax_consent_already_revoked" }, status: :conflict
              next
            end

            @consent.revoke!(actor: current_user, reason: reason)
            record_tax_audit!("mutation", resource: @consent, metadata: audit_terms(@consent).merge(revoked: true))
          end
          return if performed?

          render json: { consent: TaxReturnConsentPayload.summary(@consent) }
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "tax_consent_invalid", record: @consent)
        end

        private

        def set_client
          @client = find_tax_record!(TaxClient, params[:client_id])
          @tax_audit_tax_client_id = @client&.id
        end

        def consents
          TaxReturnConsent.for_organization(tax_organization).where(tax_client_id: @client.id)
        end

        def set_consent
          id = tax_record_id(params[:id])
          @consent = id && TaxReturnConsent.uncached { consents.find_by(id: id) }
          return if @consent

          render_tax_denied(:not_found, reason: "Consent not found for this client")
        end

        # The client's clean, undeleted vault file, held FOR NO KEY UPDATE
        # (the lock guard_tax_return_consent_change takes too) so it can't be
        # deleted, or back a consent of the other kind, before this one
        # commits.
        def evidence_document(value)
          id = tax_record_id(value)
          document = id && TaxReturnDocument.for_organization(tax_organization).where(tax_client_id: @client.id).live
            .lock("FOR NO KEY UPDATE").find_by(id: id)
          document if document&.downloadable?
        end

        # The firm's form is named by staff, or by the page when only one was in
        # use that day. Another form brings its own version instead.
        def form_not_chosen?(body, form, consent)
          return false if body[:firm_form_chosen] == true && form
          return false if form.nil? && consent.disclosure_version.present?

          TaxReturnConsentForms.several_in_use?(tax_organization, consent.purpose_key, consent.granted_at)
        end

        def client_return(value)
          id = tax_record_id(value)
          id && TaxReturn.for_organization(tax_organization).where(tax_client_id: @client.id).find_by(id: id)
        end

        # Use and Disclosure together, in a list or one value: never one record.
        def combined_kinds?(kind)
          values = Array(kind.respond_to?(:to_unsafe_h) ? kind.to_unsafe_h.values : kind)
            .flat_map { |value| value.to_s.downcase.split(/[^a-z]+/) }
          values.include?("both") || (values.include?("use") && values.include?("disclosure"))
        end

        # A check, foreign key or guard trigger refusal, raised only when a
        # concurrent change slipped past the checks above.
        def database_refusal?(error)
          error.is_a?(ActiveRecord::InvalidForeignKey) || error.cause.is_a?(PG::CheckViolation) ||
            error.cause.is_a?(PG::InsufficientPrivilege)
        end

        # IDs, kinds and purposes only: never signer or recipient names.
        def audit_terms(consent)
          {
            consent_kind: consent.consent_kind, purpose_key: consent.purpose_key, tax_year: consent.tax_year,
            tax_return_id: consent.tax_return_id, evidence_document_id: consent.signature_evidence_document_id,
            paper_on_file: (true if consent.paper_on_file), disclosure_version: consent.disclosure_version, granted_at: consent.granted_at&.iso8601,
            expires_at: consent.expires_at&.iso8601, copy_delivery_channel: consent.copy_delivery_channel
          }.compact
        end

        def refuse(code:, error: "Validation failed", record: nil, fields: nil)
          metadata = fields ? { invalid_fields: fields } : {}
          render_tax_refused(code: code, error: error, record: record, resource_type: "TaxReturnConsent", metadata: metadata)
        end

        def bounded_integer(value, min, max)
          return nil if value.blank?

          integer = Integer(value.to_s, 10)
          integer if integer.between?(min, max)
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
