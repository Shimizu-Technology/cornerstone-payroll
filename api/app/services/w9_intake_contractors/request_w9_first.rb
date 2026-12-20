# frozen_string_literal: true

module W9IntakeContractors
  # Request a W-9 first (spec v5 §3.1): a client manager's unapproved new-hire
  # request (portal_pending_approval) becomes a pre-engagement contractor in
  # one transaction. The manager who sent the request, or staff, may do it.
  # The row keeps its id, so no rejected record is left behind.
  #
  # The row was set up as a W-2 hire, so the same transaction:
  # - refuses while a W-4 is pending ("Withdraw the W-4 first");
  # - closes the pending create request as superseded;
  # - switches the pay basis to a flat-fee contractor at a zero rate through
  #   EmployeeCompensationChangeService, from the record's first version, so
  #   the pay history agrees with the row;
  # - sets intake_exception to {} and document_readiness_required to false;
  # - takes its document requirements out of use: one with history is waived
  #   with a note (requirement events are append-only), one without is
  #   removed, and a verified one refuses the conversion;
  # - cancels its onboarding_paperwork task. Engage opens it again.
  class RequestW9First
    Result = Data.define(:employee, :change_request)

    def self.call!(company:, actor:, employee:, attrs: {}, &revalidate)
      new(company: company, actor: actor, employee: employee, attrs: attrs, revalidate: revalidate).call!
    end

    def initialize(company:, actor:, employee:, attrs:, revalidate: nil)
      @company = company
      @actor = actor
      @employee = employee
      @attrs = attrs.to_h.symbolize_keys
      @revalidate = revalidate
    end

    def call!
      Current.prevent_view_as_side_effects!
      OnboardingFormAccess.authorize!(@actor, @company, :request_w9_first)
      contractor_type, business_name = contractor_fields
      result = nil

      Employee.transaction do
        company = OnboardingFormAccess.lock_company!(@company, @actor)
        actor = OnboardingFormAccess.reauthorize!(@actor, company, :request_w9_first, @revalidate)
        employee = Employee.where(company_id: company.id).lock.find(@employee.id)
        unless employee.portal_pending_approval?
          raise Conflict.new("This hire isn't waiting for approval any more.", code: "not_pending_hire")
        end
        request = EmployeeChangeRequest.where(company_id: company.id, employee_id: employee.id, request_kind: "create")
          .pending.order(:id).lock.first
        raise Conflict.new("This hire has no pending new-hire request.", code: "not_pending_hire") unless request
        if actor.client? && request.requested_by_id != actor.id
          raise OnboardingFormAccess::Denied.new("Only the manager who sent this request, or Cornerstone, can do this.",
            code: "not_requester")
        end
        refuse_pending_w4!(employee)
        now = Time.current
        clear_requirements!(employee, actor, now)
        cancel_paperwork_tasks!(employee, actor)

        request.update!(status: :superseded, reviewed_by: actor, reviewed_at: now,
          review_notes: "Replaced by a W-9 request for a pre-engagement contractor.")
        switch_to_contractor!(employee, actor)
        employee.reload
        employee.assign_attributes(
          contractor_type: contractor_type, business_name: business_name,
          portal_pending_approval: false, readiness_gate_enforced: false, intake_exception: {},
          document_readiness_required: false, w9_intake_pending: true, w9_intake_created_by: actor
        )
        employee.save!
        W9IntakeContractors.audit!(actor: actor, company: company, employee: employee, action: "requested_w9_first",
          metadata: { change_request_id: request.id, contractor_type: contractor_type,
                      actor_kind: actor.client? ? "client_manager" : "staff" })
        result = Result.new(employee: employee, change_request: request)
      end
      result
    end

    private

    def contractor_fields
      contractor_type = @attrs[:contractor_type].to_s.strip
      unless Employee::CONTRACTOR_TYPES.include?(contractor_type)
        raise Error.new("Choose individual or business.", field: :contractor_type, code: "invalid")
      end
      business_name = @attrs[:business_name].to_s.strip.presence
      if contractor_type == "business" && business_name.nil?
        raise Error.new("Enter the business name.", field: :business_name, code: "invalid")
      end
      [ contractor_type, contractor_type == "business" ? business_name : nil ]
    end

    def refuse_pending_w4!(employee)
      pending_w4 = EmployeeChangeRequest.where(company_id: employee.company_id, employee_id: employee.id).w4.pending.exists? ||
        OnboardingFormRequest.open_requests.where(company_id: employee.company_id, employee_id: employee.id, form_kind: "w4").exists?
      raise Conflict.new("Withdraw the W-4 first.", code: "w4_pending") if pending_w4
    end

    def clear_requirements!(employee, actor, now)
      requirements = EmployeeDocumentRequirement.where(company_id: employee.company_id, employee_id: employee.id)
        .order(:id).lock.to_a
      if requirements.any? { |requirement| requirement.status == "verified" }
        raise Conflict.new("A document for this hire is already verified. Approve or reject the request instead.",
          code: "requirement_verified")
      end

      requirements.each do |requirement|
        next if requirement.status == "waived"

        if requirement.events.exists?
          from = requirement.status
          requirement.update!(status: "waived", reviewed_by: actor, reviewed_at: now,
            review_note: "Closed: this hire became a W-9 request.")
          requirement.events.create!(company_id: employee.company_id, employee_id: employee.id, actor: actor,
            event_type: "status_changed", from_status: from, to_status: "waived",
            note: "Closed: this hire became a W-9 request.")
        else
          requirement.destroy!
        end
      end
    end

    def cancel_paperwork_tasks!(employee, actor)
      EmployeeHrTask.where(company_id: employee.company_id, employee_id: employee.id, task_key: "onboarding_paperwork",
        status: "open").order(:id).lock.each do |task|
        task.update!(status: "cancelled", completed_on: PayrollBusinessClock.today, completed_by: actor,
          note: "This hire became a W-9 request.")
        task.events.create!(company_id: employee.company_id, actor: actor, status: "cancelled",
          note: "This hire became a W-9 request.")
      end
    end

    def switch_to_contractor!(employee, actor)
      employee.allow_tax_classification_change = true
      EmployeeCompensationChangeService.new(
        employee: employee, actor: actor, source: actor.client? ? "client_portal" : "w9_intake",
        reason: "Changed to a pre-engagement contractor for a W-9 request",
        effective_on: EmployeeCompensationChangeService.baseline_effective_on(employee), pay_rate: 0,
        basis: { employment_type: "contractor", contractor_pay_type: "flat_fee" }
      ).call!
    end
  end
end
