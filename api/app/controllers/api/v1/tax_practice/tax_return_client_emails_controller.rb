# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # A return's automatic client status emails (TaxReturns::StageNotice),
      # for every Tax staff role: the history, what a move to a stage would
      # email (shown before the move), stopping an email that is still
      # waiting, and the return's "Don't email this client" switch.
      #
      # Payloads carry subjects, statuses and reasons, never the client's
      # address. Audit entries carry IDs and field names only.
      class TaxReturnClientEmailsController < BaseController
        before_action :set_tax_return

        # GET /api/v1/tax_practice/returns/:return_id/client_emails
        def index
          emails = TaxReturns::StageNotice.history(@tax_return)
          tax_audit("read", resource: @tax_return, metadata: { result_count: emails.size, client_emails: true }.merge(page_refresh_metadata))
          render json: state_payload(emails)
        end

        # GET /api/v1/tax_practice/returns/:return_id/client_emails/preview?tax_workflow_stage_id=
        def preview
          stage = find_tax_record!(TaxWorkflowStage, params[:tax_workflow_stage_id])
          return unless stage

          result = TaxReturns::StageNotice.preview(@tax_return, to: stage, organization: tax_organization)
          tax_audit("read", resource: @tax_return, metadata: { stage_id: stage.id, client_email_preview: true })
          render json: { preview: result.to_h }
        end

        # POST /api/v1/tax_practice/returns/:return_id/client_emails/:id/skip
        def skip
          notice = TaxPracticeNotification.for_organization(tax_organization)
            .find_by(id: tax_record_id(params[:id]), tax_return_id: @tax_return.id)
          unless notice && TaxReturns::StageNotice.client_email?(notice)
            return render_tax_refused(code: "client_email_not_found", resource_type: "TaxPracticeNotification",
              error: "That email isn't on this return")
          end

          skipped = TaxPracticeNotification.transaction do
            if TaxReturns::BillDelivery.notice?(notice) && !TaxReturns::BillDelivery.lock_for_update?(@tax_return)
              next false
            end

            notice.lock!
            TaxReturns::StageNotice.skip!(notice).tap do |changed|
              next unless changed

              record_tax_audit!("mutation", resource: notice, tax_client_id: notice.tax_client_id,
                metadata: { changed_fields: %w[skip_reason status], status: "skipped", tax_return_id: @tax_return.id })
            end
          end
          unless skipped
            return render_tax_refused(code: "client_email_already_settled", record: notice,
              error: "That email has already been sent or stopped")
          end

          render json: { email: TaxReturns::StageNotice.payload(notice) }
        end

        # PATCH /api/v1/tax_practice/returns/:return_id/client_emails/settings { client_emails_off }
        def settings
          value = ActiveModel::Type::Boolean.new.cast(params[:client_emails_off])
          if value.nil?
            return render_tax_refused(code: "client_emails_off_required", resource_type: "TaxReturn",
              error: "Send client_emails_off as true or false")
          end

          TaxReturn.transaction do
            @tax_return.lock!
            @tax_return.update!(client_emails_off: value)
            if @tax_return.saved_changes?
              record_tax_audit!("mutation", resource: @tax_return, tax_client_id: @tax_return.tax_client_id,
                metadata: { changed_fields: %w[client_emails_off] })
            end
          end
          render json: state_payload(TaxReturns::StageNotice.history(@tax_return))
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "tax_return_invalid", record: @tax_return)
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        # A bill that can't go out any more says so here too, like the fee card.
        def email_payload(notice)
          payload = TaxReturns::StageNotice.payload(notice)
          return payload unless notice.status == "pending" && TaxReturns::BillDelivery.notice?(notice)

          @bill ||= TaxReturns::Bill.for(@tax_return)
          reason = TaxReturns::BillDelivery.waiting_skip_reason(notice, @tax_return, organization: tax_organization, bill: @bill)
          return payload unless reason

          payload.merge(status: "skipped", skip_reason: reason, skip_label: TaxReturns::StageNotice::SKIP_REASONS[reason])
        end

        def state_payload(emails)
          client = @tax_return.tax_client
          choice = TaxReturns::StageNotice.portal_email_choice(client)
          {
            client_emails: emails.map { |notice| email_payload(notice) },
            client_emails_off: @tax_return.client_emails_off,
            client_wants_email: client.notification_preference != "none" && choice != "none",
            client_wants_action_emails_only: choice == "action_needed",
            client_has_email: client.email.present?
          }
        end
      end
    end
  end
end
