# frozen_string_literal: true

module OnboardingForms
  # "Searched, not found" (onboarding spec v6 §3.2). Staff or a client manager
  # records that a worker's paper form was looked for and not found, with a
  # reason. An imported W-4 election then reads "Missing — no paper found", and
  # a W-4 request becomes the "please complete" kind. Withholding never
  # changes here: whether to move someone to default withholding is a staff
  # decision, made case by case and recorded with a reason elsewhere.
  module PaperSearch
    class Refused < StandardError; end

    ALLOWED_STATUSES = {
      # Only where a search changes the status. A keyed W-4 with a signed date
      # was received, and a W-9 ticked on file stays ticked: for those, upload
      # the scan or untick the box on the employee page instead.
      "w4" => %w[on_file_elsewhere],
      "w9" => %w[missing_tin_on_file missing_no_tin out_of_date]
    }.freeze

    module_function

    def record!(employee:, actor:, form_kind:, reason:, request: nil)
      Guard.prevent_impersonated_writes!
      company = employee.company
      EmployeeLinks.require_invitation_management!(actor, company)
      form_kind = form_kind.to_s
      raise Refused, "Choose the W-4 or the W-9." unless EmployeeFormSearch::FORM_KINDS.include?(form_kind)

      row = Tracker.new(company).row_for(employee.id, form: form_kind)
      unless row && ALLOWED_STATUSES.fetch(form_kind).include?(row.status)
        raise Refused, "You can only say you looked for a form the records say exists somewhere but nobody has found."
      end

      ApplicationRecord.transaction do
        search = EmployeeFormSearch.create!(company_id: company.id, employee: employee, form_kind: form_kind,
          outcome: "not_found", reason: reason.to_s.strip, recorded_by: actor, recorded_by_staff: actor.staff_member?,
          recorded_at: Time.current)
        AuditLog.record!(
          user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "onboarding_form#paper_not_found", record_type: "Employee", record_id: employee.id,
          subject_name: employee.display_name, event_category: "compliance",
          metadata: { form_kind: form_kind, search_id: search.id, status_before: row.status },
          ip_address: request&.remote_ip, user_agent: request&.user_agent, request_id: request&.request_id
        )
        search
      end
    rescue ActiveRecord::RecordInvalid => error
      raise Refused, error.record.errors.full_messages.to_sentence
    end
  end
end
