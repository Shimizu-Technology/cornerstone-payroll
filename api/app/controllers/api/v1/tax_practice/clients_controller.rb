# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The Tax Client Master (#971). Every Tax staff role may list, search,
      # read, create, edit, archive and unarchive clients; ensure_internal is
      # admin-only. Dates of birth and bank numbers are masked in every
      # response except reveal_sensitive, whose read is audited fail-closed.
      class ClientsController < BaseController
        PER_PAGE = 50
        MAX_PER_PAGE = 100
        ARCHIVE_FILTERS = %w[active archived all].freeze
        PERMITTED = %i[
          client_type first_name last_name business_name date_of_birth spouse_name spouse_dob filing_status
          mailing_address email phone notification_preference has_tax_returns is_new_client has_prior_year_return
          changes_from_prior_year denied_eic_actc denied_eic_actc_year has_crypto_transactions other_income comments
          bank_routing_number bank_account_number bank_account_type wants_direct_deposit
        ].freeze

        before_action :require_tax_admin!, only: :ensure_internal
        before_action :set_client, only: %i[show update archive unarchive reveal_sensitive]

        # GET /api/v1/tax_practice/clients
        def index
          archived = params[:archived].presence || "active"
          client_type = params[:client_type].presence
          page = bounded_integer(params[:page], 1, 10_000) || 1
          per_page = bounded_integer(params[:per_page], 1, MAX_PER_PAGE) || PER_PAGE
          unless ARCHIVE_FILTERS.include?(archived) && (client_type.nil? || TaxClient::CLIENT_TYPES.include?(client_type))
            return render json: { error: "Unknown archived or client_type filter" }, status: :unprocessable_content
          end
          # Portal status filter (portal invites at scale): its own param.
          portal_status = params[:portal_status].presence
          unless portal_status.nil? || ::TaxPortal::ClientPortalStatus.valid?(portal_status)
            return render json: { error: "Unknown portal_status filter" }, status: :unprocessable_content
          end

          scope = TaxClient.for_organization(tax_organization).search(params[:q])
          scope = scope.active if archived == "active"
          scope = scope.archived if archived == "archived"
          scope = scope.where(client_type: client_type) if client_type
          scope = ::TaxPortal::ClientPortalStatus.filter(scope, portal_status)
          total = scope.count
          clients = scope.ordered.offset((page - 1) * per_page).limit(per_page).to_a
          portal = ::TaxPortal::ClientPortalStatus.for_clients(tax_organization, clients.map(&:id))
          # The search text may hold a name, so only whether one was sent is logged.
          tax_audit("read", metadata: { result_count: clients.size, total: total, archived: archived,
            client_type: client_type, searched: params[:q].present?, **{ portal_status: portal_status }.compact })
          latest = latest_returns_for(clients)
          render json: { clients: clients.map { |client|
                           TaxClientPayload.summary(client).merge(latest_return: latest[client.id], portal: portal[client.id])
                         },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # GET /api/v1/tax_practice/clients/:id
        def show
          tax_audit("read", resource: @client)
          render json: { client: detail(@client) }
        end

        # POST /api/v1/tax_practice/clients
        # A Payroll company is linked only through payroll_link, under an
        # active §7216 consent; linked_company_id here is refused.
        def create
          return refuse_payroll_link if params[:client].respond_to?(:key?) && params[:client][:linked_company_id].present?

          client = TaxClient.new(client_params.merge(organization: tax_organization))
          TaxClient.transaction do
            client.save!
            record_mutation!(client, client.saved_changes.keys)
          end
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization)
          render json: { client: detail(client) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(client)
        end

        # PATCH /api/v1/tax_practice/clients/:id
        # linked_company_id: null unlinks the Payroll company; any other
        # value is refused (link through payroll_link, under consent).
        def update
          attributes = client_params
          if params[:client].respond_to?(:key?) && params[:client].key?(:linked_company_id)
            return refuse_payroll_link unless params[:client][:linked_company_id].nil?

            attributes = attributes.merge(linked_company_id: nil)
          end

          TaxClient.transaction do
            @client.lock!
            @client.update!(attributes)
            record_mutation!(@client, @client.saved_changes.keys)
          end
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization)
          render json: { client: detail(@client) }
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(@client)
        end

        # POST /api/v1/tax_practice/clients/:id/archive
        def archive
          if @client.internal?
            return render json: { error: "The internal firm client can't be archived", code: "internal_client_protected" },
              status: :unprocessable_content
          end

          TaxClient.transaction do
            @client.lock!
            @client.archive!(current_user)
            record_mutation!(@client, %w[archived_at])
          end
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization)
          render json: { client: TaxClientPayload.summary(@client) }
        end

        # POST /api/v1/tax_practice/clients/:id/unarchive
        def unarchive
          TaxClient.transaction do
            @client.lock!
            @client.unarchive!
            record_mutation!(@client, %w[archived_at])
          end
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization)
          render json: { client: TaxClientPayload.summary(@client) }
        end

        # POST /api/v1/tax_practice/clients/:id/reveal_sensitive
        # Unmasked dates of birth and bank numbers. The read is written to
        # tax_audit_logs before the response leaves; if it can't be, the
        # response is withheld (503).
        def reveal_sensitive
          dependents = @client.dependents.ordered.to_a
          tax_audit("read", resource: @client, metadata: { revealed_fields: TaxClient::SENSITIVE_FIELDS,
            dependent_count: dependents.size })
          render json: { client: TaxClientPayload.revealed_sensitive(@client, dependents: dependents) }
        end

        # POST /api/v1/tax_practice/clients/ensure_internal
        # Creating the client is a logged mutation; finding it (already there,
        # or created by a concurrent request) is a logged read.
        def ensure_internal
          client = nil
          created = false
          TaxClient.transaction do
            client, created = TaxClient.find_or_create_internal(tax_organization)
            record_mutation!(client, %w[system_kind]) if created
          end
          @tax_audit_tax_client_id = client.id
          tax_audit("read", resource: client) unless created
          TimekeepingNativePracticeChoicesSyncJob.enqueue(tax_organization) if created
          render json: { client: TaxClientPayload.summary(client) }, status: created ? :created : :ok
        end

        private

        # Each listed client's newest return (highest tax year, then newest),
        # in one DISTINCT ON query for the page, so the list never needs every
        # return to show where each client stands.
        def latest_returns_for(clients)
          return {} if clients.empty?

          today = TaxReturnListQuery.guam_today
          TaxReturn.for_organization(tax_organization).where(tax_client_id: clients.map(&:id))
            .select("DISTINCT ON (tax_returns.tax_client_id) tax_returns.*")
            .order(Arel.sql("tax_returns.tax_client_id, tax_returns.tax_year DESC, tax_returns.id DESC"))
            .includes(:stage).to_a
            .to_h do |tax_return|
              late = tax_return.due_on.present? && !tax_return.stage&.is_terminal && tax_return.due_on < today
              [ tax_return.tax_client_id, {
                id: tax_return.id, tax_year: tax_return.tax_year, return_type: tax_return.return_type,
                due_on: tax_return.due_on&.iso8601, late: late, stage: TaxReturnPayload.stage_reference(tax_return.stage)
              } ]
            end
        end

        def set_client
          @client = find_tax_record!(TaxClient, params[:id])
          @tax_audit_tax_client_id = @client&.id
        end

        def client_params
          params.require(:client).permit(*PERMITTED)
        end

        def detail(client)
          TaxClientPayload.detail(client, contacts: client.contacts.ordered.to_a, dependents: client.dependents.ordered.to_a,
            service_types: client.service_types.ordered.to_a)
        end

        def refuse_payroll_link
          render_tax_refused(code: "payroll_link_requires_consent", resource_type: "TaxClient",
            error: "Link a Payroll company through the client's payroll link, under an active §7216 consent",
            metadata: { invalid_fields: %w[linked_company_id] })
        end

        # Field names only, never values.
        def record_mutation!(client, fields)
          record_tax_audit!("mutation", resource: client, tax_client_id: client.id,
            metadata: { changed_fields: (fields - %w[updated_at created_at]).sort })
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
