# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Who opened, saved or printed a pay run's checks, stubs and reports.
      #
      # GET  /pay_periods/:pay_period_id/print_history → index
      # POST /print_history                            → create
      class PrintHistoryController < BaseController
        def index
          pay_period = PayPeriod.find_by(id: params[:pay_period_id], company_id: current_company_id)
          return render json: { error: "Pay period not found" }, status: :not_found unless pay_period

          render json: { print_history: PrintHistory.new(pay_period: pay_period).call }
        end

        # Someone printed or saved a file from a preview they already had open.
        # file_record names the record of that same person opening it, in the
        # same sign-in when it is known; everything about the file is copied
        # from that record, never taken from the request.
        def create
          skip_default_audit_log!
          purpose = params[:purpose]
          unless purpose.in?(%w[print save])
            return render json: { error: "Choose print or save" }, status: :unprocessable_entity
          end

          opened = AuditLog.find_by(id: params[:file_record], company_id: current_company_id, user_id: current_user.id)
          unless opened && PrintHistory.follow_up?(opened) && PrintHistory.opened_by_current_actor?(opened)
            return render json: { error: "File not found" }, status: :not_found
          end

          AuditLog.record!(
            actor: current_audit_actor,
            organization_id: opened.organization_id,
            company_id: current_company_id,
            action: opened.action,
            record_type: opened.record_type,
            record_id: opened.record_id,
            subject_name: opened.subject_name,
            event_category: opened.event_category,
            metadata: (opened.metadata || {}).slice(*PrintHistory::FILE_METADATA)
              .merge("purpose" => purpose, "opened_record_id" => opened.metadata["opened_record_id"] || opened.id,
                "http_method" => request.request_method, "path" => request.path)
          )
          head :no_content
        end
      end
    end
  end
end
