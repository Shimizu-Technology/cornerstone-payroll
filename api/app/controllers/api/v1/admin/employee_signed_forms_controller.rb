# frozen_string_literal: true

module Api
  module V1
    module Admin
      # The forms a worker signed online, for their profile's Documents tab: each
      # signed W-4 (EmployeeChangeRequest with a signature) and W-9 (review
      # request), with when it was signed and applied. The PDFs open through the
      # reviews' own masked_copy, which checks access and logs each view.
      # Read-only. Quarantined (wrong-person) W-9s are never listed.
      class EmployeeSignedFormsController < BaseController
        before_action :private_response!
        before_action -> { require_capability!(:payroll_operations) }

        def index
          skip_default_audit_log!
          employee = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          render json: { data: w4_rows(employee) + w9_rows(employee) }
        end

        private

        def private_response!
          response.headers["Cache-Control"] = "private, no-store"
        end

        def w4_rows(employee)
          return [] unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)

          requests = EmployeeChangeRequest.w4.for_company(current_company_id).where(employee_id: employee.id)
            .where.not(employee_w4_signature_id: nil).includes(:employee_w4_signature).order(created_at: :desc, id: :desc).to_a
          elections = EmployeeW4Election.where(company_id: current_company_id, employee_id: employee.id,
            employee_change_request_id: requests.map(&:id)).index_by(&:employee_change_request_id)
          requests.map do |request|
            signature = request.employee_w4_signature
            election = elections[request.id]
            {
              form: "w4", review_id: request.id, status: request.approved? && election ? "applied" : request.status,
              channel: W4SigningChannel.for_signature(signature), signed_at: signature.signed_at.iso8601,
              applied_at: (request.reviewed_at&.iso8601 if election), effective_on: election&.effective_on&.iso8601,
              pdf: true
            }
          end
        end

        def w9_channel(submission)
          return "Paper W-9 uploaded" if submission.paper_upload?

          submission.invite_id.present? ? W4SigningChannel::EMAILED_LINK : W4SigningChannel::EMPLOYEE_APP
        end

        def w9_rows(employee)
          return [] unless ModuleSwitch.on?(current_company, W9Digital::KEY)

          EmployeeW9ReviewRequest.where(company_id: current_company_id, employee_id: employee.id).not_quarantined
            .includes(:submission).order(created_at: :desc, id: :desc).map do |review|
            submission = review.submission
            {
              form: "w9", review_id: review.id, status: review.status,
              channel: w9_channel(submission),
              signed_at: (submission.signed_at || submission.created_at).iso8601, applied_at: review.applied_at&.iso8601, effective_on: nil,
              # A paper W-9's original is the uploaded scan, already on this tab.
              pdf: !submission.paper_upload?
            }
          end
        end
      end
    end
  end
end
