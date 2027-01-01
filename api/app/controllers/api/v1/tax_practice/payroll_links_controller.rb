# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The consented link between a business Tax client and a Payroll company
      # in the same organization (#974), and the one cross-module read across
      # it. Every Tax staff role may use it.
      #
      # - update links (or relinks) the client and show reads the link summary
      #   (the company and the client's returns), each only while the client
      #   holds an active, unexpired, unrevoked payroll_entity_link Use
      #   consent, checked live by TaxReturnInformationGuard on every request.
      #   Without one, or the moment it's revoked or expires, both are a
      #   logged 403. Only a business client links.
      # - destroy unlinks; it never needs consent.
      #
      # require_tax_consent_for_payroll_link enforces the same link rule in
      # PostgreSQL. Every request writes tax_audit_logs, never Payroll's
      # audit_logs.
      class PayrollLinksController < BaseController
        TARGET = "payroll"
        PURPOSE = TaxReturnConsent::PAYROLL_ENTITY_LINK
        RETURN_LIMIT = 50
        # require_tax_consent_for_payroll_link's refusal (TaxReturnConsentGuards).
        DATABASE_GUARD_ERROR = "tax_payroll_link_requires_consent"

        before_action :set_client

        # GET /api/v1/tax_practice/clients/:client_id/payroll_link
        def show
          unless @client.linked_company_id
            return render_tax_denied(:not_found, event_category: "read", reason: "Tax client has no Payroll company link",
              code: "payroll_link_missing", metadata: { purpose_key: PURPOSE, target: TARGET })
          end

          TaxReturnConsent.transaction do
            consent = consent_or_refuse!
            next unless consent

            company = linked_company(@client.linked_company_id)
            returns = TaxReturn.for_organization(tax_organization).where(tax_client_id: @client.id)
              .order(tax_year: :desc, id: :desc).limit(RETURN_LIMIT).to_a
            tax_audit("read", resource: @client, metadata: { purpose_key: PURPOSE, target: TARGET, consent_id: consent.id,
              linked_company_id: @client.linked_company_id, return_count: returns.size })
            render json: { payroll_link: link_summary(consent, company, returns) }
          end
        end

        # PUT/PATCH /api/v1/tax_practice/clients/:client_id/payroll_link
        # { company_id }. Under the client's row lock: business only, then
        # consent, and only then is company_id looked up, so a client without
        # consent learns nothing about the organization's companies.
        def update
          TaxClient.transaction do
            @client.lock!
            unless @client.business?
              render_tax_refused(code: "payroll_link_business_only", resource_type: "TaxClient",
                error: "Only a business tax client links to a Payroll company", metadata: { invalid_fields: %w[client_type] })
              next
            end
            consent = consent_or_refuse!
            next unless consent

            company_id = tax_record_id(params[:company_id])
            company = company_id && linked_company(company_id)
            unless company
              render_tax_refused(code: "payroll_company_invalid", resource_type: "TaxClient",
                error: "Choose a Payroll company in this organization", metadata: { invalid_fields: %w[company_id] })
              next
            end

            @client.update!(linked_company_id: company.id)
            changed = @client.saved_change_to_linked_company_id?
            record_tax_audit!("mutation", resource: @client, metadata: { purpose_key: PURPOSE, target: TARGET,
              consent_id: consent.id, linked_company_id: company.id, changed_fields: (changed ? %w[linked_company_id] : []) })
            render json: { payroll_link: { tax_client_id: @client.id, linked: true, company: company_reference(company),
              consent: consent_reference(consent) } }
          end
        rescue ActiveRecord::RecordInvalid
          refuse_invalid_client
        rescue ActiveRecord::StatementInvalid => error
          raise unless error.message.include?(DATABASE_GUARD_ERROR)

          render_tax_denied(:forbidden, event_category: "mutation", reason: "No active §7216 payroll_entity_link Use consent",
            code: "tax_consent_required", metadata: { purpose_key: PURPOSE, target: TARGET, database_guard: true })
        end

        # DELETE /api/v1/tax_practice/clients/:client_id/payroll_link
        def destroy
          TaxClient.transaction do
            @client.lock!
            previous = @client.linked_company_id
            next unless previous

            @client.update!(linked_company_id: nil)
            record_tax_audit!("mutation", resource: @client, metadata: { purpose_key: PURPOSE, target: TARGET,
              unlinked_company_id: previous, changed_fields: %w[linked_company_id] })
          end
          tax_audit("read", resource: @client, metadata: { unchanged: true }) unless @client.saved_change_to_linked_company_id?
          render json: { payroll_link: { tax_client_id: @client.id, linked: false } }
        rescue ActiveRecord::RecordInvalid
          refuse_invalid_client
        end

        private

        def set_client
          @client = find_tax_record!(TaxClient, params[:client_id])
          @tax_audit_tax_client_id = @client&.id
        end

        # The covering consent, held FOR SHARE for the rest of the
        # transaction, or a logged 403 (returns nil).
        def consent_or_refuse!
          TaxReturnInformationGuard.authorize!(organization: tax_organization, tax_client: @client, purpose: PURPOSE,
            target: TARGET, lock: true)
        rescue TaxReturnInformationGuard::ConsentRequired
          render_tax_denied(:forbidden, event_category: action_name == "show" ? "read" : "mutation",
            reason: "No active §7216 payroll_entity_link Use consent", code: "tax_consent_required",
            metadata: { purpose_key: PURPOSE, target: TARGET, linked_company_id: @client.linked_company_id }.compact)
          nil
        end

        # A client row that fails validation (a concurrent change or an
        # imported legacy record): a logged 422, never a 500.
        def refuse_invalid_client
          render_tax_refused(code: "tax_client_invalid", record: @client, resource_type: "TaxClient",
            error: "The tax client's record is invalid; correct it before changing its Payroll link")
        end

        def linked_company(company_id)
          Company.where(organization_id: tax_organization.id).find_by(id: company_id)
        end

        def link_summary(consent, company, returns)
          {
            tax_client_id: @client.id, client_type: @client.client_type, display_name: @client.display_name,
            linked: true, company: company && company_reference(company), consent: consent_reference(consent),
            returns: returns.map do |tax_return|
              tax_return.slice(:id, :tax_year, :return_type, :jurisdiction, :filing_status).symbolize_keys.merge(form_type: tax_return.display_form_type, agency_name: tax_return.display_agency)
                .merge(filed_at: tax_return.filed_at&.iso8601)
            end
          }
        end

        def company_reference(company)
          { id: company.id, name: company.name }
        end

        def consent_reference(consent)
          { id: consent.id, purpose_key: consent.purpose_key, consent_kind: consent.consent_kind,
            granted_at: consent.granted_at.iso8601, expires_at: consent.expires_at.iso8601 }
        end
      end
    end
  end
end
