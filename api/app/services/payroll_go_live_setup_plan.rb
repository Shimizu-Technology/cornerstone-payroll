# frozen_string_literal: true

require "digest"
require "set"

class PayrollGoLiveSetupPlan
  COMPANY_FIELDS = %w[
    address_line1 address_line2 city state zip phone email bank_name bank_address
    pay_frequency payroll_intake_source_types payroll_intake_primary_portal_source simple_payroll_register_enabled auto_create_fit_check
    check_stock_type check_offset_x check_offset_y check_layout_config active_printer_profile_id next_check_number
  ].freeze

  attr_reader :company, :source_company, :batch, :effective_on, :employee_matches,
    :company_field_proposals, :errors, :warnings, :summary, :plan, :digest

  def initialize(company:, source_company:, batch:, effective_on:)
    @company = company
    @source_company = source_company
    @batch = batch
    @effective_on = effective_on.to_date
  end

  def call
    @employee_matches, match_errors = build_employee_matches
    @company_field_proposals = build_company_field_proposals
    @errors = base_errors + match_errors
    @warnings = build_warnings
    @summary = build_summary
    @plan = {
      "source_company_id" => source_company.id,
      "company_id" => company.id,
      "historical_import_batch_id" => batch.id,
      "effective_on" => effective_on.iso8601,
      "company_field_proposals" => company_field_proposals,
      "employee_matches" => employee_matches.map do |source, target|
        {
          "source_employee_id" => source.id,
          "employee_id" => target.id,
          "employee_name" => target.full_name,
          "match_method" => durable_identity_kind(target)
        }
      end
    }
    @digest = Digest::SHA256.hexdigest(JSON.generate(fingerprint_payload))
    self
  end

  def ready?
    errors.empty?
  end

  private

  def base_errors
    values = []
    values << "The source and successor clients must be different" if company.id == source_company.id
    values << "Both clients must belong to the same organization" if company.organization_id != source_company.organization_id
    values << "Lock the verified historical import before copying live setup" unless batch.locked?
    values << "Prepare the successor employee roster before copying live setup" unless batch.historical_client_bootstrap&.applied?
    values << "The successor already has committed Cornerstone payroll" if company.pay_periods.committed.exists?

    source_schedule = current_source_schedule
    source_workweek = current_source_workweek
    values << "Confirm the source client's pay schedule before transfer" unless source_schedule&.confirmed?
    values << "Confirm the source client's legal workweek before transfer" unless source_workweek&.confirmed?
    if source_workweek&.starts_at_minutes.to_i != 0
      values << "The source legal workweek must begin at midnight for date-based payroll records"
    end

    destination_latest = [
      company.company_pay_schedules.maximum(:effective_on),
      company.company_workweeks.maximum(:effective_on)
    ].compact.max
    if destination_latest && effective_on <= destination_latest
      values << "The transfer date must be after the successor's current setup date (#{destination_latest})"
    end
    values
  end

  def build_employee_matches
    source_index = Hash.new { |hash, key| hash[key] = [] }
    source_company.employees.active.find_each do |employee|
      key = durable_identity_key(employee)
      source_index[key] << employee if key
    end

    matches = []
    errors = []
    matched_source_ids = Set.new
    company.employees.active.order(:last_name, :first_name, :id).each do |target|
      key = durable_identity_key(target)
      unless key
        errors << "#{target.full_name}: enter a valid SSN or business EIN before matching predecessor setup"
        next
      end

      candidates = source_index.fetch(key, [])
      if candidates.one?
        source = candidates.first
        if matched_source_ids.include?(source.id)
          errors << "#{target.full_name}: the source employee is already matched to another successor employee"
        elsif EmployeeCompensationChangeService.snapshot(source, effective_on)["employment_type"] !=
          EmployeeCompensationChangeService.snapshot(target, effective_on)["employment_type"]
          errors << "#{target.full_name}: source and successor tax classifications do not match"
        else
          matches << [ source, target ]
          matched_source_ids << source.id
          begin
            proposed = EmployeeCompensationChangeService.snapshot(source, effective_on)
            EmployeeCompensationChangeService.validate_basis_transition!(
              target, effective_on, proposed.slice(*EmployeeCompensationChangeService::BASIS_ATTRIBUTES),
              source: EmployeeCompensationChangeService::GO_LIVE_SOURCE
            )
            locked = EmployeeCompensationChangeService.locked_through(target)
            errors << "#{target.full_name}: transfer date overlaps locked payroll through #{locked}" if locked && effective_on <= locked
          rescue EmployeeCompensationChangeService::Error, ActiveRecord::RecordInvalid => error
            errors << "#{target.full_name}: #{error.message}"
          end
        end
      elsif candidates.empty?
        errors << "#{target.full_name}: no active predecessor employee has the same verified payroll identity"
      else
        errors << "#{target.full_name}: multiple active predecessor employees share the same payroll identity"
      end
    end

    source_company.employees.active.where.not(id: matched_source_ids.to_a).find_each do |source|
      message = if durable_identity_key(source)
        "active predecessor employee has no successor identity match"
      else
        "active predecessor employee is missing a valid SSN or business EIN"
      end
      errors << "#{source.full_name}: #{message}"
    end
    [ matches, errors ]
  end

  def durable_identity_key(employee)
    if employee.business_contractor?
      digits = employee.contractor_ein.to_s.gsub(/\D/, "")
      return [ "business_ein", digits ] if digits.length == 9

      return nil
    end

    return unless employee.valid_filing_ssn?

    [ "ssn", employee.ssn_digits ]
  end

  def durable_identity_kind(employee)
    employee.business_contractor? ? "business_ein" : "ssn"
  end

  def build_company_field_proposals
    COMPANY_FIELDS.map do |field|
      source_value = source_company.public_send(field)
      current_value = company.public_send(field)
      retain_current = field == "payroll_intake_primary_portal_source" && company.payroll_intake_source_types.present?
      proposed_value, decision = proposed_company_value(source_value, current_value, retain_current: retain_current)
      {
        "field" => field,
        "source_value" => source_value,
        "current_value" => current_value,
        "proposed_value" => proposed_value,
        "decision" => decision,
        "requires_review" => decision != "already_matches"
      }
    end
  end

  def proposed_company_value(source_value, current_value, retain_current:)
    if retain_current || value_present?(current_value)
      [ current_value, source_value == current_value ? "already_matches" : "retain_successor" ]
    elsif value_present?(source_value)
      [ source_value, "fill_blank_from_predecessor" ]
    else
      [ current_value, "missing_in_both" ]
    end
  end

  def value_present?(value)
    value == false || value == 0 || value.present?
  end

  def current_source_schedule
    @current_source_schedule ||= CompanyPaySchedule.for_date(source_company.id, effective_on)
  end

  def current_source_workweek
    @current_source_workweek ||= CompanyWorkweek.for_date(source_company.id, effective_on)
  end

  def build_warnings
    values = [
      "Paid payroll, checks, tax filings, YTD rows, loan transactions, and audit history are never copied.",
      "The source EIN is not moved during setup transfer. Complete the legal-employer handoff only after go-live approval.",
      "Balance-tracked and generic recurring loan deductions are copied inactive until the successor balance and repayment schedule are verified. Existing successor loan schedules are retained."
    ]
    values << "The source client has no EIN recorded" if source_company.ein.blank?
    employee_matches.each do |source, target|
      next if QuickbooksHistory::NameNormalizer.employee(source) == QuickbooksHistory::NameNormalizer.employee(target)

      values << "#{target.full_name}: matched to predecessor #{source.full_name} by verified payroll identity; review the name difference"
    end
    values
  end

  def build_summary
    {
      "employee_count" => employee_matches.size,
      "company_fields_needing_review_count" => company_field_proposals.count { |proposal| proposal["requires_review"] },
      "department_count" => source_company.departments.active.count,
      "payroll_field_count" => source_company.payroll_field_definitions.active.count,
      "deduction_type_count" => source_company.deduction_types.active.count,
      "recurring_deduction_count" => EmployeeDeduction.active.joins(:employee).where(employees: { company_id: source_company.id }).count,
      "recurring_payroll_field_count" => EmployeePayrollField.active.joins(:employee).where(employees: { company_id: source_company.id }).count,
      "work_profile_count" => employee_matches.count { |source, _target| EmployeeWorkProfile.for_date(source.id, effective_on).present? },
      "tipped_employee_count" => employee_matches.count { |source, _target| source.employee_tipped_occupations.exists? },
      "sensitive_profile_count" => employee_matches.count do |source, _target|
        source.ssn_encrypted.present? || source.bank_account_number_encrypted.present? || source.bank_routing_number_encrypted.present?
      end
    }
  end

  def fingerprint_payload
    records = [ source_company, company, batch, current_source_schedule, current_source_workweek ].compact
    employee_matches.each do |source, target|
      records.concat([ source, target ])
      records.concat(source.employee_w4_elections.to_a)
      records.concat(source.employee_compensation_changes.to_a)
      records.concat(source.employee_wage_rate_versions.to_a)
      records.concat(source.employee_deductions.to_a)
      records.concat(source.employee_payroll_fields.to_a)
      records.concat(source.employee_work_profiles.to_a)
      records.concat(target.employee_w4_elections.to_a)
      records.concat(target.employee_compensation_changes.to_a)
      records.concat(target.employee_wage_rate_versions.to_a)
      records.concat(target.employee_deductions.to_a)
      records.concat(target.employee_payroll_fields.to_a)
      records.concat(target.employee_work_profiles.to_a)
    end
    records.concat(source_company.departments.to_a)
    records.concat(source_company.payroll_field_definitions.to_a)
    records.concat(source_company.deduction_types.to_a)
    records.concat(company.departments.to_a)
    records.concat(company.payroll_field_definitions.to_a)
    records.concat(company.deduction_types.to_a)

    {
      "plan" => plan,
      "records" => records.uniq.sort_by { |record| [ record.class.name, record.id ] }.map do |record|
        [ record.class.name, record.id, record.updated_at&.iso8601(6) ]
      end,
      "compensation_at_cutover" => employee_matches.flatten.map do |employee|
        [ employee.id, EmployeeCompensationChangeService.snapshot(employee, effective_on),
          employee.wage_rates_on(effective_on, include_inactive: true).map do |row|
            [ row.id, row.attributes.slice(*EmployeeWageRateVersion::SNAPSHOT_ATTRIBUTES) ]
          end ]
      end,
      "company_fields" => source_company.attributes.slice(*COMPANY_FIELDS)
    }
  end
end
