# frozen_string_literal: true

module W9IntakeContractors
  # Engage (spec v5 §8.2; v3 §5.2): a pre-engagement contractor becomes an
  # ordinary, active contractor.
  #
  # - Lock order: a client manager's organization FOR SHARE, company FOR UPDATE,
  #   then employee FOR UPDATE.
  # - Needs an applied W-9 (electronic or paper) with a taxpayer ID on file.
  #   Otherwise the person engaging enters the TIN and a reason, and
  #   PAYEE_W9_MISSING stays open at year end, so the 1099 list stays blocked
  #   until a W-9 arrives.
  # - The TIN comes with its type, stored the way W-9 Apply stores it
  #   (W9ReviewDecision#apply_complete_tin!): an SSN or ITIN on an individual,
  #   an EIN on a business. A sole proprietor with an EIN becomes a business
  #   under their own legal name.
  # - Collects the hire date (a W-9 never sets one, and filing validation
  #   needs it), pay type, rate and frequency. Pay goes through
  #   EmployeeCompensationChangeService; a direct write would raise
  #   CompensationMutationError.
  # - Clearing w9_intake_pending makes Employee#new_filing_profile? true, so
  #   the full filing check runs on the saved row.
  # - Records a status event (inactive → active) and an audit row. A client
  #   manager's Engage also records a new_hire verification item that affects
  #   pay, so Cornerstone sees it before the payroll that pays them commits.
  class Engage
    ADDRESS_FIELDS = %i[address_line1 address_line2 city state zip].freeze
    PAY_FREQUENCIES = %w[biweekly weekly semimonthly monthly].freeze
    REASON_MAX = 500
    TIN_TYPES = %w[ssn itin ein].freeze

    Result = Data.define(:employee, :w9_applied)

    def self.call!(company:, actor:, employee:, attrs:, &revalidate)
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
      OnboardingFormAccess.authorize!(@actor, @company, :engage)
      input = normalized_input
      w9_applied = false
      engaged = nil

      Employee.transaction do
        company = OnboardingFormAccess.lock_company!(@company, @actor)
        actor = OnboardingFormAccess.reauthorize!(@actor, company, :engage, @revalidate)
        employee = W9IntakeContractors.lock_intake!(company, @employee.id)
        raise Conflict.new(W9IntakeContractors::CLOSED, code: "w9_intake_closed") if employee.w9_intake_closed_at
        refuse_own_record!(employee, actor)

        w9_applied = applied_w9?(employee)
        tin_override = !w9_applied
        if tin_override && (input[:tin].nil? || input[:override_reason].blank?)
          raise Error.new("No applied W-9 is on file. Enter the contractor's taxpayer ID and a reason to engage without one.",
            field: :tin, code: "w9_required")
        end
        if tin_override
          check_tin_type!(employee, input[:tin_type])
          duplicate_tin_guard!(employee, input[:tin])
        end

        effective_on = [ input[:hire_date], PayrollBusinessClock.today ].min
        employee.hire_date = input[:hire_date]
        if tin_override
          # An applied W-9 already set the address; only the override enters one.
          employee.assign_attributes(input.slice(*ADDRESS_FIELDS).compact)
          assign_tin(employee, input[:tin_type], input[:tin])
        end
        employee.w9_intake_pending = false
        employee.w9_engaged_at = Time.current
        employee.status = "active"
        Rails.logger.silence { employee.save! }

        EmployeeCompensationChangeService.new(
          employee: employee, actor: actor, source: actor.client? ? "client_portal" : "w9_intake_engage",
          reason: "Engaged after W-9 request", effective_on: compensation_effective_on(employee, effective_on),
          pay_rate: input[:pay_rate], basis: { contractor_pay_type: input[:contractor_pay_type], pay_frequency: input[:pay_frequency] }
        ).call!

        employee.employee_status_events.create!(
          company: company, actor: actor, event_type: "reactivated", previous_status: "inactive",
          resulting_status: "active", effective_date: input[:hire_date],
          internal_notes: "Engaged after a W-9 request.", source: actor.client? ? "client_portal" : "operator"
        )
        reopen_paperwork_task!(employee, actor)
        ManagerActionVerification.contractor_engaged!(employee: employee, actor: actor, effective_on: input[:hire_date])
        W9IntakeContractors.audit!(actor: actor, company: company, employee: employee, action: "engaged", metadata: {
          w9_applied: w9_applied, tin_entered_without_w9: tin_override,
          tin_type: (input[:tin_type] if tin_override),
          override_reason: (input[:override_reason] if tin_override),
          contractor_pay_type: input[:contractor_pay_type], pay_frequency: input[:pay_frequency],
          hire_date: input[:hire_date].iso8601, actor_kind: actor.client? ? "client_manager" : "staff"
        }.compact)
        engaged = employee
      end

      HrTaskSources.enqueue(engaged, "employee_created")
      Result.new(employee: engaged.reload, w9_applied: w9_applied)
    end

    private

    def normalized_input
      errors = {}
      hire_date = parse_date(@attrs[:hire_date])
      errors[:hire_date] = "Enter the date this contractor starts." unless hire_date
      pay_type = @attrs[:contractor_pay_type].to_s
      errors[:contractor_pay_type] = "Choose hourly or flat fee." unless Employee::CONTRACTOR_PAY_TYPES.include?(pay_type)
      frequency = @attrs[:pay_frequency].to_s
      errors[:pay_frequency] = "Choose how often this contractor is paid." unless PAY_FREQUENCIES.include?(frequency)
      rate = parse_rate(@attrs[:pay_rate])
      errors[:pay_rate] = "Enter a rate of 0 or more." unless rate

      tin = @attrs[:tin].to_s.gsub(/\D/, "").presence
      errors[:tin] = "Enter all 9 digits of the taxpayer ID." if tin && tin.length != 9
      tin_type = @attrs[:tin_type].to_s.strip.presence
      errors[:tin_type] = "Choose SSN, ITIN or EIN." if tin_type && !TIN_TYPES.include?(tin_type)
      reason = @attrs[:override_reason].to_s.strip.presence
      if reason
        errors[:override_reason] = "Use #{REASON_MAX} characters or fewer." if reason.length > REASON_MAX
        errors[:override_reason] = "Remove taxpayer IDs from the reason." if W9Digital.full_tin?(reason)
        begin
          HrTaskEvidence.reject_identifiers!(reason)
        rescue HrTaskWriter::Invalid => error
          errors[:override_reason] ||= error.message
        end
      end

      unless errors.empty?
        field, message = errors.first
        raise Error.new(message, field: field, code: "invalid", details: errors.transform_values { |value| [ value ] })
      end

      address = ADDRESS_FIELDS.index_with { |field| @attrs[field].to_s.strip.presence }
      { hire_date: hire_date, contractor_pay_type: pay_type, pay_frequency: frequency, pay_rate: rate,
        tin: tin, tin_type: tin_type, override_reason: reason }.merge(address)
    end

    def parse_date(value)
      return value.to_date if value.respond_to?(:to_date) && !value.is_a?(String)

      Date.iso8601(value.to_s)
    rescue Date::Error, ArgumentError
      nil
    end

    def parse_rate(value)
      return nil if value.to_s.strip.empty?

      rate = BigDecimal(value.to_s.strip)
      rate.negative? ? nil : rate.round(2)
    rescue ArgumentError
      nil
    end

    # Applied, with a taxpayer ID on the profile. "Applied For" has no TIN yet.
    def applied_w9?(employee)
      EmployeeW9ReviewRequest.where(company_id: employee.company_id, employee_id: employee.id, status: "applied").exists? &&
        employee.form_1099_tin.present?
    end

    # The digits alone can't say whether they are an SSN or an EIN, so the
    # person engaging has to.
    def check_tin_type!(employee, tin_type)
      raise Error.new("Choose whether this is an SSN, ITIN or EIN.", field: :tin_type, code: "tin_type_required") unless tin_type
      return unless employee.business_contractor? && tin_type != "ein"

      raise Error.new("A business contractor needs an EIN.", field: :tin_type, code: "tin_type_mismatch")
    end

    def assign_tin(employee, tin_type, digits)
      if tin_type == "ein"
        employee.assign_attributes(contractor_type: "business", business_name: employee.legal_name) unless employee.business_contractor?
        employee.contractor_ein = digits
      else
        employee.assign_attributes(ssn_encrypted: digits, contractor_ein: nil)
      end
    end

    # The same check W-9 Apply runs (W9ApplyGuards): no two contractor records
    # at a company share a TIN.
    def duplicate_tin_guard!(employee, digits)
      other = W9ApplyGuards.duplicate_worker(employee, digits)
      return unless other

      raise Error.new("#{other.full_name} already has this taxpayer ID at this company. Fix the other record first.",
        field: :tin, code: "duplicate_tin")
    end

    def refuse_own_record!(employee, actor)
      return unless actor.client?
      return unless EmployeeProfileIdentity.own_record_for_client_managed?(employee, actor)

      raise OnboardingFormAccess::Denied.new("You can't engage your own contractor record.", code: "own_record")
    end

    # Pay starts on the hire date when no earlier version would be left out:
    # never before the record's first pay version, never in the future.
    def compensation_effective_on(employee, effective_on)
      [ effective_on, EmployeeCompensationChangeService.baseline_effective_on(employee) ].max
    end

    # Request a W-9 first cancelled the hire's paperwork task; Engage opens it
    # again. A row that never had one gets one from HrTaskSources after commit.
    def reopen_paperwork_task!(employee, actor)
      EmployeeHrTask.where(company_id: employee.company_id, employee_id: employee.id, task_key: "onboarding_paperwork",
        source_type: "employee_created", source_id: employee.id, status: "cancelled").lock.each do |task|
        task.update!(status: "open", completed_on: nil, completed_by: nil, note: nil)
        task.events.create!(company_id: employee.company_id, actor: actor, status: "open", note: "Contractor engaged.")
      end
    end
  end
end
