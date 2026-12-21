# frozen_string_literal: true

module W9IntakeContractors
  # Add pre-engagement contractor (spec v5 §3.1 step 1; v3 §5.2): legal name,
  # individual or business, and email. No change request, no intake policy,
  # no readiness requirements and no checklist task.
  #
  # The email check runs without the login lookup (§10.2): a W-9 needs no
  # login, and a warning would reveal who has one.
  class Create
    Result = Data.define(:employee, :warnings)

    NAME_FIELDS = %i[first_name middle_name last_name].freeze

    def self.call!(company:, actor:, attrs:, &revalidate)
      new(company: company, actor: actor, attrs: attrs, revalidate: revalidate).call!
    end

    def initialize(company:, actor:, attrs:, revalidate: nil)
      @company = company
      @actor = actor
      @attrs = attrs.to_h.symbolize_keys
      @revalidate = revalidate
    end

    def call!
      Current.prevent_view_as_side_effects!
      OnboardingFormAccess.authorize!(@actor, @company, :add_contractor)
      fields = normalized_fields
      employee = nil
      warnings = []

      Employee.transaction do
        company = OnboardingFormAccess.lock_company!(@company, @actor)
        actor = OnboardingFormAccess.reauthorize!(@actor, company, :add_contractor, @revalidate)
        # An unsaved contractor, so a shared-address warning says "worker", not "employee".
        contact = EmployeeContactValidator.call(
          employee: Employee.new(company: company, employment_type: "contractor"), company: company, email: fields[:email], actor: actor,
          source: actor.client? ? "client" : "staff", check_login_identity: false
        )
        unless contact.valid?
          raise Error.new(contact.errors.values.flatten.first.then { |message| "Email #{message}" }, field: :email,
            code: contact.email_error_code || "invalid_email", details: contact.errors)
        end
        warnings = contact.warnings

        employee = Employee.new(
          company: company,
          first_name: fields[:first_name], middle_name: fields[:middle_name], last_name: fields[:last_name],
          business_name: fields[:business_name], contractor_type: fields[:contractor_type],
          email: contact.normalized_email,
          employment_type: "contractor", contractor_pay_type: "flat_fee", pay_rate: 0,
          status: "inactive", portal_pending_approval: false, readiness_gate_enforced: false,
          document_readiness_required: false, intake_exception: {},
          w9_intake_pending: true, w9_intake_created_by: actor, created_by: actor,
          contact_source: actor.client? ? "client" : "staff",
          initial_compensation_source: "w9_intake", initial_compensation_actor: actor
        )
        employee.save!
        W9IntakeContractors.audit!(actor: actor, company: company, employee: employee, action: "created",
          metadata: { contractor_type: employee.contractor_type, actor_kind: actor.client? ? "client_manager" : "staff" })
      end

      Result.new(employee: employee, warnings: warnings)
    end

    private

    def normalized_fields
      fields = {
        first_name: @attrs[:first_name].to_s.strip, middle_name: @attrs[:middle_name].to_s.strip.presence,
        last_name: @attrs[:last_name].to_s.strip, business_name: @attrs[:business_name].to_s.strip.presence,
        contractor_type: @attrs[:contractor_type].to_s.strip, email: @attrs[:email].to_s.strip
      }
      errors = {}
      errors[:first_name] = [ "Enter the contractor's first name." ] if fields[:first_name].blank?
      errors[:last_name] = [ "Enter the contractor's last name." ] if fields[:last_name].blank?
      unless Employee::CONTRACTOR_TYPES.include?(fields[:contractor_type])
        errors[:contractor_type] = [ "Choose individual or business." ]
      end
      if fields[:contractor_type] == "business" && fields[:business_name].blank?
        errors[:business_name] = [ "Enter the business name." ]
      end
      fields[:business_name] = nil unless fields[:contractor_type] == "business"
      errors[:email] = [ "Enter the contractor's email. A W-9 link needs one." ] if fields[:email].blank?
      NAME_FIELDS.each do |field|
        next if fields[field].to_s.length <= 100

        errors[field] = [ "Use 100 characters or fewer." ]
      end
      return fields if errors.empty?

      field, messages = errors.first
      raise Error.new(messages.first, field: field, code: "invalid", details: errors)
    end
  end
end
