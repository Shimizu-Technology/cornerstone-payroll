# frozen_string_literal: true

module CertifiedPayroll
  # The one-time Copeland Act classification screen (docs/certified-payroll/
  # BUILD_PLAN.md CP-1.4b): lists every employee deduction type of the company
  # with a suggested class, saves a type's class, and records the date a
  # worker's written authorization for a deduction went on file. Writes run
  # under Setup.with_open_switch! (the canonical lock chain plus the switch and
  # entitlement re-check) and audit-log in the same transaction. Employer
  # contributions aren't deductions from pay, so they are not listed.
  module DeductionClassification
    TYPE_ATTRIBUTES = %i[copeland_category written_authorization_required dol_approval_reference dol_approval_expires_on].freeze
    EMPLOYER_BENEFIT_NAME = /\b(tools?|uniforms?|equipment|boots?|ppe|safety gear|housing|lodging|rent)\b/i

    module_function

    def types(company)
      DeductionType.where(company_id: company.id).where.not(category: "employer_contribution").order(:name, :id).to_a
    end

    # A starting point staff confirm, never applied on its own.
    def suggestion(type)
      if type.garnishment?
        { category: "statutory", reason: "Court-ordered garnishments and support are required by law." }
      elsif type.loan?
        { category: "permitted_3_5", reason: "Loan repayments are allowed when they carry no interest or fees (29 CFR 3.5(b))." }
      elsif type.sub_category == "rent" || type.name.to_s.match?(EMPLOYER_BENEFIT_NAME)
        { category: "restricted", reason: "Tools, uniforms, equipment and job-site housing mainly benefit the employer (29 CFR 3.5, 531.35)." }
      elsif type.sub_category.in?(%w[retirement insurance benefit allotment])
        { category: "permitted_3_5", written_authorization_required: true,
          reason: "Benefit and savings deductions need the worker's written consent (29 CFR 3.5)." }
      end
    end

    def update_type!(company:, actor:, deduction_type_id:, attrs:, revalidate: nil)
      attrs = Setup.slice(attrs, TYPE_ATTRIBUTES)
      Setup.with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        type = DeductionType.where(company_id: locked.id).where.not(category: "employer_contribution").lock.find(deduction_type_id)
        type.assign_attributes(attrs)
        Setup.persist!(type)
        Setup.audit!(locked, actor, switch, "certified_payroll_deduction_type#classify", type) if type.saved_changes.except("updated_at").any?
        type
      end
    end

    def record_authorization!(company:, actor:, employee_deduction_id:, on_file_on:, revalidate: nil)
      date = parse_date(on_file_on)
      Setup.with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        deduction = EmployeeDeduction.where(company_id: locked.id)
          .where(deduction_type_id: DeductionType.where(company_id: locked.id).where.not(category: "employer_contribution").select(:id))
          .lock.find(employee_deduction_id)
        if date && date > Time.current.in_time_zone(PayrollWageWarnings::CERTIFIED_TIME_ZONE).to_date
          raise Setup::Invalid, "The authorization date can't be in the future."
        end

        deduction.written_authorization_on_file_on = date
        Setup.persist!(deduction)
        if deduction.saved_changes.except("updated_at").any?
          Setup.audit!(locked, actor, switch, "certified_payroll_deduction_authorization#update", deduction,
            subject: "#{deduction.employee.full_name}: #{deduction.deduction_type.name}")
        end
        deduction
      end
    end

    def parse_date(value)
      return nil if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      raise Setup::Invalid, "Enter the authorization date as YYYY-MM-DD."
    end
  end
end
