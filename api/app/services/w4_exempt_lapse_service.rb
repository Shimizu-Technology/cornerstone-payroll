# frozen_string_literal: true

# Appends system_exempt_lapse elections after an edition's exempt renewal
# deadline has passed (digital W-4 plan, section 4.6).
#
# Processes any already-recorded exempt election regardless of whether
# hr.w4_digital is currently on or off, so turning the switch off never strands
# an existing exemption behind the post-deadline readiness guard. New paper W-4
# entry remains gated on hr.w4_digital.
#
class W4ExemptLapseService
  KEY = "hr.w4_digital"

  Result = Data.define(:lapsed_employee_ids, :skipped_pending_employee_ids)

  def self.run_for_company!(company_id, as_of: PayrollBusinessClock.today, pending_renewal_checker: nil)
    as_of_date = as_of.to_date
    expired_editions = expired_editions_on(as_of_date)
    return Result.new(lapsed_employee_ids: [], skipped_pending_employee_ids: []) if expired_editions.empty?

    company = Company.find_by(id: company_id)
    return Result.new(lapsed_employee_ids: [], skipped_pending_employee_ids: []) unless company

    candidate_employee_ids = EmployeeW4Election
      .where(company_id: company.id, withholding_exempt: true, exempt_tax_year: expired_editions.map(&:year))
      .distinct
      .order(:employee_id)
      .pluck(:employee_id)

    lapsed = []
    skipped_pending = []

    candidate_employee_ids.each do |employee_id|
      expired_editions.each do |edition|
        outcome = lapse_employee_for_edition!(
          company: company,
          employee_id: employee_id,
          edition: edition,
          pending_renewal_checker: pending_renewal_checker
        )
        lapsed << employee_id if outcome == :lapsed
        skipped_pending << employee_id if outcome == :skipped_pending
      end
    end

    Result.new(lapsed_employee_ids: lapsed.uniq, skipped_pending_employee_ids: skipped_pending.uniq)
  end

  def self.expired_editions_on(as_of_date)
    W4FormEdition::EDITIONS.values
      .select { |edition| edition.exemption_expired_on?(as_of_date) }
      .sort_by(&:year)
  end

  def self.renewal_needed?(employee, edition, as_of:)
    !edition.exemption_expired_on?(as_of) &&
      employee.w4_election_on(edition.exempt_renewal_deadline)&.exempt_tax_year == edition.year &&
      !pending_exempt_renewal?(employee: employee, exempt_year: edition.year, deadline: edition.exempt_renewal_deadline)
  end

  def self.pending_exempt_renewal?(employee:, exempt_year:, deadline:, checker: nil)
    return checker.call(employee: employee, exempt_year: exempt_year, deadline: deadline) if checker
    return false unless ModuleSwitch.on?(employee.company, KEY)

    request = EmployeeChangeRequest.w4.pending.find_by(company_id: employee.company_id, employee_id: employee.id)
    return false unless request

    values = request.proposed_changes
    values["withholding_exempt"] == true && values["exempt_tax_year"].to_i > exempt_year &&
      request.w4_timing.received_on <= deadline
  end

  def self.lapse_expired_employee!(employee:)
    expired_editions_on(PayrollBusinessClock.today).each do |edition|
      lapse_employee_for_edition!(company: employee.company, employee_id: employee.id, edition: edition)
    end
  end

  def self.lapse_employee_for_edition!(company:, employee_id:, edition:, pending_renewal_checker: nil)
    Employee.transaction(requires_new: true) do
      Company.lock("FOR KEY SHARE").find(company.id)
      employee = Employee.where(company_id: company.id).lock.find_by(id: employee_id)
      next :skipped unless employee && !employee.contractor?

      closed_runs = company.pay_periods.reportable_periods.without_training_baselines.where(status: %w[approved committed])
      closed_runs = closed_runs.where(parallel_run: false) unless company.practice_copy?
      lapse_effective_on = [ edition.exempt_renewal_deadline.next_day, closed_runs.maximum(:pay_date)&.next_day ].compact.max
      governing = employee.w4_election_on(lapse_effective_on)
      next :skipped unless governing&.withholding_exempt? && governing.exempt_tax_year == edition.year

      if pending_exempt_renewal?(
        employee: employee,
        exempt_year: edition.year,
        deadline: edition.exempt_renewal_deadline,
        checker: pending_renewal_checker
      )
        next :skipped_pending
      end

      election = EmployeeW4ElectionChangeService.new(
        employee: employee,
        actor: nil,
        source: "system_exempt_lapse",
        reason: lapse_reason(edition),
        attributes: {
          filing_status: "single",
          allowances: 0,
          additional_withholding: 0,
          w4_dependent_credit: 0,
          w4_step2_multiple_jobs: false,
          w4_step4a_other_income: 0,
          w4_step4b_deductions: 0,
          w4_form_version: governing.w4_form_version,
          w4_effective_on: lapse_effective_on,
          w4_signed_on: nil,
          w4_source_reference: nil,
          withholding_exempt: false,
          exempt_tax_year: nil,
          nonresident_alien: false,
          received_on: nil,
          receipt_method: "system"
        }
      ).call!

      AuditLog.record!(
        actor: Current.actor || AuditActor.system_job("W4ExemptLapseService"),
        company_id: company.id,
        organization_id: company.organization_id,
        action: "employee_w4#exempt_lapsed",
        record_type: "EmployeeW4Election",
        record_id: election.id,
        subject_name: employee.full_name,
        event_category: "compliance",
        metadata: {
          employee_id: employee.id,
          expired_exempt_tax_year: edition.year,
          exempt_renewal_deadline: edition.exempt_renewal_deadline.iso8601,
          effective_on: lapse_effective_on.iso8601
        }
      )
      PortalNotifications.w4_lapsed!(employee, election)
      :lapsed
    end
  rescue ActiveRecord::RecordNotUnique
    :already_lapsed
  end
  private_class_method :lapse_employee_for_edition!

  def self.lapse_reason(edition)
    "Automatic exempt lapse: #{edition.year} Form W-4 exempt status expired after " \
      "#{edition.exempt_renewal_deadline.iso8601}. Withholding defaulted to Single with no adjustments."
  end
  private_class_method :lapse_reason
end
