# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Read-only view of the client, category and task choices mirrored from
      # Cornerstone Tax, and a refresh. Nothing here edits a choice: Tax is the
      # one place they are maintained. Only the organization's practice company
      # has choices; any other company is refused before anything is read or
      # fetched, since the list names Tax's taxpayer clients.
      class TimekeepingPracticeChoicesController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from TaxWorkHours::Error, with: :render_tax_error
        rescue_from Timekeeping::PracticeChoices::NotPracticeCompany, with: :render_not_practice_company

        before_action :no_store
        before_action :require_module_enabled!
        before_action :require_practice_company!

        def index
          render json: Timekeeping::PracticeChoices.admin_payload(company: current_company)
        end

        # The Tax request runs before any lock is taken; Sync then re-checks the
        # module switch, practice company and this operator's access under the
        # company lock, and writes under that same lock.
        def refresh
          result = Timekeeping::PracticeChoices::Sync.new(
            company: current_company, actor: current_user,
            authorize: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) },
            after_write: lambda { |sync_result, ledger|
              record_refresh_audit!(
                outcome: sync_result.changed ? "changed" : "unchanged",
                record_id: ledger.id,
                revision: sync_result.catalog_revision,
                counts: sync_result.counts
              )
            }
          ).call
          render json: Timekeeping::PracticeChoices.admin_payload(company: current_company).merge("changed" => result.changed)
        end

        private

        def no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::PracticeChoices::SWITCH_KEY)

          render_module_switched_off
        end

        def require_practice_company!
          return if Timekeeping::PracticeChoices.practice_company?(current_company)

          render_not_practice_company
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_not_practice_company(error = Timekeeping::PracticeChoices::NotPracticeCompany.new)
          render json: { code: error.code, error: error.message }, status: error.status
        end

        def render_tax_error(error)
          record_refresh_audit!(outcome: "failed", error_code: error.code)
          render json: { code: "tax_#{error.code}", error: error.message }, status: :bad_gateway
        end

        # One structured row per manual refresh, in place of the generic request row.
        def record_refresh_audit!(outcome:, record_id: nil, **details)
          AuditLog.record!(
            user: current_user, company_id: current_company.id, organization_id: current_company.organization_id,
            action: "timekeeping_practice_choices#refresh", record_type: "TimekeepingPracticeChoiceSync",
            record_id: record_id || TimekeepingPracticeChoiceSync.for(current_company)&.id,
            metadata: { outcome: outcome, source: Timekeeping::PracticeChoices::SOURCE }.merge(details),
            event_category: "configuration"
          )
        end
      end
    end
  end
end
