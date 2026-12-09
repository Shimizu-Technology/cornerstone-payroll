# frozen_string_literal: true

module PriorProviderHistory
  # Resolves one unmatched register employee in a staged draft: adds their
  # held paychecks to a roster employee, or leaves them out of the history.
  # The unmatched list is server-owned (draft saves keep the stored copy), so
  # this is the only way an entry leaves it, and every decision is audited;
  # a leave-out is also kept in the draft's import summary.
  class RegisterImportResolution
    RESOLUTIONS = %w[add leave_out].freeze
    GONE_ERROR = "This employee was already added or left out. Reload to see the latest version"

    def initialize(company:, actor:, tax_year:, lock_version:, source_key:, resolution:, employee_id: nil)
      @company, @actor = company, actor
      @tax_year, @lock_version = tax_year, lock_version
      @source_key, @resolution, @employee_id = source_key.to_s, resolution.to_s, employee_id
    end

    def call
      Authorization.ensure_authorized!(actor: actor, company_id: company.id)
      year = PriorProviderHistoryDraft.parse_tax_year(@tax_year)
      raise ArgumentError, "Tax year must be 2000–2200" unless year
      raise ArgumentError, "Choose whether to add these paychecks to an employee or leave them out" unless RESOLUTIONS.include?(@resolution)

      ModuleSwitch.with_open_locks(company, [ TaxYearScope::SWITCH_KEY ]) do |locks|
        @company = locks.fetch(:company)
        @actor = Authorization.ensure_authorized!(actor: actor, company_id: company.id, lock: true)
        TaxYearScope.ensure_cross_year_allowed!(company, year, switch_on: TaxYearScope.switch_open?(locks))
        draft = PriorProviderHistoryDraft.lock.find_by(company_id: company.id, tax_year: year)
        raise RegisterConfirmation::Conflict, "The saved draft was removed. Reload before starting again." unless draft
        if @lock_version.to_s != draft.lock_version.to_s
          raise RegisterConfirmation::Conflict.new("#{draft.updated_by.name} saved newer changes. Reload to continue from their version.", draft)
        end

        payload = draft.payload.deep_dup
        metadata = payload[RegisterImport::METADATA_KEY]
        raise ArgumentError, GONE_ERROR unless metadata.is_a?(Hash)

        held = Array(metadata["unmatched_employees"])
        entry = held.find { |candidate| candidate.is_a?(Hash) && candidate["source_key"] == @source_key }
        raise ArgumentError, GONE_ERROR unless entry

        rows = Array(entry["rows"])
        audit = { "source_name" => entry["source_name"], "paycheck_count" => rows.size, "gross_pay" => gross(rows), "tax_year" => year }
        if @resolution == "add"
          employee, duplicate_warnings = add!(payload, rows)
          if duplicate_warnings.any?
            metadata["review_warnings"] = (Array(metadata["review_warnings"]) + duplicate_warnings).uniq.first(RegisterImport::MAX_LISTED)
          end
          audit.merge!("employee_id" => employee.id)
        else
          metadata["left_out_employees"] = Array(metadata["left_out_employees"]) + [ audit.merge(
            "ssn_last4" => entry["ssn_last4"], "left_out_by_name" => actor.name, "left_out_at" => Time.current.utc.iso8601
          ) ]
        end
        metadata["unmatched_employees"] = held - [ entry ]
        draft.update!(payload: payload, updated_by: actor)
        AuditLog.record!(user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "prior_provider_histories##{@resolution == 'add' ? 'add_register_employee' : 'leave_out_register_employee'}",
          record_type: "prior_provider_history_drafts", record_id: draft.id, subject_name: company.name, metadata: audit)
        draft
      end
    end

    private

    attr_reader :company, :actor

    def add!(payload, rows)
      employee = company.employees.where.not(employment_type: "contractor").find_by(id: @employee_id)
      raise ArgumentError, "Choose an employee of this client (not a contractor)" unless employee

      periods = Array(payload["periods"])
      # Check pre-existing paychecks before appending so multiple held rows for
      # the same employee in one period can be staged for reconciliation while
      # still blocking a conflict with a paycheck already assigned to them.
      preexisting_keys = periods.each_with_object({}) do |period, map|
        next unless period.is_a?(Hash) && period["key"].present?

        map[period["key"].to_s] = Array(period["paychecks"]).any? { |check| check.is_a?(Hash) && check["employee_id"].to_s == employee.id.to_s }
      end

      added_by_period = Hash.new(0)
      rows.each do |row|
        period = periods.find { |candidate| candidate.is_a?(Hash) && candidate["key"] == row["period_key"] }
        raise ArgumentError, "The #{row['pay_date']} pay date was removed. Import the register again to add these paychecks" unless period
        if period["pay_date"].to_s != row["pay_date"].to_s
          raise ArgumentError, "The #{row['pay_date']} pay date changed. Import the register again to add these paychecks"
        end
        if preexisting_keys[row["period_key"].to_s]
          raise ArgumentError, "#{employee.full_name} already has a paycheck on #{row['pay_date']}. Choose another employee, or check the register"
        end

        period["paychecks"] = Array(period["paychecks"]) + [ row.fetch("paycheck").merge("employee_id" => employee.id, "source_employee_name" => employee.full_name) ]
        added_by_period[row["pay_date"].to_s] += 1
      end
      warnings = added_by_period.filter_map do |pay_date, count|
        "#{employee.full_name} has #{count} paychecks on #{pay_date}; combine them into one before recording" if count > 1
      end
      [ employee, warnings ]
    end

    def gross(rows)
      RegisterConfirmation.money_string(rows.sum(BigDecimal("0")) { |row| BigDecimal(row.dig("paycheck", "gross_pay").presence || "0") })
    end
  end
end
