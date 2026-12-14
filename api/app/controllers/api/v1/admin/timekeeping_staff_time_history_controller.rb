# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Historical Cornerstone Tax staff time for the practice company: import
      # an authorized Tax export chunk by chunk, see how it reconciles, open an
      # entry's revisions and practice references, and record a disposition for
      # what didn't reconcile. Nothing here creates approved or payable time.
      class TimekeepingStaffTimeHistoryController < BaseController
        include RecentVerification

        prepend_before_action :no_store

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::PracticeChoices::NotPracticeCompany, with: :render_not_practice_company
        rescue_from Timekeeping::StaffTimeHistory::Error, with: :render_history_error

        before_action :require_module_enabled!
        before_action :require_practice_company!
        before_action :refuse_impersonated_write!, only: :bulk_accept_unassigned

        def show
          render json: presenter.workspace(status: params[:status].presence_in(%w[open cleared resolved all]) || "open")
        end

        def entry
          payload = (id = Timekeeping::StaffTimeHistory.positive_id(params[:source_entry_id])) && presenter.entry(id)
          return render json: { code: "entry_not_found", error: "That Tax entry isn't in the imported history." }, status: :not_found unless payload

          render json: payload
        end

        # The audit rows for the four writes below are recorded by the services,
        # inside the same locks and transaction as the change.
        def create_import
          import = importer.start!(manifest: params.require(:manifest))
          render json: { import: presenter.import_json(import) }, status: :created
        end

        def apply_chunk
          result = importer.apply_chunk!(import_id: params[:import_id], index: params[:index], chunk: params.require(:chunk))
          render json: { import: presenter.import_json(result.import), applied: result.applied, completed: result.completed }
        end

        def stop_import
          import = importer.stop!(import_id: params[:import_id], reason: params[:reason])
          render json: { import: presenter.import_json(import) }
        end

        def dispose_item
          item = Timekeeping::StaffTimeHistory::Disposition.new(company: current_company, actor: current_user, authorize: authorize_write)
                                                           .record!(item_id: params[:item_id], disposition: params[:disposition].to_s,
                                                                    reason: params[:reason])
          render json: { item: presenter.item_json(item) }
        end

        def bulk_accept_unassigned
          if params.key?(:item_ids) && params[:item_ids].nil?
            raise Timekeeping::StaffTimeHistory::ValidationError.new(
              "invalid_item_ids",
              "Choose one or more open \"Time with no client\" items, or omit item_ids to accept all open items."
            )
          end

          item_ids = params.key?(:item_ids) ? params[:item_ids] : nil
          result = Timekeeping::StaffTimeHistory::Disposition.new(company: current_company, actor: current_user, authorize: authorize_write)
                                                             .bulk_accept_unassigned!(
                                                               reason: params[:reason],
                                                               expected_count: params[:expected_count],
                                                               item_ids: item_ids
                                                             )
          status = params[:status].presence_in(%w[open cleared resolved all]) || "open"
          render json: {
            resolved_count: result[:resolved_count],
            disposition: result[:disposition],
            kind: result[:kind],
            item_ids_sha256: result[:item_ids_sha256],
            workspace: presenter.workspace(status: status)
          }
        end

        private

        def refuse_impersonated_write!
          return unless impersonated_session?

          render json: { code: "impersonated", error: "Exit Sign in as before bulk accepting historical time items." }, status: :forbidden
        end

        def presenter
          Timekeeping::StaffTimeHistory::Presenter.new(company: current_company)
        end

        def importer
          Timekeeping::StaffTimeHistory::Importer.new(company: current_company, actor: current_user, authorize: authorize_write)
        end

        # Re-checks this operator's access with the company locked.
        def authorize_write
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end

        def no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::StaffTimeHistory::SWITCH_KEY)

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
          render json: { code: error.code, error: "Tax time history is only available to the organization's practice company." },
                 status: error.status
        end

        def render_history_error(error)
          render json: { code: error.code, error: error.message, details: error.details }, status: error.status
        end
      end
    end
  end
end
